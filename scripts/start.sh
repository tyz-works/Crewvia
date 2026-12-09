#!/usr/bin/env bash
set -euo pipefail

# start.sh — Launch a crewvia agent (Director or Worker)
# Usage:
#   ./scripts/start.sh director               # Start as Director
#   ./scripts/start.sh worker [skill1 skill2 ...]  # Start as Worker with given skills

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- .env ファイルから環境変数を読み込む ---
# 既存の env var は上書きしない（env > .env > config の優先順位を維持）
if [[ -f "${REPO_ROOT}/.env" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    key="${line%%=*}"
    if [[ -z "${!key:-}" ]]; then
      export "$line"
    fi
  done < "${REPO_ROOT}/.env"
fi

# --- ユーザー由来の CREWVIA_WORKER_MODEL をフラグとして記録 ---
# config 読み込みブロックより前に記録しないと、config が CREWVIA_WORKER_MODEL を
# 上書き export した後では「ユーザーが設定した」か「config のデフォルト」かが区別できなくなる。
# このフラグを使って model_per_skill の適用可否を判定する（実装C参照）。
WORKER_MODEL_EXPLICIT=0
[[ -n "${CREWVIA_WORKER_MODEL:-}" ]] && WORKER_MODEL_EXPLICIT=1

# --- crewvia.yaml からシステム設定を読み込む ---
# 環境変数が既に設定されていれば config より優先される。
# 設定を追加する場合はここにロード処理を足す。
CONFIG_FILE="${REPO_ROOT}/config/crewvia.yaml"
# 共通 + マシン固有の local は scripts/lib_config.py が重ねて読む唯一の入口 (knowledge/machine-local-config.md)。
# 壊れた local は共通の値に黙って戻さず、起動を止める (mode / approval_channel を取り違えない)。
_crewvia_config_get() {
  python3 "${SCRIPT_DIR}/lib_config.py" --root "${REPO_ROOT}" get "$@" 2>/dev/null || true
}
if ! _CFG_ERR="$(python3 "${SCRIPT_DIR}/lib_config.py" --root "${REPO_ROOT}" dump --json 2>&1 >/dev/null)"; then
  echo "[crewvia] ERROR: config を読めません — ${_CFG_ERR}" >&2
  echo "[crewvia]   config/crewvia.local.yaml を直すか、一時的に退避してください (共通の値には黙って戻しません)。" >&2
  exit 1
fi
if [[ -z "${CREWVIA_WIP_LIMIT:-}" ]]; then
  WIP_FROM_CONFIG="$(_crewvia_config_get wip_limit)"
  if [[ "$WIP_FROM_CONFIG" =~ ^[0-9]+$ ]]; then
    export CREWVIA_WIP_LIMIT="$WIP_FROM_CONFIG"
  fi
fi
if [[ -z "${CREWVIA_DIRECTOR_MODEL:-}" ]]; then
  ORCH_MODEL_FROM_CONFIG="$(_crewvia_config_get director_model)"
  if [[ -n "$ORCH_MODEL_FROM_CONFIG" ]]; then
    export CREWVIA_DIRECTOR_MODEL="$ORCH_MODEL_FROM_CONFIG"
  fi
fi
# WORKER_MODEL_FROM_CONFIG はローカル変数のみ (export しない)。
# export すると tmux server env に継承され、Director tab や他 Worker tab が
# WORKER_MODEL_EXPLICIT=1 として誤検知し、model_per_skill が silent 無効化される。
# herdr は _HERDR_SERVER_ENV_DENY_PREFIXES で保護済みだが、tmux / inline は
# この export だけで守る必要があるため、ここではローカル保持に留める。
WORKER_MODEL_FROM_CONFIG=""
if [[ -z "${CREWVIA_WORKER_MODEL:-}" ]]; then
  WORKER_MODEL_FROM_CONFIG="$(_crewvia_config_get worker_model)"
fi
# Default fallback（config ファイル無しでも必ず値が入る）
export CREWVIA_WIP_LIMIT="${CREWVIA_WIP_LIMIT:-8}"

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 director | worker [skill1 skill2 ...]" >&2
  exit 1
fi

ROLE="$1"
shift || true

case "$ROLE" in
  director)
    AGENT_FILE="agents/director.md"
    SKILLS_ARR=()
    ;;
  worker)
    AGENT_FILE="agents/worker.md"
    SKILLS_ARR=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --mission) shift; shift ;;
        --name)    AGENT_NAME="$2"; shift 2 ;;
        --task)    shift; shift ;;
        --skills)  IFS=',' read -ra _sk <<< "$2"; SKILLS_ARR+=("${_sk[@]}"); shift 2 ;;
        --*)       echo "[start.sh] WARNING: unknown flag '$1' ignored" >&2; shift ;;
        *)         SKILLS_ARR+=("$1"); shift ;;
      esac
    done
    ;;
  *)
    echo "ERROR: Unknown role '$ROLE'. Use 'director' or 'worker'." >&2
    exit 1
    ;;
esac

# --- Worker モデル解決ヘルパー ---
# dry-run と実経路の両方から呼び、挙動を統一する。
# lib_model.py が空を返した場合は WORKER_MODEL_FROM_CONFIG にフォールバック。
# 2>/dev/null は使わない — config 不在 / PyYAML 未導入 / YAML 破損の警告は
# 起動端末に表示させることで Director が異常検知できるようにする。
_resolve_worker_model() {
  local skills_csv="${1:-}"
  local result
  result="$(python3 "${SCRIPT_DIR}/lib_model.py" resolve --config "${CONFIG_FILE}" --skills "${skills_csv}")"
  if [[ -z "${result}" ]]; then
    result="${WORKER_MODEL_FROM_CONFIG:-}"
  fi
  printf '%s' "${result}"
}

# --- 束ねた起動: CREWVIA_BIND_TASK=<slug>/<tid> (モデルの段上げ PR-2。設計 knowledge/model-escalation.md §4.3-3・§4.5) ---
# 段上げした task 専用の Worker を起動する。モデルは card から `plan.sh model-for` で取る (**1 か所**。値の検査 =
# check_mission_slug / check_task_id も plan.sh 側。start.sh は値を渡すだけ)。決められない (値が壊れている・card が無い・
# model_override が壊れている・exit 1) ときは **起動しない** — 束ねの無い Worker が普通に task を取るより安全。
# dry-run (CREWVIA_PRINT_MODEL=1) と実際の起動の両方が、ここで決めた BIND_MODEL を使う。
# queue は REPO_ROOT/queue を**明示して渡す**: start.sh は後で CREWVIA_QUEUE を同じ値に固定するが、ここは固定の前なので、
# 引き継いだ env (別の queue を指しうる) を読ませると card の解決が起動後の Worker と食い違う。
BIND_TASK=""
BIND_MODEL=""
BIND_ERR=""
BIND_PULL_FLAGS=""
BIND_SOURCE="skill"
if [[ -n "${CREWVIA_BIND_TASK:-}" ]]; then
  BIND_TASK="${CREWVIA_BIND_TASK}"
  if [[ "${ROLE}" != "worker" ]]; then
    BIND_ERR="CREWVIA_BIND_TASK は worker の起動にだけ使えます (role: ${ROLE})"
  elif [[ "$BIND_TASK" != */* || "${BIND_TASK#*/}" == */* || "${BIND_TASK%%/*}" == "" || "${BIND_TASK#*/}" == "" ]]; then
    BIND_ERR="CREWVIA_BIND_TASK は <mission_slug>/<task_id> の形です"
  else
    _BIND_SLUG="${BIND_TASK%%/*}"
    _BIND_TID="${BIND_TASK#*/}"
    if _BIND_OUT="$(CREWVIA_QUEUE="${REPO_ROOT}/queue" bash "${SCRIPT_DIR}/plan.sh" model-for "$_BIND_TID" --mission "$_BIND_SLUG" --source 2>/dev/null)" \
        && BIND_MODEL="$(printf '%s\n' "$_BIND_OUT" | sed -n 1p)" && [[ -n "$BIND_MODEL" ]]; then
      BIND_SOURCE="$(printf '%s\n' "$_BIND_OUT" | sed -n 2p)"
      [[ "$BIND_SOURCE" == "override" ]] || BIND_SOURCE="skill"      # card に model_override が無い束ね = skills の既定 (override と書かない)
      BIND_PULL_FLAGS="--task ${_BIND_TID} --mission ${_BIND_SLUG} "
    else
      BIND_MODEL=""
      BIND_ERR="plan.sh model-for が ${BIND_TASK} の実効モデルを決められませんでした (値の形・card の有無・model_override・config を確認: bash scripts/plan.sh model-for <tid> --mission <slug>)"
    fi
  fi
fi

# --- dry-run モード: CREWVIA_PRINT_MODEL=1 ---
# AGENT_NAME 割り当て・registry 書き込みなど副作用のある処理より前に exit する。
# QA が何度実行しても registry / worktree を汚さない。
if [[ "${CREWVIA_PRINT_MODEL:-0}" == "1" ]]; then
  if [[ -n "$BIND_ERR" ]]; then
    echo "[crewvia] ERROR: $BIND_ERR" >&2
    exit 1
  fi
  if [[ "${ROLE}" == "director" ]]; then
    echo "${CREWVIA_DIRECTOR_MODEL:-}"
  elif [[ "${WORKER_MODEL_EXPLICIT}" == "1" ]]; then
    echo "${CREWVIA_WORKER_MODEL:-}"
  elif [[ -n "$BIND_MODEL" ]]; then
    echo "$BIND_MODEL"
  else
    _SKILLS_CSV="$(IFS=,; echo "${SKILLS_ARR[*]:-}")"
    echo "$(_resolve_worker_model "${_SKILLS_CSV}")"
  fi
  exit 0
fi

# --- permission mode 解決ヘルパー（課題2） ---
# dry-run と実経路の両方から呼び、挙動を統一する（_resolve_worker_model と同じ設計）。
#
# 背景: grep で確認した通り、旧 start.sh には --permission-mode 指定が一切なく、
# claude CLI の permission mode は「起動ディレクトリごとの永続設定」(過去にその
# ディレクトリで対話選択した値、無ければ CLI 既定値) に依存していた。
# 2026-09-08 に別 skill の Worker 2 名 (qa の Arjun, docs の Minjun) が
# 「default (= 旧称 manual, ask each time)」で起動し、ツール呼び出しのたびに
# 対話式の番号選択プロンプトで停止する事故が発生（$0 --help 上のエイリアス表
# `manual` → `default` は claude 2.1.263 のバンドルで確認済み）。
#
# 対応: Worker には --permission-mode auto を明示指定する。
#   - auto は claude --help / 対話メニュー文言 (claude 2.1.263 実測) で
#     "no routine prompts; a reviewer model screens actions" と説明されており、
#     bypassPermissions ("no further prompts" = 全チェック無効) とは別の値。
#   - crewvia の実質的な安全弁は hooks/pre-tool-use.sh (Bash|Write|Edit|MultiEdit
#     を横取りし、config/skill-permissions.yaml の allow/deny → 不一致なら
#     Taskvia 承認フローへ blocking で問い合わせ、必ず allow/deny を返す。
#     emit_decision は "ask" を返さない) であり、これは permission mode の値に
#     関わらず常に実行される（hook はモードから独立したチェックポイント）。
#     つまり auto にしても（横取り対象の Bash|Write|Edit|MultiEdit|NotebookEdit
#     については）Taskvia 承認ゲートは無効化されない。ただし横取り対象は
#     この 5 ツールのみで、WebFetch や Task 等は auto 下では無確認のまま
#     実行される (t007, PR#189 レビュー指摘・Seo 補足)。
#   - knowledge/pr-85-analysis.md は 2026-09-02 時点の `--permission-mode auto`
#     (PR #85, 2026-05-12 作成) を「実質 bypass 相当」として明示的に却下しているが、
#     これは当時の auto の意味論に基づく判断であり、現行 auto の意味論
#     ("reviewer model screens actions") には当てはまらない。念のため、より緩い
#     bypassPermissions は採用しない。
#
# Director には明示指定しない (デフォルトのまま = 対話確認が残る)。理由:
#   hooks/pre-tool-use.sh は起動直後に registry から role: director を検出すると
#   Taskvia 承認を完全スキップする（ソース冒頭のコメント参照）。つまり Director に
#   とっては CLI 側の対話確認こそが唯一の安全弁であり、ここまで緩めると
#   "緩すぎると危険" 側に倒れる。Director は Taizo が mux_attach で直接監視する
#   運用が前提（start.sh 末尾で kickoff 後に自動 attach）で、今回報告された事故も
#   Worker 限定のため、Director の挙動は変更しない。
#
# env var で上書き可能（config.yaml 化はスコープ外 — 必要になったら追加）。
_resolve_permission_mode() {
  local role="$1"
  if [[ "${role}" == "director" ]]; then
    printf '%s' "${CREWVIA_DIRECTOR_PERMISSION_MODE:-}"
  else
    # ${VAR-default} (コロン無し) を使う: 未設定なら auto、明示的に空文字を
    # export した場合はそれを尊重し空のままにする（CLI 既定への opt-out 手段
    # として残す）。他の env var (CREWVIA_WORKER_MODEL 等) は空文字=未設定
    # 扱いが慣例だが、ここは対話プロンプト停止事故の恒久対策としての既定値
    # 上書きなので、意図的に空 export した運用者の判断を優先する。
    printf '%s' "${CREWVIA_WORKER_PERMISSION_MODE-auto}"
  fi
}

# --- dry-run モード: CREWVIA_PRINT_PERMISSION_MODE=1 ---
# CREWVIA_PRINT_MODEL と同じく副作用のある処理より前に exit する。
if [[ "${CREWVIA_PRINT_PERMISSION_MODE:-0}" == "1" ]]; then
  echo "$(_resolve_permission_mode "${ROLE}")"
  exit 0
fi

# Determine AGENT_NAME
REGISTRY_YAML="${REPO_ROOT}/registry/workers.yaml"

if [[ "${ROLE}" == "director" ]]; then
  # Check if an director is already registered
  EXISTING_ORCH=$(python3 "${SCRIPT_DIR}/lib_registry.py" get-director "$REGISTRY_YAML" 2>/dev/null || true)

  if [[ -n "$EXISTING_ORCH" ]]; then
    AGENT_NAME="$EXISTING_ORCH"
  else
    # First launch: prompt for name or use random
    echo ""
    echo "[crewvia] 初回起動です。Director の名前を入力してください。"
    echo "          半角英字のみ（例: Alex）。Enter で自動割り当て。"
    printf "> "
    read -r INPUT_NAME </dev/tty || INPUT_NAME=""
    if [[ "$INPUT_NAME" =~ ^[a-zA-Z]+$ ]]; then
      AGENT_NAME="$INPUT_NAME"
    else
      AGENT_NAME=$(bash "${SCRIPT_DIR}/assign-name.sh")
    fi
    # Register director in registry
    mkdir -p "${REPO_ROOT}/registry"
    python3 "${SCRIPT_DIR}/lib_registry.py" register-director "$REGISTRY_YAML" "$AGENT_NAME"
    echo "[crewvia] Director '${AGENT_NAME}' を registry に登録しました。"
  fi
else
  # Director の env から AGENT_NAME が漏れていたら無視して再割り当てする
  if [[ -n "${AGENT_NAME:-}" ]]; then
    EXISTING_DIR=$(python3 "${SCRIPT_DIR}/lib_registry.py" get-director "$REGISTRY_YAML" 2>/dev/null || true)
    if [[ "${AGENT_NAME}" == "$EXISTING_DIR" ]]; then
      echo "[crewvia] AGENT_NAME='${AGENT_NAME}' は Director 名と一致 — Worker 用に再割り当てします。" >&2
      unset AGENT_NAME
    fi
  fi
  if [[ -z "${AGENT_NAME:-}" ]]; then
    AGENT_NAME=$(bash "${SCRIPT_DIR}/assign-name.sh" "${SKILLS_ARR[@]+"${SKILLS_ARR[@]}"}")
  fi
fi

# --- 並列モード選択（Director 起動時のみ、CREWVIA_MUX_ENABLED 未設定時のみ） ---
# Director が並列モードを選ぶと、CREWVIA_MUX_ENABLED=1 が exec claude に引き継がれ、
# Director が後続で起動する Worker もすべて mux ウィンドウ (tmux or herdr) で動く。
# backend は CREWVIA_MUX env または config/crewvia.yaml の mode: で決まる。
#
# herdr backend を要求しているのに herdr が不在 / server を起動できないなら exit 1。
# （server 未起動なら lib_mux.py available が detached で起動する）
# tmux にフォールバックしない（異なる mux に分散する事故防止）。
if [[ "${ROLE}" == "director" ]] && [[ -z "${CREWVIA_MUX_ENABLED:-}" ]]; then
  # --- 実効 backend を最初に 1 回だけ解決する (env CREWVIA_MUX > config mode: > auto) ---
  # server の検査・export・案内文はこの値だけを使う。env と config の mode: が別の
  # backend を指すとき (例: CREWVIA_MUX=rex + mode: herdr) に、config 側の backend の
  # 検査や export が env を上書きして食い違う事故を防ぐ (QA F1 / Codex F1)。
  # env も config も tmux / herdr / rex / hc でなければ _EFFECTIVE_BACKEND は空 (auto / inline)。
  _ENV_MUX="$(printf '%s' "${CREWVIA_MUX:-}" | tr '[:upper:]' '[:lower:]')"
  MODE_FROM_CONFIG="$(_crewvia_config_get mode)"
  _EFFECTIVE_BACKEND=""
  case "$_ENV_MUX" in
    tmux|herdr|rex|hc) _EFFECTIVE_BACKEND="$_ENV_MUX" ;;
  esac
  if [[ -n "$_EFFECTIVE_BACKEND" ]]; then
    # env が config の mode: より優先。config が別の backend (tmux / herdr / rex / hc) を
    # 指すときだけ env 側に揃える。config が空 (→ 従来どおり確認プロンプト) や inline
    # (→ 従来どおり inline) のときと、env == config のときの既存の動作は変えない。
    case "$MODE_FROM_CONFIG" in
      tmux|herdr|rex|hc) MODE_FROM_CONFIG="$_EFFECTIVE_BACKEND" ;;
    esac
    export CREWVIA_MUX="$_EFFECTIVE_BACKEND"
  fi

  # rex: server を (無ければ) 掃除した env で起動し api_revision を検査する。
  # herdr と違い lib_mux.py available は server を起動しないので、ここで明示的に行う
  # (rex-mux-backend.md §10.1 案 2)。起動できなければ tmux に落とさず exit 1。
  _REX_CHECKED=0
  _require_rex() {
    local why="$1"
    [[ "$_REX_CHECKED" == "1" ]] && return 0
    if ! command -v rex >/dev/null 2>&1; then
      echo "[crewvia] ERROR: ${why} が設定されていますが rex バイナリが見つかりません。" >&2
      echo "          rex をインストールするか CREWVIA_MUX=tmux に変更してください。" >&2
      exit 1
    fi
    if ! CREWVIA_MUX=rex python3 "${SCRIPT_DIR}/lib_mux.py" ensure-server; then
      echo "[crewvia] ERROR: ${why} が設定されていますが rex server を使えません（理由は上）。" >&2
      echo "          'rex server status' / 'rex server logs' を確認してください。" >&2
      exit 1
    fi
    _REX_CHECKED=1
  }
  if [[ "$_EFFECTIVE_BACKEND" == "rex" ]]; then
    _require_rex "CREWVIA_MUX=rex"
  fi

  # herdr が実効 backend のときだけ herdr の不在チェックを先に行う
  if [[ "$_EFFECTIVE_BACKEND" == "herdr" ]]; then
    if ! command -v herdr >/dev/null 2>&1; then
      echo "[crewvia] ERROR: CREWVIA_MUX=herdr が設定されていますが herdr バイナリが見つかりません。" >&2
      echo "          herdr をインストールするか CREWVIA_MUX=tmux に変更してください。" >&2
      exit 1
    fi
    if ! python3 "${SCRIPT_DIR}/lib_mux.py" available >/dev/null 2>&1; then
      echo "[crewvia] ERROR: CREWVIA_MUX=herdr が設定されていますが herdr server を起動できません。" >&2
      echo "          手動で 'herdr server' を実行し、~/.config/herdr/herdr-server.log を確認してください。" >&2
      exit 1
    fi
  fi

  # hc (herdr-core) が実効 backend のときだけ hc の不在チェックを先に行う
  if [[ "$_EFFECTIVE_BACKEND" == "hc" ]]; then
    if ! command -v hc >/dev/null 2>&1; then
      echo "[crewvia] ERROR: CREWVIA_MUX=hc が設定されていますが hc バイナリが見つかりません。" >&2
      echo "          hc (herdr-core) をインストールするか CREWVIA_MUX=tmux に変更してください。" >&2
      exit 1
    fi
    if ! python3 "${SCRIPT_DIR}/lib_mux.py" available >/dev/null 2>&1; then
      echo "[crewvia] ERROR: CREWVIA_MUX=hc が設定されていますが hc server を使えません。" >&2
      echo "          'hc server status' を確認してください。" >&2
      exit 1
    fi
  fi

  if [[ "$MODE_FROM_CONFIG" == "herdr" ]]; then
    # herdr backend を config で指定している場合も不在チェック
    if ! command -v herdr >/dev/null 2>&1 || ! python3 "${SCRIPT_DIR}/lib_mux.py" available >/dev/null 2>&1; then
      echo "[crewvia] ERROR: ${_EFFECTIVE_BACKEND:+CREWVIA_MUX=herdr / }mode: herdr が設定されていますが herdr が利用できません。" >&2
      exit 1
    fi
    export CREWVIA_MUX=herdr
    export CREWVIA_MUX_ENABLED=1
    echo "[crewvia] herdr 並列モードで起動します（config 設定）。"
  elif [[ "$MODE_FROM_CONFIG" == "rex" ]]; then
    _require_rex "config に mode: rex"
    export CREWVIA_MUX=rex
    export CREWVIA_MUX_ENABLED=1
    echo "[crewvia] rex 並列モードで起動します（config 設定）。"
  elif [[ "$MODE_FROM_CONFIG" == "hc" ]]; then
    if ! command -v hc >/dev/null 2>&1 || ! python3 "${SCRIPT_DIR}/lib_mux.py" available >/dev/null 2>&1; then
      echo "[crewvia] ERROR: ${_EFFECTIVE_BACKEND:+CREWVIA_MUX=hc / }mode: hc が設定されていますが hc が利用できません。" >&2
      exit 1
    fi
    export CREWVIA_MUX=hc
    export CREWVIA_MUX_ENABLED=1
    echo "[crewvia] hc 並列モードで起動します（config 設定）。"
  elif [[ "$MODE_FROM_CONFIG" == "tmux" ]]; then
    export CREWVIA_MUX=tmux
    export CREWVIA_MUX_ENABLED=1
    echo "[crewvia] tmux モードで起動します（config 設定）。"
  elif [[ "$MODE_FROM_CONFIG" == "inline" ]]; then
    export CREWVIA_MUX_ENABLED=0
    echo "[crewvia] インラインモードで起動します（config 設定）。"
  elif ! python3 "${SCRIPT_DIR}/lib_mux.py" available >/dev/null 2>&1; then
    echo "[crewvia] mux backend (tmux / herdr / rex / hc) 未検出 → インラインモードで起動します。" >&2
    echo "          （並列 Worker 起動には 'brew install tmux' を推奨）" >&2
    export CREWVIA_MUX_ENABLED=0
  elif [[ ! -e /dev/tty ]]; then
    # 非対話環境（CI など）: 並列モードはスキップ
    export CREWVIA_MUX_ENABLED=0
  else
    echo ""
    echo "[crewvia] 並列モードにしますか？（mux backend: ${CREWVIA_MUX:-自動検出}）"
    echo "          Y = 並列モード（Director と Worker を mux ウィンドウに展開）"
    echo "          n = インラインモード（Worker 並列起動不可、単独セッション）"
    printf "> [Y/n]: "
    read -r TMUX_CHOICE </dev/tty || TMUX_CHOICE=""
    case "$TMUX_CHOICE" in
      n|N|no|No|NO)
        export CREWVIA_MUX_ENABLED=0
        echo "[crewvia] インラインモードで起動します。"
        ;;
      *)
        export CREWVIA_MUX_ENABLED=1
        echo "[crewvia] 並列モードで起動します。"
        ;;
    esac
  fi
fi

export AGENT_NAME
export ROLE

# --- 承認チャネル設定を config から読み込む (lib_config 経由。CREWVIA_APPROVAL_CHANNEL が未設定の場合) ---
if [[ -z "${CREWVIA_APPROVAL_CHANNEL:-}" ]]; then
  _AC_MODE="$(_crewvia_config_get approval_channel.mode)"
  [[ -n "$_AC_MODE" ]] && export CREWVIA_APPROVAL_CHANNEL="$_AC_MODE"
fi
export CREWVIA_APPROVAL_CHANNEL="${CREWVIA_APPROVAL_CHANNEL:-taskvia}"

# ntfy 設定を config から読み込む（env var 優先）
[[ -z "${NTFY_URL:-}" ]]                   && export NTFY_URL="$(_crewvia_config_get approval_channel.ntfy.url)"
[[ -z "${NTFY_TOPIC:-}" ]]                 && export NTFY_TOPIC="$(_crewvia_config_get approval_channel.ntfy.topic)"
[[ -z "${NTFY_USER:-}" ]]                  && export NTFY_USER="$(_crewvia_config_get approval_channel.ntfy.user)"
[[ -z "${NTFY_PASS:-}" ]]                  && export NTFY_PASS="$(_crewvia_config_get approval_channel.ntfy.pass)"
[[ -z "${APPROVAL_TOKEN_TTL_SECONDS:-}" ]] && export APPROVAL_TOKEN_TTL_SECONDS="$(_crewvia_config_get approval_channel.ntfy.token_ttl_seconds)"
export NTFY_URL="${NTFY_URL:-}"
export NTFY_TOPIC="${NTFY_TOPIC:-}"
export NTFY_USER="${NTFY_USER:-}"
export NTFY_PASS="${NTFY_PASS:-}"
export APPROVAL_TOKEN_TTL_SECONDS="${APPROVAL_TOKEN_TTL_SECONDS:-900}"

# --- Taskvia 連携モード確定（CREWVIA_TASKVIA 未設定の場合は config を読む） ---
# crewvia ランチャー経由なら ask は既に resolved 済み。直接 start.sh を呼んだ場合は
# ここで config を読み、ask なら非対話フォールバック（enabled）を使う。
if [[ -z "${CREWVIA_TASKVIA:-}" ]]; then
  TASKVIA_MODE_FROM_CONFIG="$(_crewvia_config_get taskvia)"
  case "${TASKVIA_MODE_FROM_CONFIG:-ask}" in
    enabled|disabled|ask) export CREWVIA_TASKVIA="${TASKVIA_MODE_FROM_CONFIG:-ask}" ;;
    *) export CREWVIA_TASKVIA="ask" ;;
  esac
  # ask が残っている場合は enabled にフォールバック（start.sh 直呼び = 非対話前提）
  if [[ "${CREWVIA_TASKVIA}" == "ask" ]]; then
    export CREWVIA_TASKVIA="enabled"
  fi
fi

if [[ "${CREWVIA_TASKVIA}" == "disabled" ]]; then
  echo "[crewvia] Taskvia 連携を無効化します（スタンドアロンモード）。" >&2
  export TASKVIA_TOKEN=""
  export TASKVIA_URL="${TASKVIA_URL:-https://taskvia.vercel.app}"
else
  export TASKVIA_URL="${TASKVIA_URL:-https://taskvia.vercel.app}"
  if [[ "${TASKVIA_URL}" != https://* ]]; then
    echo "[crewvia] ERROR: TASKVIA_URL must start with https://: ${TASKVIA_URL}" >&2
    exit 1
  fi
fi

# CREWVIA_REPO: crewvia 本体のパス。Worker の cwd が target project に
# 切り替わった後も、registry / knowledge / hooks などを絶対パスで
# 呼び出せるように、常に export する。
export CREWVIA_REPO="$REPO_ROOT"
export CREWVIA_REPO_ROOT="$REPO_ROOT"
export CREWVIA_QUEUE="${REPO_ROOT}/queue"

# --- plan コマンド: scripts/bin/plan を PATH に追加する ---
# Worker/Director が `plan <subcommand> ...` だけで plan.sh を呼べるようにする。
# 狙いは「呼び出しのために $CREWVIA_REPO_ROOT の絶対パスを覚え/打つ」習慣そのもの
# を無くすこと — この習慣が編集・git 操作にまで無意識に持ち込まれ、Worker が
# main checkout を直接編集してしまう事故（2026-09-08）の誘因になった。
# scripts/bin/plan は $CREWVIA_REPO_ROOT/scripts/plan.sh へ exec するだけの薄い
# ラッパーで、引数・終了コード・stdout/stderr は完全に透過する。
# 後方互換: 既存の "$CREWVIA_REPO_ROOT/scripts/plan.sh ..." 呼び出しは変更なしで
# 引き続き動く。
export PATH="${REPO_ROOT}/scripts/bin:${PATH}"

# Export SKILLS as comma-separated env var
if [[ ${#SKILLS_ARR[@]} -gt 0 ]]; then
  export SKILLS="$(IFS=','; echo "${SKILLS_ARR[*]}")"
else
  export SKILLS=""
fi

# --- Worker の cwd を決定する ---
# Worker は TARGET_DIR env var が指定されていればそのプロジェクトの cwd で
# claude を起動する (claude は cwd の CLAUDE.md / .claude/settings.json /
# git 状態を読むため、target project の文脈で動かすには cwd 切替が必須)。
# Director は常に crewvia 本体の cwd のまま (registry / queue を管理
# する必要があるため)。
WORK_DIR="$REPO_ROOT"
if [[ "${ROLE}" == "worker" ]] && [[ -n "${TARGET_DIR:-}" ]]; then
  if [[ ! -d "$TARGET_DIR" ]]; then
    echo "[crewvia] ERROR: TARGET_DIR does not exist or is not a directory: $TARGET_DIR" >&2
    exit 1
  fi
  WORK_DIR="$(cd "$TARGET_DIR" && pwd)"  # canonicalize
  echo "[crewvia] Worker target project: $WORK_DIR"
  export TARGET_DIR="$WORK_DIR"  # Worker 側にも canonicalized pathを渡す
fi

# --- 並列モードか (実効値の解決) ---
# 下の mux 分岐と trust の事前検査の 2 箇所がこの値を見る (経緯は「Launch with or without mux」の
# コメント: t002 設計判断 (A))。CREWVIA_MUX_ENABLED が明示されていれば最優先、未設定のときだけ
# CREWVIA_MUX の有無にフォールバックする。
_EFFECTIVE_MUX_ENABLED="${CREWVIA_MUX_ENABLED:-}"
if [[ -z "$_EFFECTIVE_MUX_ENABLED" ]] && [[ -n "${CREWVIA_MUX:-}" ]]; then
  _EFFECTIVE_MUX_ENABLED=1
fi

# --- CLAUDE_CONFIG_DIR / HOME を絶対パスへ解決する (t070 / B6 2巡目 P2) ---
# mux モードでは、trust precheck (start.sh 自身のカレントディレクトリが基準) と、後で
# WORK_DIR に cd してから claude を起動する spawn 先とで、相対パスの解釈の基準が変わる
# (例: /repo から CLAUDE_CONFIG_DIR=.config, TARGET_DIR=/other で起動すると、precheck は
# /repo/.config を見るが claude は /other/.config で起動してしまう — 「同じ文字列」を
# 渡しても「同じ解決済みの対象」にはならない)。BENCH_MODE でも下の ENV_EXPORTS への伝播は
# 起きる (bench mode が外すのは precheck 本体と自動 kickoff だけ) ので、bench mode 条件は
# 付けずにここで解決する — 検査経路 (precheck) と伝播経路 (ENV_EXPORTS) の両方が、この後は
# 同じ変数を読むだけになるので「同じ解決済みの対象」であることが構造的に保証される
# (2 箇所で別々に解決して食い違う余地を作らない。t051 P1 の続き)。
# 解決できない (存在しない dir 等) ときは元の値のまま残す — 見つからない設定は
# lib_trust.py 側で「無い (untrusted)」として扱われ、起動が止まる (安全側)。
if [[ "${_EFFECTIVE_MUX_ENABLED:-0}" == "1" ]]; then
  if [[ -n "${CLAUDE_CONFIG_DIR:-}" ]] && [[ "${CLAUDE_CONFIG_DIR}" != /* ]]; then
    _RESOLVED_CONFIG_DIR="$(cd "${CLAUDE_CONFIG_DIR}" 2>/dev/null && pwd)" || _RESOLVED_CONFIG_DIR=""
    [[ -n "$_RESOLVED_CONFIG_DIR" ]] && export CLAUDE_CONFIG_DIR="$_RESOLVED_CONFIG_DIR"
  fi
  if [[ "${HOME}" != /* ]]; then
    _RESOLVED_HOME="$(cd "${HOME}" 2>/dev/null && pwd)" || _RESOLVED_HOME=""
    [[ -n "$_RESOLVED_HOME" ]] && export HOME="$_RESOLVED_HOME"
  fi
fi

# --- 起動の拒否は端末だけでなくログにも残す (t021 / backlog #18) ---
# start.sh の拒否は端末にしか出ず、dispatcher が pane で起動した場合は誰も見ないまま消えていた。
# 書き先は logs/start-sh/refusals.log (logs/ は gitignore 済み。dispatcher の logs/dispatcher/ と同じ流儀)。
# ログを書けなくても拒否は取り消さない (警告だけ出す)。
_log_refusal() {
  local kind="$1" msg="$2" dir="${REPO_ROOT}/logs/start-sh" line
  line="$(date '+%Y-%m-%dT%H:%M:%S%z') REFUSED kind=${kind} role=${ROLE} agent=${AGENT_NAME:-?} dir=${WORK_DIR} | $(printf '%s' "$msg" | tr '\n' ' ' | tr -s ' ')"
  { mkdir -p "$dir" && printf '%s\n' "$line" >> "${dir}/refusals.log"; } 2>/dev/null \
    || echo "[crewvia] WARNING: 拒否をログに書けませんでした: ${dir}/refusals.log" >&2
}

# --- claude の trust ダイアログを踏む前に止める (t021 / backlog #28) ---
# 信頼されていない cwd で claude を起動すると "Do you trust this folder?" が出る。既定の選択は
# "No, exit" で、下の kickoff の Enter がそれを選んで claude が終了し、残りの文字列が pane の
# シェルに落ちる。だから起動する**前**に ~/.claude.json を読んで止める。判定・倒す向き・
# 祖先の継承・パス正規化は lib_trust.py の冒頭に理由つきで書いてある (読めない = 信頼済みとは
# 扱わない = 止める。~/.claude.json は書き換えない)。
# 対象は kickoff を自動で送る経路 (mux モード) だけ: インラインモード (exec claude) は利用者が
# その端末でダイアログを見て答えられる。BENCH_MODE は自動 kickoff をしない。
# 副作用 (crewvia-worker-*.json / settings.local.json / registry の last_active) より前に置くので、
# 拒否した起動は target dir に何も残さない。
if [[ "${_EFFECTIVE_MUX_ENABLED:-0}" == "1" ]] && [[ "${CREWVIA_BENCH_MODE:-0}" != "1" ]]; then
  _TRUST_RC=0
  _TRUST_MSG="$(python3 "${SCRIPT_DIR}/lib_trust.py" check "$WORK_DIR")" || _TRUST_RC=$?
  if [[ $_TRUST_RC -ne 0 ]]; then
    if [[ $_TRUST_RC -ne 10 && $_TRUST_RC -ne 11 ]]; then
      # 検査自体が壊れた (python 不在・例外)。「信頼済み」には倒さない。
      _TRUST_MSG="[crewvia] ERROR: trust の検査が異常終了したので (exit ${_TRUST_RC})、$WORK_DIR を信頼済みとは扱わず起動しません。${_TRUST_MSG:+ 出力: ${_TRUST_MSG}}"
    fi
    echo "$_TRUST_MSG" >&2
    _log_refusal trust "$_TRUST_MSG"
    exit 1
  fi
fi

# --- TARGET_DIR モード: crewvia 専用 settings ファイルに絶対パス hook を書き込む ---
# Worker が TARGET_DIR で起動すると ${CLAUDE_PROJECT_DIR} が TARGET_DIR を指し、
# crewvia hooks（pre-tool-use.sh / post-tool-use.sh）が見つからず hook error が
# 発生する（root cause: memory crewvia-target-dir-hook-path-pitfall 参照）。
#
# 旧実装: settings.local.json の hooks キーを直接上書き → 対象プロジェクトの既存 hooks が消滅
# 新実装（Option D）: crewvia-worker-{AGENT_NAME}.json を専用ファイルとして書き込み、
#   --settings で追加ロードする。settings.local.json は一切触らない。
#   → 対象プロジェクトの既存 hooks を完全保持し、crewvia hooks がマージされて両方発火する。
#   → Worker 停止時（plan.sh done）でファイルを削除。SIGKILL 後は次回起動時に孤立ファイルを削除。
if [[ "${ROLE}" == "worker" ]] && [[ "$WORK_DIR" != "$REPO_ROOT" ]]; then
  # 置き場所は crewvia 側の registry/workers/<名前>/ (gitignored)。**target repo には何も書かない**
  # (knowledge/git-policy.md §17.9: 起動のたびに target の .claude/ が untracked で残り、target 側の
  # cron が git status の dirty で止まった = 事故 B)。
  _WORKER_SETTINGS_DIR="${REPO_ROOT}/registry/workers/${AGENT_NAME}"
  mkdir -p "$_WORKER_SETTINGS_DIR"
  _WORKER_SETTINGS="${_WORKER_SETTINGS_DIR}/claude-settings.json"

  # 旧版が target に残したファイルを消す (互換。在るときだけ・crewvia が書いた名前のものだけ)。
  _LEGACY_WORKER_SETTINGS="$WORK_DIR/.claude/crewvia-worker-${AGENT_NAME}.json"
  if [[ -f "$_LEGACY_WORKER_SETTINGS" ]]; then
    rm "$_LEGACY_WORKER_SETTINGS"
    echo "[crewvia] 旧版が残した crewvia worker settings を削除しました: $_LEGACY_WORKER_SETTINGS"
  fi

  # crewvia 専用ファイルに絶対パス hooks を書き込む（settings.local.json は触らない）
  python3 - "$_WORKER_SETTINGS" "$REPO_ROOT" <<'PYEOF'
import sys, json
settings_path = sys.argv[1]
repo_root = sys.argv[2]

data = {
    "hooks": {
        "PreToolUse": [{
            "matcher": "Bash|Write|Edit|MultiEdit",
            "hooks": [{"type": "command", "command": f"{repo_root}/hooks/pre-tool-use.sh"}]
        }],
        "PostToolUse": [{
            "matcher": "Bash|Write|Edit|MultiEdit",
            "hooks": [{"type": "command", "command": f"{repo_root}/hooks/post-tool-use.sh"}]
        }]
    }
}

with open(settings_path, 'w') as f:
    json.dump(data, f, ensure_ascii=False, indent=2)
PYEOF
  echo "[crewvia] TARGET_DIR mode: crewvia hooks → $_WORKER_SETTINGS"
fi

echo "[crewvia] Starting as $AGENT_NAME ($ROLE)"

# Check for TASKVIA_TOKEN (try token file if env not set; skip entirely when Taskvia disabled)
if [[ "${CREWVIA_TASKVIA}" != "disabled" ]]; then
  if [[ -z "${TASKVIA_TOKEN:-}" ]]; then
    TOKEN_FILE="${REPO_ROOT}/config/.taskvia-token"
    if [[ -f "$TOKEN_FILE" ]]; then
      chmod 600 "$TOKEN_FILE"
      TASKVIA_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
      export TASKVIA_TOKEN
    else
      echo "[crewvia] WARNING: TASKVIA_TOKEN is not set. Running in standalone mode (no Taskvia integration)." >&2
    fi
  fi
fi

# Resolve agent markdown path
AGENT_MD="${REPO_ROOT}/${AGENT_FILE}"
if [[ ! -f "$AGENT_MD" ]]; then
  echo "[crewvia] WARNING: Agent file not found: $AGENT_MD. Running without system prompt." >&2
  AGENT_MD=""
fi

# --- Worker: load knowledge files and update registry last_active ---
FULL_PROMPT=""

if [[ "${ROLE}" == "worker" ]]; then
  # Build knowledge context from per-skill knowledge files
  KNOWLEDGE_CONTEXT=""
  for skill in "${SKILLS_ARR[@]+"${SKILLS_ARR[@]}"}"; do
    KNOWLEDGE_FILE="${REPO_ROOT}/knowledge/${skill}.md"
    if [[ -f "$KNOWLEDGE_FILE" ]] && [[ -s "$KNOWLEDGE_FILE" ]]; then
      KNOWLEDGE_CONTEXT+=$'\n\n'"## ${skill} ナレッジベース"$'\n'"$(cat "$KNOWLEDGE_FILE")"
    fi
  done

  # Build full prompt: identity header + agent.md + knowledge context
  NAME_HEADER="# Worker Identity

あなたの名前は **${AGENT_NAME}** です。
担当スキル: ${SKILLS:-（未指定）}

registry/workers.yaml でこの名前のエントリを確認し、過去の task_count を把握してください。"

  BASE_PROMPT="${AGENT_MD:+$(cat "$AGENT_MD")}"
  FULL_PROMPT="${NAME_HEADER}"$'\n\n'"${BASE_PROMPT}${KNOWLEDGE_CONTEXT}"

  # Update last_active for this worker in registry
  REGISTRY_YAML="${REPO_ROOT}/registry/workers.yaml"
  if [[ -f "$REGISTRY_YAML" ]]; then
    # 起動時に渡された skills を registry の skills に和集合で足す（消さない）。
    # dispatcher は task の skills を registry と突き合わせるので、registry が
    # 古いと「起動要求 ⇄ 仕事なし退役」が互いを打ち消す（backlog #14）。
    if [[ ${#SKILLS_ARR[@]} -gt 0 ]]; then
      python3 "${SCRIPT_DIR}/lib_registry.py" add-skills "$REGISTRY_YAML" "$AGENT_NAME" "${SKILLS_ARR[@]}"
    fi
    python3 "${SCRIPT_DIR}/lib_registry.py" set-last-active "$REGISTRY_YAML" "$AGENT_NAME"
  fi

else
  # Director: identity header + agent.md
  NAME_HEADER="# Director Identity

あなたの名前は **${AGENT_NAME}** です。

registry/workers.yaml を読んで現在のチーム構成を把握してください。"

  BASE_PROMPT="${AGENT_MD:+$(cat "$AGENT_MD")}"
  FULL_PROMPT="${NAME_HEADER}"$'\n\n'"${BASE_PROMPT}"
fi

# Build prompt flag
PROMPT_FLAG=()
if [[ -n "$FULL_PROMPT" ]]; then
  PROMPT_FLAG=(--append-system-prompt "$FULL_PROMPT")
fi

# Resolve model per role
# Director: CREWVIA_DIRECTOR_MODEL (env > config) をそのまま使う
# Worker 優先順位:
#   1. CREWVIA_WORKER_MODEL が起動前から明示的に設定されていた (WORKER_MODEL_EXPLICIT=1) → 最優先
#   2. それ以外 → _resolve_worker_model() で skill に応じたモデルを解決 (model_per_skill 適用)
#   3. resolver が空を返した → --model を付けない (claude CLI のデフォルトに委ねる)
if [[ -n "$BIND_ERR" ]]; then
  # 束ねた起動で実効モデルを決められない → 起動しない (副作用より前。refusals.log にも残す)
  echo "[crewvia] ERROR: $BIND_ERR" >&2
  _log_refusal bind-task "$BIND_ERR"
  exit 1
fi
if [[ "${ROLE}" == "director" ]]; then
  SELECTED_MODEL="${CREWVIA_DIRECTOR_MODEL:-}"
elif [[ "${WORKER_MODEL_EXPLICIT}" == "1" ]]; then
  # ユーザーが env var で明示指定 → skill mapping を使わず env var を尊重
  SELECTED_MODEL="${CREWVIA_WORKER_MODEL:-}"
  # 束ねた起動で、明示 env が card の実効モデルより低い: 人の明示が勝つが 1 行警告する (§4.5)。
  if [[ -n "$BIND_MODEL" ]] && python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
import lib_model as m
env, card = m.alias_of(sys.argv[2]), m.alias_of(sys.argv[3])
sys.exit(0 if env is not None and card is not None and m.ESCALATION_LADDER.index(env) < m.ESCALATION_LADDER.index(card) else 1)
' "$SCRIPT_DIR" "$SELECTED_MODEL" "$BIND_MODEL"; then
    echo "[crewvia] WARNING: CREWVIA_WORKER_MODEL=${SELECTED_MODEL} は ${BIND_TASK} の実効モデル ${BIND_MODEL} より低いですが、明示の env を優先します" >&2
  fi
elif [[ -n "$BIND_MODEL" ]]; then
  # 束ねた起動: card の実効モデル (model_override があればそれ・無ければ skills の既定)
  SELECTED_MODEL="$BIND_MODEL"
else
  # skill に応じてモデルを自動選択 (_resolve_worker_model は dry-run と同じ helper を使う)
  SKILLS_CSV="$(IFS=,; echo "${SKILLS_ARR[*]:-}")"
  SELECTED_MODEL="$(_resolve_worker_model "${SKILLS_CSV}")"
fi
# 使ったモデルの出どころ (model.json の source。knowledge/model-escalation.md §4.2)。
# env = 人が起動前に CREWVIA_WORKER_MODEL を明示 / skill = model_per_skill か worker_model / none = 解決が空
if [[ "${ROLE}" == "worker" && "${WORKER_MODEL_EXPLICIT}" == "1" ]]; then
  SELECTED_MODEL_SOURCE="env"
elif [[ -n "$BIND_MODEL" ]]; then
  SELECTED_MODEL_SOURCE="$BIND_SOURCE"
elif [[ -n "$SELECTED_MODEL" ]]; then
  SELECTED_MODEL_SOURCE="skill"
else
  SELECTED_MODEL_SOURCE="none"
fi
# 使ったモデルの記録 (段上げ PR-1・registry/workers/<Name>/model.json。設計 §4.2)。pull が card の execution_model に写す。
# mux でも inline でも書く (inline = CREWVIA_MUX_ENABLED=0 も pull する Worker。書く場所を分岐の中に閉じ込めない)。
# 書けなければ起動しない (fail-closed。下の関数の中を参照)。同名の先任の記録は呼ぶたびに丸ごと置き換わる (写さない)。
# mux は「同じ名前の窓が生きているか」を mux_spawn の 1 か所 (10/11) で判定し、空いていると決めた後・起動の直前に
# --pre-launch-cmd でこの記録を書く。生きた Worker が居れば記録のコマンドは走らず model.json は変わらない。
# 起動に失敗しても記録は消さない (退避・復元もしない)。inline は exec の直前に下の関数を呼ぶ。
_record_worker_model() {
  # 記録は割り当ての根拠 (bound_task / source) なので、書けなければ**常に失敗を返す** (呼び側が起動した Worker を止める = fail-closed)。
  # 束ねの有無で分けない: 書けないまま続行すると、同名の前任の読める記録 (source=env・古い bound_task) が
  # 新しい Worker の許可として残る (PR-2 Codex 2 巡目 P2)。
  if python3 "${SCRIPT_DIR}/lib_worker_model.py" record "${REPO_ROOT}/registry" "$AGENT_NAME" \
      "$SELECTED_MODEL_SOURCE" "$SELECTED_MODEL" "$BIND_TASK" >/dev/null; then
    return 0
  fi
  echo "[crewvia] ERROR: $AGENT_NAME のモデルの記録を書けませんでした (bound_task=${BIND_TASK:-なし}) — 前任の記録が残ると他の task を取りうるので起動しません" >&2
  return 1
}

MODEL_FLAG=()
if [[ -n "$SELECTED_MODEL" ]]; then
  MODEL_FLAG=(--model "$SELECTED_MODEL")
  echo "[crewvia] Model: $SELECTED_MODEL"
fi

# permission mode（課題2）: 解決ロジック・理由は _resolve_permission_mode 定義を参照。
SELECTED_PERMISSION_MODE="$(_resolve_permission_mode "${ROLE}")"
PERMISSION_MODE_FLAG=()
if [[ -n "$SELECTED_PERMISSION_MODE" ]]; then
  PERMISSION_MODE_FLAG=(--permission-mode "$SELECTED_PERMISSION_MODE")
  echo "[crewvia] Permission mode: $SELECTED_PERMISSION_MODE"
fi

# task_160 F8是正: TARGET_DIRモードではcwdがcrewvia配下から外れるため、crewviaの
# プロジェクトレベル .claude/settings.json(hooks含む)がclaude本体に読み込まれず
# hooksが発火しない(実測確認済み)。--settings で crewvia 自身の settings.json を
# 明示的に追加ロードさせることで解決する。target project 自身の .claude/settings.json
# は書き換えない・上書きもしない(--settings は追加ロードであり、target project 自身の
# hooks/permissions と共存することを実測確認済み)。~/.claude/settings.json(ユーザー
# レベル)への登録は行わない(禁止選択肢)。
SETTINGS_FLAG=()
if [[ "${ROLE}" == "worker" ]] && [[ "$WORK_DIR" != "$REPO_ROOT" ]]; then
  # crewvia settings.json（共通設定）+ crewvia-worker-{AGENT_NAME}.json（絶対パス hooks）を両方追加ロード。
  # crewvia-worker-*.json は上の injection ブロックで作成済み。
  SETTINGS_FLAG=(
    --settings "${REPO_ROOT}/.claude/settings.json"
    --settings "${REPO_ROOT}/registry/workers/${AGENT_NAME}/claude-settings.json"
  )
fi

# Launch with or without mux (tmux / herdr)
#
# t002 (mission 20260909-dead-config-sweep) 設計判断 (A): 実装を docs に合わせる。
# CLAUDE.md / config/crewvia.yaml の環境変数表は元々「CREWVIA_MUX が設定済みなら
# CREWVIA_MUX_ENABLED は不要」と説明していたが、実際にこの値を消費する唯一の
# 箇所である本行は CREWVIA_MUX_ENABLED しか見ていなかった。CREWVIA_MUX_ENABLED を
# 設定する処理は L232 の `ROLE == director` ブロック内にしか無いため、
# ROLE=worker で CREWVIA_MUX=herdr/tmux を明示しても未設定のまま本行に到達し、
# インラインモード (exec claude) に転落していた（「設定したのに効かない」の
# 実例そのもの — 本ミッションが潰す対象）。
#
# (B) docs を実装に合わせる／(C) 二重ゲートを単一判定に統合する、も検討したが:
#   - (B) は「設定したのに効かない」を追認するだけで、本ミッションの目的に反する。
#   - (C) は L232 の director 専用ブロック（interactive prompt / config fallback）
#     ごと再設計する必要があり、本番の起動経路 (start.sh) への変更範囲が
#     不必要に広がる。消費箇所はここ 1 箇所しか無いため、ここで一度だけ
#     実効値を解決すれば二重ゲートの実害（ROLE=worker で無効）は解消できる。
# よって (A): CREWVIA_MUX_ENABLED が明示されていれば最優先でそれを尊重し
# (0 での強制インラインも含む)、未設定時のみ CREWVIA_MUX の有無にフォールバックする。
# (_EFFECTIVE_MUX_ENABLED は WORK_DIR の決定の直後で解決済み。trust の事前検査 (t021) が同じ値を
#  要るため、ここにあった解決をそこへ移した。答えを出すのは 1 箇所のまま。)
if [[ "${_EFFECTIVE_MUX_ENABLED:-0}" == "1" ]]; then
  # Load mux abstraction layer (backend selected via CREWVIA_MUX or config/crewvia.yaml).
  # shellcheck source=lib_mux.sh
  source "${SCRIPT_DIR}/lib_mux.sh"

  WINDOW_NAME="${AGENT_NAME}-${ROLE}"

  # --- シェル文字列への値の埋め込みは必ずこれを通す (t070 P1 / family D) ---
  # LAUNCH_CMD は mux が新しいペインのシェルへ「入力して Enter」する文字列であり、後で
  # そのシェルが評価する。自前でクォート ('$var' 等) を組み立てると、値に ' が含まれる
  # だけで起動が壊れ、`/tmp/x'; printf INJECTED; #` のような値ならペインの評価時に
  # 追加のコマンドが実行される (Codex 2巡目 P1)。
  #
  # bash 組み込みの printf '%q' には頼らない (t089 / PR#237 4巡目 P2-2): TmuxBackend.spawn は
  # LAUNCH_CMD を pane の**設定済みシェル**に打ち込むだけで、そのシェルが bash である保証は無い。
  # `%q` は改行・非 ASCII (C ロケール下) を含む値を `$'...'` (ANSI-C quoting、bash 専用の構文) で
  # 出力するが、dash 等の POSIX シェルは `$'...'` を知らず、`$` と後続の文字列を全く別の意味に
  # 解釈する (直接確認済み — 設定のパスが壊れ、`cd` が失敗する)。代わりに、値をシングルクォート
  # `'...'` で囲み、値の中の `'` だけを `'\''` に置き換える POSIX 互換のクォートにする —
  # シングルクォートの中は改行・非 ASCII を含むどんな bytes もそのまま保存され、bash / dash / ash /
  # ksh / zsh のどのシェルでも同じ意味になる (`$'...'` のような特殊構文を一切使わない)。
  _shq() {
    local s=$1
    printf "'%s'" "${s//\'/\'\\\'\'}"
  }

  # --- 最後の網: pane に claude の trust ダイアログが出ていないか (t021 / backlog #28) ---
  # 上の事前検査 (lib_trust.py check) をすり抜けた場合 (git worktree・未知の継承規則・claude の版差)
  # の備え。下の「❯ が出るまで待つ」は入力行の目印を見るので、trust ダイアログの選択カーソル
  # (`❯ 1. Yes, I trust this folder`) にも反応し、kickoff の Enter が既定の "No, exit" を選んで
  # claude が終了していた。それでも「Kickoff message sent (verified)」と言っていた (症状の本体は
  # 失敗が不可視だったこと)。画面にダイアログの文言があれば、kickoff を送らず失敗として止める。
  # 文言の定義は lib_trust.py の 1 箇所。
  _trust_dialog_shown() {   # 0 = 出ている / 1 = 出ていないと確認できた / 2 = 観測できなかった (t051 P2)
    # capture() は「pane を読めなかった」ときも「画面が本当に空」なときも同じ "" を返し、ここでは
    # 区別できない (lib_mux.py Mux.verify_sent の docstring と同じ理由)。空を「ダイアログなし」に
    # 倒すと、まさに読めなかった側で危険側へ倒れる (元の finding: capture 失敗が握り潰され、空画面が
    # detector exit 1 = ダイアログなし、になっていた)。読めたと確認できるまで「無い」とは言わない。
    local screen rc=0
    screen="$(mux_capture "$WINDOW_NAME" 2>/dev/null)" || true
    if [[ -z "$screen" ]]; then
      return 2
    fi
    printf '%s' "$screen" | python3 "${SCRIPT_DIR}/lib_trust.py" dialog || rc=$?
    [[ $rc -ge 2 ]] && return 2
    return "$rc"
  }
  _abort_on_trust_dialog() {   # $1 = いつ見つけたか
    local msg="[crewvia] ERROR: $WINDOW_NAME は claude の trust ダイアログで止まっています (${1})。kickoff は着弾していません。
          ダイアログは既定が \"No, exit\" なので Enter を送りません。この窓は片付けます (ダイアログに
          dispatcher の割り当て + Enter が届くのを防ぐため)。dir を信頼してから起動し直してください:
            ! cd $(_shq "${WORK_DIR}") && claude      # \"Yes, I trust this folder\" を選び、/exit"
    echo "$msg" >&2
    _log_refusal trust-dialog "$msg"
    mux_kill "$WINDOW_NAME" >/dev/null 2>&1 \
      || echo "[crewvia] WARNING: $WINDOW_NAME を片付けられませんでした。手動で: mux_kill $WINDOW_NAME" >&2
    exit 1
  }
  _abort_on_unobservable_dialog() {   # $1 = いつ確認しようとしたか (t051 P2)
    local msg="[crewvia] ERROR: $WINDOW_NAME の画面を検査できないため、trust ダイアログの有無を確認できません (${1})。
          kickoff は送信していません。読めない状態を「ダイアログなし」とは扱いません (capture の失敗と
          画面が本当に空の場合を区別できないため、区別できないときは危険側 = 止める側に倒します)。
          この窓は片付けます。mux_capture ${WINDOW_NAME} で状況を確認し、dir を信頼してから起動し直してください:
            ! cd $(_shq "${WORK_DIR}") && claude      # \"Yes, I trust this folder\" を選び、/exit"
    echo "$msg" >&2
    _log_refusal trust-dialog-unobservable "$msg"
    mux_kill "$WINDOW_NAME" >/dev/null 2>&1 \
      || echo "[crewvia] WARNING: $WINDOW_NAME を片付けられませんでした。手動で: mux_kill $WINDOW_NAME" >&2
    exit 1
  }
  _trust_dialog_check() {   # $1 = いつ見たか。プロンプト待ちループ専用 (`for _i in seq 1 30`) の緩い網。
    # bench mode は自動 kickoff をしない (precheck と同じ除外条件) ので対象外にする (t051 P2x2)。
    # 観測できない間 (rc=2) は中止しない — 上位のポーリングと、送信直前/直後の厳格な網 (下記
    # _require_no_trust_dialog) に判定を委ねる。ここで焦って止めると、pane がまだ何も描画していない
    # だけの正常な起動シーケンスまで拾ってしまう。
    [[ "${CREWVIA_BENCH_MODE:-0}" == "1" ]] && return 0
    local rc=0
    _trust_dialog_shown || rc=$?
    case $rc in
      0) _abort_on_trust_dialog "$1" ;;
      1) ;;
      *) if [[ -z "${_TRUST_DETECTOR_WARNED:-}" ]]; then
           echo "[crewvia] WARNING: $WINDOW_NAME の画面をまだ検査できません (${1}) — ポーリングを続けます" >&2
           _TRUST_DETECTOR_WARNED=1
         fi ;;
    esac
  }
  _require_no_trust_dialog() {   # $1 = いつ。kickoff の送信直前・送信後専用の厳格な網 (t051 P2)。
    # 画面の検査が成功した (= ダイアログの有無を確認できた) ことを要求する。有限回 (3回) 再試行し、
    # それでも観測できなければ拒否する — 「読めない」を「無い」に倒して kickoff の Enter を送ってしまう
    # (この網が本来防ぐはずだった失敗そのもの) のを避けるため。bench mode は自動 kickoff をしないので
    # このガード自体が呼ばれない (呼び出し元が BENCH_MODE 時はブロックごとスキップする)。
    local when="$1" attempt rc
    for attempt in 1 2 3; do
      rc=0
      _trust_dialog_shown || rc=$?
      case $rc in
        0) _abort_on_trust_dialog "$when" ;;
        1) return 0 ;;
      esac
      sleep 1
    done
    _abort_on_unobservable_dialog "$when"
  }

  # CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1: CLAUDE_CODE_CHILD_SESSION マーカーが存在しても
  # transcript 保存を強制する公式の env var（Claude Code 2.x 以降）。unset と組み合わせる二重防御。
  # unset が主防御（herdr 汚染変数の除去）で、FORCE は副防御（unset 漏れ時のフォールバック）。
  # 選択根拠: CHILD_SESSION は transcript 保存 以外に --resume 動作にも影響するため unset は維持、
  # かつ公式 env var で transcript 保存を明示的に保証する (b)方式を採用。
  # 値はすべて _shq (printf %q) で安全にクォートしてから export 文へ連結する (t070 P1 /
  # family D: 生の '$VAR' 埋め込みは、AGENT_NAME・TARGET_DIR・WORK_DIR のような外部由来の値
  # (Worker 名・プロジェクトパス・env var) に ' が含まれるだけで起動が壊れ、`'; cmd; #` の
  # ような値ならペインでコマンドが追加実行される)。
  ENV_EXPORTS="export AGENT_NAME=$(_shq "$AGENT_NAME") TASKVIA_URL=$(_shq "$TASKVIA_URL") TASKVIA_TOKEN=$(_shq "${TASKVIA_TOKEN:-}") CREWVIA_TASKVIA=$(_shq "${CREWVIA_TASKVIA:-enabled}") ROLE=$(_shq "$ROLE") SKILLS=$(_shq "${SKILLS:-}") CREWVIA_REPO=$(_shq "$CREWVIA_REPO") CREWVIA_REPO_ROOT=$(_shq "$CREWVIA_REPO_ROOT") CREWVIA_QUEUE=$(_shq "$CREWVIA_QUEUE") CREWVIA_APPROVAL_CHANNEL=$(_shq "${CREWVIA_APPROVAL_CHANNEL:-taskvia}") NTFY_URL=$(_shq "${NTFY_URL:-}") NTFY_TOPIC=$(_shq "${NTFY_TOPIC:-}") NTFY_USER=$(_shq "${NTFY_USER:-}") NTFY_PASS=$(_shq "${NTFY_PASS:-}") APPROVAL_TOKEN_TTL_SECONDS=$(_shq "${APPROVAL_TOKEN_TTL_SECONDS:-900}") CREWVIA_MUX=$(_shq "${CREWVIA_MUX:-}") CREWVIA_REX_SESSION=$(_shq "${CREWVIA_REX_SESSION:-}") CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1"
  [[ "${ROLE}" == "worker" ]] && [[ "$WORK_DIR" != "$REPO_ROOT" ]] && ENV_EXPORTS+=" TARGET_DIR=$(_shq "$WORK_DIR")"

  # --- CLAUDE_CONFIG_DIR: precheck が読んだ設定と、実際に起動する claude が読む設定を同一にする (t051 P1) ---
  # (絶対パスへの解決は上の「並列モードか」ブロックの直後、precheck より前に済んでいる — t070 P2)。
  # 上の trust precheck (lib_trust.py check) は start.sh プロセスの ambient CLAUDE_CONFIG_DIR を読むが、
  # ここまでの ENV_EXPORTS には含めていなかった。spawn 先のペインは mux server が保持し続ける起動時点の
  # env (herdr-server-stale-env-inheritance) をそのまま引き継ぐため、precheck が見た設定と spawn 先が
  # 読む設定が食い違いうる (信頼済みの設定が precheck を通ったのに別設定で起動して trust ダイアログに
  # 当たる／その逆)。precheck と spawn 先を同じ値に揃え、未設定なら server 側に残っているかもしれない
  # 古い値も明示的に消す (export 一覧に含めないだけでは、既に export 済みの値は消えない)。
  if [[ -n "${CLAUDE_CONFIG_DIR:-}" ]]; then
    ENV_EXPORTS+=" CLAUDE_CONFIG_DIR=$(_shq "${CLAUDE_CONFIG_DIR}")"
    _TRUST_UNSET_STALE_CONFIG_DIR=""
  else
    _TRUST_UNSET_STALE_CONFIG_DIR="unset CLAUDE_CONFIG_DIR; "
  fi

  # --- HOME: 同じ理由 (t051 family B sweep)。絶対パス解決も CLAUDE_CONFIG_DIR と同じ箇所で済み。---
  # CLAUDE_CONFIG_DIR が未設定のとき、precheck (lib_trust.py) は `$HOME/.claude.json` を見る。
  # HOME も CLAUDE_CONFIG_DIR と同じく ENV_EXPORTS に含めていなかったので、理論上は同じ
  # 不伝播 (herdr-server-stale-env-inheritance) が起こりうる。`set -euo pipefail` の下で
  # ここまで実行できている時点で HOME は必ず設定済みなので、unset 分岐は要らない。
  ENV_EXPORTS+=" HOME=$(_shq "${HOME}")"

  # --model flag (空なら省略)
  MODEL_CLI_ARG=""
  if [[ -n "$SELECTED_MODEL" ]]; then
    MODEL_CLI_ARG=" --model $(_shq "$SELECTED_MODEL")"
  fi

  # --settings flag (TARGET_DIRモードのworkerのみ。crewvia settings.json + crewvia-worker ファイルの2つを渡す)
  SETTINGS_CLI_ARG=""
  if [[ ${#SETTINGS_FLAG[@]} -gt 0 ]]; then
    SETTINGS_CLI_ARG=" --settings $(_shq "${REPO_ROOT}/.claude/settings.json") --settings $(_shq "${REPO_ROOT}/registry/workers/${AGENT_NAME}/claude-settings.json")"
  fi

  # --permission-mode flag (空なら省略。課題2 — 理由は _resolve_permission_mode 定義を参照)
  PERMISSION_MODE_CLI_ARG=""
  if [[ -n "$SELECTED_PERMISSION_MODE" ]]; then
    PERMISSION_MODE_CLI_ARG=" --permission-mode $(_shq "$SELECTED_PERMISSION_MODE")"
  fi

  # --append-system-prompt-file flag (target の Worker だけ。S3: knowledge/git-policy.md §17.9)
  # target の Worker は、system prompt を target の .claude/settings.local.json に書かない
  # (他 repo では .gitignore が保証されず、untracked で残って cron を止めた)。crewvia 側
  # registry/workers/<名前>/system-prompt.md に書き、`--append-system-prompt-file` で渡す。
  # 実測 (claude 2.1.340): `--settings` のファイルや settings.local.json の `systemPrompt` は届かない
  # (秘密の語を聞いても UNKNOWN)。`--append-system-prompt-file` は 36KB でも届く。
  # 書けなければ起動しない (黙って prompt 無しで起動しない)。
  PROMPT_FILE_CLI_ARG=""
  if [[ -n "$FULL_PROMPT" ]] && [[ "${CREWVIA_BENCH_MODE:-0}" != "1" ]] \
      && [[ "${ROLE}" == "worker" ]] && [[ "$WORK_DIR" != "$REPO_ROOT" ]]; then
    _PROMPT_FILE="${REPO_ROOT}/registry/workers/${AGENT_NAME}/system-prompt.md"
    if ! { mkdir -p "$(dirname "$_PROMPT_FILE")" && printf '%s' "$FULL_PROMPT" > "$_PROMPT_FILE"; }; then
      echo "[crewvia] ERROR: $AGENT_NAME の system prompt を書けませんでした ($_PROMPT_FILE) — prompt 無しでは起動しません" >&2
      exit 1
    fi
    PROMPT_FILE_CLI_ARG=" --append-system-prompt-file $(_shq "$_PROMPT_FILE")"
  elif [[ -n "$FULL_PROMPT" ]] && [[ "${CREWVIA_BENCH_MODE:-0}" != "1" ]]; then
    # Write the system prompt to .claude/settings.local.json in the target dir so
    # claude picks it up without shell-expansion issues (the prompt contains $ /
    # backticks that would be incorrectly expanded when embedded in a send-keys
    # string). settings.local.json is .gitignore'd, preventing worktree pollution
    # from the ~38KB prompt being committed accidentally (settings.json is tracked).
    # Python handles JSON encoding safely including Japanese / special characters.
    # BENCH_MODE skips this to avoid the ~38KB prompt causing claude to crash;
    # benchmark-ctx.sh writes a minimal bench-specific settings.json instead.
    PROMPT_TMPFILE=$(mktemp /tmp/crewvia_prompt.XXXXXX)
    printf '%s' "$FULL_PROMPT" > "$PROMPT_TMPFILE"
    SETTINGS_DIR="$WORK_DIR/.claude"
    mkdir -p "$SETTINGS_DIR"
    python3 - "$PROMPT_TMPFILE" "$SETTINGS_DIR/settings.local.json" <<'PYEOF'
import sys, json
prompt = open(sys.argv[1]).read()
try:
    existing = json.load(open(sys.argv[2]))
except Exception:
    existing = {}
existing['systemPrompt'] = prompt
with open(sys.argv[2], 'w') as f:
    json.dump(existing, f, ensure_ascii=False, indent=2)
PYEOF
  fi
  # unset CLAUDE_CODE_CHILD_SESSION: herdr server が陳腐化した環境変数を引き継いでいる場合に
  # Director/Worker の claude プロセスへ汚染が伝播しないよう、起動直前に必ず除去する。
  #
  # export PATH: mux (tmux/herdr) が spawn する新しいペインは、この start.sh
  # プロセスが export した PATH を継承しない（spawn() は env 引数を持たない —
  # 上の ENV_EXPORTS と同じ理由）。scripts/bin/plan を
  # 使えるようにするため、ペイン側の $PATH に対して明示的に prepend する。
  #
  # `cd ... && claude...` (t089 / PR#237 4巡目 P2-2): `cd` とそれ以前の文 (export / unset) を
  # `;` で単純に連ねると、`cd` が失敗しても (`_shq` の値が壊れた・dir が存在しない等) 後続の
  # `claude` がそのまま実行され、**別のディレクトリ (pane がそれまで居た cwd) で Claude が
  # 起動する**（直接確認済み）。ここだけ `&&` にし、`cd` の失敗を後続に伝播させる。
  # それより前の export / unset は代入・変数削除であり、失敗しても後続の意味が変わらない
  # (族A の棚卸し: LAUNCH_CMD 内で「前のコマンドの失敗を握り潰すと危険」なのはこの 1 箇所だけ)。
  LAUNCH_CMD="$ENV_EXPORTS; export PATH=$(_shq "${REPO_ROOT}/scripts/bin:")\"\$PATH\"; unset CLAUDE_CODE_CHILD_SESSION; ${_TRUST_UNSET_STALE_CONFIG_DIR}cd $(_shq "$WORK_DIR") && exec claude${MODEL_CLI_ARG}${SETTINGS_CLI_ARG}${PROMPT_FILE_CLI_ARG}${PERMISSION_MODE_CLI_ARG}"

  # Drop spawn records whose pane is gone (a retired Worker's pane closes without
  # `kill()`, so its record outlives it).  Housekeeping only: the answer never
  # changes whether the spawn below is attempted, so a failure here is not one.
  mux_reap_records >/dev/null 2>&1 || true

  # Spawn agent window (mux_spawn handles has-session/new-session/new-window internally).
  # mux_spawn only refuses when the window still holds a live agent; a window
  # left behind empty by a mux restart is relaunched in place and succeeds.
  #
  # The exit code says *why* it did not launch (t001): 10 = a live process is in
  # the pane, 11 = the pane could not be read (treated as busy).  Only those may
  # be reported as "already running".  Every other failure — including a
  # relaunch into an empty pane that did not take, after which the name is still
  # in `mux_list` — used to fall into the same message.
  # model.json は spawn が「この名前は空いている」と判断した後・起動する直前に書く (設計 §4.2)。
  # 窓が見えてから記録までの隙に dispatcher が「記録なし」と見て退役させる・前任の記録で誤割り当てする経路を閉じる。
  # 「同じ名前の窓が生きているか」の判定は mux_spawn (lib_mux の 4 backend) の 1 か所に任せ、その判定の後に
  # --pre-launch-cmd で記録を書く。生きた Worker が居れば (10/11) 記録のコマンドは走らず、model.json は 1 バイトも変わらない。
  # 書けなければ spawn しない (12・fail-closed)。spawn が失敗しても記録は消さない: 失敗しても Worker が起動していないとは
  # 限らない (hc の server identity / write_pane_record の失敗・Rex の block 起動後の失敗)。記録は「空きと決めた直後」にしか
  # 書かないので、その名前の Worker が居なければ残った記録は誰の許可にもならない (設計 §4.2・§12)。退避・復元・印の一時ファイルは持たない。
  _MODEL_REC_ARGS=()
  if [[ "${ROLE}" == "worker" ]]; then
    _MODEL_REC_CMD="python3 $(_shq "${SCRIPT_DIR}/lib_worker_model.py") record $(_shq "${REPO_ROOT}/registry") $(_shq "$AGENT_NAME") $(_shq "$SELECTED_MODEL_SOURCE") $(_shq "$SELECTED_MODEL") $(_shq "$BIND_TASK") >/dev/null"
    _MODEL_REC_ARGS=(--pre-launch-cmd "$_MODEL_REC_CMD")
  fi
  SPAWN_RC=0
  mux_spawn "$WINDOW_NAME" "$LAUNCH_CMD" "$WORK_DIR" "${_MODEL_REC_ARGS[@]+"${_MODEL_REC_ARGS[@]}"}" || SPAWN_RC=$?
  if [[ $SPAWN_RC -ne 0 ]]; then
    case $SPAWN_RC in
      12) echo "[crewvia] ERROR: $AGENT_NAME のモデルの記録を書けませんでした (bound_task=${BIND_TASK:-なし}) — 前任の記録が残ると他の task を取りうるので起動しません" >&2
          _log_refusal bind-task-record "model.json を書けないので ${AGENT_NAME} の起動を止めました (bound=${BIND_TASK:-なし})"
          exit 1 ;;
      10) echo "[crewvia] $WINDOW_NAME is already running — not launching a second one" ;;
      11) echo "[crewvia] $WINDOW_NAME exists but its pane could not be read — not launching a second one." >&2
          echo "          確認: mux_capture $WINDOW_NAME (中身が空の shell なら mux_kill $WINDOW_NAME してから再実行)" >&2 ;;
      *)
        if grep -qx "$WINDOW_NAME" <<<"$(mux_list)"; then
          echo "[crewvia] ERROR: $WINDOW_NAME is listed but the launch did not take (spawn failed — see the warnings above)." >&2
          echo "          'already running' ではありません。確認: mux_capture $WINDOW_NAME / 直すなら mux_kill $WINDOW_NAME してから再実行" >&2
        else
          echo "[crewvia] ERROR: Failed to spawn mux window: $WINDOW_NAME" >&2
        fi
        ;;
    esac
    # An existing Director is what the user wanted to reach, so attach to it
    # instead of exiting silently.
    if [[ "${ROLE}" == "director" && ( $SPAWN_RC -eq 10 || $SPAWN_RC -eq 11 ) ]]; then
      echo "[crewvia] Attaching to $WINDOW_NAME ..."
      mux_attach "$WINDOW_NAME"
    fi
    exit 0
  fi
  echo "[crewvia] Agent launched in mux window: $WINDOW_NAME"

  # Worker の TARGET_DIR を記録する (t009 / #21)。dispatcher が「別 repo 用の Worker に
  # crewvia 本体の task を回す」のを止める根拠になる。**起動が成功した後にだけ**書く —
  # 上の 10/11 (既に生きた Worker が居る) で終わった呼び出しが、生きている Worker の記録を
  # 別の TARGET_DIR で上書きしてはいけない。書き先は spawn 記録 (registry/mux/) とは別
  # (kill の認可の証拠に相乗りしない。lib_worker_target.py の冒頭)。
  # 書けなくても起動は止めない: 記録が無い Worker は「target_dir 付きの task を受けない」
  # 側に倒れるだけで、crewvia 本体の task は従来どおり受ける。
  if [[ "${ROLE}" == "worker" ]]; then
    _RECORDED_TARGET=""
    [[ "$WORK_DIR" != "$REPO_ROOT" ]] && _RECORDED_TARGET="$WORK_DIR"
    python3 "${SCRIPT_DIR}/lib_worker_target.py" record "${REPO_ROOT}/registry" "$AGENT_NAME" \
      "$_RECORDED_TARGET" >/dev/null \
      || echo "[crewvia] WARNING: $AGENT_NAME の TARGET_DIR を記録できませんでした — target_dir 付きの task は割り当てられません" >&2
  fi

  # Claude Code の入力プロンプト（❯）が表示されるまで待ってから kickoff メッセージを送る。
  # 固定 sleep だと環境依存でタイミングがずれるため、プロンプト検出でポーリングする。
  # (spec §4.2-D: capture で ❯ を確認してから send する規約)
  PROMPT_READY=0
  for _i in $(seq 1 30); do
    # `❯` はダイアログの選択カーソルでもあるので、先にダイアログかどうかを見る (t021)。
    _trust_dialog_check "❯ の待機中"
    if grep -q '❯' <<<"$(mux_capture "$WINDOW_NAME" 2>/dev/null)"; then
      PROMPT_READY=1
      break
    fi
    sleep 1
  done
  if [[ "$PROMPT_READY" -eq 0 ]]; then
    echo "[crewvia] WARNING: Claude prompt not detected after 30s in $WINDOW_NAME" >&2
  fi

  if [[ "${CREWVIA_BENCH_MODE:-0}" != "1" ]]; then
    if [[ "${ROLE}" == "worker" ]]; then
      # TARGET_DIR が設定されている場合は --target-dir を渡して target 不一致タスクをスキップ
      if [[ -n "${TARGET_DIR:-}" ]]; then
        KICKOFF_MSG="ミッション開始。plan pull ${BIND_PULL_FLAGS}--agent ${AGENT_NAME} --skills ${SKILLS} --target-dir ${TARGET_DIR} でタスクを取得し、指示に従って作業してください。完了したら plan done で報告し（pull の JSON の execution_id を、報告の --execution に渡してください。Bash は呼び出しごとに env が消えるので、完了・失敗・差し戻しのたびに --execution ex-… を付けます）、待機してください（Dispatcher が次のタスクを自動割り当てします）。"
      else
        KICKOFF_MSG="ミッション開始。plan pull ${BIND_PULL_FLAGS}--agent ${AGENT_NAME} --skills ${SKILLS} でタスクを取得し、指示に従って作業してください。JSON に worktree_path が含まれる場合はそのディレクトリに cd し、.crewvia-env を source してから作業してください（例: cd <worktree_path> && source .crewvia-env）。完了したら plan done で報告し（pull の JSON の execution_id を、報告の --execution に渡してください。Bash は呼び出しごとに env が消えるので、完了・失敗・差し戻しのたびに --execution ex-… を付けます）、待機してください（Dispatcher が次のタスクを自動割り当てします）。"
      fi
    else
      KICKOFF_MSG="ミッション開始。plan status で状態を確認し、タスク分解・Worker 割り当て・全体管理を開始してください。"
    fi
    # --- kickoff 着弾検証 + リトライ ---
    # mux_send の戻り値だけでは着弾を検知できない: lib_mux.send は "❯" を最大 5s
    # 待って best-effort で送信し、その後の Enter insurance チェックも
    # rc=0 を返す前提で作られている（プロンプト未検出でも rc=0）。
    # そのため送信後に capture で入力行を再確認し（mux_verify_sent =
    # verify-sent verb、send() の Enter insurance と同じ _text_in_input_line
    # 判定を再利用）、まだ入力行に残っていれば「届いていない」とみなして
    # リトライする。「送ったつもり」を無くすのが目的（今日 3 回発生した
    # Worker 消滅の真因）。
    #
    # stderr は握り潰さない (t007, PR#189 レビュー指摘 F2): mux_send が
    # "pane not found" 等の warning を stderr に出しても、旧実装は
    # `2>&1 | 標準出力ごと /dev/null` してしまい、pane 消滅が完全に無音に
    # なっていた。stdout だけを捨て、warning はターミナル/ログに残す。
    _KICKOFF_LANDED=0
    for _kickoff_attempt in 1 2 3; do
      # 送る直前にもう一度: `❯` を見つけた後にダイアログが出た場合の窓 (t021)。送信直前は
      # 厳格な網 (_require_no_trust_dialog) を使う — 観測できないまま Enter を送らない (t051 P2)。
      _require_no_trust_dialog "kickoff 送信前 (${_kickoff_attempt}/3)"
      # send が False (Rex: 入力欄が空と確認できない・pane の前面がシェル等) のとき、
      # verify_sent は「入力行に残っていない」だけで True を返す (そもそも打っていない
      # だけでも)。send の戻り値を無視して「verified」と言わない。
      _SEND_OK=0
      mux_send "$WINDOW_NAME" "$KICKOFF_MSG" >/dev/null && _SEND_OK=1
      sleep 1.5
      if [[ "$_SEND_OK" -eq 1 ]] && mux_verify_sent "$WINDOW_NAME" "$KICKOFF_MSG"; then
        _KICKOFF_LANDED=1
        break
      fi
      [[ "$_SEND_OK" -eq 1 ]] || echo "[crewvia] WARNING: mux_send が失敗しました (${_kickoff_attempt}/3)" >&2
      echo "[crewvia] WARNING: kickoff message not confirmed in $WINDOW_NAME (attempt ${_kickoff_attempt}/3)" >&2
      sleep 2
    done

    # 着弾検証が通っても、画面がダイアログのままなら「verified」と言わない (t021)。ここも厳格な網
    # (_require_no_trust_dialog) — 観測できないまま「verified」を名乗らない (t051 P2)。
    _require_no_trust_dialog "kickoff 送信後"

    if [[ "$_KICKOFF_LANDED" -eq 1 ]]; then
      echo "[crewvia] Kickoff message sent to $WINDOW_NAME (verified)"
    else
      # 「送ったつもり」を出さない — 失敗として明示的に報告する。
      # ここで pane を放置すると Worker は指示も task も無いまま idle になり、
      # 個体差で数十秒後に自主終了して pane ごと消える (今日 3 回発生)。
      echo "[crewvia] ERROR: kickoff message did NOT land in $WINDOW_NAME after 3 attempts." >&2
      echo "          $ROLE は指示なしで idle の可能性があります。手動確認してください: mux_capture $WINDOW_NAME / mux_attach $WINDOW_NAME" >&2
    fi
  else
    echo "[crewvia] BENCH_MODE: skipping auto-kickoff (benchmark-ctx.sh will control task dispatch)"
  fi

  # Director: dispatcher / watchdog を mux 窓で起動（二重起動防止）
  if [[ "${ROLE}" == "director" ]]; then
    # CREWVIA_MUX を spawn するコマンド文字列自体に明示的に埋め込む。
    # mux_spawn (→ lib_mux.py spawn → 各 backend の pane_run/send-keys) はどの
    # backend でも呼び出し側プロセスの env を新しいペインへ自動伝播しない
    # (spawn() は env 引数を持たない。渡すと TypeError — t017)。herdr は特に
    # サーバー起動時の env スナップショットを全ペインへ継承するため、
    # ambient env 継承に頼ると「dispatcher にはあるのに watchdog には無い」
    # ような非対称が起こりうる (t016)。コマンド文字列へ直接埋め込めば、
    # herdr/tmux のどちらでも、どのタイミングでペインが作られても確実に効く。
    # t005: 起動コマンドの単一の出どころは lib_daemon_watch.py。相互監視の
    # respawn も同じ関数を通るので、「./crewvia で起動したデーモン」と
    # 「相手デーモンに起こし直されたデーモン」が env や引数で食い違わない。
    # 以前はここに文字列リテラルを持っていたが、2 箇所に同じ文字列がある状態は、
    # まさに「どちらの backend と話すか」を決める変数だけが片方に無い、という形で
    # ずれる (spawn_command() の docstring 参照)。
    #
    # t036: 起動は `spawn` サブコマンド経由。デーモンを起動する主体は
    # ./crewvia・相手デーモンの respawn・手動 restart の 3 つあり、そのうち
    # 2 つだけをロックで囲っても二重起動は閉じない。`spawn` はそのデーモンの
    # ロックを取ってから起動するので、相手が respawn を決めた直後にここを
    # 叩いても、片方が必ず待つ。
    #
    # 終了コードは以前の mux_spawn と同じ: 0 = 起動した / 非 0 = 起動しなかった
    # (生きたものが既に居る、またはロックが取れなかった)。理由は stderr に出る。
    # 名前だけの確認では mux が空で復元した窓も「起動済み」に見えてしまい、
    # dispatcher が黙って居なくなる — 中身の生死で答えるのはこの先の spawn()。
    if python3 "${SCRIPT_DIR}/lib_daemon_watch.py" spawn dispatcher --repo-root "$REPO_ROOT"; then
      echo "[crewvia] Dispatcher started in mux window: dispatcher"
    else
      echo "[crewvia] Dispatcher already running (dispatcher)"
    fi

    # Director: watchdog(v2)を mux 窓で起動（二重起動防止）
    # F6是正: tmuxモードでは従来watchdogが一度も起動していなかった。非tmuxブランチの
    # watchdog.sh(v1・DEPRECATED)ではなくwatchdog.py(v2)を起動する（v1は延命させない）。
    if python3 "${SCRIPT_DIR}/lib_daemon_watch.py" spawn watchdog --repo-root "$REPO_ROOT"; then
      echo "[crewvia] Watchdog(v2) started in mux window: watchdog"
    else
      echo "[crewvia] Watchdog already running (watchdog)"
    fi

    # Auto-attach to Director window after kickoff + dispatcher launch.
    echo "[crewvia] Attaching to $WINDOW_NAME ..."
    if [[ "${CREWVIA_MUX:-}" == "rex" ]]; then
      # Rex の CLI には端末で入る client が無い (実測。rex-mux-backend.md §10.2)。focus は
      # Rex.app が接続しているときだけ効くので、失敗しても起動は成功として扱う。
      # `rex focus` は app が接続していなくても成功する (実測) ので、成否に関係なく案内を出す。
      mux_attach "$WINDOW_NAME" || true
      echo "[crewvia] Director は Rex の中で動いています。Rex.app の session '${CREWVIA_REX_SESSION:-crewvia}' → 窓 '$WINDOW_NAME' を開いてください（CLI: rex ls / rex capture -b <block>）。"
    else
      mux_attach "$WINDOW_NAME"
    fi
  fi
else
  # Default: run inline (no tmux)
  # Director 起動時に watchdog をバックグラウンドで起動
  if [[ "${ROLE}" == "director" ]]; then
    WATCHDOG="${REPO_ROOT}/scripts/watchdog.sh"
    if [[ -f "$WATCHDOG" ]]; then
      bash "$WATCHDOG" &
      WATCHDOG_PID=$!
      echo "[crewvia] Watchdog started (PID: ${WATCHDOG_PID})"
      trap "kill ${WATCHDOG_PID} 2>/dev/null || true" EXIT
    fi
  fi
  # Worker 向け cwd 切替 (TARGET_DIR 指定時のみ)。Director はそのまま。
  cd "$WORK_DIR" || {
    echo "[crewvia] ERROR: failed to cd into $WORK_DIR" >&2
    exit 1
  }
  if [[ "${ROLE}" == "worker" ]]; then
    _record_worker_model || { _log_refusal bind-task-record "model.json を書けないので ${AGENT_NAME} の起動を止めました (bound=${BIND_TASK:-なし})"; exit 1; }
  fi
  # herdr server 汚染の伝播を防ぐため exec 直前に除去する (mux 経由と同様の防御)。
  unset CLAUDE_CODE_CHILD_SESSION
  # 二重防御: unset が漏れても transcript 保存を公式 env var で保証する (→ t004)。
  export CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1
  exec claude "${MODEL_FLAG[@]+"${MODEL_FLAG[@]}"}" "${PROMPT_FLAG[@]+"${PROMPT_FLAG[@]}"}" "${SETTINGS_FLAG[@]+"${SETTINGS_FLAG[@]}"}" "${PERMISSION_MODE_FLAG[@]+"${PERMISSION_MODE_FLAG[@]}"}"
fi
