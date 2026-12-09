#!/usr/bin/env bash
set -euo pipefail

# kai-review.sh — codex exec ラッパー (Kai reviewer 専用)
# t006 (mission 20260909-safety-gate-hardening) で `codex exec review` サブコマンド
# から `codex exec --output-schema` (diff は自前取得して stdin で渡す) に移行した。
#
# Usage:
#   bash scripts/kai-review.sh --pr <PR#> --task <task_id>
#                              [--mission <slug>] [--model <model>] [--agent <name>]
#                              [--skip-pull] [--execution <ex-…>] [--dry-run]
#
# --execution : 報告 (done / needs-director) で名乗る試行の ID。--skip-pull のとき、省略すれば**起動時に 1 回だけ**
#               card の current_execution_id (active な試行・card の worker が自分のときだけ) を読んで固定する。
#               報告の時点では読み直さない (試行が替わっていれば plan.sh が照合で拒否する)。
#               読めなければ名乗りなし + 警告 1 行。
#               **渡されたのに値が空** (未設定の変数の展開など) は「省略」ではなく exit 1 (card を読まず・何も報告しない)。
#
# --skip-pull vs --dry-run (F6, PR#180):
#   --skip-pull : plan.sh pull だけを飛ばす（task は既に in_progress 前提）。
#                 終盤の plan.sh done / needs-director は通常通り実行され、
#                 実タスクの status が書き換わる。「再実行」用。
#   --dry-run   : plan.sh への書き込み (pull / done / needs-director) を
#                 一切行わない。--skip-pull も暗黙で有効になる。判定結果
#                 (done 相当 / needs-director 相当 + サマリ) を stdout に
#                 人が読める形で表示するだけ。実 PR に対する動作確認・
#                 smoke test 用途（実タスクの status を壊さない）。
#
# 処理フロー (t006, mission 20260909-safety-gate-hardening で `codex exec review`
# サブコマンドから `codex exec` 本体 + `--output-schema` へ移行。旧フローは
# git blame 参照):
#   1. 引数パース (--pr, --task, --mission, --model, --agent, --skip-pull, --dry-run)
#   2. heartbeat 更新 (dispatcher.publish_agents が Kai-codex を認識するため)
#   3. plan.sh pull --task <task> --agent <agent> --skills codex-review
#      → task.status: pending → in_progress + Taskvia PATCH + assignment file
#      (--skip-pull / --dry-run 時はスキップ)
#   4. gh pr view <PR#> --json headRefName で head branch 取得 (存在確認・ログ用)
#   5. refs/pull/<PR#>/head を origin から一意な local ref に fetch し (F-2, PR#180 —
#      fork PR や削除済み branch でも動く)、そこから専用 git worktree (mktemp -d) を
#      --detach で作成する。主 working tree ($CREWVIA_REPO_ROOT) の
#      HEAD は一切動かさない (F1/F1b, PR#180)
#   6. (t006) `origin/main` を一意な local ref へ都度 fetch し (local main の
#      陳腐化を避ける。実機で 2 commit 差の乖離を観測済み)、`git diff
#      <fetched-main>...HEAD` で diff を自前取得する。`codex exec review
#      --base <BRANCH>` はカスタム [PROMPT] と同時指定できない (実機確認済み、
#      t001 Result 参照) ため、clean review でも必ず構造化シグナルを出させる
#      手段が review サブコマンドには無かった。diff が空 / 異常に巨大
#      (context 切り詰めリスク) な場合は codex を呼ばず無条件で needs-director
#      に倒す (受け入れ基準(i), t006 Description 参照 — 空配列は「clean」と
#      「レビューできていない」を区別しないため)。
#   7. 取得した diff を stdin で `codex exec -C <review-worktree>
#      --output-schema <schema> -o <mktemp output file> "<review prompt>"` に渡す。
#      `--output-schema` で最終応答を `{"findings":[...]}`  形式の JSON に強制する
#      ことで、「clean review 相当」は信頼できる空配列として、finding ありは
#      構造化データとして返る (詳細: config/kai-review-findings.schema.json)。
#   8. 出力ファイルを読み込み findings を判定。JSON 経路 (`.findings` が
#      ちょうど 1 つの JSON ドキュメントとして得られ、かつ配列である場合) が
#      唯一の auto-done 経路 (t011: `[P0]`-`[P3]` タグ判定の fallback は
#      廃止済み — 「引用かどうか」を行単位で判別しようとする設計自体が
#      再発可能な穴だったため。詳細は「findings 判定」セクション参照)。
#      JSON findings 配列が得られない場合 (HAD_SIGNAL=0) は、内容に関わらず
#      無条件で needs-director 側に倒す (fail-closed, R-1,
#      mission 20260909-safety-gate-hardening)。JSON が複数ドキュメント
#      (JSONL 等、スキーマ違反) の場合も同様に fail-closed に倒す
#      (F-B, t006 — 詳細は「findings 判定」セクション参照)
#   9. findings なし / all-low(P3) → plan.sh done
#      修正必要 (P0/P1/P2 or 構造化シグナル無し) → plan.sh needs-director
#      (plan.sh done は Taskvia sync + registry.workers.yaml の task_count 自動 bump)
#      --dry-run 時はどちらも実行せず、判定結果を表示するのみ
#  10. レビュー用 worktree・fetch した一時 ref・出力/stderr の一時ファイルは
#      trap で必ず後始末する

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# --- 定数 ---
DEFAULT_MODEL=""  # 空 = codex CLI のデフォルトモデルに任せる (--model 未指定)
DEFAULT_AGENT="Kai-codex"  # registry/workers.yaml に登録済みの Codex 用 worker 名

# --- カラー出力 ---
_info()  { echo "[kai-review] $*"; }
_warn()  { echo "[kai-review] WARNING: $*" >&2; }
_error() { echo "[kai-review] ERROR: $*" >&2; }

# --- 引数パース ---
PR_NUM=""
TASK_ID=""
MISSION_SLUG=""
MODEL="$DEFAULT_MODEL"
AGENT="$DEFAULT_AGENT"
SKIP_PULL=0  # デバッグ用: plan.sh pull を skip する (task が既に in_progress の場合の再実行時など)
EXPLICIT_EXECUTION_ID=""  # --execution: --skip-pull の再実行で名乗る試行 (省略時は card から読む)
EXECUTION_FLAG_GIVEN=0    # --execution が**渡されたか** (値が空でも 1)。空は「省略」ではなく拒否 (plan.sh の --execution "" と揃える)
DRY_RUN=0    # F6: plan.sh への書き込み (pull/done/needs-director) を一切行わない smoke-test モード

while [[ $# -gt 0 ]]; do
  case "$1" in
    # 値の取る option は、値が無い・次のオプション (`-` 始まり) のときに次の語を値として食わない
    # (`--task --mission x` で TASK=--mission にならない)。使い方の誤りとして exit 1 (副作用の前。--execution と同じ)
    --pr|--task|--mission|--model|--agent)
      if [[ $# -lt 2 || "$2" == -* ]]; then
        _error "$1 には値が要ります (値が無い、または次のオプション ${2:-} が続いています)"
        exit 1
      fi
      case "$1" in
        --pr)      PR_NUM="$2" ;;
        --task)    TASK_ID="$2" ;;
        --mission) MISSION_SLUG="$2" ;;
        --model)   MODEL="$2" ;;
        --agent)   AGENT="$2" ;;
      esac
      shift 2 ;;
    --skip-pull)  SKIP_PULL=1;       shift 1 ;;
    # 値が無い・次のオプション (`-` 始まり) のときは値を食わない (`--execution --dry-run` で --dry-run を失わない)。
    # 空のまま下の検査が拒否する
    --execution)
      EXECUTION_FLAG_GIVEN=1
      if [[ $# -ge 2 && "$2" != -* ]]; then EXPLICIT_EXECUTION_ID="$2"; shift 2
      else EXPLICIT_EXECUTION_ID=""; shift 1; fi ;;
    --dry-run)    DRY_RUN=1;         shift 1 ;;
    -h|--help)
      sed -n '3,43p' "$0" | sed 's/^# //'
      exit 0
      ;;
    *)
      _error "Unknown option: $1"
      exit 1
      ;;
  esac
done

# --execution は渡されたのに空・欠落 (未設定の変数の展開、次のオプションが続く)・ID の形でないなら、card の試行を採用せず
# **何も読まず・pull せず**拒否する (副作用の前)。ID の形は lib_execution の定義 (EXECUTION_ID_RE) を使う (コピーしない)
if [[ $EXECUTION_FLAG_GIVEN -eq 1 ]]; then
  if [[ -z "$EXPLICIT_EXECUTION_ID" ]]; then
    _error "--execution の値が空です (省略するか、ex-… を渡してください)"
    exit 1
  fi
  if ! python3 - "$SCRIPT_DIR" "$EXPLICIT_EXECUTION_ID" <<'PYEOF'
import sys
sys.path.insert(0, sys.argv[1])
from lib_execution import EXECUTION_ID_RE
sys.exit(0 if EXECUTION_ID_RE.fullmatch(sys.argv[2]) else 1)
PYEOF
  then
    _error "--execution の値が ex-<32 桁の 16 進> の形ではありません"
    exit 1
  fi
fi

# --- 必須引数チェック ---
if [[ -z "$PR_NUM" || -z "$TASK_ID" ]]; then
  _error "--pr <PR#> and --task <task_id> are required"
  echo "Usage: bash scripts/kai-review.sh --pr <PR#> --task <task_id> [--mission <slug>] [--model <model>] [--agent <name>] [--skip-pull] [--dry-run]" >&2
  exit 1
fi

# AGENT_NAME を export しておくと plan.sh done が assignment file を掃除できる
export AGENT_NAME="$AGENT"
# 名乗りは**この実行の pull の JSON から**だけ取る (EXEC_ARGS)。親 shell から継いだ別 task の ID を名乗って
# 自分の done / needs-director が EXECUTION_NOT_CURRENT で拒否されないよう、env の名乗りは捨てる (execution.md §5.2)。
unset CREWVIA_EXECUTION_ID

_info "Starting review: PR#${PR_NUM} task=${TASK_ID} agent=${AGENT} model=${MODEL}"

# --- plan.sh パス解決 ---
PLAN_SH="${CREWVIA_REPO_ROOT:-$REPO_ROOT}/scripts/plan.sh"
if [[ ! -f "$PLAN_SH" ]]; then
  _error "plan.sh not found: $PLAN_SH"
  exit 1
fi

# --- 実効 mission の解決 (t026 / PR #214 Kai 3 巡目 P2) ---
# `--mission` は省略できる (plan.sh が解決する) が、この後の処理には mission 名が要る:
# サイズ超過の拒否記録は `<mission>__<task>.json` として書かれ、dispatcher は同じ名前で探す。
# 省略のまま `MISSION_SLUG` が空だと記録が書かれず、task が pending に戻されたとき
# dispatcher が同じ拒否済みレビューをもう一度 spawn する (#11 のループ)。
# **pull の前に 1 度だけ解決して保持し**、以降の plan.sh 呼び出し (pull / needs-director /
# done) と拒否記録のすべてに同じ値を渡す。解決は plan.sh 自身に聞く (`resolve-mission`):
# 探索順 (default_mission 優先) は `pull` と同じ定義を共有しており、ここで別々に
# 解決して食い違う形にしない。--mission が明示されていれば、そのまま使う (従来どおり)。
if [[ -z "$MISSION_SLUG" ]]; then
  if RESOLVED_MISSION="$("$PLAN_SH" resolve-mission "$TASK_ID" 2>/dev/null)" \
     && [[ -n "$RESOLVED_MISSION" ]]; then
    MISSION_SLUG="$RESOLVED_MISSION"
    _info "Resolved mission for ${TASK_ID}: ${MISSION_SLUG}"
  elif [[ $DRY_RUN -eq 1 ]]; then
    # dry-run は plan.sh の状態に依存しない smoke test のまま。書き込みは元々しない。
    _warn "could not resolve the mission of ${TASK_ID} (dry-run continues without it)"
  else
    _error "could not resolve the mission of task ${TASK_ID} — pass --mission <slug>"
    exit 1
  fi
fi

# --- failure path 共通ヘルパー (F4, PR#180) ---
# 全ての needs-director 呼び出しをここに統一し、--mission 漏れを防ぐ。
# call_needs_director: needs-director を呼ぶだけ（exit しない）。findings 判定後の
#   「review は完走したが修正が必要」パスで使う。--dry-run 時は plan.sh を呼ばず、
#   何を呼ぶはずだったかを stdout に表示するだけにする (F6, PR#180)。
# fail_needs_director: エラーログ + needs-director + exit 1。スクリプト自体が
#   完走できなかった failure path 用。
# EXEC_ARGS: pull の JSON から取った今の試行の名乗り (`--execution <id>`)。pull しない経路 (--skip-pull・dry-run) と、JSON に
# execution_id が無い plan.sh (E2 より前) では空 = 名乗らない (試行なしの card は名乗りなしで通る。実行中の試行には E5 PR-2 から
# EXECUTION_REQUIRED で拒否される。execution.md §5.2 / §5.4 / §20.3)。
EXEC_ARGS=()

call_needs_director() {
  if [[ $DRY_RUN -eq 1 ]]; then
    # P3 fix (PR#180 Seo review): 実呼び出し (下の行) には `--` 区切りが無いため、
    # ここでも付けない。付けたままだと dry-run ログを見て手で再現しようとした際に
    # 実際のコマンドと食い違う。
    _info "[DRY-RUN] would call: plan.sh needs-director ${TASK_ID} ${MISSION_SLUG:+--mission ${MISSION_SLUG} }${1}"
    return 0
  fi
  "$PLAN_SH" needs-director "$TASK_ID" ${MISSION_SLUG:+--mission "$MISSION_SLUG"} ${EXEC_ARGS[@]+"${EXEC_ARGS[@]}"} "$1" \
    || { _rc=$?; report_refused_hint needs-director "$_rc"; exit "$_rc"; }
}

# call_needs_director_file: 理由が長い (findings の全文を残す) 経路。plan.sh needs-director は位置引数の理由と
#   --result-file を同時に取らないので、ファイルの先頭行に 1 行の要約を置き、ファイルだけを渡す。
call_needs_director_file() {
  if [[ $DRY_RUN -eq 1 ]]; then
    _info "[DRY-RUN] would call: plan.sh needs-director ${TASK_ID} ${MISSION_SLUG:+--mission ${MISSION_SLUG} }--result-file <file>"
    return 0
  fi
  "$PLAN_SH" needs-director "$TASK_ID" ${MISSION_SLUG:+--mission "$MISSION_SLUG"} ${EXEC_ARGS[@]+"${EXEC_ARGS[@]}"} --result-file "$1" \
    || { _rc=$?; report_refused_hint needs-director "$_rc"; exit "$_rc"; }
}

fail_needs_director() {
  _error "$1"
  call_needs_director "$1"
  exit 1
}

# read_card_execution_id: card の今の試行の ID を**1 回だけ**読んで標準出力に出す (読めなければ空)。active
# (reserved / running) で、card の worker が自分のときだけ。--skip-pull の名乗りと、pull の JSON が読めなかったときの
# 名乗り (E5 PR-2: 名乗りなしの done / needs-director は EXECUTION_REQUIRED で拒否されるので、読めるなら読む) が使う。
read_card_execution_id() {
  python3 - "${CREWVIA_QUEUE:-${CREWVIA_REPO_ROOT:-$REPO_ROOT}/queue}" "$MISSION_SLUG" "$TASK_ID" "$SCRIPT_DIR" "$AGENT" 2>/dev/null <<'PYEOF' || true
import glob, os, re, sys
queue, slug, tid, scripts, agent = sys.argv[1:6]
sys.path.insert(0, scripts)
import lib_task_cards as cards
pattern = os.path.join(queue, 'missions', slug or '*', 'tasks', tid + '.md')
paths = glob.glob(pattern)
if len(paths) != 1:
    sys.exit(0)
meta, _body = cards.read_task_card(paths[0], tid)
if cards.is_unreadable(meta) or not isinstance(meta, dict):
    sys.exit(0)
# card の持ち主が別の Worker なら、その試行は自分のものではない (置き換えの試行を名乗らない)
holder = meta.get('worker')
if isinstance(holder, str) and holder and holder != agent:
    sys.exit(0)
xid = meta.get('current_execution_id')
if isinstance(xid, str) and re.fullmatch(r'ex-[0-9a-f]{32}', xid) and meta.get('execution_status') in ('reserved', 'running'):
    print(xid)
PYEOF
}

# report_refused_hint: done / needs-director が拒否された (exit 3 = 名乗りの照合の拒否) ときの後始末の案内。
# 拒否は何も書かないが、task の今の状態は error_code ごとに違う (別の試行が既に進行中 / 既に終わっている、など) ので、
# in_progress と断定せず、reset も勧めない。まず status で確かめてから Director が回復の要否を判断する。Result の全文は消さずに残す。
report_refused_hint() {
  _error "plan.sh ${1} が拒否されました (exit ${2})。task ${TASK_ID} の今の状態を"\
" \`plan.sh status${MISSION_SLUG:+ --mission ${MISSION_SLUG}}\` で確かめてから、回復が要るかを判断してください"\
" (別の試行が進行中・既に終わっている場合があります)"
  if [[ -n "$RESULT_FILE" && -f "$RESULT_FILE" ]]; then
    _error "review の Result の全文は ${RESULT_FILE} に残しました"
    RESULT_FILE=""      # cleanup で消さない
  fi
}

# --- 一時リソースの後始末 (F1b/F2/F3, PR#180) ---
# レビュー用 worktree・fetch した一時 local ref・出力/stderr の一時ファイルは、
# 成功・失敗どちらの経路でも必ず削除する。ここで空文字初期化しておき、set -u 下でも
# cleanup が安全に参照できるようにする。
REVIEW_WT=""
OUTPUT_FILE=""
STDERR_FILE=""
AGY_DIFF_DIR=""          # agy に読ませる diff を置く一時 dir (worktree の外。argv に diff を載せない)
AGY_OUT_FILE=""
AGY_ERR_FILE=""
CURSOR_DIFF_DIR=""       # cursor-agent に読ませる diff の一時 dir (agy と同じく worktree の外)
CURSOR_OUT_FILE=""
CURSOR_ERR_FILE=""
CURSOR_WT=""             # cursor-agent 専用の使い捨て worktree (REVIEW_WT は codex / agy が読むので cursor に触らせない)
CLAUDE_DIFF_DIR=""       # claude -p に読ませる diff の一時 dir (agy と同じく worktree の外・argv に載せない)
CLAUDE_OUT_FILE=""
CLAUDE_ERR_FILE=""
RESULT_FILE=""           # card に全文を残す Result / 理由のファイル (plan.sh が読んだ後に消す)
FETCH_LOCAL_REF=""
BASE_FETCH_LOCAL_REF=""  # t006: origin/main を都度 fetch する一時 ref (下記参照)

# --- worktree add / remove の repo 単位ロック (t002 / F3, t001 で git-helpers.sh と共有に) ---
# 定義は scripts/lib_worktree_lock.sh の crewvia_wt_git 1 か所 (Worker の plan.sh pull = git-helpers.sh も同じロックを通す)。
# fetch / update-ref -d / worktree add・remove はすべて crewvia_wt_git 経由で呼ぶ。
# shellcheck source=lib_worktree_lock.sh
source "${SCRIPT_DIR}/lib_worktree_lock.sh" || { echo "kai-review.sh: scripts/lib_worktree_lock.sh を読めません" >&2; exit 1; }

cursor_drop_wt() {
  if [[ -n "$CURSOR_WT" && -d "$CURSOR_WT" ]]; then
    crewvia_wt_git "${WORK_DIR:-$REPO_ROOT}" worktree remove --force "$CURSOR_WT" 2>/dev/null || rm -rf "$CURSOR_WT"
  fi
  CURSOR_WT=""
}

cleanup() {
  if [[ -n "$OUTPUT_FILE" ]]; then
    rm -f "$OUTPUT_FILE"
  fi
  if [[ -n "$STDERR_FILE" ]]; then
    rm -f "$STDERR_FILE"
  fi
  if [[ -n "$RESULT_FILE" ]]; then
    rm -f "$RESULT_FILE"
  fi
  [[ -n "$AGY_OUT_FILE" ]] && rm -f "$AGY_OUT_FILE"
  [[ -n "$AGY_ERR_FILE" ]] && rm -f "$AGY_ERR_FILE"
  [[ -n "$AGY_DIFF_DIR" ]] && rm -rf "$AGY_DIFF_DIR"
  [[ -n "$CURSOR_OUT_FILE" ]] && rm -f "$CURSOR_OUT_FILE"
  [[ -n "$CURSOR_ERR_FILE" ]] && rm -f "$CURSOR_ERR_FILE"
  [[ -n "$CURSOR_DIFF_DIR" ]] && rm -rf "$CURSOR_DIFF_DIR"
  [[ -n "$CLAUDE_OUT_FILE" ]] && rm -f "$CLAUDE_OUT_FILE"
  [[ -n "$CLAUDE_ERR_FILE" ]] && rm -f "$CLAUDE_ERR_FILE"
  [[ -n "$CLAUDE_DIFF_DIR" ]] && rm -rf "$CLAUDE_DIFF_DIR"
  cursor_drop_wt
  if [[ -n "$REVIEW_WT" && -d "$REVIEW_WT" ]]; then
    crewvia_wt_git "${WORK_DIR:-$REPO_ROOT}" worktree remove --force "$REVIEW_WT" 2>/dev/null \
      || rm -rf "$REVIEW_WT"
  fi
  if [[ -n "$FETCH_LOCAL_REF" ]]; then
    crewvia_wt_git "${WORK_DIR:-$REPO_ROOT}" update-ref -d "$FETCH_LOCAL_REF" 2>/dev/null || true
  fi
  if [[ -n "$BASE_FETCH_LOCAL_REF" ]]; then
    crewvia_wt_git "${WORK_DIR:-$REPO_ROOT}" update-ref -d "$BASE_FETCH_LOCAL_REF" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# --- heartbeat 更新 (Phase 2) ---
# dispatcher.publish_agents は registry/heartbeats/<agent> の mtime を見て
# Taskvia に agent presence を送る。ここで touch しないと Kai-codex が
# カンバンに表示されない。alive 判定閾値は AGENT_PRESENCE_TTL=600s。
HEARTBEATS_DIR="${CREWVIA_REPO_ROOT:-$REPO_ROOT}/registry/heartbeats"
mkdir -p "$HEARTBEATS_DIR"
touch "$HEARTBEATS_DIR/$AGENT"

# --- plan.sh pull で task を in_progress に遷移させる (Phase 2) ---
# これにより:
#   - task.status: pending → in_progress
#   - task.worker: null → $AGENT (plan.sh done の bump_task_count が発火する条件)
#   - queue/assignments/$AGENT: dispatcher に「in-flight」を伝える
#   - Taskvia PATCH (taskvia_sync_pull) が発火
#
# 既に in_progress の task を dispatcher が誤って再 spawn した場合、
# plan.sh pull は「already in_progress」で exit 1 する。今回の実行は abort する。
# 手動で再実行するときは --skip-pull を指定する。
# --dry-run は plan.sh への書き込みを一切行わないため、pull も暗黙でスキップする
# (F6, PR#180) — 実 PR に対する smoke test で実タスクの status を書き換えないため。
if [[ $SKIP_PULL -eq 0 && $DRY_RUN -eq 0 ]]; then
  _info "Pulling task ${TASK_ID} as ${AGENT}..."
  PULL_ARGS=(pull --task "$TASK_ID" --agent "$AGENT" --skills codex-review)
  if [[ -n "$MISSION_SLUG" ]]; then
    PULL_ARGS+=(--mission "$MISSION_SLUG")
  fi
  # plan.sh pull は結果を stdout に JSON で吐く。**捨てない**: `execution_id` を取り出して done / needs-director に
  # `--execution` で渡す (今の試行を名乗る。違う試行なら plan.sh が拒否する。execution.md §5.4)。JSON が読めない・欄が
  # 無い (E2 より前の plan.sh) ときは名乗れないので止まる (下)。失敗時は stderr が見える方が良いので tee はしない。
  # (task がまだ in_progress に遷移できていない = needs-director を打っても plan.sh 側で
  #  弾かれる可能性が高いため、ここは元のまま plain exit とする)
  if ! PULL_JSON="$("$PLAN_SH" "${PULL_ARGS[@]}")"; then
    _error "plan.sh pull failed for task ${TASK_ID} — aborting review"
    exit 1
  fi
  PULL_EXECUTION_ID="$(printf '%s' "$PULL_JSON" | python3 -c 'import json,sys
try:
    v = json.load(sys.stdin).get("execution_id")
except Exception:
    v = None
print(v if isinstance(v, str) else "")' 2>/dev/null || true)"
  if [[ -z "$PULL_EXECUTION_ID" ]]; then
    # 自分の pull の JSON から ID を読めなかった。**card から取り直さない** (execution.md §20.7 / §20.10 の Codex P1):
    # pull のロックを放した後に Director が reset → 別の Kai-codex が再 pull すると、worker 名は同じなので card の
    # current_execution_id は置き換えの試行の ID になり、それを名乗ると古いこのプロセスが置き換えの試行を done / fail
    # できてしまう。codex も起動せず、done / needs-director も打たずに止まる (固定の文言。pull の JSON の中身は出さない)。
    # card は in_progress のまま残り、Director が status を見て代理で報告するか `update --status pending --reset` で開ける。
    _error "plan.sh pull の出力から execution_id を読めませんでした — task ${TASK_ID} は何も報告せずに止まります。in_progress のまま残るので Director が回復してください"
    exit 1
  fi
  EXEC_ARGS=(--execution "$PULL_EXECUTION_ID")
elif [[ $DRY_RUN -eq 1 ]]; then
  _info "DRY_RUN=1: skipping plan.sh pull (no writes to plan.sh in dry-run mode)"
else
  _info "SKIP_PULL=1: skipping plan.sh pull (assumes task is already in_progress with worker=${AGENT})"
  # pull しないので JSON が無い。名乗りは --execution (優先) か、**起動時にこの 1 回だけ**読む card の今の試行
  # (active で、card の worker が自分のときだけ)。読んだ値は SKIP_EXECUTION_ID / EXEC_ARGS に固定し、報告の時点で
  # card を読み直さない。報告の時点で試行が替わっていたら、固定した ID を plan.sh が照合して exit 3 で拒否する
  # (置き換えの試行を名乗って通ることは無い。execution.md §20.4 の P1)。
  SKIP_EXECUTION_ID="$EXPLICIT_EXECUTION_ID"
  if [[ $EXECUTION_FLAG_GIVEN -eq 0 ]]; then
    SKIP_EXECUTION_ID="$(read_card_execution_id)"
  fi
  if [[ -n "$SKIP_EXECUTION_ID" ]]; then
    EXEC_ARGS=(--execution "$SKIP_EXECUTION_ID")
  else
    _warn "--skip-pull: 今の試行の execution_id を読めませんでした — done / needs-director を名乗りなしで報告します (task ${TASK_ID})"
  fi
fi

# --- card の target_dir / pr_repo (他 repo の PR の review。knowledge/git-policy.md §17.5) ---
# review の対象 repo は crewvia 本体とは限らない: card に target_dir があれば、PR の fetch・一時 worktree・diff の base は
# **その repo** のもの (旧実装は常に crewvia 側の repo を見ていて、target の PR には repo も base も合わなかった)。
# pr_repo (owner/name) があれば gh は --repo で、無ければ target_dir を cwd にして gh を呼ぶ。読めなければ従来どおり
# crewvia 本体 (card が無い単体試験・--dry-run を壊さない)。
read_card_target() {
  python3 - "${CREWVIA_QUEUE:-${CREWVIA_REPO_ROOT:-$REPO_ROOT}/queue}" "$MISSION_SLUG" "$TASK_ID" "$SCRIPT_DIR" 2>/dev/null <<'PYEOF' || true
import glob, os, sys
queue, slug, tid, scripts = sys.argv[1:5]
sys.path.insert(0, scripts)
import lib_task_cards as cards
paths = glob.glob(os.path.join(queue, 'missions', slug or '*', 'tasks', tid + '.md'))
if len(paths) != 1:
    sys.exit(0)
meta, _body = cards.read_task_card(paths[0], tid)
if cards.is_unreadable(meta) or not isinstance(meta, dict):
    sys.exit(0)
def one_line(v):
    return v if isinstance(v, str) and '\n' not in v and '\r' not in v else ''
print(one_line(meta.get('target_dir')))
print(one_line(meta.get('pr_repo')))
PYEOF
}
CARD_TARGET_DIR=""
CARD_PR_REPO=""
{ IFS= read -r CARD_TARGET_DIR; IFS= read -r CARD_PR_REPO; } < <(read_card_target) || true
if [[ -n "$CARD_TARGET_DIR" && ( "$CARD_TARGET_DIR" != /* || ! -d "$CARD_TARGET_DIR" ) ]]; then
  fail_needs_director "NEEDS FIX: card の target_dir が存在する絶対パスの dir ではありません: ${CARD_TARGET_DIR@Q}"
fi
# gh を対象 repo に向ける (pr_repo があれば --repo。無ければ target_dir を cwd に)
gh_for_pr() {
  if [[ -n "$CARD_PR_REPO" ]]; then
    gh "$@" --repo "$CARD_PR_REPO"
  elif [[ -n "$CARD_TARGET_DIR" ]]; then
    (cd "$CARD_TARGET_DIR" && gh "$@")
  else
    gh "$@"
  fi
}

# --- gh コマンド確認 ---
if ! command -v gh &>/dev/null; then
  fail_needs_director "NEEDS FIX: gh command not found on this machine"
fi

# --- codex コマンド確認は engine の解決の後 (codex / both のときだけ要求する。下記) ---

# --- PR の head branch 取得 ---
_info "Fetching PR#${PR_NUM} head branch..."
HEAD_BRANCH=$(gh_for_pr pr view "$PR_NUM" --json headRefName --jq '.headRefName' 2>&1) || {
  fail_needs_director "NEEDS FIX: gh pr view #${PR_NUM} failed — ${HEAD_BRANCH}"
}

if [[ -z "$HEAD_BRANCH" ]]; then
  fail_needs_director "NEEDS FIX: headRefName empty for PR#${PR_NUM}"
fi

_info "PR#${PR_NUM} head branch: ${HEAD_BRANCH}"

# --- 主 working tree (worktree 非依存の実体) ---
# git fetch はここで実行するが、checkout はしない。主 WT の HEAD は一切動かさない
# (F1b, PR#180) — review は専用の使い捨て worktree で行う。
WORK_DIR="${CARD_TARGET_DIR:-${CREWVIA_REPO_ROOT:-$REPO_ROOT}}"
_info "Repo root (unaffected by review): ${WORK_DIR}"

# --- PR の head commit を fetch (F-2, PR#180) ---
# 旧実装は `git fetch origin "$HEAD_BRANCH"` + `origin/<branch>` を参照していたが、
# これは headRefName が origin 上に生きているブランチであることが前提になる。
# fork からの PR や、マージ後に削除済みの branch (実機再現: PR#179) では
# `fatal: couldn't find remote ref ...` で必ず失敗する。
# GitHub は PR がある限り `refs/pull/<PR#>/head` を必ず公開しているため、
# こちらを直接 fetch する方式に変更する (fork PR・削除済み branch 双方で動く)。
# fetch 先は $WORK_DIR (主リポジトリ) 内の一意な local ref に固定する:
#   - FETCH_HEAD は $WORK_DIR 単位で共有される 1 ファイルなので、他プロセスが
#     同時に fetch すると上書きされ得る (F1 で origin/<branch> に変更した際と同じ理由)。
#   - PR番号を含む固定名だと同一 PR の同時 review で衝突し得るため $$ (PID) で一意化する。
FETCH_LOCAL_REF="refs/kai-review-fetch/pr-${PR_NUM}-$$"
_info "Fetching refs/pull/${PR_NUM}/head → ${FETCH_LOCAL_REF} ..."
if ! crewvia_wt_git "$WORK_DIR" fetch --force origin "refs/pull/${PR_NUM}/head:${FETCH_LOCAL_REF}" 2>&1; then
  fail_needs_director "NEEDS FIX: git fetch origin refs/pull/${PR_NUM}/head failed for PR#${PR_NUM}"
fi

# --- 専用 review worktree を作成 (F1/F1b, PR#180) ---
REVIEW_WT="$(mktemp -d "${TMPDIR:-/tmp}/kai-review-wt.XXXXXX")"
_info "Creating isolated review worktree at ${REVIEW_WT} (detached at ${FETCH_LOCAL_REF})..."
if ! crewvia_wt_git "$WORK_DIR" worktree add --detach "$REVIEW_WT" "$FETCH_LOCAL_REF" 2>&1; then
  fail_needs_director "NEEDS FIX: git worktree add failed for PR#${PR_NUM} (${FETCH_LOCAL_REF})"
fi

# --- 承認 head を控える (knowledge/review.md 手順①。diff を読む前に控える) ---
# approved_head に書く sha はこの時点の値。done を呼ぶ直前にもう一度取り直して
# 一致を確かめる (下の「承認 head の再確認」)。
HEAD_BEFORE="$(git -C "$WORK_DIR" rev-parse --verify "$FETCH_LOCAL_REF" 2>&1)" || {
  fail_needs_director "NEEDS FIX: git rev-parse ${FETCH_LOCAL_REF} failed for PR#${PR_NUM} — ${HEAD_BEFORE}"
}
if [[ ! "$HEAD_BEFORE" =~ ^[0-9a-f]{40}$ ]]; then
  fail_needs_director "NEEDS FIX: unexpected head sha for PR#${PR_NUM}: ${HEAD_BEFORE}"
fi
_info "PR#${PR_NUM} head before review: ${HEAD_BEFORE}"

# --- diff base の取得 (t006) ---
# 旧実装 (`codex exec review --base main`) はローカルの `main` ブランチを直接
# 参照していた。実機確認 (t006, 2026-09-09): 本番の主リポジトリで local main
# (348fa96) が origin/main (06fb70d, 2 commit 差) より古いまま放置されている
# ケースを実際に観測した — Director が review/自動化を頻繁に回す一方で
# 明示的な `git pull` は都度行われないため、local main が容易に陳腐化する。
# diff の base が古いと「レビュー対象外の差分まで含む」または「本来レビュー
# すべき差分の一部を merge-base 計算で除外する」方向に誤る可能性があり、
# 受け入れ基準(i) (診断できない不完全な diff は信用しない) の趣旨に反する。
# そのため origin から都度 `main` を一意な local ref へ fetch し、必ず最新の
# origin/main を diff base とする (旧実装からの意図的な改善。PR head の
# fetch と同じパターンを流用)。
#
# 何を base にするかは mission の Git Policy (lib_git_policy の pr_base。既定は main) が決める
# (vNext 01b G3。knowledge/git-policy.md §4.1)。決められなければ (mission が分からない・mission.yaml の
# `git:` が壊れている) main に倒さず止める: 違う base の PR を「差分が多い / 少ない」まま通さない。
if [[ -z "$MISSION_SLUG" ]]; then
  fail_needs_director "NEEDS FIX: cannot resolve the PR base for ${TASK_ID} — the mission is unknown (fail-closed, no fallback to main)"
fi
if [[ -n "$CARD_TARGET_DIR" ]]; then
  # target repo の PR: base は mission の `git:` (crewvia 本体の repo の値) でなく、pull が record に記録した target の
  # 既定 branch (`plan.sh pr-base`。§17.5)。worktree 無しで走った旧 task は今までどおり main、読めなければ止める。
  _pr_base_cmd=("$PLAN_SH" pr-base --mission "$MISSION_SLUG" --task "$TASK_ID")
else
  _pr_base_cmd=(python3 "${SCRIPT_DIR}/lib_git_policy.py" pr-base --lines
                --queue "${CREWVIA_QUEUE:-${CREWVIA_REPO_ROOT:-$REPO_ROOT}/queue}" --mission "$MISSION_SLUG")
fi
if ! PR_BASE_BRANCH="$("${_pr_base_cmd[@]}" 2>&1)" \
   || [[ -z "$PR_BASE_BRANCH" ]]; then
  fail_needs_director "NEEDS FIX: cannot resolve the PR base for ${MISSION_SLUG}/${TASK_ID} — ${PR_BASE_BRANCH:-no output} (fail-closed, no fallback to main)"
fi
BASE_FETCH_LOCAL_REF="refs/kai-review-fetch/base-${PR_BASE_BRANCH//\//_}-$$"
if ! crewvia_wt_git "$WORK_DIR" fetch --force origin "${PR_BASE_BRANCH}:${BASE_FETCH_LOCAL_REF}" 2>&1; then
  fail_needs_director "NEEDS FIX: git fetch origin ${PR_BASE_BRANCH} failed while resolving diff base"
fi
DIFF_BASE="$BASE_FETCH_LOCAL_REF"
_info "Computing diff (origin/${PR_BASE_BRANCH}...HEAD) in ${REVIEW_WT} ..."
if ! DIFF_CONTENT="$(git -C "$REVIEW_WT" diff "${DIFF_BASE}...HEAD" 2>&1)"; then
  fail_needs_director "NEEDS FIX: git diff ${DIFF_BASE}...HEAD failed in review worktree — ${DIFF_CONTENT}"
fi

# 受け入れ基準(i) (Seo 指摘, t006): diff 取得の失敗 / 空 diff / context 超過による
# 切り詰め のいずれでも codex の空配列は「clean」と区別のつかない信頼できない
# シグナルになる。空 diff はレビュー対象が無い = review が成立していないことを
# 意味するため、codex を一切呼ばず無条件で needs-director に倒す。
if [[ -z "$DIFF_CONTENT" ]]; then
  fail_needs_director "NEEDS FIX: diff ${DIFF_BASE}...HEAD is empty — cannot trust an empty findings array without a genuine diff (fail-closed, t006 acceptance criterion i)"
fi

# 巨大すぎる diff は codex の context window 内で切り詰められ、「見えていない
# 部分に finding が無い」という誤った安全確認につながりうる。切り詰めの発生を
# 直接検知する手段が無いため、実測ベースの安全マージンを上限として設け、
# 超過時は codex を呼ばず needs-director に倒す(完全automated な代替が無いため、
# diff を分割する等の運用は Director 判断に委ねる)。
# t010 (t008 QA 実測): bash の ${#var} は UTF-8 文字数を数えるため、日本語コメント
# の多い diff では文字数がバイト数の約1/3になり、閾値素通り→codex呼び出し→
# 空配列 auto-done という危険側に倒れていた。printf | wc -c で実バイト数を数える。
DIFF_BYTES=$(printf '%s' "$DIFF_CONTENT" | wc -c)
MAX_DIFF_BYTES=$((300 * 1024))  # 300KB
if [[ $DIFF_BYTES -gt $MAX_DIFF_BYTES ]]; then
  # t010 (#11): 拒否した「事実」を記録する。同じ PR は何度やっても同じ大きさなので、
  # 記録が無いと dispatcher が pending に戻された task をまた spawn し、また拒否し、
  # needs_director を再送し続ける (spawn → 拒否 → needs_director → pending → spawn)。
  # dispatcher はこの記録がある間は spawn せず、Director に手動差分レビューへの
  # 切り替えを 1 回だけ伝える。**needs-director より先に書く** — task が
  # needs_director に見えた時点で記録が既にある、という順序が要る。
  # 書けなくても拒否自体は止めない (fail-closed のまま)。ループの抑止は台帳
  # (dispatcher 側の「伝えた」記録) が別に担うので、通知の洪水にはならない。
  # --dry-run は plan.sh への書き込みを一切しない約束なので、こちらも書かない。
  if [[ $DRY_RUN -eq 0 && -n "$MISSION_SLUG" ]]; then
    if ! python3 "${SCRIPT_DIR}/lib_review_refusal.py" record \
         --registry "${CREWVIA_REPO_ROOT:-$REPO_ROOT}/registry" \
         --mission "$MISSION_SLUG" --task "$TASK_ID" --pr "$PR_NUM" \
         --diff-bytes "$DIFF_BYTES" --max-bytes "$MAX_DIFF_BYTES" >/dev/null; then
      _warn "could not record the size refusal for ${MISSION_SLUG}/${TASK_ID} — dispatcher may respawn this review after a reset"
    fi
  fi
  fail_needs_director "NEEDS FIX: diff is ${DIFF_BYTES} bytes (> ${MAX_DIFF_BYTES}) — too large to trust against silent context truncation (fail-closed, t006 acceptance criterion i). PR#${PR_NUM}: 手動差分レビューに切り替えてください"
fi
_info "Diff size: ${DIFF_BYTES} bytes"

# --- 出力/stderr ファイル (F3, PR#180) ---
# 固定 /tmp パスは codex-review task が並列実行された場合に相互上書きする事故を招く
# (Kai-codex は dispatcher 側で同時 1 本しか spawn しないが、手動起動との衝突も
#  避けるため mktemp で一意化する)。cleanup trap で削除する。
OUTPUT_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-output.XXXXXX")"
STDERR_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-stderr.XXXXXX")"

# --- schema ファイル (t006) ---
SCHEMA_FILE="${CREWVIA_REPO_ROOT:-$REPO_ROOT}/config/kai-review-findings.schema.json"
if [[ ! -f "$SCHEMA_FILE" ]]; then
  fail_needs_director "NEEDS FIX: findings schema file not found: ${SCHEMA_FILE}"
fi

REVIEW_PROMPT="$(cat <<'PROMPT_EOF'
Review the diff provided in the <stdin> block below (a unified git diff, base
against HEAD, in this checkout's working directory). Read any files referenced
by the diff in this working directory as needed to understand the surrounding
context before judging correctness — do not judge from the diff hunks alone.

Focus on:
  - correctness bugs (crashes, wrong output, logic errors, off-by-one, race
    conditions, fail-open defaults where fail-closed is required)
  - security issues (injection, unsafe shell quoting/expansion, path
    traversal, secrets)
  - other issues worth a human's attention before merge

For every issue found, add an entry to the JSON `findings` array with:
  - "priority": "P0" (release-blocking: crash / data loss / security) through
    "P3" (minor nit)
  - "title": a short one-line summary
  - "body": more detail, including why it matters (or null if not needed)
  - "file": the path most relevant to the finding (or null if not applicable)

Only return an empty `findings` array after you have actually read and
reasoned about the diff and found nothing worth flagging. Do not guess; if you
are unsure whether something is a real bug, report it at a lower priority
rather than omitting it.
PROMPT_EOF
)"

# --- レビュー先の解決 (t080) ---
# `config/crewvia.yaml` の review.engine (codex|agy|claude|both|ensemble。既定 codex = 今までと同じ) と env CREWVIA_REVIEW_ENGINE。
# ensemble = agy と claude の合議 (両方の findings を合わせて判定・片方でも失敗なら needs-director。knowledge/claude-review.md)。
# cursor は判定に使わない (engine: cursor は lib が bad_engine で拒否)。both の review.compare にだけ置ける (knowledge/cursor-review.md)。
# 読めない・値が不正なら既定に倒さず止める (agy を選んだつもりが codex になるのを防ぐ)。読み口は lib_review_engine.py の 1 か所。
if ! REVIEW_CFG="$(python3 "${SCRIPT_DIR}/lib_review_engine.py" get \
      --config "${CREWVIA_REPO_ROOT:-$REPO_ROOT}/config/crewvia.yaml" 2>&1)"; then
  fail_needs_director "NEEDS FIX: review engine config is invalid — ${REVIEW_CFG} (fail-closed, no fallback to codex)"
fi
{ IFS= read -r REVIEW_ENGINE; IFS= read -r AGY_MODEL; IFS= read -r AGY_TIMEOUT
  IFS= read -r CURSOR_MODEL; IFS= read -r CURSOR_TIMEOUT; IFS= read -r REVIEW_COMPARE
  IFS= read -r CLAUDE_MODEL; IFS= read -r CLAUDE_TIMEOUT; IFS= read -r CODEX_TIMEOUT; } <<<"$REVIEW_CFG"
_info "Review engine: ${REVIEW_ENGINE}"
if [[ "$REVIEW_ENGINE" == codex || "$REVIEW_ENGINE" == both ]] && ! command -v codex &>/dev/null; then
  fail_needs_director "NEEDS FIX: codex command not found on this machine"
fi

# --- codex exec 実行 (t006: review サブコマンドではなく exec 本体 + --output-schema) ---
# -C "$REVIEW_WT" で作業ディレクトリを指定する (codex が周辺コードを読む際の cwd)。
# --sandbox read-only: レビューは書き込みを必要としないため、誤って
# ファイルを変更されるリスクを構造的に無くす。
# timeout --kill-after の「孤児を残さない」版 (20261118-ci-ubuntu-2604 t003)。
#   usage: _timeout_kill_group <kill-after> <timeout> <cmd> [args...]   (exit code は timeout のもの: 124 / 137)
# Ubuntu 26.04 の timeout は uutils (Rust coreutils) 0.10.0 で、--kill-after の SIGKILL を直接の子の pid にしか
# 送らない (GNU は自分の process group 全体)。SIGTERM を無視する子 (codex / cursor-agent / claude が起こした
# 孫を含む) が孤児で残り、`| tee` や `>file` の下で出力の pipe を握り続けて、timeout をかけたはずの kai-review が
# 孫の寿命まで無言で座り続けた (t009 が塞いだ穴の再発)。timeout は自分で group leader になる (setpgid(0,0)) ので、
# exec 前の subshell の pid = その group id。timeout が 124 / 137 で戻ったら、その group に残った子孫へ KILL を送る。
# 正常終了 (rc=0) と他の失敗では何も送らない。GNU では group が空なので ESRCH で何も起きない。
_timeout_kill_group() {
  local ka="$1" t="$2" rc=0 pgf pg
  shift 2
  pgf="$(mktemp)" || { timeout --kill-after="$ka" "$t" "$@"; return; }
  ( echo "$BASHPID" >"$pgf"; exec timeout --kill-after="$ka" "$t" "$@" ) || rc=$?
  pg="$(cat "$pgf" 2>/dev/null)"; rm -f "$pgf"
  if [[ ( $rc -eq 124 || $rc -eq 137 ) && "$pg" =~ ^[0-9]+$ ]]; then
    kill -KILL -- "-${pg}" 2>/dev/null || true
  fi
  return "$rc"
}

# timeout (t009): codex 本体が応答しない・無言で座り込む場合、他の 3 エンジン (agy / cursor / claude)
# と違って上限が無く、watchdog の timeout.max (review card は 7200 秒) まで無言で座り続けていた
# (t007/Seo が PR #352 レビューで発見)。cursor / claude と同じ書き方 (timeout --kill-after) で揃える:
# SIGTERM を codex が無視しても、この秒数の後に SIGKILL (--kill-after)。パイプライン
# (`| tee`) の下で timeout を使うので、set -o pipefail (冒頭) で exit code がそのまま伝わる
# (timeout 自体は 124 / --kill-after で落ちたときは 137。どちらも非ゼロは CODEX FAILURE に
# 倒れて fail_needs_director = fail-closed。LGTM には絶対に倒れない)。
CODEX_KILL_AFTER_SECONDS=10
run_codex_review() {
  _info "Running codex exec -C ${REVIEW_WT} --output-schema ... ${MODEL:+-m $MODEL} (diff=${DIFF_BYTES} bytes, timeout=${CODEX_TIMEOUT}s) ..."
  CODEX_EXIT=0
  printf '%s' "$DIFF_CONTENT" | _timeout_kill_group "${CODEX_KILL_AFTER_SECONDS}s" "${CODEX_TIMEOUT}s" codex exec -C "$REVIEW_WT" \
    --sandbox read-only \
    --output-schema "$SCHEMA_FILE" \
    ${MODEL:+-m "$MODEL"} \
    --ephemeral \
    -o "$OUTPUT_FILE" \
    "$REVIEW_PROMPT" \
    2>&1 | tee "$STDERR_FILE" || CODEX_EXIT=$?
  if [[ $CODEX_EXIT -ne 0 ]]; then
    fail_needs_director "CODEX FAILURE: exit=${CODEX_EXIT} — review not completed reliably"
  fi
}

# --- agy (Antigravity CLI + Gemini) 実行 (t080) ---
# サブスクのログインのまま呼ぶ (API キーは使わない)。--mode plan・**--dangerously-skip-permissions は使わない**・
# cwd はレビュー用 worktree。diff は argv に載せない (引数 1 個 128KB 上限) — worktree の外の一時 dir に書き、
# prompt でそのパスを読ませる (--add-dir で読める範囲に足す)。`-p` は最後に置く (前に置くと次の option を prompt と読む)。
# **fail-closed**: 次のどれかなら成功を返さない (findings 無しの LGTM に倒さない)。理由は AGY_FAIL (固定語彙 + 数字) に入る:
#   exit != 0 / status != SUCCESS / structured_output が null か欠け / denied_actions が空でない / 実行後に worktree が汚れた。
# 成功なら structured_output (schema 準拠の {"findings":[...]}) を $1 に書く。
AGY_FAIL=""
AGY_DIAG=""   # 失敗時の診断 (伏せ字済み・上限つき。後片付けで一時ファイルが消える前に Result へ入れる)
agy_collect_diag() {
  AGY_DIAG="$(python3 "${SCRIPT_DIR}/lib_review_engine.py" diagnose --out "$AGY_OUT_FILE" --err "$AGY_ERR_FILE" 2>/dev/null)" \
    || AGY_DIAG="(diagnostics unavailable)"
}
run_agy_review() {
  local out_to="$1" rc=0 st dirty
  AGY_FAIL=""
  [[ -n "$AGY_DIFF_DIR" ]] || AGY_DIFF_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kai-review-agy.XXXXXX")"
  [[ -n "$AGY_OUT_FILE" ]] || AGY_OUT_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-agy-out.XXXXXX")"
  [[ -n "$AGY_ERR_FILE" ]] || AGY_ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-agy-err.XXXXXX")"
  printf '%s' "$DIFF_CONTENT" > "${AGY_DIFF_DIR}/review.diff" || { AGY_FAIL="diff_write_failed"; return 1; }
  : > "$AGY_OUT_FILE"
  local prompt
  prompt="${REVIEW_PROMPT//the <stdin> block below/the file ${AGY_DIFF_DIR}/review.diff}"
  prompt="${prompt}

Read the unified diff from the file ${AGY_DIFF_DIR}/review.diff (it is outside this checkout; read it as a file).
Do NOT run any command (no git, no shell): only read files. Do not create or modify any file.
Return only the JSON object required by the schema."
  # --add-dir は workspace に足すだけで読み取り許可にはならない。agy 1.4.10 の headless (-p) は
  # 確認プロンプトを出せないので、許可の無い read_file を自動で拒否し、status:SUCCESS のまま
  # denied_actions だけが載った空応答を返す (= fail-closed で needs-director。2026-10-29 実測)。
  # だから読んでよい範囲を allow-rule で明示する。許す tool は read_file だけ:
  # command を許すと「コマンドを実行しない read-only review」という前提が崩れる
  # (--dangerously-skip-permissions も同じ理由で使わない)。
  # allow の形 (2026-11-14 実測・agy 1.5.9。1.5.3 は 2 run だけで再現せず): 拒否の run は allow の外を読もうとしていた。
  #  - diff dir は `/*` だと直下 1 階層だけ。モデルが diff dir の下の `scripts/plan.sh` (2 階層) を読みに行って拒否された (拒否の直接の原因) → `/**`
  #  - review worktree は `.git` が「gitdir: <主 repo>/.git/worktrees/<名>」を指すファイルで、別の run ではモデルが
  #    その HEAD を読みに行っていた (worktree の外。その run は拒否されず、理由は不明)。予防として
  #    その gitdir だけ `/**` で足す (主 repo 全体は許さない)
  # どちらも読み取りだけ (command は許さない・read-only review の前提は変わらない)。knowledge/agy-review.md
  local agy_settings review_gitdir
  review_gitdir="$(git -C "$REVIEW_WT" rev-parse --absolute-git-dir 2>/dev/null)" \
    && [[ "$review_gitdir" == /* ]] || { AGY_FAIL="settings_build_failed"; return 1; }
  agy_settings="$(AGY_DIFF_DIR="$AGY_DIFF_DIR" REVIEW_WT="$REVIEW_WT" REVIEW_GITDIR="$review_gitdir" python3 -c '
import json, os
print(json.dumps({"permissions": {"allow": [
    "read_file(%s/**)" % os.environ["AGY_DIFF_DIR"],
    "read_file(%s/**)" % os.environ["REVIEW_WT"],
    "read_file(%s/**)" % os.environ["REVIEW_GITDIR"],
]}}))')" || { AGY_FAIL="settings_build_failed"; return 1; }
  _info "Running agy --mode plan --model ${AGY_MODEL} (diff=${DIFF_BYTES} bytes, timeout=${AGY_TIMEOUT}s) ..."
  ( cd "$REVIEW_WT" && agy --mode plan --model "$AGY_MODEL" --output-format json \
      --json-schema "$SCHEMA_FILE" --add-dir "$AGY_DIFF_DIR" --print-timeout "${AGY_TIMEOUT}s" \
      --settings "$agy_settings" \
      -p "$prompt" ) >"$AGY_OUT_FILE" 2>"$AGY_ERR_FILE" || rc=$?
  if [[ $rc -ne 0 ]]; then AGY_FAIL="exit_${rc}"; return 1; fi
  # 判定は 1 つの JSON ドキュメントだけから (複数・壊れた出力は失敗)
  if ! st="$(jq -e -s 'if length == 1 then .[0] else error("docs") end
        | if (.status // "") != "SUCCESS" then "status"
          elif ((.denied_actions // []) | length) > 0 then "denied_actions"
          elif (.structured_output | type) != "object" then "no_structured_output"
          else "ok" end' -r "$AGY_OUT_FILE" 2>/dev/null)"; then
    AGY_FAIL="unparseable_output"; return 1
  fi
  if [[ "$st" != "ok" ]]; then AGY_FAIL="$st"; return 1; fi
  # 書き換えていないこと (読み取りだけのはずの worktree が汚れていれば、その結果は信用しない)
  if ! dirty="$(git -C "$REVIEW_WT" status --porcelain 2>&1)"; then AGY_FAIL="worktree_status_failed"; return 1; fi
  if [[ -n "$dirty" ]]; then AGY_FAIL="worktree_modified"; return 1; fi
  jq -c '.structured_output' "$AGY_OUT_FILE" > "$out_to" 2>/dev/null || { AGY_FAIL="unparseable_output"; return 1; }
  return 0
}

# --- cursor (Cursor CLI: cursor-agent) 実行 ---
# **比較専用** (both の compare からだけ呼ぶ。判定には使わない: 外を読む・出力の schema を強制できない。knowledge/cursor-review.md)。
# Cursor のサブスクのログインのまま (API キーなし)。--mode plan (読み取り専用)・**--force / --yolo / --approve-mcps / --sandbox disabled は使わない**。
# `--json-schema` が無いので、result の自由文の末尾の JSON を lib_review_engine.py extract-cursor が取り出して schema で検証する。
# タイムアウトのフラグが無いので timeout で包む。prompt は位置引数で最後。diff は argv に載せず worktree の外の一時 dir (--add-dir)。
# **fail-closed**: exit != 0 (timeout は 124) / JSON が読めない / is_error / subtype != success / findings の JSON が無い・schema 不適合 /
#   実行の前後で worktree の指紋 (ignored を含む) が変わった / SIGTERM を無視して --kill-after で落とした → 成功を返さない。理由は CURSOR_FAIL (固定語彙)。成功なら findings の JSON を $1 に書く。
CURSOR_FAIL=""
CURSOR_DIAG=""
cursor_collect_diag() {
  CURSOR_DIAG="$(python3 "${SCRIPT_DIR}/lib_review_engine.py" diagnose --engine cursor --out "$CURSOR_OUT_FILE" --err "$CURSOR_ERR_FILE" 2>/dev/null)" \
    || CURSOR_DIAG="(diagnostics unavailable)"
}
# 木の指紋 (追跡・未追跡・ignored の全パス + 各パスの lstat。lib_review_engine.py fingerprint)。
# `status --porcelain` だけだと ignored (.claude/settings.local.json 等) の書き換えを見ない (Codex #313 r2 P2)。
# HEAD (rev-parse) も足す (commit・reset で status が空のまま中身が変わる形。Codex #313 r3)。
# 全 tracked ファイルの走査はしない: cursor は判定の後に走るので、書き換えは比較側の失敗として報告するだけ (knowledge/cursor-review.md)。
# 実行の前後で比べる。git / python が失敗したら失敗を返す (素通りさせない)
wt_fingerprint() {
  local fp head
  head="$(git -C "$1" rev-parse --verify HEAD 2>/dev/null)" || return 1
  fp="$(set -o pipefail; git -C "$1" status --porcelain=v1 -z --ignored=matching --untracked-files=all 2>/dev/null \
      | python3 "${SCRIPT_DIR}/lib_review_engine.py" fingerprint --root "$1" 2>/dev/null)" || return 1
  [[ -n "$head" && -n "$fp" ]] || return 1
  printf '%s %s\n' "$head" "$fp"
}
# timeout の SIGTERM を cursor-agent が無視しても待ち続けないよう、この秒数の後に SIGKILL (--kill-after)。
# 強制終了 (timeout の exit 137) も失敗 (timeout_killed)
CURSOR_KILL_AFTER_SECONDS=10
# cursor は専用の使い捨て worktree (PR head と同じ commit) で走らせ、終わったら成否を問わず消す。
# REVIEW_WT で走らせると、書き換え・途中失敗の汚れを both の codex / agy がそのまま読む (Codex #313 r1 P1)。
run_cursor_review() {
  local rc=0
  CURSOR_FAIL=""
  _run_cursor_review "$@" || rc=1
  cursor_drop_wt
  return $rc
}
_run_cursor_review() {
  local out_to="$1" rc=0 findings
  if ! command -v cursor-agent &>/dev/null; then CURSOR_FAIL="cursor_agent_not_found"; return 1; fi
  # --trust はレビュー用 worktree (PR の中身) を信頼する。
  # (1) Cursor の設定 (.cursor/ = MCP・権限・hook・rules、.cursorrules) が木のどこかにあれば走らせない (symlink も ls-files に出る)
  # (2) PR が agent の設定 (.claude/ の settings・hooks・skills、.mcp.json、.codex/、.vscode/、AGENTS.md) を**変えて**いたら走らせない。
  #     crewvia 自身が .claude/ を持つので「ある」では拒否できない。base (main = レビュー済み) の中身は信頼し、PR の変更だけを信頼しない
  local cfg changed
  if ! cfg="$(git -C "$REVIEW_WT" ls-files -z 2>/dev/null | tr '\0' '\n')"; then CURSOR_FAIL="worktree_status_failed"; return 1; fi
  if [[ -e "${REVIEW_WT}/.cursor" || -L "${REVIEW_WT}/.cursor" ]] \
      || grep -qE '(^|/)(\.cursor(/|$)|\.cursorrules$|\.cursorignore$)' <<<"$cfg"; then
    CURSOR_FAIL="workspace_has_cursor_config"; return 1
  fi
  if ! changed="$(git -C "$REVIEW_WT" diff --no-renames --name-only -z "${DIFF_BASE}...HEAD" 2>/dev/null | tr '\0' '\n')"; then
    CURSOR_FAIL="worktree_status_failed"; return 1
  fi
  # --no-renames: rename 検出だと .claude/ から外へ出した (= base の設定を消した) 元のパスが出ない (agy #313 r3)。
  # 名前が .claude 等で終わる symlink も拾う。PR が足した・変えた symlink は行き先を問わず拒否 (設定の場所へ向けられる)
  if grep -qE '(^|/)(\.(claude|codex|vscode)(/|$)|\.mcp\.json$|AGENTS\.md$)' <<<"$changed"; then
    CURSOR_FAIL="pr_changes_agent_config"; return 1
  fi
  local raw
  if ! raw="$(git -C "$REVIEW_WT" diff --no-renames --raw "${DIFF_BASE}...HEAD" 2>/dev/null)"; then
    CURSOR_FAIL="worktree_status_failed"; return 1    # 取れないなら素通りさせない
  fi
  if grep -qE '^:[0-7]+ 120000 ' <<<"$raw"; then
    CURSOR_FAIL="pr_changes_agent_config"; return 1
  fi
  [[ -n "$CURSOR_DIFF_DIR" ]] || CURSOR_DIFF_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kai-review-cursor.XXXXXX")"
  [[ -n "$CURSOR_OUT_FILE" ]] || CURSOR_OUT_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-cursor-out.XXXXXX")"
  [[ -n "$CURSOR_ERR_FILE" ]] || CURSOR_ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-cursor-err.XXXXXX")"
  printf '%s' "$DIFF_CONTENT" > "${CURSOR_DIFF_DIR}/review.diff" || { CURSOR_FAIL="diff_write_failed"; return 1; }
  : > "$CURSOR_OUT_FILE"; : > "$CURSOR_ERR_FILE"
  CURSOR_WT="$(mktemp -d "${TMPDIR:-/tmp}/kai-review-cursor-wt.XXXXXX")"
  if ! crewvia_wt_git "$WORK_DIR" worktree add --detach "$CURSOR_WT" "$FETCH_LOCAL_REF" >/dev/null 2>&1; then
    CURSOR_FAIL="worktree_create_failed"; return 1
  fi
  local fp_before fp_after
  if ! fp_before="$(wt_fingerprint "$CURSOR_WT")"; then CURSOR_FAIL="worktree_status_failed"; return 1; fi
  local prompt
  prompt="${REVIEW_PROMPT//the <stdin> block below/the file ${CURSOR_DIFF_DIR}/review.diff}"
  prompt="${prompt}

Read the unified diff from the file ${CURSOR_DIFF_DIR}/review.diff (it is outside this checkout; read it as a file).
You may read files in this checkout to verify the code. Do not run commands. Do not create or modify any file.
Your final message must END with the JSON object required by the schema (starting with {\"findings\"), with nothing after it."
  _info "Running cursor-agent --mode plan --model ${CURSOR_MODEL} (diff=${DIFF_BYTES} bytes, timeout=${CURSOR_TIMEOUT}s) ..."
  ( cd "$CURSOR_WT" && _timeout_kill_group "${CURSOR_KILL_AFTER_SECONDS}s" "${CURSOR_TIMEOUT}s" cursor-agent -p --model "$CURSOR_MODEL" --mode plan --trust \
      --output-format json --add-dir "$CURSOR_DIFF_DIR" "$prompt" ) >"$CURSOR_OUT_FILE" 2>"$CURSOR_ERR_FILE" || rc=$?
  if [[ $rc -eq 124 ]]; then CURSOR_FAIL="timeout"; return 1; fi
  if [[ $rc -eq 137 ]]; then CURSOR_FAIL="timeout_killed"; return 1; fi   # SIGTERM を無視して --kill-after で落とした
  if [[ $rc -ne 0 ]]; then CURSOR_FAIL="exit_${rc}"; return 1; fi
  if ! findings="$(python3 "${SCRIPT_DIR}/lib_review_engine.py" extract-cursor --out "$CURSOR_OUT_FILE" \
        --schema "$SCHEMA_FILE" 2>&1)"; then
    CURSOR_FAIL="${findings:-unparseable_output}"; CURSOR_FAIL="${CURSOR_FAIL%%$'\n'*}"; return 1
  fi
  if ! fp_after="$(wt_fingerprint "$CURSOR_WT")"; then CURSOR_FAIL="worktree_status_failed"; return 1; fi
  if [[ "$fp_after" != "$fp_before" ]]; then CURSOR_FAIL="worktree_modified"; return 1; fi
  printf '%s\n' "$findings" > "$out_to" || { CURSOR_FAIL="unparseable_output"; return 1; }
  return 0
}

# --- claude (Claude Code CLI: claude -p) 実行 ---
# Worker と同じアカウントのサブスクの枠を使う (API キーは使わない)。**読み取り専用**: --permission-mode plan +
# --allowedTools を Read / Grep / Glob だけに絞り、Bash と書き込み系は --disallowedTools。--json-schema で
# structured_output を schema に合わせる (lib_review_engine.py extract-claude が同じ schema でもう一度検証する)。
# --setting-sources user: レビューする PR の .claude/ (settings・hooks) を読まない (PR が足した hook を走らせない)。
#   秘密ファイルの読み取り禁止 (Read の deny) は user の settings にあるのでそのまま効く。--bare は hooks を飛ばすので使わない。
# --strict-mcp-config (--mcp-config なし) で MCP を 1 つも起動しない。--no-session-persistence で会話を残さない。
# **Bash は許さない**: 読み取り系の prefix (git diff / sed -n / cat …) でも `git diff --output=` / `--ext-diff`・`sed -n 'w f'`
#   で書け・外部コマンドを起動でき、`cat` は Read の deny (秘密ファイル) を迂回する。git の文脈は diff と同じ一時 dir に
#   `git log` を書いて渡す (review.log)。
# prompt は stdin で渡す (--add-dir / --allowedTools は可変長で、後ろの位置引数を食う)。diff は argv に載せない (一時 dir)。
# 子の claude の env は allowlist (CLAUDE_ENV_KEEP) だけ: crewvia の env (AGENT_NAME・TASK_ID・CREWVIA_*・TASKVIA_* の token) を
# 渡さない = Worker と誤認されない (hook の承認・ログ投稿・assignment の補完が走らない)・秘密の env を読ませない。
# **fail-closed**: exit != 0 (timeout は 124 / --kill-after は 137) / JSON が読めない / is_error / subtype != success /
#   permission_denials が空でない / structured_output が無い・schema 不適合 / 実行の前後で REVIEW_WT の指紋 (HEAD +
#   status --ignored + lstat) が変わった → 成功を返さない。理由は CLAUDE_FAIL (固定語彙)。成功なら findings の JSON を $1 に書く。
CLAUDE_FAIL=""
CLAUDE_DIAG=""
CLAUDE_KILL_AFTER_SECONDS=10
CLAUDE_ALLOWED_TOOLS=(Read Grep Glob)
CLAUDE_DISALLOWED_TOOLS=(Bash Write Edit MultiEdit NotebookEdit WebFetch WebSearch Task Agent ExitPlanMode)
# 子に残す env (名前の allowlist。値は argv に載せない = subshell の中で残り全部を unset)。claude の認証は HOME 下のログイン
CLAUDE_ENV_KEEP=' PATH HOME USER LOGNAME SHELL LANG LC_ALL LC_CTYPE TERM TMPDIR TZ CLAUDE_CONFIG_DIR XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_RUNTIME_DIR '
claude_collect_diag() {
  CLAUDE_DIAG="$(python3 "${SCRIPT_DIR}/lib_review_engine.py" diagnose --engine claude --out "$CLAUDE_OUT_FILE" --err "$CLAUDE_ERR_FILE" 2>/dev/null)" \
    || CLAUDE_DIAG="(diagnostics unavailable)"
}
run_claude_review() {
  local out_to="$1" rc=0 findings fp_before fp_after
  CLAUDE_FAIL=""
  if ! command -v claude &>/dev/null; then CLAUDE_FAIL="claude_not_found"; return 1; fi
  [[ -n "$CLAUDE_DIFF_DIR" ]] || CLAUDE_DIFF_DIR="$(mktemp -d "${TMPDIR:-/tmp}/kai-review-claude.XXXXXX")"
  [[ -n "$CLAUDE_OUT_FILE" ]] || CLAUDE_OUT_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-claude-out.XXXXXX")"
  [[ -n "$CLAUDE_ERR_FILE" ]] || CLAUDE_ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-claude-err.XXXXXX")"
  printf '%s' "$DIFF_CONTENT" > "${CLAUDE_DIFF_DIR}/review.diff" || { CLAUDE_FAIL="diff_write_failed"; return 1; }
  git -C "$REVIEW_WT" log --no-color --format='%h %s' "${DIFF_BASE}..HEAD" > "${CLAUDE_DIFF_DIR}/review.log" 2>/dev/null \
    || { CLAUDE_FAIL="diff_write_failed"; return 1; }
  : > "$CLAUDE_OUT_FILE"; : > "$CLAUDE_ERR_FILE"
  if ! fp_before="$(wt_fingerprint "$REVIEW_WT")"; then CLAUDE_FAIL="worktree_status_failed"; return 1; fi
  local schema prompt
  schema="$(cat "$SCHEMA_FILE")" || { CLAUDE_FAIL="schema_read_failed"; return 1; }
  prompt="${REVIEW_PROMPT//the <stdin> block below/the file ${CLAUDE_DIFF_DIR}/review.diff}"
  prompt="${prompt}

You are an independent, adversarial reviewer — not the author of this change (a different agent wrote it).
Your job is to find what breaks. Try to construct concrete failing inputs, states and command sequences.
If the file knowledge/review-attack-checklist.md exists in this checkout, read it first and apply it.
Check inputs exhaustively: wrong type, missing field, duplicate key, incomplete record — one at a time, not one healthy shape.
Severity: if a reachable input causes a wrong verdict, data loss or a silent misbehavior, report it as P2 or higher; do not downgrade it to P3.

Every finding's \"body\" MUST include either concrete reproduction steps or the shape of a failing test
(inputs, the command or call, the expected vs. the actual result). If you cannot write one, do not report it.

Read the unified diff from the file ${CLAUDE_DIFF_DIR}/review.diff (it is outside this checkout; read it as a file).
The commits of this change (git log from the base to HEAD) are in ${CLAUDE_DIFF_DIR}/review.log.
Read files in this checkout (Read / Grep / Glob) to verify the code. Shell commands are not available.
Do not create, modify or delete any file. Return only the JSON object required by the schema."
  _info "Running claude -p --permission-mode plan --model ${CLAUDE_MODEL} (diff=${DIFF_BYTES} bytes, timeout=${CLAUDE_TIMEOUT}s) ..."
  printf '%s' "$prompt" | (
    cd "$REVIEW_WT" || exit 1
    # allowlist に無い env を全部外す (名前の一覧を取ってから unset。値は argv に出ない。readonly は外せないので無視)
    while IFS= read -r _v; do
      [[ "$CLAUDE_ENV_KEEP" == *" $_v "* ]] || unset "$_v" 2>/dev/null || true
    done < <(compgen -e)
    _timeout_kill_group "${CLAUDE_KILL_AFTER_SECONDS}s" "${CLAUDE_TIMEOUT}s" claude -p \
      --output-format json --json-schema "$schema" --permission-mode plan --model "$CLAUDE_MODEL" \
      --setting-sources user --strict-mcp-config --no-session-persistence \
      --add-dir "$CLAUDE_DIFF_DIR" \
      --allowedTools "${CLAUDE_ALLOWED_TOOLS[@]}" \
      --disallowedTools "${CLAUDE_DISALLOWED_TOOLS[@]}"
  ) >"$CLAUDE_OUT_FILE" 2>"$CLAUDE_ERR_FILE" || rc=$?
  if [[ $rc -eq 124 ]]; then CLAUDE_FAIL="timeout"; return 1; fi
  if [[ $rc -eq 137 ]]; then CLAUDE_FAIL="timeout_killed"; return 1; fi
  if [[ $rc -ne 0 ]]; then CLAUDE_FAIL="exit_${rc}"; return 1; fi
  if ! findings="$(python3 "${SCRIPT_DIR}/lib_review_engine.py" extract-claude --out "$CLAUDE_OUT_FILE" \
        --schema "$SCHEMA_FILE" 2>&1)"; then
    CLAUDE_FAIL="${findings:-unparseable_output}"; CLAUDE_FAIL="${CLAUDE_FAIL%%$'\n'*}"; return 1
  fi
  if ! fp_after="$(wt_fingerprint "$REVIEW_WT")"; then CLAUDE_FAIL="worktree_status_failed"; return 1; fi
  if [[ "$fp_after" != "$fp_before" ]]; then CLAUDE_FAIL="worktree_modified"; return 1; fi
  printf '%s\n' "$findings" > "$out_to" || { CLAUDE_FAIL="unparseable_output"; return 1; }
  return 0
}
claude_drop_tmp() {
  rm -f "$CLAUDE_OUT_FILE" "$CLAUDE_ERR_FILE"; rm -rf "$CLAUDE_DIFF_DIR"
  CLAUDE_OUT_FILE=""; CLAUDE_ERR_FILE=""; CLAUDE_DIFF_DIR=""
}

# both: Result に併記する比較用エンジンの節 (判定には使わない)。REVIEW_COMPARE は "agy,cursor" 形式。
# cursor-agent は --mode plan / --sandbox でも worktree の外を読み書きできうる (実測。knowledge/cursor-review.md)。
# だから cursor は**判定の後**に走らせる: codex (と agy) を先に走らせて判定に要る結果をシェル変数に取り、
# それらの一時ファイルを消してから最後に cursor (専用 worktree)。cursor が何をしても判定は汚れない。
# agy の一時物は走り終えたらすぐ消す。併記の順は compare に書いた順のまま。
declare -A COMPARE_NOTE=()
run_compare_engine() {
  local eng="$1" cmp
  cmp="$(mktemp "${TMPDIR:-/tmp}/kai-review-cmp.XXXXXX")"
  case "$eng" in
    agy)
      if run_agy_review "$cmp"; then
        COMPARE_NOTE[agy]="$(cat "$cmp")"
      else
        agy_collect_diag
        COMPARE_NOTE[agy]="(agy failed: ${AGY_FAIL} — not used for the verdict)${AGY_DIAG:+
${AGY_DIAG}}"
      fi
      rm -f "$AGY_OUT_FILE" "$AGY_ERR_FILE"; rm -rf "$AGY_DIFF_DIR"
      AGY_OUT_FILE=""; AGY_ERR_FILE=""; AGY_DIFF_DIR="" ;;
    cursor)
      if run_cursor_review "$cmp"; then
        COMPARE_NOTE[cursor]="$(cat "$cmp")"
      else
        cursor_collect_diag
        COMPARE_NOTE[cursor]="(cursor failed: ${CURSOR_FAIL} — not used for the verdict)${CURSOR_DIAG:+
${CURSOR_DIAG}}"
      fi
      rm -f "$CURSOR_OUT_FILE" "$CURSOR_ERR_FILE"; rm -rf "$CURSOR_DIFF_DIR"
      CURSOR_OUT_FILE=""; CURSOR_ERR_FILE=""; CURSOR_DIFF_DIR="" ;;
    claude)
      if run_claude_review "$cmp"; then
        COMPARE_NOTE[claude]="$(cat "$cmp")"
      else
        claude_collect_diag
        COMPARE_NOTE[claude]="(claude failed: ${CLAUDE_FAIL} — not used for the verdict)${CLAUDE_DIAG:+
${CLAUDE_DIAG}}"
      fi
      claude_drop_tmp ;;
  esac
  rm -f "$cmp"
}
IFS=, read -r -a COMPARE_LIST <<<"$REVIEW_COMPARE"
compare_has() { local e; for e in "${COMPARE_LIST[@]}"; do [[ "$e" == "$1" ]] && return 0; done; return 1; }
compare_model() { case "$1" in agy) echo "$AGY_MODEL" ;; cursor) echo "$CURSOR_MODEL" ;; claude) echo "$CLAUDE_MODEL" ;; esac; }

# ensemble: agy と claude の両方を走らせ、両方が成功したときだけ findings を合わせて 1 つの JSON にする
# (各 finding に "engine" を足す。重複はそのまま)。判定は下の共通の経路 (P0-P2 が 1 つでもあれば NEEDS FIX・
# P3 だけ / 空なら LGTM)。**片方でも失敗したら needs-director** (もう片方だけで LGTM にしない)。
ENSEMBLE_RAW_AGY=""
ENSEMBLE_RAW_CLAUDE=""
run_ensemble_review() {
  local agy_out claude_out agy_ok=1 claude_ok=1 msg=""
  agy_out="$(mktemp "${TMPDIR:-/tmp}/kai-review-ens-agy.XXXXXX")"
  claude_out="$(mktemp "${TMPDIR:-/tmp}/kai-review-ens-claude.XXXXXX")"
  run_agy_review "$agy_out" || { agy_ok=0; agy_collect_diag; }
  rm -f "$AGY_OUT_FILE" "$AGY_ERR_FILE"; rm -rf "$AGY_DIFF_DIR"; AGY_OUT_FILE=""; AGY_ERR_FILE=""; AGY_DIFF_DIR=""
  # agy の結果は claude を走らせる前にシェル変数に取り、ファイルを消す (claude に読ませ・書き換えさせる余地を作らない)
  if [[ $agy_ok -eq 1 ]]; then ENSEMBLE_RAW_AGY="$(cat "$agy_out")"; fi
  rm -f "$agy_out"
  # agy が失敗しても claude は走らせる (Result に両方の状態を残す)。判定は失敗のまま
  run_claude_review "$claude_out" || { claude_ok=0; claude_collect_diag; }
  claude_drop_tmp
  if [[ $agy_ok -eq 1 && $claude_ok -eq 1 ]]; then
    ENSEMBLE_RAW_CLAUDE="$(cat "$claude_out")"
    if printf '%s' "$ENSEMBLE_RAW_AGY" | jq -c -s --slurpfile c "$claude_out" \
        'if length == 1 and ($c | length) == 1
            and ((.[0].findings | type) == "array") and (($c[0].findings | type) == "array")
         then {findings: ((.[0].findings | map(. + {engine: "agy"})) + ($c[0].findings | map(. + {engine: "claude"})))}
         else error("shape") end' > "$OUTPUT_FILE" 2>/dev/null; then
      rm -f "$agy_out" "$claude_out"
      return 0
    fi
    msg="ENSEMBLE FAILURE: could not merge the findings of agy and claude (fail-closed)"
  else
    msg="ENSEMBLE FAILURE: agy=$([[ $agy_ok -eq 1 ]] && echo ok || echo "failed:${AGY_FAIL}") claude=$([[ $claude_ok -eq 1 ]] && echo ok || echo "failed:${CLAUDE_FAIL}") — review not completed reliably (fail-closed; one engine alone never gives LGTM; agy model=${AGY_MODEL} claude model=${CLAUDE_MODEL})"
    [[ $agy_ok -eq 0 && -n "$AGY_DIAG" ]] && msg="${msg}
### agy diagnostics (redacted)
${AGY_DIAG}"
    [[ $claude_ok -eq 0 && -n "$CLAUDE_DIAG" ]] && msg="${msg}
### claude diagnostics (redacted)
${CLAUDE_DIAG}"
  fi
  rm -f "$agy_out" "$claude_out"
  fail_needs_director "$msg"
}

case "$REVIEW_ENGINE" in
  codex) run_codex_review ;;
  agy)
    if ! run_agy_review "$OUTPUT_FILE"; then
      agy_collect_diag
      fail_needs_director "AGY FAILURE: ${AGY_FAIL} — review not completed reliably (fail-closed; engine=agy model=${AGY_MODEL})${AGY_DIAG:+
### agy diagnostics (redacted)
${AGY_DIAG}}"
    fi
    ;;
  claude)
    if ! run_claude_review "$OUTPUT_FILE"; then
      claude_collect_diag
      claude_drop_tmp
      fail_needs_director "CLAUDE FAILURE: ${CLAUDE_FAIL} — review not completed reliably (fail-closed; engine=claude model=${CLAUDE_MODEL})${CLAUDE_DIAG:+
### claude diagnostics (redacted)
${CLAUDE_DIAG}}"
    fi
    claude_drop_tmp
    ;;
  ensemble) run_ensemble_review ;;
  both)
    run_codex_review
    compare_has agy && run_compare_engine agy
    # claude・cursor は下で、判定に要る結果をシェル変数に取ってから走らせる
    ;;
esac

# --- 出力ファイル確認 (P2 fix, PR#180 Seo review) ---
# OUTPUT_FILE は F3 で mktemp 導入済みのため、`-f` (存在するか) だけでは
# codex 実行前から既に true になっており、このチェックは原理的に発火しない
# (到達不能な dead code だった)。`-s` (非空かどうか) に変えることで、
# 「codex が exit 0 で終わったのにファイルが空/未書き込みのまま」という
# 実際に起こり得るケースを検出できるようにする。
if [[ ! -s "$OUTPUT_FILE" ]]; then
  fail_needs_director "NEEDS FIX: codex review produced no output (file missing or empty, exit=${CODEX_EXIT:-})"
fi

REVIEW_CONTENT="$(cat "$OUTPUT_FILE")"
_info "Review output length: ${#REVIEW_CONTENT} chars"

# both の cursor は最後 (判定に要る結果は REVIEW_CONTENT / COMPARE_NOTE に取った)。codex の一時ファイルは先に消し、
# cursor に読ませない・書き換えさせない。この後 REVIEW_WT・OUTPUT_FILE は読まない (cursor が触っても判定は変わらない)
# claude (compare) も同じ: 判定の結果を取った後に走らせる (読み取り専用だが、判定の入力を読ませ・書かせる余地を作らない)
if [[ "$REVIEW_ENGINE" == both ]] && { compare_has claude || compare_has cursor; }; then
  rm -f "$OUTPUT_FILE" "$STDERR_FILE"; OUTPUT_FILE=""; STDERR_FILE=""
  if compare_has claude; then run_compare_engine claude; fi
  if compare_has cursor; then run_compare_engine cursor; fi
fi

# --- findings 判定 (F2, PR#180 / F-1, F-3, PR#180 QA fix) ---
# 判定方針 (2026-09-08 現物確認: codex-cli 0.144.5 の `codex exec review`):
#   実際の出力は JSON ではなく自然文 + Markdown 箇条書きだった。finding がある場合は
#   各行に `- [P0]` / `- [P1]` / `- [P2]` / `- [P3]` という優先度タグが付き、finding が
#   無い場合はタグなしの説明文のみで、"LGTM" 等のキーワードは一切出ない (現物例は
#   knowledge/codex-reviewer.md および本 task の Result 参照)。
#   旧ロジックの「明示的 LGTM キーワードが無ければ needs-director」というルールは、
#   clean な review でも LGTM と言わないため常に発火してしまう既知バグ (F2 そのもの) だったため、
#   このルールは廃止し [P#] タグの有無で判定する方式に移った (t011 で [P#] タグ経路
#   自体を廃止済み。下記参照。このパラグラフ以下は当時の判断の記録として残す)。
#
#   F-1 (P0 抜け, QA FAIL): タグ抽出が `[P1-3]` のみで P0 を拾わず、[P0] だけの
#   findings が LGTM 誤判定 (自動 done) されていた。レビューゲートが「危険な方向
#   (自動承認)」に倒れる欠陥のため、P0 もタグ抽出・JSON priority 判定の両方に含めた
#   (タグ抽出自体は t011 で廃止済み)。
#
#   F-3 (critical keyword 誤発火, QA FAIL): 旧ロジックは critical 系キーワードを
#   タグ/JSON 判定の結果によらず常に上書き適用していたため、"No critical issues
#   found." のような**否定文脈の健全な報告文**まで拾って clean な review を
#   needs-director に誤発火させ、F2 の目的 (誤 needs-director を減らす) を部分的に
#   打ち消していた。対応 (t008 Description の一案を採用): (a) JSON 判定が成功した場合、
#   または [P#] タグが 1 つでも見つかった場合は、それらの判定に自信があるとみなし
#   keyword fallback を一切適用しない (HAD_SIGNAL=1)。(b) [P#] タグが 1 つも
#   見つからなかった場合のみ、critical キーワードを safety net として見る
#   (HAD_SIGNAL=0 のまま) — この「タグ不在」の状況こそ、コード側の判定材料が
#   無いためキーワードに頼らざるを得ないケースであり、かつ QA の再現例 3 件が
#   まさにこの経路 (タグ無し・散文のみ) で誤爆していたため。同一行に
#   no/not/none/nothing/without/clean/zero 等の否定語が同居する行は「~の問題は
#   無い」という健全な報告と判断し除外する。
#
#   [P2] (Seo 最終レビュー, t018): JSON 経路の「入口ゲート」自体が fail-open
#   だった。旧 `jq -e '.findings | length'` は `.findings` が存在しないスキーマ
#   でも `null` でも `length` が `0` を返し (jq の `length` は null に対して
#   エラーではなく 0 を返す仕様)、`0` は `-e` にとって false/null ではないため
#   exit 0 になる。結果 FINDINGS_COUNT=0 → JSON 経路に入ったまま NEEDS_FIX=0
#   (自動 done)、しかも HAD_SIGNAL=1 が立つため後段の safety net まで無効化
#   されていた。これは **同一構造 (倒れる方向が常に自動承認) の 3 度目**:
#   F-1 ([P0] タグ取りこぼし) → [P1]/t012 (JSON 内側の allowlist) → 今回
#   (JSON 経路への入口ゲート)。`.findings | arrays | length` に変更し、
#   `.findings` が真に配列である場合のみ (空配列 `[]` も含む) JSON 経路に
#   入るようにした。配列でない/存在しない/null の場合は `arrays` がフィルタで
#   除外して jq が何も出力せず exit 非 0 になるため、`if` が false になって
#   (t011 以降は) fail-closed 分岐 (no-signal) へ確実にフォールバックする。
#
#   R-1 (t001, mission 20260909-safety-gate-hardening): PR#180 で F-3 として
#   導入した「critical キーワード + 同一行否定語除外」の散文 safety net は、
#   これ自体が **4 度目の「倒れる方向が自動承認」欠陥**の温床だった。
#   同一行内のどこかに no/not/none/without 等の否定語があれば行ごと除外する
#   実装は、否定語が critical な指摘と無関係な箇所を否定しているだけの場合
#   (再現例: "This introduces a critical race condition ... that does not
#   have a workaround, and callers cannot recover once it triggers." —
#   "not"/"cannot" は "critical race condition" ではなく別の節を否定して
#   いる) に、本物の critical finding ごと安全側 (auto-done) に倒してしまう
#   (実測: Phase 3 QA t010)。「同一行」という判定 unit が粗すぎ、かつ
#   「危険パターンに一致しなければ自動 done」という default-safe な構造
#   自体が、設計原則 (危険な結論=自動 done は allowlist であるべき) に反して
#   いた。個別のキーワード/否定語調整では同種の欠陥を再発させるだけと判断し、
#   safety net を全廃した。
#
#   実機検証 (t001, 2026-09-09, codex-cli 0.144.5): 代替案として「codex に
#   必ず [P#] タグ (finding 無しでも明示マーカー) を出力させるカスタム
#   prompt を渡す」ことを検討したが、`codex exec review --base <BRANCH>` は
#   `--base` と `[PROMPT]` (カスタム指示) を同時指定できないことを実機で
#   確認した (`error: the argument '--base <BRANCH>' cannot be used with
#   '[PROMPT]'`)。`--output-schema <FILE>` (JSON Schema 強制) も試したが、
#   空 diff / 実質的な diff の双方で review サブコマンドの最終出力書式
#   (自然文 + [P#] タグ) は一切変化しないことを確認した。つまり当時の
#   codex-cli は `--base` を使う限り「finding が無い場合の明示マーカー」を
#   強制する手段が無く、clean な review は今後も引き続きタグ無しの自然文
#   のみを返すと考えられていた (t006 で `--output-schema` への移行によりこの
#   制約自体が解消された。下記参照)。
#
#   当時の結論だった「JSON findings 配列も [P#] タグも一切見つからない
#   (HAD_SIGNAL=0) 場合は、内容に関わらず無条件で needs-director に倒す」
#   という fail-closed の原則は、t011 で [P#] タグ経路を廃止した後も
#   変わらず継続している — 判定材料が「JSON findings 配列」1 つだけに
#   絞られた点が変更点である。
#
#   t006 (mission 20260909-safety-gate-hardening) での更新: 上記 R-1 は
#   「`--base` を使う限りタグを強制する手段が無い」ことを根拠に fail-closed
#   方式を採ったが、`review` サブコマンドを使うのをやめ diff を自前取得して
#   `codex exec --output-schema` に渡す方式に移行することで、clean review も
#   含めて **常に構造化 JSON (信頼できる空配列) を返させる**ことができた
#   (Director 実機検証・本 task の実機検証 Result 参照)。fail-closed の設計
#   原則自体 (構造化シグナルが無ければ needs-director) は変更していない —
#   単に「clean review でもタグ相当のシグナルが得られない」という R-1 時点の
#   制約が解消されたため、実運用上 no-signal に落ちる頻度が下がるだけである。
#
#   F-B (Seo 指摘, t006): `--output-schema` 経路では codex の最終応答が常に
#   JSON になる前提だが、複数 JSON ドキュメント (JSONL 等、スキーマ違反) が
#   返った場合、旧実装は `jq -e '.findings | arrays | length'` が複数行を
#   出力し、後続の `[[ "$FINDINGS_COUNT" -gt 0 ]]` が bash の構文エラーに
#   なって false 扱いになり、**`NEEDS_FIX=0` のまま `HAD_SIGNAL=1` が
#   立って auto-done してしまう**欠陥を持っていた (Seo 隔離ハーネス実測:
#   `{"findings":[]}` と `{"findings":[{"severity":"critical"}]}` の 2 行
#   入力で `[[: 0 1: syntax error in expression` → method=json needs_fix=0)。
#   `codex exec review` (JSON を返さない) では休眠していたが、`--output-schema`
#   移行でこの経路が本番化するため、JSON 経路に入る前に「出力がちょうど 1 つの
#   JSON ドキュメントであること」を jq でゲートし、2 つ以上 (または 0、パース
#   不能) の場合は JSON 経路そのものに入らず fail-closed 側 (no-signal) に
#   確実にフォールバックするようにした。
#
#   F-A (Seo 指摘, t007): [P#] タグ抽出 (当時存在した [P#] タグ判定分岐) が
#   出力全体への無アンカー grep だったため、レビュー対象の diff/コードが
#   (`kai-review.sh` / `test_kai_review.sh` 自身のように) 文字列 `[P3]` 等を
#   含んでいて codex がそれを地の文で引用しただけで `HAD_SIGNAL=1` が立ち、
#   同じ出力中に散文で述べられた本物の critical finding が丸ごと無視されて
#   いた (実測: "...mentioning [P3] priority tags... critical data-loss
#   bug..." → method=tags needs_fix=0 で auto-done)。R-1 (t001) で auto-done
#   経路が「JSON 空配列」と「[P#] タグ」の 2 本に絞られた結果、この偽造され
#   うるトークンが auto-done への最安経路になっていた。t007 では「タグ抽出を
#   finding 行 (行頭の箇条書きマーカーに続くタグ) にアンカーする」対処を
#   採ったが、t009 QA の実測 (18 ケース) で **fenced コードブロック /
#   インデント コードブロック内の bullet 形式の引用は依然として行頭アンカー
#   に一致してしまう**ことが判明した (D2/D4)。最悪ケースでは codex が構造化
#   JSON で報告した P0 finding が、地の文 + fenced 引用 + JSON の混在により
#   JSON ドキュメントが 1 つに切り出せず F-B ゲートで tag fallback に落ち、
#   引用された [P3] を拾って丸ごと捨てられた (自動承認) ことも実機で確認
#   された。
#
#   t011 (mission 20260909-safety-gate-hardening): 「引用かどうか」は行単位
#   では判別できないのに、判定 unit を行に置いたまま解決したつもりになって
#   いた、という t009 QA の構造的な指摘を受け、コードブロックを剥がす前処理
#   を追加する案ではなく **[P#] タグ経路そのものを削除する**方針を採った。
#   前処理追加案は markdown パースの完全性に依存するため、同じ形の穴が別の
#   引用形式 (ネストした fence、チルダ fence `~~~`、HTML `<pre>` 等) で再発
#   する — 「表現の列挙で網羅するのは原理的に不可能」という、本 mission が
#   F-1 → [P1]/t012 → [P2] → F-A → t009 で 5 回学んだ教訓そのものである。
#   t006 以降 codex は `--output-schema` により schema 準拠の JSON を必ず
#   返すため、タグ経路は「JSON 解析が失敗したときの fallback」という位置づけ
#   以上の価値を持たなくなっていた。JSON 解析の失敗自体が異常であり、
#   needs-director が正しい結論である。削除後、auto-done に到達する経路は
#   「codex が単一 JSON ドキュメントを返し、`.findings` が配列で、denylist
#   判定で危険な finding が 0 件」の 1 本だけになった (判定 unit を 1 つに
#   絞る、という本 mission の中心原則の直接適用)。
#
#   現在の判定ロジック (入口・内側・fallback):
#   - 入口: [P2] で修正済み。findings が配列でない限り JSON 経路に入らない。
#     F-B (t006) で「JSON ドキュメントがちょうど 1 つであること」も追加ゲート。
#   - 内側 (findings > 0 の denylist, t012): 未知の priority/severity・欠損・
#     jq 自体の失敗はいずれも危険側 (NEEDS_FIX=1) に倒れることを確認済み。
#   - jq 不在環境: jq が無ければ exit 127 で入口の `if` が false になり
#     fail-closed 分岐 (no-signal) に落ちるため安全。
#   - fallback (no-signal, t011 で [P#] タグ判定を削除): HAD_SIGNAL は
#     「配列として JSON 判定できた」場合のみ 1 になり、それ以外
#     (HAD_SIGNAL=0 — JSON 解析失敗・複数ドキュメント・codex 未起動・
#     clean review でも JSON を返さなかった、等すべて) は下記の通り
#     無条件で needs-director に倒れるため、fail-open な抜け道は無い。
NEEDS_FIX=0
JUDGE_METHOD="pending"
HAD_SIGNAL=0

# F-B (t006): 出力に含まれる JSON ドキュメント数を数える。ちょうど 1 つの
# 場合のみ JSON 経路の対象とする (JSONL/破損出力は bash 数値比較のエラーで
# 握りつぶされる余地を残すため、根本から入口を絞る)。
JSON_LINES="$(printf '%s' "$REVIEW_CONTENT" | jq -c '.' 2>/dev/null)" || true
JSON_DOC_COUNT=0
if [[ -n "$JSON_LINES" ]]; then
  JSON_DOC_COUNT=$(printf '%s\n' "$JSON_LINES" | grep -c '.')
fi
if [[ "$JSON_DOC_COUNT" -gt 1 ]]; then
  _warn "codex output contains ${JSON_DOC_COUNT} JSON documents (F-B: expected exactly 1) — schema violation, skipping JSON path"
fi

if [[ "$JSON_DOC_COUNT" -eq 1 ]] && FINDINGS_COUNT=$(printf '%s' "$REVIEW_CONTENT" | jq -e '.findings | arrays | length' 2>/dev/null); then
  JUDGE_METHOD="json"
  HAD_SIGNAL=1
  HIGH_COUNT=0
  if [[ "$FINDINGS_COUNT" -gt 0 ]]; then
    # denylist で判定する (P1 fix, PR#180 Seo review): 旧実装は「危険な値」の
    # allowlist (priority 0/1/2, severity high/critical) だったため、列挙外の
    # 値 (例: severity="major"/"medium") や priority/severity が丸ごと欠損した
    # finding が全て安全側 (自動 done) に落ちる fail-open 構造だった。
    # findings が 1 件でもある以上、「安全と確認できたものだけ」を安全とし、
    # それ以外 (未知の値・分類不能・欠損・jq 自体の失敗) は全て危険側
    # (NEEDS_FIX=1) に倒す。F-1 で採った「倒れる方向が自動承認である以上
    # マージ前に塞ぐ」という判断基準を JSON 経路全体に適用する。
    if HIGH_COUNT=$(echo "$REVIEW_CONTENT" | jq '[
        .findings[]
        | ((.priority // "") | tostring | ascii_downcase | ltrimstr("p")) as $pr
        | ((.severity // "") | tostring | ascii_downcase) as $sev
        | select(
            ($pr == "" and $sev == "")
            or ($pr != "" and $pr != "3")
            or ($sev != "" and ($sev | IN("low", "info", "none") | not))
          )
      ] | length' 2>/dev/null); then
      HIGH_COUNT="${HIGH_COUNT:-1}"
    else
      # jq 自体が失敗した場合も、findings>0 は既に確定しているので
      # 安全側 (0) には倒さず危険側 (1 以上) に倒す。
      HIGH_COUNT=1
    fi
    [[ "$HIGH_COUNT" -gt 0 ]] && NEEDS_FIX=1
  fi
  _info "Judged via structured JSON output (findings=${FINDINGS_COUNT}, unsafe_or_unclassified=${HIGH_COUNT})"
else
  # t011: [P#] タグ判定 (旧 F-A fallback) を削除した。JSON 経路に入れなかった
  # 出力は理由を問わず HAD_SIGNAL=0 のままにし、下の fail-closed 分岐
  # (no-signal → needs-director) に委ねる。[P#] タグは codex の地の文や
  # fenced/インデント コードブロック内の引用にも現れ得るため、「引用かどうか」
  # を行単位のアンカリングで判別しようとする設計自体が再発可能な穴だった
  # (F-A → t009 QA FAIL)。判定 unit を JSON 経路 1 つに絞ることで、この種の
  # 「引用に化けうるトークン」を根本から判定材料の対象外にする。
  _info "No valid JSON findings array in review output (doc_count=${JSON_DOC_COUNT}) — no structured signal"
fi

# fail-closed (R-1, t011 で判定材料を JSON findings 配列 1 つに絞った):
# JSON findings 配列が得られなかった (HAD_SIGNAL=0) 場合、内容に関わらず
# 無条件で needs-director に倒す。
# 旧実装 (F-3) はここで critical キーワード + 同一行否定語除外の散文
# ヒューリスティクスを safety net として使っていたが、これ自体が「無関係な
# 否定語が同一行にあると本物の critical finding を見逃す」欠陥 (R-1) の
# 温床だった。さらに旧実装 (F-A, t007) は [P#] タグを fallback の判定材料と
# していたが、「引用かどうか」を行単位で判別するのは原理的に不可能だったため
# t011 で廃止した。HAD_SIGNAL=0 は「codex が JSON を返さなかった/出力が
# 壊れた/API エラー/JSON が複数ドキュメントだった」のいずれかを意味し、
# いずれの場合も「安全と確認できた」わけではないため、危険な結論
# (auto-done) の allowlist には入れない。
if [[ $HAD_SIGNAL -eq 0 ]]; then
  JUDGE_METHOD="no-signal"
  _warn "No structured JSON findings array found in review output — treating as needs-director (fail-closed, R-1/t011)"
  NEEDS_FIX=1
fi

# レビュー内容が空 or 極端に短い場合は要確認。
# t006 で判明: この閾値は `codex exec review` の自然文出力 (どんな内容でも
# 数十文字は超える) を前提にしていたため、`--output-schema` 移行後の正当な
# clean review `{"findings": []}` (16 文字) まで誤って needs-director に
# 倒してしまっていた (実機確認で検出)。JSON 経路で確定判定できた場合は
# 「ちょうど 1 つの JSON ドキュメントとして構造的に検証済み」であることが
# 既に信頼の根拠であり、文字数は無関係なので、この長さチェックは JSON 以外の
# 経路 (タグ判定 / no-signal) にのみ適用する。
if [[ "$JUDGE_METHOD" != "json" && ${#REVIEW_CONTENT} -lt 20 ]]; then
  _warn "Review output is very short (${#REVIEW_CONTENT} chars), treating as needs-director"
  NEEDS_FIX=1
fi

_info "Findings judgment: method=${JUDGE_METHOD} needs_fix=${NEEDS_FIX}"

# --- 結果報告 ---
# Codex の出力は全文を card に残す (旧実装は先頭 200 文字で切り、一時ファイルも消えるため指摘が失われた)。
# 全文をファイルに書いて `--result-file` で渡す。needs-director は位置引数の理由と --result-file を同時に取らない
# ので、ファイルの先頭行に 1 行の要約を置く。要約は切り詰めた生出力ではなく findings の JSON から作る。
FINDINGS_SUMMARY=""
if [[ "$JUDGE_METHOD" == "json" ]]; then
  FINDINGS_SUMMARY="$(printf '%s' "$REVIEW_CONTENT" | jq -r '
    (.findings // []) as $f
    | if ($f | length) == 0 then "no findings"
      else
        ($f | map((.priority // "?") | tostring) | group_by(.) | map("\(.[0])×\(length)") | join(", ")) as $counts
        | ($f | sort_by((.priority // "~") | tostring) | .[0].title // "(no title)" | tostring
           | gsub("[\r\n]+"; " ") | .[0:100]) as $first
        | "\($counts): \($first)"
      end' 2>/dev/null)" || FINDINGS_SUMMARY=""
fi
if [[ -z "$FINDINGS_SUMMARY" ]]; then
  # JSON の findings を読めなかった経路 (no-signal 等)。生出力の先頭だけをヒントにする (全文はファイルに残る)。
  FINDINGS_SUMMARY="no structured findings (method=${JUDGE_METHOD}): ${REVIEW_CONTENT:0:100}"
  FINDINGS_SUMMARY="${FINDINGS_SUMMARY//$'\n'/ }"
fi

case "$REVIEW_ENGINE" in
  agy)      REVIEWED_BY="model=${AGY_MODEL}" ;;
  claude)   REVIEWED_BY="model=${CLAUDE_MODEL}" ;;
  ensemble) REVIEWED_BY="ensemble agy=${AGY_MODEL} claude=${CLAUDE_MODEL}" ;;
  *)        REVIEWED_BY="model=${MODEL}" ;;
esac
DONE_MSG="LGTM: PR#${PR_NUM} ${HEAD_BRANCH} reviewed by Kai (${REVIEWED_BY}) — ${FINDINGS_SUMMARY}"
NEEDS_FIX_MSG="NEEDS FIX: PR#${PR_NUM} ${HEAD_BRANCH} — ${FINDINGS_SUMMARY}"
if [[ $NEEDS_FIX -eq 1 ]]; then
  RESULT_FIRST_LINE="$NEEDS_FIX_MSG"
else
  RESULT_FIRST_LINE="$DONE_MSG"
fi

RESULT_FILE="$(mktemp "${TMPDIR:-/tmp}/kai-review-result.XXXXXX")"
{
  printf '%s\n\n' "$RESULT_FIRST_LINE"
  if [[ "$JUDGE_METHOD" == "json" ]]; then
    echo "### Findings"
    echo ""
    printf '%s' "$REVIEW_CONTENT" | jq -r '
      (.findings // []) | if length == 0 then "(none)" else
        to_entries[] | .key as $i | .value
        | "#### \($i + 1). [\((.priority // "?") | tostring)] \(.title // "(no title)")\n"
          + (if .engine != null then "- engine: \(.engine)\n" else "" end)
          + "- file: \(.file // "-")" + (if .line != null then "\n- line: \(.line)" else "" end)
          + "\n\n\(.body // "")\n" end' 2>/dev/null \
      || echo "(findings could not be formatted — see the raw output below)"
    echo ""
  fi
  # 見出しは旧 (codex のみ) と揃える: codex / both = "Codex raw output"、agy = "agy raw output"、claude = "claude raw output"。
  # ensemble は engine ごとの節 (合わせた findings は上の Findings)
  if [[ "$REVIEW_ENGINE" == ensemble ]]; then
    echo "### agy raw output (model=${AGY_MODEL})"
    echo ""
    printf '%s\n' "$ENSEMBLE_RAW_AGY"
    echo ""
    echo "### claude raw output (model=${CLAUDE_MODEL})"
    echo ""
    printf '%s\n' "$ENSEMBLE_RAW_CLAUDE"
  else
    case "$REVIEW_ENGINE" in
      agy)    echo "### agy raw output" ;;
      claude) echo "### claude raw output" ;;
      *)      echo "### Codex raw output" ;;
    esac
    echo ""
    printf '%s\n' "$REVIEW_CONTENT"
  fi
  if [[ "$REVIEW_ENGINE" == "both" ]]; then
    for _eng in "${COMPARE_LIST[@]}"; do
      echo ""
      echo "### ${_eng} (比較用 — 判定は Codex。model=$(compare_model "$_eng"))"
      echo ""
      [[ "$_eng" == cursor ]] && { echo "> 注意: cursor-agent は worktree の外も読める (秘密・同時に走る別のレビューの一時物が読まれうる。knowledge/cursor-review.md)。"; echo ""; }
      printf '%s\n' "${COMPARE_NOTE[$_eng]}"
    done
  fi
} > "$RESULT_FILE"

# --- 承認 head の再確認 (knowledge/review.md 手順④。LGTM 経路でだけ) ---
# done を呼ぶ直前にもう一度 PR の現在の head を取り、レビュー開始時に控えた HEAD_BEFORE と
# 一致するときだけ approved_head を書く。approved_head: 行は Result の最後の非空行でなければ
# ならない (唯一の不変条件) ので、全文を組み立てた後に追記する。要修正の経路では書かない。
if [[ $NEEDS_FIX -eq 0 ]]; then
  if CURRENT_HEAD="$(gh_for_pr pr view "$PR_NUM" --json headRefOid --jq '.headRefOid' 2>&1)" \
     && [[ "$CURRENT_HEAD" =~ ^[0-9a-f]{40}$ ]]; then
    if [[ "$CURRENT_HEAD" == "$HEAD_BEFORE" ]]; then
      printf '\napproved_head: %s\n' "$HEAD_BEFORE" >> "$RESULT_FILE"
    else
      _warn "PR#${PR_NUM} head changed during review (reviewed ${HEAD_BEFORE}, now ${CURRENT_HEAD}) — not approving"
      printf '\nレビュー中に push があったため承認しません（再レビューが必要です。レビューした head: %s / 現在の head: %s）。\n' \
        "$HEAD_BEFORE" "$CURRENT_HEAD" >> "$RESULT_FILE"
    fi
  else
    _warn "could not re-confirm PR#${PR_NUM} head before approving — not approving"
    printf '\nレビュー中に push があったか確認できなかったため承認しません（再レビューが必要です。レビューした head: %s）。\n' \
      "$HEAD_BEFORE" >> "$RESULT_FILE"
  fi
fi

if [[ $DRY_RUN -eq 1 ]]; then
  # F6, PR#180: plan.sh には一切書き込まず、判定結果を人が読める形で表示するだけ。
  echo ""
  echo "=================================================="
  echo " [DRY-RUN] kai-review.sh 判定結果 (plan.sh へは書き込みません)"
  echo "=================================================="
  echo " PR       : #${PR_NUM} (${HEAD_BRANCH})"
  echo " Task     : ${TASK_ID}${MISSION_SLUG:+ (mission=${MISSION_SLUG})}"
  echo " Judge    : method=${JUDGE_METHOD} needs_fix=${NEEDS_FIX}"
  if [[ $NEEDS_FIX -eq 1 ]]; then
    echo " Verdict  : NEEDS-DIRECTOR相当 (実行時は plan.sh needs-director --result-file を呼ぶ)"
  else
    echo " Verdict  : DONE/LGTM相当 (実行時は plan.sh done --result-file を呼ぶ)"
  fi
  echo " Message  : ${RESULT_FIRST_LINE}"
  echo " --- result file (card に残る全文) ---"
  cat "$RESULT_FILE"
  echo "=================================================="
elif [[ $NEEDS_FIX -eq 1 ]]; then
  _info "Review found issues requiring fixes"
  call_needs_director_file "$RESULT_FILE"
else
  _info "Review passed (structured signal confirmed safe: no P0-P2 findings)"
  "$PLAN_SH" done "$TASK_ID" ${MISSION_SLUG:+--mission "$MISSION_SLUG"} ${EXEC_ARGS[@]+"${EXEC_ARGS[@]}"} --result-file "$RESULT_FILE" \
    || { _rc=$?; report_refused_hint done "$_rc"; exit "$_rc"; }
fi

_info "Review complete."
