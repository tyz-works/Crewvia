#!/usr/bin/env bash
# hooks/pre-tool-use.sh
# Claude Code PreToolUse hook — Taskvia 承認ゲート
#
# ~/.claude/settings.json に登録:
#   "hooks": {
#     "PreToolUse": [{ "matcher": "*", "hooks": [{ "type": "command", "command": "/path/to/hooks/pre-tool-use.sh" }] }]
#   }
#
# 環境変数:
#   TASKVIA_URL               — Taskvia のベースURL (default: https://taskvia.vercel.app)
#   TASKVIA_TOKEN             — Bearer トークン（未設定時はスタンドアロンモード）
#   AGENT_NAME                — エージェント識別子 (default: hostname)
#   TASK_TITLE                — 現在のタスク名 (任意)
#   TASK_ID                   — 現在のタスクID (任意)
#   APPROVAL_TIMEOUT          — 承認ポーリング上限秒数 (default: 600)
#   CREWVIA_PROJECT           — Taskvia に送るプロジェクト識別子 (default: crewvia)
#   CREWVIA_APPROVAL_CHANNEL  — 承認チャネル: taskvia|ntfy|both (default: taskvia)
#   NTFY_URL / NTFY_TOPIC     — ntfy サーバー設定（mode=ntfy|both 時に必要）
#   NTFY_USER / NTFY_PASS     — ntfy Basic 認証（任意）

set -euo pipefail

# 読み取り・メタ系ツール: Taskvia 承認をスキップして即 exit 0
SAFE_TOOLS=(
  Read
  Grep
  Glob
  LS
  NotebookRead
  TodoWrite
  TaskCreate
  TaskGet
  TaskList
  TaskOutput
  TaskStop
  TaskUpdate
  WebFetch
  WebSearch
  Skill
  ToolSearch
  Agent
)

TASKVIA_URL="${TASKVIA_URL:-https://taskvia.vercel.app}"
TASKVIA_TOKEN="${TASKVIA_TOKEN:-}"
AGENT_NAME="${AGENT_NAME:-$(hostname -s)}"

# クラッシュガードを最上部に登録する。
# これより後のどの箇所で set -e が発動しても crash guard が確実に発火する。
_DECISION_EMITTED=false
_crash_guard_early() {
  if ! $_DECISION_EMITTED; then
    echo "[pre-tool-use] ⚠️ crash guard: hook exited without decision" >&2
    # jq に頼らない固定 JSON (jq が無い・起動不能でも必ず deny を出す)。printf は builtin。
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Hook crashed without emitting decision"}}'
    # EXIT trap の中の exit で終了コードを 0 にする。Claude Code は stdout の JSON を終了コード 0 の
    # ときだけ処理し、0 / 2 以外 (set -e の 126 等) は「ブロックしないエラー」で通常の権限判定に進む。
    exit 0
  fi
}
trap '_crash_guard_early' EXIT

# stdin の hook JSON は 1 回だけ読む (下の rm guard が Director 分岐より前で使う)
INPUT="$(cat)"

# --- rm guard: 再帰 + 強制の rm (rm -r -f 系) の判定。全ロール (Director 含む) に効く ---
# Director の承認スキップより前に置く = バイパスできない位置 (構造ガードと同じ扱い)。
# 判定は scripts/lib_rm_guard.py の 1 か所 (knowledge/rm-guard.md)。command は stdin で渡す (argv の E2BIG を避ける)。
# 何も出さない = 対象外か許可。deny の hook JSON を出したらそのまま返す。起動失敗・想定外の出力は deny (fail-closed)。
# Bash の入力に見えるものだけ起動する (Bash 以外のツールは対象外)。
case "$INPUT" in
  *Bash*)
    _RMG_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/lib_rm_guard.py"
    _RMG_RC=0
    _RMG_OUT="$(printf '%s' "$INPUT" | python3 "$_RMG_PY" 2>/dev/null)" || _RMG_RC=$?
    if [ "$_RMG_RC" -ne 0 ]; then
      echo "[pre-tool-use] 🚫 rm guard: 判定の起動に失敗 (fail-closed) rc=${_RMG_RC}" >&2
      printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"[rm-guard] 判定の起動に失敗したため拒否します (fail-closed)"}}'
      _DECISION_EMITTED=true
      exit 0
    fi
    if [ -n "$_RMG_OUT" ]; then
      case "$_RMG_OUT" in
        '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny",'*) ;;
        *) _RMG_OUT='{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"[rm-guard] 判定の出力が不正なため拒否します (fail-closed)"}}' ;;
      esac
      echo "[pre-tool-use] 🚫 rm guard: rm -r -f を止めました" >&2
      printf '%s\n' "$_RMG_OUT"
      _DECISION_EMITTED=true
      exit 0
    fi
    ;;
esac

# Director は承認不要 — registry で role: director を確認して即通過
_CREWVIA_REPO_EARLY="${CREWVIA_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
_REGISTRY="${_CREWVIA_REPO_EARLY}/registry/workers.yaml"
if [ -f "$_REGISTRY" ] && grep -qA1 "name: ${AGENT_NAME}$" "$_REGISTRY" 2>/dev/null; then
  # grep 'role:' が見つからない（一般 Worker）場合に pipefail で落ちないよう || true を付ける
  _AGENT_ROLE="$(grep -A3 "name: ${AGENT_NAME}$" "$_REGISTRY" | grep 'role:' | awk '{print $2}' | head -1 || true)"
  if [ "$_AGENT_ROLE" = "director" ]; then
    _DECISION_EMITTED=true
    exit 0
  fi
fi
TASK_TITLE="${TASK_TITLE:-}"
TASK_ID="${TASK_ID:-}"
# APPROVAL_TIMEOUT env var でポーリング上限を上書きできる（デフォルト: 600秒）
TIMEOUT="${APPROVAL_TIMEOUT:-600}"
_SKILL_EXCEPTION=false

_CREWVIA_REPO="${CREWVIA_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# 承認チャネルライブラリを読み込む
# shellcheck source=hooks/lib_approval_channel.sh
if [ -f "${_CREWVIA_REPO}/hooks/lib_approval_channel.sh" ]; then
  . "${_CREWVIA_REPO}/hooks/lib_approval_channel.sh"
  load_ntfy_config
  _APPROVAL_CHANNEL_MODE="$(get_approval_channel_mode)"
else
  _APPROVAL_CHANNEL_MODE="taskvia"
fi

# Claude Code PreToolUse hook の permission 決定を stdout に出力する
# 注意: _DECISION_EMITTED と crash guard trap はスクリプト上部に移動済み。
#       ここでは emit_decision を定義し、_APPROVAL_LOG_DIR を設定する。
_APPROVAL_LOG_DIR="${_CREWVIA_REPO}/registry/approvals"

# 判定 (python) の起動失敗の理由に rc と stderr の最後の空でない行を添える (原因が E2BIG か lib の破損か見分けるため)。
# 先頭行だと traceback では "Traceback ..." / "File ..." になり例外の種類 (ModuleNotFoundError 等) が載らない。
# 使い方: _judge_note <rc> <stderr を書いたファイル> → "rc=… stderr=…" を出力 (200 字まで・改行なし)
_judge_note() {
  local rc="$1" f="$2" line=""
  [ -s "$f" ] && line="$(grep -v '^[[:space:]]*$' "$f" 2>/dev/null | tail -n 1 | tr -d '\000-\037"\\' | head -c 200)" || true
  printf 'rc=%s stderr=%s' "$rc" "${line:-<empty>}"
}

emit_decision() {
  local decision="$1" reason="$2"

  # ローカル承認ログ（safe tool の allow 以外を記録）
  if [ "$decision" != "allow" ] || [[ "$reason" != "Safe tool:"* && "$reason" != "Non-destructive command" ]]; then
    mkdir -p "$_APPROVAL_LOG_DIR"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      "$AGENT_NAME" \
      "${TASK_ID:-}" \
      "$decision" \
      "${TOOL_SUMMARY:-$TOOL_NAME}" \
      "$reason" \
      >> "${_APPROVAL_LOG_DIR}/approvals.tsv"
  fi

  # reason は argv に載せない。research guard の reason には外から来る大きな値
  # (command の語) が入りうるので、jq --arg r で渡すと 128KB (MAX_ARG_STRLEN) 超で
  # exec が E2BIG で失敗し、出力なし = 素通りになる。printf は builtin なので
  # exec せず、--rawfile で stdin から読ませる。失敗したら _DECISION_EMITTED を
  # 立てないまま戻り (set -e で終了)、crash guard が deny を出す。
  printf '%s' "$reason" | jq -nc \
    --arg d "$decision" \
    --rawfile r /dev/stdin \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: $d, permissionDecisionReason: $r}}'
  _DECISION_EMITTED=true
}

# trap は上部の _crash_guard_early で既に登録済み。
# emit_decision が定義された後に trap を上書きして同名関数を使う（より詳細なメッセージを出力可）
_crash_guard() {
  if ! $_DECISION_EMITTED; then
    echo "[pre-tool-use] ⚠️ crash guard: hook exited without decision" >&2
    # jq に頼らない固定 JSON (jq が無い・起動不能でも必ず deny を出す)。printf は builtin。
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"Hook crashed without emitting decision"}}'
    # EXIT trap の中の exit で終了コードを 0 にする。Claude Code は stdout の JSON を終了コード 0 の
    # ときだけ処理し、0 / 2 以外 (set -e の 126 等) は「ブロックしないエラー」で通常の権限判定に進む。
    exit 0
  fi
}
trap '_crash_guard' EXIT

# env に TASK_ID がなければ assignments ファイルから補完する
_TASK_FILE=""
if [ -z "$TASK_ID" ] && [ -n "$AGENT_NAME" ]; then
  _ASSIGNMENT_FILE="${_CREWVIA_REPO}/queue/assignments/${AGENT_NAME}"
  if [ -f "$_ASSIGNMENT_FILE" ]; then
    _ASSIGNMENT="$(cat "$_ASSIGNMENT_FILE" | tr -d '\n')"
    _MISSION_SLUG="${_ASSIGNMENT%%:*}"
    TASK_ID="${_ASSIGNMENT##*:}"
    _TASK_FILE="${_CREWVIA_REPO}/queue/missions/${_MISSION_SLUG}/tasks/${TASK_ID}.md"
    if [ -f "$_TASK_FILE" ]; then
      TASK_TITLE="$(grep '^title:' "$_TASK_FILE" | head -1 | sed 's/^title:[[:space:]]*//' | sed 's/^"\(.*\)"$/\1/')"
    fi
  fi
fi

# stdin から hook の JSON ペイロードを読む (INPUT は上で読み済み)
TOOL_NAME="$(echo "$INPUT" | jq -r '.tool_name // "unknown"')"
TOOL_INPUT="$(echo "$INPUT" | jq -c '.tool_input // {}' 2>/dev/null || echo '{}')"

# 読み取り・メタ系ツールは即通過（明示的 allow で crash guard を抑制）
for _safe in "${SAFE_TOOLS[@]}"; do
  if [ "$TOOL_NAME" = "$_safe" ]; then
    emit_decision "allow" "Safe tool: ${TOOL_NAME}"
    exit 0
  fi
done

# tool_input から簡易サマリーを作成
TOOL_SUMMARY="${TOOL_NAME}"
COMMAND="$(echo "$TOOL_INPUT" | jq -r '.command // empty' 2>/dev/null || true)"
FILE_PATH="$(echo "$TOOL_INPUT" | jq -r '.file_path // empty' 2>/dev/null || true)"
# NotebookEdit は file_path ではなく notebook_path を使う (t014: Edit/Write/MultiEdit
# と同じ書き込み系ツールなのにフィールド名が違うため下記ガードで二重に漏れていた)
NOTEBOOK_PATH="$(echo "$TOOL_INPUT" | jq -r '.notebook_path // empty' 2>/dev/null || true)"
if [ -n "$COMMAND" ]; then
  TOOL_SUMMARY="${TOOL_NAME}($(head -c 80 <<<"$COMMAND"))"
elif [ -n "$FILE_PATH" ]; then
  TOOL_SUMMARY="${TOOL_NAME}(${FILE_PATH})"
elif [ -n "$NOTEBOOK_PATH" ]; then
  TOOL_SUMMARY="${TOOL_NAME}(${NOTEBOOK_PATH})"
fi

# --- Worktree scope guard: crewvia 自身の main checkout への直接書き込みを防ぐ ---
# 背景 (t009/t011): worktree モードで作業中の Worker が Edit/Write ツールに main repo
# ($CREWVIA_REPO) の絶対パスを渡してしまい、専用 worktree ではなく main checkout
# (branch=main) を直接編集する事故が発生した (git status で気づき自己復旧、実害なし。
# 気づかなければ main に混入していた)。worker.md の明文化だけでは再発を防げないため、
# 構造的なガードをここに入れる。_global.deny と同様、skill 設定や urgent 例外では
# バイパスできない絶対安全弁として扱う（skill/Taskvia チェックより前に判定する）。
#
# 対象: 「worktree を持つ Worker」の Edit/Write/MultiEdit/NotebookEdit のみ
#   = TASK_ID が解決済み (タスクを pull 済み。下記 t014 の注記参照)
#   AND TARGET_DIR が未設定 (target project モードではない = worktree モードのはず)
#   AND anchor ($CREWVIA_REPO) が main checkout であることを .git の種別で確認できる
#     (下記 t014 の注記参照)
#   AND 編集先が $CREWVIA_REPO 配下 かつ queue/ registry/ .claude/worktrees/ 以外
# ★ 新しい書き込み系ツールが増えたら必ずここに追加すること。現状の対象:
#   - Edit/Write/MultiEdit: config/skill-permissions.yaml は全 skill で三点セットで
#     常に許可しており、ファイル書き込みという意味では全く同格のツール。Edit/Write
#     だけを見るガードは MultiEdit 経由で素通しになる control-bypass だった
#     (commit security review で検出、t011 で修正)。
#   - NotebookEdit: 上と全く同じ理由に加え、パスが file_path ではなく notebook_path
#     なので抽出ロジックも二重に漏れていた (t014 で判明。$FILE_PATH の代わりに
#     ${FILE_PATH:-$NOTEBOOK_PATH} を使うことで対応)。
#   ※ Bash 経由での書き込み (heredoc / sed -i / tee 等) はこのガードの対象外
#   のまま残る既知の残存リスク。ツールベースの最終防波堤であり、worker.md の
#   明文化 (呼び出しは $CREWVIA_REPO、編集は worktree 内) が一次防御である
#   前提は変わらない。
# 対象外 (誤爆防止。いずれかに該当すれば即スキップ):
#   - Director (この関数より前の role チェックで既に exit 済み)
#   - TARGET_DIR 設定済みの Worker (この crewvia 本体用のガードは対象外。target の主 checkout は下の target 版ガード = PR-3 が見る)
#   - TASK_ID 未解決のセッション (対話デバッグ等。上記条件で自動的に除外)
#   - anchor の .git がディレクトリでない場合 (下記 t014 の注記参照)
#   - queue/ registry/ 配下 (plan.sh 等が書く共有領域。正当な経路)
#   - .claude/worktrees/ 配下 (= 自分の worktree、または他 Worker の worktree。
#     いずれも main checkout そのものではないので対象外)
#   - $CREWVIA_REPO の外 (target project 等、無関係のパス)
# 注意: cwd は見ない。「どの Worker も (TARGET_DIR の有無によらず。target repo の task も §17) plan.sh pull は worktree を返すか、
# 失敗で exit 1 して JSON を出さない (card は needs_director。GIT-05。01c E2 から、JSON を出す前に試行を start
# (reserved → running) するので、start の CAS が外れた pull も exit 1・JSON なし)」という不変条件があるため、TASK_ID 解決済み + TARGET_DIR
# 未設定なのに worktree の外を指すパスを編集しようとしている時点で、cwd が実際どこに
# あるかによらず既に異常な状態 — パスだけで判定して構わない（むしろ「cwd も main に
# 迷い込んでいる」というより深刻なケースも同時に拾える）。
#
# t014 (Seo/Opus 5 レビュー指摘) での修正:
#   [P1] トリガ条件が env の CREWVIA_TASK_ID 単独だと本番で dead code だった。
#     CREWVIA_TASK_ID を設定する経路 (plan.sh の .crewvia-env 書き出し、worker.md の
#     source) はいずれも Bash tool の subshell 内であり、hook は Claude Code の
#     子プロセスとして起動されるため subshell の export は届かない。実測でも
#     「実運用と同じ env (未設定) → 発火せず素通り」「テストと同じ env (明示付与)
#     → 発火」の差が確認された。実際には TASK_ID は :127-140 の assignments
#     ファイル ($CREWVIA_REPO/queue/assignments/<agent>) fallback で既にここまで
#     に解決済みなので、TASK_ID (env の TASK_ID か assignments 解決結果) を見る
#     ことで本番でも発火するようにする。env の CREWVIA_TASK_ID も (source 済みの
#     同一呼び出し内など稀に届くケース向けに) OR で残す。
#   [P2] _CREWVIA_REPO の fallback (:77) が worktree を指すと、worktree には
#     .claude/worktrees/ が存在せず除外句がどれもヒットしないため、その Worker は
#     自分の worktree すら一切 Edit できなくなる (誤爆で運用停止)。main checkout の
#     .git はディレクトリ、linked worktree の .git はファイルなので、anchor の
#     .git がディレクトリであることを確認できた場合のみガードを有効にする。
#     誤爆で止まるより、ガードが効かないほうがはるかにマシという判断。
if { [ "$TOOL_NAME" = "Edit" ] || [ "$TOOL_NAME" = "Write" ] || [ "$TOOL_NAME" = "MultiEdit" ] || [ "$TOOL_NAME" = "NotebookEdit" ]; } \
   && { [ -n "${TASK_ID:-}" ] || [ -n "${CREWVIA_TASK_ID:-}" ]; } && [ -z "${TARGET_DIR:-}" ]; then
  _GUARD_PATH="${FILE_PATH:-${NOTEBOOK_PATH:-}}"
  if [ -n "$_GUARD_PATH" ]; then
    case "$_GUARD_PATH" in
      /*) _GUARD_ABS_FILE="$_GUARD_PATH" ;;
      *)  _GUARD_ABS_FILE="$(pwd)/$_GUARD_PATH" ;;
    esac
    # realpath -m: パス正規化のみ (存在チェックなし。Write は新規ファイル作成のため
    # 対象ファイルが存在しないケースがある)
    _GUARD_REPO_REAL="$(realpath -m "$_CREWVIA_REPO" 2>/dev/null || echo "$_CREWVIA_REPO")"
    # [P2] anchor が本当に main checkout かどうかを .git の種別で自己確認する。
    # fallback が worktree に化けていた場合はここで .git がファイルになり、
    # ガードそのものを安全に無効化する。
    if [ -d "${_GUARD_REPO_REAL}/.git" ]; then
      _GUARD_FILE_REAL="$(realpath -m "$_GUARD_ABS_FILE" 2>/dev/null || echo "$_GUARD_ABS_FILE")"
      case "$_GUARD_FILE_REAL" in
        "${_GUARD_REPO_REAL}"/queue/*|"${_GUARD_REPO_REAL}"/registry/*|"${_GUARD_REPO_REAL}"/.claude/worktrees/*)
          : # 正当な経路 — 対象外
          ;;
        "${_GUARD_REPO_REAL}"/*)
          echo "[pre-tool-use] 🚫 main repo direct edit blocked: ${_GUARD_FILE_REAL}" >&2
          emit_decision "deny" "worktree Worker が main checkout (${_CREWVIA_REPO}) を直接編集しようとしました。worktree 内のパスを使ってください (cwd: $(pwd))。"
          exit 0
          ;;
        *)
          : # $CREWVIA_REPO の外 (target project 等) — 対象外
          ;;
      esac
    fi
  fi
fi

# --- Target checkout scope guard (PR-3 / knowledge/git-policy.md §17.6): target_dir の task の Worker が
#     target repo の主 checkout (TARGET_DIR) を直接編集するのを防ぐ (事故 A の最終防波堤) ---
# 対象: TARGET_DIR が設定済み ∧ TASK_ID 解決済みの Worker の Edit/Write/MultiEdit/NotebookEdit。
#   対象パスが TARGET_DIR 配下で、TARGET_DIR/.claude/worktrees/ の外なら deny。
# 対象外 (誤爆防止): Director (role チェックで既に exit 済み)・TASK_ID 未解決・TARGET_DIR が / や空・
#   TARGET_DIR に .git ディレクトリが無い (主 checkout と確認できない = 効かない側に倒す。t014 と同じ判断)・
#   TARGET_DIR の外 (crewvia 本体の queue/ 等、他の正当な書き込み先)・自分や他 Worker の worktree
#   (TARGET_DIR/.claude/worktrees/ 配下)。
# cwd は見ない (パスだけで判定。既存の worktree 版と同じ)。
if { [ "$TOOL_NAME" = "Edit" ] || [ "$TOOL_NAME" = "Write" ] || [ "$TOOL_NAME" = "MultiEdit" ] || [ "$TOOL_NAME" = "NotebookEdit" ]; } \
   && { [ -n "${TASK_ID:-}" ] || [ -n "${CREWVIA_TASK_ID:-}" ]; } && [ -n "${TARGET_DIR:-}" ]; then
  _TG_PATH="${FILE_PATH:-${NOTEBOOK_PATH:-}}"
  _TG_ROOT="$(realpath -m "$TARGET_DIR" 2>/dev/null || echo "$TARGET_DIR")"
  if [ -n "$_TG_PATH" ] && [ "$_TG_ROOT" != "/" ] && [ -d "${_TG_ROOT}/.git" ]; then
    case "$_TG_PATH" in
      /*) _TG_ABS="$_TG_PATH" ;;
      *)  _TG_ABS="$(pwd)/$_TG_PATH" ;;
    esac
    _TG_REAL="$(realpath -m "$_TG_ABS" 2>/dev/null || echo "$_TG_ABS")"
    case "$_TG_REAL" in
      "${_TG_ROOT}"/.claude/worktrees/*)
        : # 自分の worktree (または他 Worker の worktree) — 対象外
        ;;
      "${_TG_ROOT}"/*)
        echo "[pre-tool-use] 🚫 target main checkout direct edit blocked: ${_TG_REAL}" >&2
        emit_decision "deny" "target_dir の Worker が target repo の主 checkout (${TARGET_DIR}) を直接編集しようとしました。plan.sh pull が返した worktree_path 内のパスを使ってください (cwd: $(pwd))。"
        exit 0
        ;;
      *)
        : # TARGET_DIR の外 — 対象外
        ;;
    esac
  fi
fi

# --- Main repo Bash git guard: worktree Worker が Bash 経由で主リポジトリに対して
#     破壊的 git 操作を行うのを防ぐ (t001, mission 20260908-main-repo-protection) ---
# 背景: 2026-09-08、docs Worker (worktree モードで作業中) が
#   cd $CREWVIA_REPO_ROOT && git fetch origin main && git checkout -b docs/...
# を実行し、主リポジトリ (main checkout) のブランチを main から切り替える事故が
# 発生した (Director が検知・復旧、実害なし。Sofia でも同種の事故があり2回目)。
#
# 上記の worktree scope guard (t011/t014) は Edit/Write/MultiEdit/NotebookEdit
# のみを対象としており、任意の git 操作を含む Bash コマンド全般は対象外だった。
# 実装者もこれを既知の残存リスクとして明記していた (この関数直上のコメント参照)。
#
# 検証済み (Director, git 2.43.0。再調査不要): git の reference-transaction
# hook は `git checkout <existing>` / `git switch <existing>` に一切発火しない
# (`checkout -b <new>` は新ブランチ ref の「作成」に対して発火するだけで、
# HEAD 更新そのものには一切発火しない。HEAD は symbolic ref であり ref
# transaction を通らない)。したがって「HEAD の移動そのものを止める」手段は
# git hook 経由では原理的に存在せず、主防御はこの Bash コマンド文字列ガードで
# 行う。
#
# 判定方式 (詳細・既知の限界は hooks/lib_main_repo_git_guard.py 参照):
# コマンド文字列に「主リポジトリへの参照」($CREWVIA_REPO_ROOT / $CREWVIA_REPO の
# 変数表記、または主リポジトリの絶対パス) と「破壊的 git 動詞」(checkout/switch/
# reset/merge/rebase/commit/clean/stash/branch -D/worktree add) が同居していたら
# deny する。読み取り系 (status/log/diff/show) は対象外。
#
# 主リポジトリへの参照が `.claude/worktrees/` へ続く場合は対象外 — それは別の
# 独立した worktree checkout (別の .git を持つ) への参照であり、そこでの通常の
# git 操作 (checkout -b / commit / merge 等) を誤ってブロックしないため。これが
# 誤爆防止の最重要ポイント (誤爆すると worktree Worker が一切作業できなくなる)。
#
# 判定は python 側でコマンド文字列内のクォート区間をマスクした上で行う —
# plan.sh done の Result 引数のように、事故を説明する文章の中で偶然
# "git checkout" や "$CREWVIA_REPO_ROOT" という文字列が引用されただけのケース
# (このタスク自身の Result がまさにそれに該当しうる) を誤検知しないため。
#
# 対象外 (誤爆防止。いずれかに該当すれば即スキップ):
#   - Director (この関数より前の role チェックで既に exit 済み)
#   - TARGET_DIR 設定済みの Worker は crewvia 本体ではなく target の主 checkout を anchor にして判定する (PR-3 / §17.6。下の分岐)
#   - TASK_ID 未解決のセッション (対話デバッグ等)
#   - anchor ($CREWVIA_REPO) の .git がディレクトリでない場合 (t014 と同じ理由:
#     fallback が worktree に化けていた場合にガードを安全に無効化する。誤爆で
#     止まるより、ガードが効かないほうがはるかにマシという判断)
#   - 主リポジトリへの参照が無いコマンド、または破壊的 git 動詞が無いコマンド
#     (read-only git や $CREWVIA_REPO_ROOT/scripts/plan.sh 呼び出しはこちら)
#
# §17.17: 文字列判定に加えて、入力 JSON の .cwd とコマンド内の cd / pushd / git -C / --git-dir /
# --work-tree を追って「その git が走るディレクトリ」を決める (lib の evaluate_by_cwd)。anchor の配下で
# .claude/worktrees/ の外なら拒否 (cwd が主 checkout のままの素の `git checkout -b x`・二重引用符の
# "$TARGET_DIR"・相対パスの `cd ../..` も止まる)。解決できないとき (知らない変数・コマンド置換・.cwd 無し)
# は従来の文字列判定の答えをそのまま使う。残る限界: 変数に代入してから使う形 (`R=$X; cd $R`)・
# `xargs git` / `sudo git` 等 git が先頭にない形 (文字列判定へ倒れる)。詳細: knowledge/git-policy.md §17.17。
# PR-3 (§17.6): TARGET_DIR が設定済みの Worker は anchor に target の主 checkout を足して同じ判定にかける
# (`cd $TARGET_DIR && git checkout -b ...` 等を拒否。TARGET_DIR/.claude/worktrees/ への参照は対象外)。
# target に .git ディレクトリが無い・/ のときは target を足さず、従来どおり crewvia 本体の anchor だけ
# (TARGET_DIR 設定済みで target を足せないときは crewvia 本体の検査もしない = 従来の「TARGET_DIR モードは対象外」)。
if [ "$TOOL_NAME" = "Bash" ] && [ -n "$COMMAND" ] \
   && { [ -n "${TASK_ID:-}" ] || [ -n "${CREWVIA_TASK_ID:-}" ]; }; then
  _MRG_REPO_REAL="$(realpath -m "$_CREWVIA_REPO" 2>/dev/null || echo "$_CREWVIA_REPO")"
  _MRG_TARGET_ARGS=()
  # §17.17: hook 入力 JSON の .cwd (前の Bash 呼び出しの cd を反映した作業ディレクトリ)。無い・空なら渡さない
  # (= 文字列判定だけ。今までと同じ)。hook プロセスの $(pwd) は当てにしない。
  _MRG_CWD="$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null || true)"
  _MRG_CWD_ARGS=()
  [ -n "$_MRG_CWD" ] && _MRG_CWD_ARGS=(--cwd "$_MRG_CWD")
  _MRG_ENABLED=false
  if [ -z "${TARGET_DIR:-}" ]; then
    [ -d "${_MRG_REPO_REAL}/.git" ] && _MRG_ENABLED=true
  else
    _MRG_TARGET_REAL="$(realpath -m "$TARGET_DIR" 2>/dev/null || echo "$TARGET_DIR")"
    if [ "$_MRG_TARGET_REAL" != "/" ] && [ -d "${_MRG_TARGET_REAL}/.git" ]; then
      _MRG_TARGET_ARGS=(--target-dir "$_MRG_TARGET_REAL")
      _MRG_ENABLED=true
    fi
  fi
  if $_MRG_ENABLED; then
    _MRG_GUARD_PY="${_CREWVIA_REPO}/hooks/lib_main_repo_git_guard.py"
    if [ -f "$_MRG_GUARD_PY" ]; then
      # command は stdin で渡す (argv は 128KB で E2BIG → 判定が走らず通る穴だった)。
      # 起動失敗・想定外の出力は許可でなく拒否に倒す (fail-closed)。
      _JERR="$(mktemp)"
      _MRG_RC=0
      _MRG_RESULT="$(python3 "$_MRG_GUARD_PY" "$_MRG_REPO_REAL" ${_MRG_TARGET_ARGS[@]+"${_MRG_TARGET_ARGS[@]}"} ${_MRG_CWD_ARGS[@]+"${_MRG_CWD_ARGS[@]}"} <<<"$COMMAND" 2>"$_JERR")" || _MRG_RC=$?
      if [ "$_MRG_RC" -ne 0 ] || { [ "$_MRG_RESULT" != "OK" ] && [ "$_MRG_RESULT" != "DENY" ]; }; then
        _MRG_NOTE="$(_judge_note "$_MRG_RC" "$_JERR")"
        rm -f "$_JERR"
        echo "[pre-tool-use] 🚫 main repo guard: 判定の起動に失敗 (fail-closed) ${_MRG_NOTE}" >&2
        emit_decision "deny" "main repo guard の判定の起動に失敗したため拒否します (判定の起動に失敗: ${_MRG_NOTE})。"
        exit 0
      fi
      rm -f "$_JERR"
      if [ "$_MRG_RESULT" = "DENY" ]; then
        echo "[pre-tool-use] 🚫 main repo destructive git op via Bash blocked: $(echo "$COMMAND" | head -c 200)" >&2
        emit_decision "deny" "worktree Worker が主リポジトリ (${_CREWVIA_REPO}) に対して破壊的な git 操作を Bash 経由で実行しようとしました。plan.sh pull が返した worktree_path 内 (cwd: ${_MRG_CWD:-$(pwd)}) で git 操作してください (主 checkout では checkout/commit 等をしない)。"
        exit 0
      fi
    fi
  fi
fi

# --- Task file direct-write guard: Bash 経由の task ファイル書き込みを防ぐ (t015) ---
# 背景: t004 で review skill の Worker (review/research/verify/planning は
# config/skill-permissions.yaml で Edit/Write/MultiEdit を deny されており、
# ファイルを書く手段が Bash しか無い) が Result を
# `cat >> queue/missions/<slug>/tasks/t004.md <<'EOF' ... EOF` で書き込もうとして
# ハングした (CPU は回っていたが 42 分間無応答)。過去にも research skill Worker が
# 同じパターンで 9 分以上ハングした記録がある (再発)。
#
# 根本原因は plan.sh を経由せず task ファイルを直接シェルリダイレクトで書こうと
# したこと自体にある。cmd_done は result を build_task_body 経由で body に
# 書くだけで frontmatter には触れないため、`plan.sh done <task_id> "<全文>"` に
# 複数行を渡すのは完全に安全 (1 行制約が必要なのは `needs-director` の reason
# だけ)。つまり task ファイルへの直接書き込みには正規の用途が存在しない。
#
# 対象: TOOL_NAME=Bash の COMMAND が、以下のいずれかの書き込み系構文で
#   `queue/missions/**/tasks/*.md` を対象にしている場合のみ deny する
#   - `>` / `>>` によるリダイレクト (heredoc と組み合わせた `cat >> file <<EOF` /
#     `cat <<EOF > file` のどちらの語順でも、最終的にリダイレクト演算子の直後に
#     パスが来る点は変わらないため、この 1 パターンで両方を捕捉できる)
#   - `sed -i`
#   - `tee`
# t011/t014 の worktree edit guard と同じ配置・crash guard 作法 (skill チェック
# より前、emit_decision "deny" + exit 0) に従う。Director はこの関数より前の
# role チェックで既に exit 済みのため対象外 (t011/t014 と同じ前提)。
#
# ★ スコープを意図的に絞っている: heredoc 自体はテストスクリプト作成等で
#   正当に使われるため、対象は「queue/missions/**/tasks/*.md への書き込み」
#   のみに限定する。他の heredoc / リダイレクトは一切対象にしない。
# ★ plan.sh 自身の書き込みは対象外: plan.sh は task ファイルを Python の
#   open()/write() で書いており、シェルリダイレクト構文を一切使わないため、
#   `./scripts/plan.sh done ...` のようなコマンド文字列はそもそもこのパターンに
#   マッチしない (誤検知しない)。
# ★ 既知の残存リスク (worker.md に明記する): `cd queue/missions/<slug> && sed -i
#   ... tasks/t001.md` のように相対パスの先頭に `queue/missions/` が現れない
#   形、変数展開 (`F=queue/missions/.../t001.md; cat >> "$F"`)、`dd of=...`、
#   `python3 -c "open('...').write(...)"` はシェルの cwd/変数状態を追跡したり
#   コマンドの意味を解釈したりしないため、このガードでは捕捉できない (t019:
#   Seo 最終レビューで実測)。t011/t014 の Bash 経由書き込みと同様、
#   ツールベースの構造的ガードは「最終防波堤」であり、worker.md の明文化
#   (Result は plan.sh 経由) が一次防御である前提は変わらない。
#
# t019 (Seo/Opus 5 最終レビュー [P2]) での修正: 上記 3 つの grep はコマンド
# 文字列全体を対象にしているため、リダイレクトが実際のリダイレクトなのか
# クォート内の引用テキストなのかを区別できず、`./scripts/plan.sh done t017
# "原因は cat >> queue/missions/.../t004.md の heredoc"` や `gh pr comment
# 183 --body "guard blocks: cat >> queue/missions/.../t004.md"` のように
# 該当パスを**報告のために引用しただけ**のコマンドまで deny していた (本イン
# シデントを Result / PR コメントで報告しようとする行為そのものが deny され
# る自己矛盾)。
#
# 対策: シングル/ダブルクォートで囲まれた区間を除去した「クォート除去後の
# コマンド文字列」に対して判定する。これにより引用テキストの中に現れる
# `>>`/`sed -i`/`tee` は判定対象から外れる。
#
# ただし「先頭トークンが plan.sh / gh なら丸ごとスキップ」という素朴な除外は
# 採用しない — その除外文字列がコマンドのどこかに含まれていれば良い
# (glob `*plan.sh\ *` は先頭以外にもマッチする) ため、
# `X; ./scripts/plan.sh --help; cat >> queue/missions/.../t004.md <<EOF`
# のような compound command で偽装すればガードを丸ごと迂回できてしまう
# (Director 指摘)。代わりに「クォート除去が安全と判断できる場合に限り
# クォート除去後の文字列で判定し、そうでなければ常に元の $COMMAND 全体を
# 判定する (= 何もしなければ従来どおり検出できる、フェイルセーフな設計)」
# という方式にする。安全と判断できないケース (= 常に元の $COMMAND で判定):
#   - `$(...)` / `` `...` `` (コマンド置換) を含む場合: クォート内であって
#     も実際にシェルへ渡されて実行されるため、除去すると置換内部の本物の
#     書き込みコマンドを見逃してしまう (=検出漏れ)。したがって除去自体を
#     行わない。
#   - クォート除去後もなお `;` `&&` `||` `|` が残っている場合: これらは元々
#     クォートの外側にあった実際の制御演算子であり、compound command で
#     偽装した別コマンドが続いている可能性がある。したがってこの場合も
#     除去した文字列は使わず、元の $COMMAND 全体で判定する
#     (`X; ./scripts/plan.sh --help; cat >> .../t004.md <<EOF` は
#     `;` が残るため除去版は使われず、元の $COMMAND に対する grep が
#     `cat >> .../t004.md` を検出して deny する)。
#
# t023 (Seo/Opus 5 再レビュー [P2]) での追加修正: 上の「いずれの場合も除去
# しないだけなので新たな見逃しは生まれない」という当初の想定は誤りだった。
# `cat >> "queue/missions/m1/tasks/t004.md" <<EOF` のように**パス自体を
# クォートで囲む**ごく自然な書き方は、`$(...)` も制御演算子も含まないため
# フェイルセーフ分岐に入らず、クォート除去版がそのまま判定に使われる。
# するとクォートで囲まれた本物のパスがクォートごと丸ごと消え、判定から
# 抜け落ちてしまう (t004 の再発防止という本来の目的に対して最も素直な書き方
# が抜ける、という Seo 実測による指摘。元の 3 つの grep が `['"]?` を持って
# クォート付きパスを明示的に想定していたのに、その想定を一括除去が壊した形)。
#
# 対策: 一括除去の**前に**、「クォート区間の中身が丸ごと task ファイルパスと
# 一致する場合に限り」そのクォートだけを外す (中身は残す) 前処理を挟む。
# 散文 (`"原因は cat >> .../t004.md の heredoc"` 等) はパスの前後に他の語を
# 含むため `^パスだけ$` に一致せずクォートが外れない → 続く一括除去で丸ごと
# 消える (t019 の誤 deny 修正は維持)。一方 `cat >> "queue/missions/.../t004.md"`
# のようにクォートの中身がパスそのものである場合は、このクォートだけが先に
# 外れてパスが裸のテキストとして残るため、続く一括除去の対象にならず生き残る
# (Seo が実測で 10 ケース全通過を確認済みの方式)。
#
# t002 (#183, 方針の根拠は Result 参照) での修正: 「クォート除去後も制御演算子
# (`;`/`&&`/`||`/`|`) が残るなら常に元の $COMMAND (クォート込み) で判定する」
# というフェイルセーフは、報告コマンドに後続パイプが付くだけで t019 の誤 deny
# バグを再発させていた (例: `./scripts/plan.sh done t001 "...cat >> .../t004.md
# を引用した説明..." | tee log` — 末尾の `| tee log` という**本物の**制御演算子
# のせいでフェイルセーフに落ち、クォート込みの生コマンドを grep すると引用文中の
# `cat >> .../t004.md` が再び「本物のリダイレクト」として誤検出される)。
#
# 制御演算子が残ること自体は「クォートの外側に本物のシェル構文がある」ことしか
# 意味せず、その本物の構文は (クォート内でない限り) 除去後の文字列にもそのまま
# 残っているため、フェイルセーフは実際には不要 (`X; ./scripts/plan.sh --help;
# cat >> .../t001.md <<EOF` の実書き込みはクォートで囲まれていないので除去後
# 文字列でも検出できる)。フェイルセーフが本当に必要なのは、クォートの中身が
# **ネストしたインタプリタに丸ごと渡されて実際に実行される**場合だけ (例:
# `bash -c "cat >> .../t004.md"; true` — この場合にクォートを除去すると本物の
# 書き込みを見逃す)。そこで「制御演算子が残る」ことをフェイルセーフの唯一の
# トリガーにするのをやめ、上記のようなネストインタプリタ呼び出しを示す狭い
# マーカーが実際に含まれる場合だけ元の $COMMAND で判定するよう絞り込む。
#
# ★ このマーカー一覧は「書き込みを検出する」denylist (リダイレクト/sed -i/tee
#   の 3 パターン) を拡張するものではない。あくまで「クォート除去後の文字列を
#   信用してよいか」を決める別レイヤの判定であり、網羅は主張しない。ここに無い
#   方法 (未知のラッパースクリプト等) でネストインタプリタに渡された場合は
#   引き続き検出できない — これは変数展開 / dd / python -c 等、既存の
#   「既知の残存リスク」と同じ性質の残存リスクとして扱う (worker.md の明文化が
#   一次防御である前提は変わらない)。
if [ "$TOOL_NAME" = "Bash" ] && [ -n "$COMMAND" ]; then
  _QM_CHECK_CMD="$COMMAND"
  case "$COMMAND" in
    *'$('*|*'`'*)
      : # コマンド置換あり → クォート除去は行わず元の $COMMAND のまま判定
      ;;
    *)
      # クォート区間の中身が丸ごと task ファイルパスに一致する場合のみ、
      # そのクォートだけを剥がす (中身のパスは残す)。sed の区切り文字は
      # パスに `/` を含むため `@` を使う。
      _QM_PATH_RE='[A-Za-z0-9_./-]*queue/missions/[A-Za-z0-9_.-]+/tasks/[A-Za-z0-9_-]+\.md'
      _CMD_UNQUOTE_PATH="$(printf '%s' "$COMMAND" | sed -E \
        "s@'(${_QM_PATH_RE})'@\1@g; s@\"(${_QM_PATH_RE})\"@\1@g")"
      _CMD_NO_QUOTES="$(printf '%s' "$_CMD_UNQUOTE_PATH" | sed "s/'[^']*'//g; s/\"[^\"]*\"//g")"
      case "$_CMD_NO_QUOTES" in
        *';'*|*'&&'*|*'||'*|*'|'*)
          # 制御演算子が残る (=元からクォート外) だけでは生コマンドに戻さない
          # (t002/#183)。ネストインタプリタへの丸投げを示す狭いマーカーが
          # 実際にある場合に限り、フェイルセーフとして元の $COMMAND で判定する。
          _QM_NESTED_INTERP_RE='\b(bash|sh|zsh|dash|ksh)[[:space:]]+-c\b|\bpython3?[[:space:]]+-c\b|\b(perl|node|ruby)[[:space:]]+-e\b|\beval\b'
          if ! grep -qE "$_QM_NESTED_INTERP_RE" <<<"$COMMAND"; then
            _QM_CHECK_CMD="$_CMD_NO_QUOTES"
          fi
          ;;
        *)
          _QM_CHECK_CMD="$_CMD_NO_QUOTES"
          ;;
      esac
      ;;
  esac

  _TASK_FILE_WRITE=0
  if grep -qE '>{1,2}[[:space:]]*['"'"'\"]?[A-Za-z0-9_./-]*queue/missions/[A-Za-z0-9_.-]+/tasks/[A-Za-z0-9_-]+\.md' <<<"$_QM_CHECK_CMD"; then
    _TASK_FILE_WRITE=1
  elif grep -qE 'sed[[:space:]]+-i[^|;&]*queue/missions/[A-Za-z0-9_.-]+/tasks/[A-Za-z0-9_-]+\.md' <<<"$_QM_CHECK_CMD"; then
    _TASK_FILE_WRITE=1
  elif grep -qE '\btee\b[^|;&]*queue/missions/[A-Za-z0-9_.-]+/tasks/[A-Za-z0-9_-]+\.md' <<<"$_QM_CHECK_CMD"; then
    _TASK_FILE_WRITE=1
  fi
  if [ "$_TASK_FILE_WRITE" = "1" ]; then
    echo "[pre-tool-use] 🚫 task file direct write blocked: $(echo "$COMMAND" | head -c 200)" >&2
    emit_decision "deny" "task ファイル (queue/missions/**/tasks/*.md) への直接書き込みは禁止されています (過去に heredoc がハングした事故が複数回あります)。'./scripts/plan.sh done <task_id> \"<Result全文>\"' で記録してください (複数行可。1行制約が必要なのは needs-director の reason だけです)。"
    exit 0
  fi
fi

# --- Plan-review write scope guard: plan_review スキルは plan_review.md 以外への
#     書き込みを一切許可しない (t002, mission 20260908-launch-reliability) ---
# 背景: plan-reviewer (scripts/review-plan.sh が起動する Opus セッション) は
# config/skill-permissions.yaml の plan_review セクションで Write を許可されて
# いるが、hook は非 Bash ツールに bare な tool 名 ("Write" 等、file_path を含ま
# ない) を signature として渡すため、その allow はパスを一切区別できず「どの
# パスへの Write でも通す」ことと同義になっていた。agents/plan_reviewer.md の
# 「plan_review.md 以外への出力禁止」はプロンプト層のお願いに過ぎず、構造的な
# 強制力が無かった。
#
# 実際に発生した事故 (20260908-codex-reviewer-phase3): plan-reviewer が
# plan_review.md だけでなく mission.yaml も書き換え、status/last_verdict に
# 規格外の値 (active / GO) を書き込んだ。plan.sh launch は status=='ready' 以外
# を拒否するため、mission の launch まで壊れる二次被害が出た。
#
# 対策: SKILLS に plan_review が含まれるセッションの Write/Edit/MultiEdit/
# NotebookEdit を、書き込み先が queue/missions/<slug>/plan_review.md である
# 場合のみ許可し、それ以外は deny する。skill-permissions.yaml 側の bare
# "Write" allow より前に評価される構造的ガードなので、config の記述ミスや
# 将来の変更（skill 側だけの緩和）ではバイパスできない。
#
# 対象外 (誤爆防止): SKILLS に plan_review が含まれないセッション。
case ",${SKILLS:-}," in
  *,plan_review,*)
    if { [ "$TOOL_NAME" = "Edit" ] || [ "$TOOL_NAME" = "Write" ] || [ "$TOOL_NAME" = "MultiEdit" ] || [ "$TOOL_NAME" = "NotebookEdit" ]; }; then
      _PR_GUARD_PATH="${FILE_PATH:-${NOTEBOOK_PATH:-}}"
      _PR_ALLOWED=0
      if [ -n "$_PR_GUARD_PATH" ]; then
        case "$_PR_GUARD_PATH" in
          /*) _PR_ABS="$_PR_GUARD_PATH" ;;
          *)  _PR_ABS="$(pwd)/$_PR_GUARD_PATH" ;;
        esac
        _PR_REPO_REAL="$(realpath -m "$_CREWVIA_REPO" 2>/dev/null || echo "$_CREWVIA_REPO")"
        # realpath -m: 存在チェックなし (Write は新規ファイル作成のケースがある)
        _PR_ABS_REAL="$(realpath -m "$_PR_ABS" 2>/dev/null || echo "$_PR_ABS")"
        case "$_PR_ABS_REAL" in
          "${_PR_REPO_REAL}"/queue/missions/*/plan_review.md)
            _PR_ALLOWED=1
            ;;
        esac
      fi
      if [ "$_PR_ALLOWED" -ne 1 ]; then
        echo "[pre-tool-use] 🚫 plan_review write scope violation: ${TOOL_NAME}(${_PR_GUARD_PATH:-unknown})" >&2
        emit_decision "deny" "plan_review スキルは queue/missions/<slug>/plan_review.md 以外への書き込みが禁止されています (mission.yaml や task ファイルを直接変更しないでください)。"
        exit 0
      fi
    fi
    ;;
esac

# --- Research scope guard: research スキルの Write 範囲と Bash の読み取り専用 allowlist
#     (mission 20261012-research-skill-write-scope-and-bash-guard / t001) ---
# 背景: research は yaml で Edit/Write/MultiEdit/git push を deny している (lint と add の
# 判定 = research は deliverable pr/file を作れない、はこの deny に依る。変えない)。
# しかしそのままでは調査メモすら残せず、Bash の書き込みを止めているのは auto mode の
# 分類器だけだった (TASKVIA_TOKEN が空だと下の Taskvia 分岐は native に委ねて exit する)。
# 判定は hooks/lib_research_guard.py の 1 か所 (fail closed)。この塊は native への委譲
# (下の Taskvia 無効分岐) より前に置く = TASKVIA_TOKEN の有無に関係なく効く。
#   - Write/Edit/MultiEdit/NotebookEdit: queue/missions/<自分の slug>/notes/<自分の tid>*.md
#     (と、skill-permissions.yaml の research_write_scope を設定したときだけ obsidian の新規ノート)
#     なら allow (yaml の deny より優先)、それ以外は deny。
#   - Bash: 解釈の要らない読み取り専用の形 (lib の SPECS 表) 以外は deny。通った形は下の通常の判定へ進む。
# 対象外: SKILLS (と task card の skills) に research を含まないセッション。
# card は env の TASK_ID の有無に関係なく assignment から引く (t005 / Codex P2: 上の _TASK_FILE は
# TASK_ID が空のときしか埋まらないので、それに頼ると TASK_ID 設定済みの research を見逃す)。
_RG_SKILLS=",${SKILLS:-},"
_RG_CARDS="${_TASK_FILE:-}"
case "${AGENT_NAME:-}" in
  ""|*/*|.*) ;;
  *)
    if [ -f "${_CREWVIA_REPO}/queue/assignments/${AGENT_NAME}" ]; then
      _RG_ASG="$(tr -d '\n' < "${_CREWVIA_REPO}/queue/assignments/${AGENT_NAME}" 2>/dev/null || true)"
      case "$_RG_ASG" in
        *:*) _RG_CARDS="${_RG_CARDS}
${_CREWVIA_REPO}/queue/missions/${_RG_ASG%%:*}/tasks/${_RG_ASG##*:}.md" ;;
      esac
    fi
    ;;
esac
while IFS= read -r _RG_CARD; do
  if [ -n "$_RG_CARD" ] && [ -f "$_RG_CARD" ]; then
    _RG_SKILLS="${_RG_SKILLS}$(grep '^skills:' "$_RG_CARD" 2>/dev/null | head -1 | sed 's/^skills:[[:space:]]*//' | tr -d '[]"' | tr -d ' ' || true),"
  fi
done <<< "$_RG_CARDS"
case "$_RG_SKILLS" in
  *,research,*)
    _RG_PY="${_CREWVIA_REPO}/hooks/lib_research_guard.py"
    if { [ "$TOOL_NAME" = "Edit" ] || [ "$TOOL_NAME" = "Write" ] || [ "$TOOL_NAME" = "MultiEdit" ] || [ "$TOOL_NAME" = "NotebookEdit" ]; }; then
      _RG_RESULT="$(python3 "$_RG_PY" write "$_CREWVIA_REPO" "$AGENT_NAME" "${FILE_PATH:-${NOTEBOOK_PATH:-}}" "$(pwd)" "${_CREWVIA_REPO}/config/skill-permissions.yaml" 2>/dev/null || echo '{"decision":"deny","reason":"research guard crashed"}')"
      _RG_DECISION="$(echo "$_RG_RESULT" | jq -r '.decision // "deny"' 2>/dev/null || echo deny)"
      _RG_REASON="$(echo "$_RG_RESULT" | jq -r '.reason // "research guard"' 2>/dev/null || echo "research guard")"
      if [ "$_RG_DECISION" = "allow" ]; then
        # 範囲例外が上書きしてよいのは research 自身の deny (Edit/Write/MultiEdit) だけ (Codex 4 巡目 P2 / t011)。
        # _global.deny と research 以外の skill の deny は、この allow で exit する前に評価する
        # (_global.deny は「何があっても上書きできない」絶対安全弁。下の通常の判定まで進まないのでここで見る)。
        # 評価は yaml が正本。lib_skill_perms の deny だけを採用し、none / allow は範囲例外の答えを変えない。
        # 読めない・落ちた場合は deny (fail closed)。
        _RG_OTHER_SKILLS="$(printf '%s' "$_RG_SKILLS" | tr ',' '\n' | grep -v -e '^$' -e '^research$' | sort -u | paste -sd, - || true)"
        _RG_PERM="$(python3 "${_CREWVIA_REPO}/hooks/lib_skill_perms.py" "${_CREWVIA_REPO}/config/skill-permissions.yaml" "$_RG_OTHER_SKILLS" "$TOOL_NAME" 2>/dev/null || echo '{"decision":"deny","source":"lib_skill_perms crashed"}')"
        # yaml が読めなかった (yaml_not_found / usage_error) 場合は none が返るが、_global / 他 skill の制限を
        # 見ていないので allow にしない (fail closed。t013 / Codex 5 巡目 P2)。
        _RG_PERM_DECISION="$(echo "$_RG_PERM" | jq -r '.decision // "deny"' 2>/dev/null || echo deny)"
        _RG_PERM_SOURCE="$(echo "$_RG_PERM" | jq -r '.source // "unknown"' 2>/dev/null || echo unknown)"
        case "$_RG_PERM_SOURCE" in
          yaml_not_found|usage_error|unknown) _RG_PERM_DECISION="deny"; _RG_PERM_SOURCE="skill-permissions.yaml を読めない (${_RG_PERM_SOURCE})" ;;
        esac
        if [ "$_RG_PERM_DECISION" = "deny" ]; then
          echo "[pre-tool-use] 🚫 research write scope overridden by deny: ${TOOL_NAME} (${_RG_PERM_SOURCE})" >&2
          emit_decision "deny" "Permission denied: ${_RG_PERM_SOURCE}"
          exit 0
        fi
        emit_decision "allow" "Research write scope: ${_RG_REASON}"
        exit 0
      fi
      echo "[pre-tool-use] 🚫 research write scope violation: ${TOOL_NAME}(${FILE_PATH:-${NOTEBOOK_PATH:-unknown}})" >&2
      emit_decision "deny" "$_RG_REASON"
      exit 0
    elif [ "$TOOL_NAME" = "Bash" ]; then
      _RG_RESULT="$(printf '%s' "$COMMAND" | python3 "$_RG_PY" bash --repo "$_CREWVIA_REPO" --agent "${AGENT_NAME:-}" --cwd "$(pwd)" 2>/dev/null || echo '{"decision":"deny","reason":"research guard crashed"}')"
      _RG_DECISION="$(echo "$_RG_RESULT" | jq -r '.decision // "deny"' 2>/dev/null || echo deny)"
      if [ "$_RG_DECISION" != "allow" ]; then
        _RG_REASON="$(echo "$_RG_RESULT" | jq -r '.reason // "research guard"' 2>/dev/null || echo "research guard")"
        echo "[pre-tool-use] 🚫 research bash blocked: $(echo "$COMMAND" | head -c 200)" >&2
        emit_decision "deny" "$_RG_REASON"
        exit 0
      fi
    fi
    ;;
esac

# --- Skill-based permission check ---
_SKILL_PERMS_YAML="${_CREWVIA_REPO}/config/skill-permissions.yaml"
_SKILL_PERMS_PY="${_CREWVIA_REPO}/hooks/lib_skill_perms.py"

# ツール署名を構築（_global.deny と skill チェック両方で使う）
if [ "$TOOL_NAME" = "Bash" ] && [ -n "$COMMAND" ]; then
  _TOOL_SIG="Bash(${COMMAND})"
else
  _TOOL_SIG="${TOOL_NAME}"
fi

# _global.deny は全チェックに先行する絶対安全弁（何があってもバイパスされない）
# 注意: CREWVIA_TASKVIA=disabled でも _global.deny は発動する（意図的な設計）
if [ -f "$_SKILL_PERMS_YAML" ] && [ -f "$_SKILL_PERMS_PY" ]; then
  # tool signature は stdin で渡す (argv は 128KB で E2BIG → deny なしに倒れる穴だった)。
  # 起動失敗は deny に倒す (絶対安全弁なので fail-closed)。
  _JERR="$(mktemp)"
  _GLOBAL_RC=0
  _GLOBAL_RESULT="$(python3 "$_SKILL_PERMS_PY" "$_SKILL_PERMS_YAML" "__global_only__" <<<"$_TOOL_SIG" 2>"$_JERR")" || _GLOBAL_RC=$?
  if [ "$_GLOBAL_RC" -ne 0 ]; then
    _GLOBAL_RESULT="$(jq -nc --arg s "判定の起動に失敗 (fail-closed): $(_judge_note "$_GLOBAL_RC" "$_JERR")" '{decision:"deny",source:$s}')"
  fi
  rm -f "$_JERR"
  _GLOBAL_DECISION="$(echo "$_GLOBAL_RESULT" | jq -r '.decision' 2>/dev/null)" || _GLOBAL_DECISION="deny"
  case "$_GLOBAL_DECISION" in deny|none|allow) ;; *)
    _GLOBAL_DECISION="deny"; _GLOBAL_RESULT='{"decision":"deny","source":"判定の起動に失敗 (出力不正・fail-closed)"}' ;;
  esac
  if [ "$_GLOBAL_DECISION" = "deny" ]; then
    _GLOBAL_SOURCE="$(echo "$_GLOBAL_RESULT" | jq -r '.source // "unknown"')"
    echo "[skill-perms] ❌ global denied: ${_TOOL_SIG} (${_GLOBAL_SOURCE})" >&2
    emit_decision "deny" "Global permission denied: ${_GLOBAL_SOURCE}"
    exit 0
  fi
fi

# Bash コマンドの安全性判定（_global.deny 通過後に評価）
if [ "$TOOL_NAME" = "Bash" ] && [ -n "$COMMAND" ]; then

  # 壊滅的コマンド — 承認不可・即拒否（コマンド先頭のみマッチ）
  _CATASTROPHIC_PREFIXES=(
    "rm -rf /"
    "rm -rf ~"
    "rm -rf ."
    "mkfs "
    "mkfs."
    "dd if="
    ":(){ :|:& };:"
  )
  for _cat in "${_CATASTROPHIC_PREFIXES[@]}"; do
    if [[ "$COMMAND" == ${_cat}* ]]; then
      echo "[pre-tool-use] 🚫 catastrophic command blocked: ${COMMAND}" >&2
      emit_decision "deny" "Catastrophic command blocked: ${_cat}"
      exit 0
    fi
  done

  _NEEDS_APPROVAL=false

  # 機密ファイルパターン — コマンド文字列に含まれていたら承認必須
  _SENSITIVE_PATTERNS=(.env .pem .key _rsa _ed25519 _dsa .secret credentials .ssh/ .aws/)
  for _pat in "${_SENSITIVE_PATTERNS[@]}"; do
    if [[ "$COMMAND" == *"$_pat"* ]]; then
      _NEEDS_APPROVAL=true
      break
    fi
  done

  # 破壊的 / 外部影響コマンド — prefix マッチで承認必須
  _DANGEROUS_COMMANDS=(
    "rm "
    "curl "
    "wget "
    "ssh "
    "scp "
    "rsync "
    "docker "
    "kubectl "
    "terraform "
    "sudo "
    "chmod "
    "chown "
    "npm publish"
  )
  for _dcmd in "${_DANGEROUS_COMMANDS[@]}"; do
    if [[ "$COMMAND" == ${_dcmd}* ]]; then
      _NEEDS_APPROVAL=true
      break
    fi
  done

  # compound command 内の危険パターン検出（Python 側 _GLOBAL_DENY_SUBSTRINGS と二重化）
  if [[ "$COMMAND" == *"&&"* || "$COMMAND" == *"||"* || "$COMMAND" == *";"* || "$COMMAND" == *"|"* ]]; then
    _CMD_STRIPPED=$(printf '%s' "$COMMAND" | sed "s/'[^']*'//g; s/\"[^\"]*\"//g")
    if grep -qE '\brm\s+-\S*r\S*f' <<<"$_CMD_STRIPPED"; then
      _NEEDS_APPROVAL=true
    fi
    if grep -qE '\bsudo\b' <<<"$_CMD_STRIPPED"; then
      _NEEDS_APPROVAL=true
    fi
    if grep -qE '\|\s*(ba)?sh\b' <<<"$_CMD_STRIPPED"; then
      _NEEDS_APPROVAL=true
    fi
  fi

  if ! $_NEEDS_APPROVAL; then
    # SKILLS 設定時は per-skill チェックへ進む（skill deny を評価するため）
    # SKILLS 未設定時は非破壊コマンドとして即許可
    if [ -z "${SKILLS:-}" ]; then
      emit_decision "allow" "Non-destructive command"
      exit 0
    fi
  fi
fi

# Per-skill チェック（SKILLS がある場合のみ）
# Note: Bash safety の後に配置。Non-Bash ツール (Edit/Write 等) と、
# Bash safety で _NEEDS_APPROVAL=true になったコマンドがここに到達する。
if [ -n "${SKILLS:-}" ] && [ -f "$_SKILL_PERMS_YAML" ] && [ -f "$_SKILL_PERMS_PY" ]; then
  # タスクファイルから skills を取得 (フォールバック: SKILLS env)
  _TASK_SKILLS="${SKILLS}"
  if [ -n "${_TASK_FILE:-}" ] && [ -f "${_TASK_FILE:-}" ]; then
    _TS="$(grep '^skills:' "$_TASK_FILE" 2>/dev/null | head -1 | sed 's/^skills:[[:space:]]*//' | tr -d '[]"' | tr ',' ' ' | xargs | tr ' ' ',' || true)"
    [ -n "$_TS" ] && _TASK_SKILLS="$_TS"
  fi

  # stdin で渡す。起動失敗は none (= 承認に回る/Taskvia 無効時は素通り) でなく deny に倒す
  # (urgent なら Taskvia の例外承認に回る既存の経路をそのまま使う)。
  _JERR="$(mktemp)"
  _PERM_RC=0
  _PERM_RESULT="$(python3 "$_SKILL_PERMS_PY" "$_SKILL_PERMS_YAML" "$_TASK_SKILLS" <<<"$_TOOL_SIG" 2>"$_JERR")" || _PERM_RC=$?
  if [ "$_PERM_RC" -ne 0 ]; then
    _PERM_RESULT="$(jq -nc --arg s "判定の起動に失敗 (fail-closed): $(_judge_note "$_PERM_RC" "$_JERR")" '{decision:"deny",source:$s}')"
  fi
  rm -f "$_JERR"
  _PERM_DECISION="$(echo "$_PERM_RESULT" | jq -r '.decision' 2>/dev/null)" || _PERM_DECISION="deny"
  case "$_PERM_DECISION" in deny|none|allow) ;; *)
    _PERM_DECISION="deny"; _PERM_RESULT='{"decision":"deny","source":"判定の起動に失敗 (出力不正・fail-closed)"}' ;;
  esac
  _PERM_SOURCE="$(echo "$_PERM_RESULT" | jq -r '.source // "unknown"')"

  case "$_PERM_DECISION" in
    allow)
      emit_decision "allow" "Skill permission: ${_PERM_SOURCE}"
      exit 0
      ;;
    deny)
      # urgent タスクなら Taskvia に例外リクエストとして転送
      if [ -n "${_TASK_FILE:-}" ] && grep -q '^priority:[[:space:]]*urgent' "$_TASK_FILE" 2>/dev/null; then
        echo "[skill-perms] ⚠️ deny but urgent task, forwarding to Taskvia: ${_TOOL_SIG}" >&2
        _SKILL_EXCEPTION=true
        # fall through to Taskvia
      else
        echo "[skill-perms] ❌ denied: ${_TOOL_SIG} (${_PERM_SOURCE})" >&2
        emit_decision "deny" "Skill permission denied: ${_PERM_SOURCE}"
        exit 0
      fi
      ;;
    # none → fall through to Taskvia
  esac
fi

# Taskvia 無効モード: CREWVIA_TASKVIA=disabled または トークン未設定なら承認なしで通過
# ただし skill-deny の urgent 例外は Taskvia なしでは承認できないため拒否する
if [ "${CREWVIA_TASKVIA:-}" = "disabled" ] || [ -z "$TASKVIA_TOKEN" ]; then
  if [ "$_SKILL_EXCEPTION" = "true" ]; then
    echo "[skill-perms] ❌ urgent exception denied: Taskvia unavailable for approval" >&2
    emit_decision "deny" "Skill deny (urgent): Taskvia unavailable for exception approval"
    exit 0
  fi
  # Taskvia 無効時は native permission にフォールバック（crash guard 抑制）
  _DECISION_EMITTED=true
  exit 0
fi

# 優先度判定: Bash / Write / Edit → high、その他 → medium
PRIORITY="medium"
case "$TOOL_NAME" in Bash|Write|Edit) PRIORITY="high" ;; esac

# config (共通 / local) が読めない → 承認の経路を決められない。承認を黙って通さず、既定の taskvia に倒さず拒否する
if [ "${_APPROVAL_CHANNEL_MODE:-}" = "config-unreadable" ]; then
  emit_decision "deny" "config/crewvia.yaml or crewvia.local.yaml is unreadable (config-unreadable); cannot choose the approval channel"
  exit 0
fi

AUTH_HEADER="Authorization: Bearer ${TASKVIA_TOKEN}"

# ntfy/both モードでは Taskvia に notify:true を渡し Taskvia 側で ntfy publish させる (α方針)
_NOTIFY_FLAG="false"
case "${_APPROVAL_CHANNEL_MODE:-taskvia}" in
  ntfy|both) _NOTIFY_FLAG="true" ;;
esac

# 承認リクエスト投入
PAYLOAD="$(jq -nc \
  --arg tool   "$TOOL_SUMMARY" \
  --arg agent  "$AGENT_NAME" \
  --arg title  "${TASK_TITLE:-Untitled}" \
  --arg tid    "${TASK_ID:-}" \
  --arg prio   "$PRIORITY" \
  --arg proj   "${CREWVIA_PROJECT:-crewvia}" \
  --argjson exc "${_SKILL_EXCEPTION}" \
  --argjson notify "${_NOTIFY_FLAG}" \
  '{tool: $tool, agent: $agent, task_title: $title, task_id: ($tid | if . == "" then null else . end), priority: $prio, project: $proj, exception: $exc, notify: $notify}' 2>/dev/null)" || {
  emit_decision "deny" "Taskvia payload construction failed"
  exit 0
}

RESPONSE="$(curl -sf --connect-timeout 5 --max-time 10 -X POST "${TASKVIA_URL}/api/request" \
  -H "Content-Type: application/json" \
  -H "$AUTH_HEADER" \
  -d "$PAYLOAD" 2>/dev/null)" || RESPONSE=""

CARD_ID="$(echo "$RESPONSE" | jq -r '.id' 2>/dev/null)" || CARD_ID=""

if [ -z "$CARD_ID" ] || [ "$CARD_ID" = "null" ]; then
  echo "[taskvia] リクエスト投入失敗。デフォルト拒否。" >&2
  emit_decision "deny" "Taskvia request submission failed"
  exit 0
fi

echo "[taskvia] 承認待ち: ${TOOL_SUMMARY} (id=${CARD_ID}, channel=${_APPROVAL_CHANNEL_MODE:-taskvia})" >&2

# ポーリング（1秒間隔・TIMEOUT秒）
for i in $(seq 1 "$TIMEOUT"); do
  sleep 1
  STATUS="$(curl -sf --connect-timeout 5 --max-time 10 "${TASKVIA_URL}/api/status/${CARD_ID}" \
    -H "$AUTH_HEADER" \
    | jq -r '.status' 2>/dev/null || echo "error")"

  case "$STATUS" in
    approved)
      echo "[taskvia] ✅ 承認済み: ${TOOL_SUMMARY}" >&2
      emit_decision "allow" "Taskvia approved (id=${CARD_ID})"
      exit 0
      ;;
    denied)
      echo "[taskvia] ❌ 拒否: ${TOOL_SUMMARY}" >&2
      emit_decision "deny" "Taskvia denied (id=${CARD_ID})"
      exit 0
      ;;
    not_found)
      echo "[taskvia] TTL切れ（拒否扱い）: ${TOOL_SUMMARY}" >&2
      emit_decision "deny" "Taskvia card not found / TTL expired (id=${CARD_ID})"
      exit 0
      ;;
  esac
done

echo "[approval] ⏱️ タイムアウト（${TIMEOUT}秒）: ${TOOL_SUMMARY} (channel=${_APPROVAL_CHANNEL_MODE:-taskvia})" >&2
emit_decision "deny" "Approval timed out after ${TIMEOUT}s (channel=${_APPROVAL_CHANNEL_MODE:-taskvia}, id=${CARD_ID})"
exit 0
