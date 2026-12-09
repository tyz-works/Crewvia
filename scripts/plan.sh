#!/usr/bin/env bash
set -euo pipefail

# plan.sh — Crewvia タスクプラン管理 CLI（per-task / multi-mission 版）
#
# Layout:
#   queue/
#     state.yaml                    active mission slugs + default_mission
#     missions/<slug>/
#       mission.yaml                title / status / next_task_id
#       tasks/tNNN.md               frontmatter + body (Description / Result)
#     archive/                      完了済み mission の退避先
#     .lock                         fcntl 排他ロックファイル
#
# Usage:
#   plan.sh init "<title>" [--mission <slug>] [--force] [--inactive]   (--inactive: state.yaml を変えない。以降は --mission 必須)
#   plan.sh add  "<title>" [--mission <slug>] --skills <csv> [--blocked-by <csv>]
#                          [--priority high|medium|low] [--description <text>]
#                          [--deliverable pr|file|none]
#                              --deliverable: この task の成果物の宣言。pr = PR を作る / file = ファイルを作る /
#                              none = 作らない。lint は宣言と config/skill-permissions.yaml の
#                              can_produce_deliverable を突き合わせ、done は pr の task に --pr か --no-pr を求める
#   plan.sh pull [--mission <slug>] [--skills <csv>] [--agent <name>] [--target-dir <path>]
#                [--task <task_id>]
#                              --skills 省略時は環境変数 SKILLS → registry の Worker の skills の順。
#                              どれも無ければ拒否 (skill の絞り込みを丸ごと無効にしない)。
#                              Director (registry の role: director) は pull できない
#                              --agent も AGENT_NAME も空 (空白のみ含む) なら exit 1 で拒否 (何も書かない)。テスト用の env -u / env -i を pull に使わない
#   plan.sh done <task_id> ("<result>" | --result-file <path|->) [--mission <slug>] (--pr <N> | --no-pr "<理由>")
#                [--execution <id>]
#                              --execution <id>: (e3-execution-flag-compat) 受け付けて読み捨てる。done / fail / needs-director /
#                              ready-for-verification / verifying / verify-result に共通。E3 が照合に使う前から、rollback した
#                              先でも起動済みの Worker・kai-review.sh が付ける `--execution` で報告が止まらないための互換
#                              Result は --result-file <path|-> で (位置引数の "…" はバッククォート/$(...) をシェルが実行する。C1)
#                              deliverable: pr の task は --pr か --no-pr が必須 (無いと拒否。exit 2・何も書かない)
#                              --pr <N>: この task の PR 番号。blocked_by を逆にたどった下流のうち、
#                              deliverable が pr でない (file / none と明示宣言された) task だけを
#                              通過し (別の PR を作る task・宣言の無い task で止まる。#29)、到達した
#                              codex-review / review の task に pr_number を書く (未設定のものだけ)。
#                              上流に deliverable: pr の task が 2 つ以上ある合流点には書かない
#                              (どの PR か一意でないため。理由は stderr に出す)。
#                              codex-review が blocked なら pending に戻す。Result からは推測しない
#                              この task を待つ codex-review (直接・推移とも。pr_number 未設定・合流点でない)
#                              があるのに --pr が無いと拒否 (exit 2、何も書かない)。
#                              PR を作らない task は --no-pr "<理由>" (card に残る。--no-pr のときは伝播しない)
#   plan.sh fail <task_id> [<handoff_path>] (--head <sha> | --no-head <理由>) [--mission <slug>] [--execution <id>]
#   plan.sh update <task_id> [--mission <slug>] [--skills <csv>] [--blocked-by <csv>]
#                            [--priority high|medium|low] [--worker <name>] [--status <status>]
#                            [--description <text>] [--reset] [--deliverable pr|file|none]
#                            [--blocked-reason "<理由>"] [--idle-timeout <s>] [--max-timeout <s>]
#                              --blocked-reason: blocked の理由 (1 行・500 字まで)。--status blocked と一緒に渡す
#                              (card が既に blocked なら単独でも可 = 理由の書き換え)。blocked にならない card への指定は拒否。
#                              blocked から別の status に戻す (--status / --reset) と blocked_reason は消える。
#                              既存 card の timeout.idle / timeout.max を書き換える唯一の非手編集の経路 (t002)。
#                              既存の timeout dict は片方だけ渡した方だけ上書きしてマージする。
#                              監視中 (in_progress) の task には即効かない — WorkerMonitor は監視開始時に
#                              1 回だけ card を読むので、次に新しく pull されて監視が作り直されるまで反映されない。
#   plan.sh update <task_id> --close-execution [--mission <slug>]
#                              task に触れず、Controller の外で手放されて active のまま残った試行 (終わった task に残った
#                              running 等。store-check の execution_active_on_finished_task) を failed / ABANDONED_OUTSIDE_CONTROLLER で閉じる
#   plan.sh retry <task_id> --reason "<理由>" [--mission <slug>] [--over-cap "<理由>"] [--escalate-model | --no-escalate]
#                              終わった試行の task (failed / needs_director / needs_human_review / verification_failed) を、
#                              理由つきで pending に戻す (新しい task を足さない)。試行が active なら exit 3 (先に
#                              update --close-execution か --reset)。pr_number・execution_count・rework_count は保ち、worker /
#                              started_at / completed_at と前の試行の証拠 (handoff_path / fail_head) は台帳 (history/) に写して消す。
#                              総試行数 (execution_count) が上限 (config attempts.max_total、既定 6。card の max_attempts で上書き)
#                              に達していたら exit 3 (ATTEMPT_CAP)。--over-cap "<理由>" で通し、台帳の retry に残す。
#                              理由は台帳にだけ書く (監査ログには出さない)。`update --reset` は残してある (理由が要らない差し戻し)
#   plan.sh reopen <task_id> --reason "<理由>" --branch reuse --cause quality|mechanical [--mission <slug>] [--cascade none|reviews|all]
#                              [--over-cap "<理由>"] [--escalate-model | --no-escalate]  (--cause は必須: quality = モデルを 1 段上げる /
#                              mechanical = 上げない。段上げは実装 task だけ・設計 knowledge/model-escalation.md §4.1)
#                              確定した結果 (done / verified / skipped) の task を、理由つきで pending に戻し (reopen_count += 1)、
#                              下流の古い結果を無効化する (vNext 02 PR-F。設計 §4)。--branch reuse は必須 (merge 済みの PR の task は
#                              扱わない。Director が確認して明示)。既定の --cascade reviews は skills に codex-review / review / qa を
#                              含む下流と、I からそこへの経路上の中間 task を戻す。実行中の下流は none なら exit 3、それ以外は試行を閉じて戻す。
#                              経路上に skipped の task があれば exit 3。退避済み mission も exit 3。途中で止まったら同じ引数で再実行
#   plan.sh release-dep <task_id> [--dep <csv>] [--mission <slug>]
#                              failed の依存で保留されている task を、Director が明示的に
#                              進めてよいと決める (省略時は今 failed の依存すべて)。
#                              依存の辺は消えず、card に released_deps として残る
#   plan.sh retire <task_id> --agent <name> --execution <id>
#                            [--mission <slug>] [--outcome reset|needs-director]
#                            [--reason "<1 行>"] [--checkpoint <dir|none>] [--no-wait]
#                              実行アイデンティティで束縛した後始末。前提が外れたら
#                              1 バイトも書かずに exit 3 (詳細は cmd_retire)。
#                              --execution: 試行の ID (plan.sh status の ex-…。退役 marker の task_execution_id)。必須
#                              (E4b で世代 = --started-at での名指しを外した。渡すと未知のオプションとして exit 1)
#                              終了させた試行は Controller が閉じる (RETIRED)。同じ ID の再送は exit 0
#                              --no-wait: キューロックを待たずに諦め exit 4。
#                              待てない常駐デーモン (watchdog) 用
#   plan.sh task-graph          herdr-task-graph 用の tasks.json を書き出す
#   plan.sh board               tasks.json と一緒に board.html (止まっている所と依存の図) を書き出す
#                              （queue は変更しない。普段は queue を書き換える
#                                サブコマンドが自動で呼ぶ）
#   plan.sh status [--mission <slug>] [--all]
#   plan.sh resolve-mission <task_id> [--mission <slug>]
#                              task が属する mission の slug を 1 行出す (読み取り専用。
#                              --mission 省略時の探索順は pull と同じ)
#   plan.sh archive <slug>
#   plan.sh dashboard [--all]   fzf/gum の TUI (bash 側で完結。引数の規則は他と同じ)
#
# 引数は厳格: 未知の option (`-x` / `--xxx`) と余った positional は usage を出して exit 2
# (`pull` だけ exit 1 — pull の 2 は「タスクなし」)。`--` 以降は positional。
# `-h` / `--help` は usage を出して exit 0 で、queue にも registry にも何も書かない。
# done / fail / needs-director / update で --mission を省略して task id が複数 mission に
# 当たるとき、CREWVIA_MISSION_SLUG の mission に自分 (AGENT_NAME) が in_progress で担当している
# 場合に限ってそれを使う (stderr に 1 行出す)。それ以外は拒否して候補とコマンドを示す。
#
#   plan.sh reap-orphan-assignment <agent> [--no-wait]
#                              <agent> (例: Kai-codex) の queue/assignments/<agent> が、
#                              既に決着した task (lib_state_store.is_orphan_target: 手放し済み ∪
#                              needs_director ∪ worker の無い pending。S4 で回復の R-2 と同じ集合に揃えた)
#                              を指す孤児なら撤去する。
#                              読めない / mission:task の形でない / task が見つからない /
#                              決着していない (in_progress 等) を指す場合は 1 バイトも
#                              書かずに exit 3 (retire と同じ PRECONDITION_UNMET)。
#                              --no-wait: キューロックを待たずに諦め exit 4 (dispatcher 用)
#   plan.sh store-check [--mission <slug>]
#                              queue の食い違い (card = 正本と assignment / .identity の projection、
#                              next_task_id、archive 済みで active に残った slug、残骸) を**書かずに**列挙する
#                              (読み取り専用・ロックを取らない)。ロックが無いので、途中のトランザクションを
#                              1 回見うる: 2 回連続で出たものだけが本物。修復は次のロック取得時に
#                              各コマンドが行う (R-1〜R-4)
#   plan.sh history <task_id> [--mission <slug>]
#                              試行の台帳 (queue/missions/<m>/history/<task_id>/) を seq 順に全部出す
#                              (読み取り専用・ロックを取らない。読めないファイルは飛ばさず exit 1)。
#                              1 遷移 = 1 ファイル。上書きも追記もしない (設計: knowledge/vnext-02-attempt-reopen-checkpoint.md §3.2)
#   plan.sh pr-base [--mission <slug> --task <task_id>] [--diff-ref]
#                              PR の base を 1 行出す (読み取り専用。決められなければ exit 1・stdout 空。詳細は cmd_pr_base)
#   plan.sh resolve-pr <pr_number> [--target-dir <dir>]
#                              PR 番号から、その PR を作った task を <mission_slug>/<task_id> で 1 行出す
#                              (repo の絞り込みは pull と同じ規則: --target-dir flag > TARGET_DIR env > crewvia 本体)
#                              (読み取り専用。pr-base と同じく決められなければ exit 1・stdout 空。詳細は cmd_resolve_pr)
#   plan.sh ci-gate <pr_number> [--target-dir <dir> | --repo <owner/name>] [--since <epoch秒>]
#                              PR の CI の門 (読み取り専用。通すとき exit 0、通さないとき exit 1 + 理由 1 行。設計: knowledge/ci-wait-operations.md §2.2)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
QUEUE_DIR="${CREWVIA_QUEUE:-${REPO_ROOT}/queue}"

if [[ $# -eq 0 ]]; then
  echo "Usage: plan.sh <init|add|pull|done|needs-director|fail|update|retry|reopen|release-dep|retire|reap-orphan-assignment|ready-for-verification|verifying|snapshot|verify-result|review|launch|task-graph|board|lint|status|archive|resync|dashboard|dashboard-data|resolve-mission|store-check|history|pr-base|resolve-pr|ci-gate|model-for> [args...]" >&2
  exit 1
fi

SUBCOMMAND="$1"
shift

# `plan.sh -h` / `--help`: 何も書かずに usage を出す。サブコマンドの位置に `--help` を置いたとき
# 「--help という名前の subcommand」として扱わず (init --help が「--help」mission を作った事故)、
# queue の骨組みも作らない (骨組みは `with_lock()` の中、ロックを取った後 = 書く直前に `_ensure_queue_dirs()` が作る)。
if [[ "$SUBCOMMAND" == "-h" || "$SUBCOMMAND" == "--help" || "$SUBCOMMAND" == "help" ]]; then
  sed -n '/^# Usage:/,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 0
fi

# `dashboard` は python の dispatch を通らず bash 側で完結する (fzf/gum の TUI) ので、parse_opts と
# 同じ規則をここで掛ける: `-h` / `--help` は usage を出して exit 0、未知の option と positional は
# exit 2。**どちらの場合も queue の骨組みは作らない** (mkdir は検証を通ったあと)。
# 検証を bash 側の分岐に持たなかった頃は、`dashboard --help` が queue/ を作って TUI を起動し、
# `dashboard --bogus` が受理された (t006 QA の FAIL)。
if [[ "$SUBCOMMAND" == "dashboard" ]]; then
  _dashboard_usage_exit() {
    echo "plan.sh dashboard: $1" >&2
    echo "Usage: plan.sh dashboard [--all]" >&2
    exit 2
  }
  _dashboard_option_like='^--?[A-Za-z][A-Za-z0-9_-]*(=.*)?$'
  _dashboard_after_dd=0
  for _dashboard_arg in "$@"; do
    if [[ "$_dashboard_after_dd" -eq 1 ]]; then
      _dashboard_usage_exit "expected 0 positional argument(s), got '$_dashboard_arg'"
    fi
    case "$_dashboard_arg" in
      --) _dashboard_after_dd=1 ;;
      -h|--help) echo "Usage: plan.sh dashboard [--all]"; exit 0 ;;
      --all) ;;
      *)
        if [[ "$_dashboard_arg" =~ $_dashboard_option_like ]]; then
          _dashboard_usage_exit "unknown option '$_dashboard_arg'"
        fi
        _dashboard_usage_exit "expected 0 positional argument(s), got '$_dashboard_arg'"
        ;;
    esac
  done
  unset -f _dashboard_usage_exit
  unset _dashboard_option_like _dashboard_arg _dashboard_after_dd
  # 検証を通ったあとにだけ骨組みを作る
  mkdir -p "$QUEUE_DIR" "$QUEUE_DIR/missions" "$QUEUE_DIR/archive"
fi

# ─── dashboard TUI (fzf + gum) ───────────────────────────────────────────────

_plan_dashboard() {
  local show_all=""
  for arg in "$@"; do [[ "$arg" == "--all" ]] && show_all="--all"; done

  for dep in fzf gum jq; do
    command -v "$dep" &>/dev/null \
      || { echo "Error: '$dep' not installed. Run: brew install $dep" >&2; return 1; }
  done

  local self="$SCRIPT_DIR/plan.sh"
  local tmpdata tmppreview_m tmppreview_t
  tmpdata=$(mktemp /tmp/crewvia-dash-XXXX.json)
  tmppreview_m=$(mktemp /tmp/crewvia-preview-m-XXXX.sh)
  tmppreview_t=$(mktemp /tmp/crewvia-preview-t-XXXX.sh)
  chmod +x "$tmppreview_m" "$tmppreview_t"
  # shellcheck disable=SC2064
  trap "rm -f '$tmpdata' '$tmppreview_m' '$tmppreview_t'" EXIT

  cat > "$tmppreview_m" << 'PREVEOF'
#!/bin/bash
SLUG="$1"; DATA="$2"
jq -r --arg s "$SLUG" '
  (.missions + .archived) | map(select(.slug == $s)) | .[0] // {} |
  "Tasks: \(.done // 0)/\(.total // 0)" + "\n" +
  ((.tasks // []) |
    if length == 0 then "  (no tasks)"
    else [.[] |
      "  " + (if .status == "done" then "[32m✅"
         elif .status == "in_progress" then "[33m🔄"
         elif .status == "blocked" then "[31m🚫"
         else "[37m⏳" end) +
      " \(.id) \(.title)[0m" +
      (if .worker then " (\(.worker))" else "" end)
    ] | join("\n")
    end)
' "$DATA"
PREVEOF

  cat > "$tmppreview_t" << 'PREVEOF'
#!/bin/bash
TASK_ID="$1"; SLUG="$2"; DATA="$3"
jq -r --arg s "$SLUG" --arg t "$TASK_ID" '
  (.missions + .archived) | map(select(.slug == $s)) | .[0].tasks // [] |
  map(select(.id == $t)) | .[0] // {} |
  "Status:    \(.status // "?")\n" +
  "Worker:    \(.worker // "unassigned")\n" +
  "Priority:  \(.priority // "?")\n" +
  "Skills:    \((.skills // []) | join(", "))\n" +
  (if ((.blocked_by // []) | length) > 0 then "Blocked:   \(.blocked_by | join(", "))\n" else "" end) +
  "\n── Description ──\n" +
  (.description // "(no description)")
' "$DATA"
PREVEOF

  local refresh=1
  while [[ "$refresh" -eq 1 ]]; do
    refresh=0
    "$self" dashboard-data $show_all 2>/dev/null > "$tmpdata" \
      || { echo "Failed to load mission data." >&2; return 1; }

    local lines
    lines=$(jq -r '
      (.missions + .archived) | .[] |
      (if .archived then "[90m📦"
       elif .status == "done" then "[32m✅"
       elif .status == "in_progress" then "[33m🔄"
       elif .status == "blocked" then "[31m🚫"
       elif .status == "drafting" then "[36m📝"
       else "[37m⏳" end) as $icon |
      "\(.slug)\t\($icon) \(.title) [\(.done)/\(.total)][0m"
    ' "$tmpdata")

    if [[ -z "$lines" ]]; then
      gum style --foreground 240 "No missions found."
      return 0
    fi

    local result key slug
    result=$(printf '%s\n' "$lines" | fzf \
      --ansi \
      --delimiter=$'\t' \
      --with-nth='2..' \
      --prompt='  Mission > ' \
      --header=$'  Enter=Select  r=Refresh  q=Quit' \
      --expect='r,q' \
      --preview="$tmppreview_m {1} $tmpdata" \
      --preview-window='right:50%:wrap' \
      2>/dev/null) || return 0

    key=$(printf '%s' "$result" | head -1)
    slug=$(printf '%s' "$result" | tail -n +2 | cut -f1)

    if [[ "$key" == "q" ]]; then return 0; fi
    if [[ "$key" == "r" ]]; then refresh=1; continue; fi
    [[ -z "$slug" ]] && continue

    _dashboard_tasks "$self" "$slug" "$show_all" "$tmpdata" "$tmppreview_t"
  done
}

_dashboard_tasks() {
  local self="$1" slug="$2" show_all="$3" tmpdata="$4" tmppreview_t="$5"

  while true; do
    "$self" dashboard-data $show_all 2>/dev/null > "$tmpdata" || true

    local lines
    lines=$(jq -r --arg s "$slug" '
      (.missions + .archived) | map(select(.slug == $s)) | .[0].tasks // [] | .[] |
      (if .status == "done" then "[32m✅"
       elif .status == "in_progress" then "[33m🔄"
       elif .status == "blocked" then "[31m🚫"
       else "[37m⏳" end) as $icon |
      "\(.id)\t\($icon) \(.title)[0m" + (if .worker then " (\(.worker))" else "" end)
    ' "$tmpdata")

    if [[ -z "$lines" ]]; then
      gum style --foreground 240 "No tasks in this mission."
      sleep 1
      return 0
    fi

    local result key task_id
    result=$(printf '%s\n' "$lines" | fzf \
      --ansi \
      --delimiter=$'\t' \
      --with-nth='2..' \
      --prompt="  Task ($slug) > " \
      --header=$'  Enter=Detail  r=Refresh  q/Esc=Back' \
      --expect='r,q' \
      --preview="$tmppreview_t {1} $slug $tmpdata" \
      --preview-window='right:50%:wrap' \
      2>/dev/null) || return 0

    key=$(printf '%s' "$result" | head -1)
    task_id=$(printf '%s' "$result" | tail -n +2 | cut -f1)

    if [[ "$key" == "q" ]]; then return 0; fi
    if [[ "$key" == "r" ]]; then continue; fi
    [[ -z "$task_id" ]] && return 0

    _dashboard_task_detail "$slug" "$task_id" "$tmpdata"
  done
}

_dashboard_task_detail() {
  local slug="$1" task_id="$2" tmpdata="$3"

  local info
  info=$(jq -c --arg s "$slug" --arg t "$task_id" '
    (.missions + .archived) | map(select(.slug == $s)) | .[0].tasks // [] |
    map(select(.id == $t)) | .[0] // {}
  ' "$tmpdata")

  local title status worker priority skills description color
  title=$(jq -r '.title // "?"' <<< "$info")
  status=$(jq -r '.status // "?"' <<< "$info")
  worker=$(jq -r '.worker // "unassigned"' <<< "$info")
  priority=$(jq -r '.priority // "?"' <<< "$info")
  skills=$(jq -r '(.skills // []) | join(", ")' <<< "$info")
  description=$(jq -r '.description // "(no description)"' <<< "$info")

  case "$status" in
    done)        color=2;;
    in_progress) color=3;;
    blocked)     color=1;;
    *)           color=8;;
  esac

  clear
  gum style \
    --border rounded --border-foreground "$color" \
    --padding "1 2" --width 72 \
    "$(gum style --bold "$task_id: $title")" \
    "" \
    "Status:   $(gum style --foreground "$color" "$status")" \
    "Worker:   $worker" \
    "Priority: $priority" \
    "Skills:   $skills" \
    "" \
    "$(gum style --bold 'Description')" \
    "$description"

  echo ""
  read -rp "  [Press Enter to go back] " < /dev/tty || true
}

# ─────────────────────────────────────────────────────────────────────────────

if [[ "$SUBCOMMAND" == "dashboard" ]]; then
  _plan_dashboard "$@"
  exit $?
fi

# 呼び出し元の stdin を fd 3 に退避する。python 本体はこの下のヒアドキュメント (= fd 0) から
# 読まれるので、`--result-file -` が読む「呼び出し元の標準入力」は fd 0 では取れない (C1)。
# stdin が閉じられていても起動は止めない (その場合 `--result-file -` だけが拒否される)。
if ! { exec 3<&0; } 2>/dev/null; then
  exec 3</dev/null
fi

# Delegate to Python3
python3 - "$QUEUE_DIR" "$SUBCOMMAND" "$REPO_ROOT" "$@" <<'PYEOF'
import sys
import os
import json
import fcntl
import contextlib
import copy
import re
import shutil
import hashlib
import subprocess
import shlex
import time
import urllib.request
from datetime import datetime, timezone

QUEUE_DIR = sys.argv[1]
SUBCOMMAND = sys.argv[2]
REPO_ROOT = sys.argv[3]
ARGS = sys.argv[4:]

STATE_FILE = os.path.join(QUEUE_DIR, 'state.yaml')
MISSIONS_DIR = os.path.join(QUEUE_DIR, 'missions')
ARCHIVE_DIR = os.path.join(QUEUE_DIR, 'archive')
LOCK_FILE = os.path.join(QUEUE_DIR, '.lock')


# ---------------------------------------------------------------------------
# scripts/ の共有モジュール
# ---------------------------------------------------------------------------
#
# 読み込み元は REPO_ROOT (= 実行された plan.sh 自身の置き場) であって
# CREWVIA_REPO_ROOT ではない。コードは、今走っている plan.sh と同じ checkout
# から来なければならない — worktree の plan.sh が本体のコードを読むと、
# worktree で直したはずの規則が効かない。
#
# 失敗はそのまま外に出す。try で包んで自前の実装に落ちると、「規則は 1 箇所」
# という性質が壊れた環境でだけ静かに失われる。plan.sh が起動しないほうがまだよい。

def _load_scripts_module(name):
    """`scripts/<name>.py` を読み込む。失敗はそのまま外に出す。"""
    import importlib.util, pathlib
    path = pathlib.Path(REPO_ROOT) / 'scripts' / f'{name}.py'
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise ImportError(f'共有モジュールを読めません: {path}')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


# task カードの読み取り —— parser・識別子・隔離の規則は 1 箇所しかない。
# dispatcher.sh も同じモジュールを読む: 同じ queue を 2 つの別のコードが別の
# 規則で読んでいたのが Codex 5 巡目 P2 の指摘で、そのときズレは「pull は
# 受理するのに dispatch サイクルが KeyError で落ちる」という形で出た。
# 再発防止は tests/test_task_card_identity.py。
_TASK_CARDS = _load_scripts_module('lib_task_cards')
parse_yaml = _TASK_CARDS.parse_yaml
parse_frontmatter = _TASK_CARDS.parse_frontmatter
_scalar = _TASK_CARDS._scalar
_split_inline_list = _TASK_CARDS._split_inline_list

PRIORITY_ORDER = {'high': 0, 'medium': 1, 'low': 2}

# task の status の語彙・終端 / 保留 / 手放した の集合・コマンドごとの「受け付ける元の
# status」は lib_task_status.py の 1 か所 (vNext 01a S1)。dispatcher.sh / lint_plan.py も
# 同じモジュールを読む。ここに status の集合を書き戻さないこと —
# tests/test_task_status_single_definition.py が AST で落とす。
_TASK_STATUS = _load_scripts_module('lib_task_status')
TASK_STATUSES = _TASK_STATUS.TASK_STATUSES
TERMINAL_STATUSES = _TASK_STATUS.TERMINAL_STATUSES

# queue への**書き込み**は lib_state_store.py の 1 か所 (vNext 01a S3)。ロック (`queue/.lock`)・
# 原子的な書き込み (tmp → fsync → replace → **親 dir の fsync**)・直列化・監査ログ
# (`queue/audit/transitions-YYYYMMDD.jsonl`)・assignment の公開 / 撤去の判定がここに集まる。
# plan.sh に同じ処理のコピーを戻さないこと (原案 §14-7)。読み取りは lib_task_cards.py。
# 普通に import する (`_load_scripts_module` は sys.modules に載せないので、dataclass を持つ
# lib はそちらでは読めない)。
def _import_scripts_module(name):
    import importlib
    scripts_dir = os.path.join(REPO_ROOT, 'scripts')
    if scripts_dir not in sys.path:
        sys.path.insert(0, scripts_dir)
    return importlib.import_module(name)


_STORE = _import_scripts_module('lib_state_store')
# task の branch・worktree path・base・PR base を決めるのは lib_git_policy.py の 1 か所 (vNext 01b G3。
# knowledge/git-policy.md §3)。plan.sh は `pr-base` で PR base を読むだけで、判断の式を持たない。
_GIT_POLICY = _import_scripts_module('lib_git_policy')
# 試行 (Execution) の予約・開始・終了は lib_task_controller.py の 1 か所 (vNext 01c。knowledge/execution.md)。
# 呼び出し元は **pull だけ** (E2)。他のコマンドを移すのは E3 / E4 (どれも cutover = ユーザー承認の PR)。
_EXEC = _import_scripts_module('lib_execution')
_CONTROLLER = _import_scripts_module('lib_task_controller')
# 試行の台帳 (queue/missions/<m>/history/tNNN/) の形と読み口は lib_history.py の 1 か所 (vNext 02 PR-D)。
# 書くのは Controller の `_finish` だけ。plan.sh は `history` と `pull` の `previous_attempt` で読むだけ。
_HISTORY = _import_scripts_module('lib_history')
# Worker が起動されたときのモデルの記録 (registry/workers/<Name>/model.json) は lib_worker_model.py の 1 か所
# (モデルの段上げ PR-1・knowledge/model-escalation.md §4.2)。plan.sh の pull が読むだけで、書くのは start.sh。
_WORKER_MODEL = _import_scripts_module('lib_worker_model')
# モデルの別名の段 (ESCALATION_LADDER) と実効モデル (effective_model) も lib_model.py の 1 か所 (PR-2・設計 §5)。
_MODEL = _import_scripts_module('lib_model')
# 共通 config/crewvia.yaml + マシン固有の config/crewvia.local.yaml を重ねて読むのは lib_config.py の 1 か所
# (knowledge/machine-local-config.md)。config を読む subcommand は壊れた local を拒否する (UsageExit・何も書かない)。
_CONFIG = _import_scripts_module('lib_config')
#: task-graph の生成物 (registry/task-graph/tasks.json。queue の外) を書く関数。plan.sh 自身は
#: 書き込みの実装を持たない (同じ関数を別名で呼ぶだけ)。tests/task_graph_publisher_harness.py が
#: この名前を差し替える。
_atomic_write = _STORE.atomic_write_text

# Pseudo-status for a task file that failed to parse (see lib_task_cards). Never
# 'pending', so pull/dispatch skip it automatically; never in
# TERMINAL_STATUSES, so a mission with a corrupted task is never mistaken for
# complete. It exists purely so ONE malformed tNNN.md cannot take the rest of
# the mission down with it (t009: a multi-line needs-director reason broke
# frontmatter parsing and froze plan.sh status / dispatch entirely).
CORRUPT_TASK_STATUS = _TASK_CARDS.CORRUPT_TASK_STATUS

STATUS_ICON = {
    'done': '✅',
    'verified': '✅',
    'in_progress': '🔄',
    'pending': '📋',
    'skipped': '⏭️',
    'failed': '❌',
    'ready_for_verification': '🔍',
    'verifying': '🔎',
    'verification_failed': '⚠️',
    'needs_human_review': '👁️',
    'needs_director': '🆘',
    CORRUPT_TASK_STATUS: '💥',
}


def die(msg, code=1):
    print(msg, file=sys.stderr)
    sys.exit(code)


#: 「この status の task にはこのコマンドを使えない」の終了コード。何も書かずに終わる。
REFUSED_TRANSITION = 2


def refuse_transition(command, task_id, cur_status):
    """許可遷移表 (lib_task_status.ACCEPTS_FROM) が拒否した。全コマンドで同じ書き方・同じ終了コード。"""
    die(f"task '{task_id}': {_TASK_STATUS.refusal_reason(command, cur_status)}", REFUSED_TRANSITION)


def now_iso():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def now_generation():
    """`started_at` に入れる実行世代。

    now_iso() の秒精度では、差し戻し直後の再 pull が同じ秒に収まった瞬間に
    先任と後任の started_at が文字列として一致し、「別の実行」を区別できなく
    なる。世代として突き合わせる値である以上、衝突してはいけないので小数秒まで
    刻む (RFC3339 で valid、timezone は同じく UTC)。

    値としては不透明な識別子であり、時刻として演算される想定ではない。
    """
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.%fZ')


# ---------------------------------------------------------------------------
# Frontmatter helpers (.md task files)
# ---------------------------------------------------------------------------
#
# 直列化 (dump_yaml / serialize_frontmatter / state.yaml の書き方) は
# lib_state_store.py にある —— queue への書き込みの唯一の入口 (vNext 01a S3)。
# ここに同じ規則のコピーを戻さないこと (原案 §14-7 二重実装の禁止)。
# 読み取りの parser は lib_task_cards.py。

TASK_META_DEFAULTS = {
    'acceptance_criteria': None,
    'verification': None,
    'rework_count': 0,
    'max_rework': 3,
}


def parse_task_body(body):
    """Extract Description and Result sections from task body.

    Only the *first* `## Description` and `## Result` headers are treated as
    section boundaries. Later occurrences are kept verbatim inside the current
    section, so a worker-supplied result that contains the literal text
    `## Result` does not silently corrupt the file on the next round-trip.
    """
    sections = {}
    current = None
    buf = []
    for line in body.splitlines():
        m = re.match(r'^##\s+(Description|Result)\s*$', line, re.IGNORECASE)
        if m and m.group(1).lower() not in sections and current != m.group(1).lower():
            name = m.group(1).lower()
            if current is not None:
                sections[current] = '\n'.join(buf).rstrip()
            current = name
            buf = []
        else:
            buf.append(line)
    if current is not None:
        sections[current] = '\n'.join(buf).rstrip()
    return sections.get('description', '').strip(), sections.get('result', '').strip()


def build_task_body(description, result):
    desc = (description or '').rstrip()
    res = (result or '').rstrip()
    return f"## Description\n{desc}\n\n## Result\n{res}\n"


def extract_trailing_body_section(body):
    """Return any appendix that follows the Result section under its own
    `## <heading>` (other than a literal Description/Result reappearing,
    which parse_task_body already treats as part of Result — see its
    docstring), or '' if there is none.

    cmd_needs_director appends a `## Needs-Director 詳細` appendix to the body
    to preserve a long/multi-line reason (split_long_freeform). But
    parse_task_body has no notion of a third section: everything after the
    first `## Result` header — including that appendix — is captured as one
    opaque `result` string. cmd_done/cmd_fail then discard that entire string
    (`desc, _ = parse_task_body(body)`) and rebuild the body from just
    `description` and the new CLI-supplied result, silently destroying the
    appendix along with it. This is not a rare case — it's the normal
    `needs_director → update --reset → re-run → done` flow (t013 P2 fix).

    Callers that are about to discard the old body via build_task_body should
    call this first and re-append the result (if any) to the new body, so the
    appendix survives independently of whatever the new Result text is.
    """
    lines = body.splitlines()
    result_seen = False
    trailing_start = None
    for i, line in enumerate(lines):
        if re.match(r'^##\s+(Description|Result)\s*$', line, re.IGNORECASE):
            if re.match(r'^##\s+Result\s*$', line, re.IGNORECASE):
                result_seen = True
            continue
        if result_seen and re.match(r'^##\s+\S', line):
            trailing_start = i
            break
    if trailing_start is None:
        return ''
    return '\n'.join(lines[trailing_start:]).strip()


_SECTION_LINE_RE = re.compile(r'^##\s+\S')
_BODY_HEADER_RE = re.compile(r'^##\s+(Description|Result)\s*$', re.IGNORECASE)
#: card の本文の末尾に残してよい節の見出し (`## ` の後ろがこれで始まるもの)。それ以外の `## ` 節は、前の Result の本文の
#: 一部 (Worker が Result の中に書いた見出し) の残骸なので、done / fail が本文を組み直すときに持ち越さない (t005)。
KNOWN_APPENDIX_HEADINGS = ('Needs-Director 詳細', 'Verification', 'Pre-Compact Snapshot')


def demote_section_headings(text):
    """Result / 理由の本文の行頭 `## <語>` を `### <語>` に下げる (Description / Result の見出しは対象外)。

    `lib_history.result_section` (dispatcher と ci-gate の読み口) は最初の別名の `## ` 節で Result を切る。本文に `## ` が
    あると、末尾の `approved_head:` 行が節の外に出て承認 head が None になる。拒否ではなく下げる理由: 見出しつきの
    報告 (`## QA Gate` など) を書いた Worker の done を止めない・中身は失われない・読み口を 1 か所のまま保てる。
    検証 (QA Gate / required_evidence) は下げる前の本文で行う。"""
    out = []
    for line in (text or '').split('\n'):
        if _SECTION_LINE_RE.match(line) and not _BODY_HEADER_RE.match(line):
            line = '#' + line
        out.append(line)
    return '\n'.join(out)


def keep_known_appendices(trailing):
    """`extract_trailing_body_section` の結果から、`KNOWN_APPENDIX_HEADINGS` の節だけを残す ('' なら無し)。

    reopen / retry の後の done は前の本文を組み直す。以前の Result が `## ` を含んでいた card には、その後ろの節が
    「末尾の節」として残っており、新しい Result の後ろに前回の本文が居座った (t002 の card)。"""
    if not trailing:
        return ''
    sections, cur = [], None
    for line in trailing.split('\n'):
        if _SECTION_LINE_RE.match(line) and not _BODY_HEADER_RE.match(line):
            cur = [line]
            sections.append(cur)
        elif cur is not None:
            cur.append(line)
    kept = ['\n'.join(sec).strip() for sec in sections
            if sec[0].split(None, 1)[1].startswith(KNOWN_APPENDIX_HEADINGS)]
    return '\n\n'.join(kept)


def append_trailing_body_section(body, trailing):
    """Re-append a trailing appendix (from extract_trailing_body_section)
    onto a freshly rebuilt body, if there is one."""
    if not trailing:
        return body
    return body.rstrip() + '\n\n' + trailing + '\n'


FREEFORM_SUMMARY_LIMIT = 200


def split_long_freeform(text, limit=FREEFORM_SUMMARY_LIMIT):
    """Split free-form text into (frontmatter_summary, full_text_or_None).

    frontmatter values must be single-line (see _dump_scalar) and short —
    dumping a long or multi-line string straight into frontmatter is exactly
    what broke t009 (a multi-line needs-director reason corrupted the task
    file and froze the whole mission). Callers that accept free-form text
    from the user (needs-director reason, etc.) should route it through this
    helper: write the returned summary to frontmatter, and when full_text is
    not None, append it to the task body instead so nothing is lost.
    """
    text = text or ''
    has_newline = '\n' in text or '\r' in text
    if not has_newline and len(text) <= limit:
        return text, None
    normalized = re.sub(r'\r\n|\r|\n', ' / ', text).strip()
    if len(normalized) <= limit:
        # Short multi-line input: the ' / '-joined summary already carries
        # everything losslessly, so appending a "full text in body" marker
        # (and duplicating the text into the body) would be misleading and
        # redundant (t013 P3 fix — e.g. "a\nb" used to become "a / b…(全文は
        # 本文を参照)" even though nothing was actually lost).
        return normalized, None
    summary = normalized[:limit].rstrip() + '…(全文は本文を参照)'
    return summary, text


def split_result_file_reason(text, limit=FREEFORM_SUMMARY_LIMIT):
    """`needs-director --result-file` の理由を (frontmatter の要約, 全文 or None) に分ける。

    要約は**ファイルの最初の空でない行** (limit 字で切る)。呼び出し元 (kai-review.sh 等) が先頭行に 1 行の要約を
    置く約束で、見出し・file・本文を ' / ' で連結した形 (`split_long_freeform`) だと通知 (dispatcher → Director) が
    読めない。先頭行が全文 (1 行だけで limit 字以内) のときだけ全文は None (本文に重ねて書かない)。
    1 行だけでも limit 字を超えるなら要約は切れているので全文を残す。
    """
    text = text or ''
    first = next((ln.strip() for ln in text.splitlines() if ln.strip()), '')
    rest = text.strip()
    summary = first if len(first) <= limit else first[:limit].rstrip() + '…(全文は本文を参照)'
    return summary, (None if rest == first and len(first) <= limit else text)


# ---------------------------------------------------------------------------
# State / mission / task I/O
# ---------------------------------------------------------------------------

def load_state():
    if not os.path.exists(STATE_FILE):
        return {'active_missions': [], 'default_mission': None}
    with open(STATE_FILE) as f:
        text = f.read()
    try:
        data = parse_yaml(text, source=STATE_FILE)
    except ValueError as e:
        die(f"failed to parse {STATE_FILE}: {e}")
    if 'active_missions' not in data or data['active_missions'] is None:
        data['active_missions'] = []
    if 'default_mission' not in data:
        data['default_mission'] = None
    return data


def save_state(state):
    """state.yaml を書く。`with_lock()` の中でだけ呼べる (lib_state_store の Txn 経由)。"""
    txn = _txn()
    txn.write_state(state)
    _AUDIT_OTHER_ROWS.append((None, None))


def mission_dir(slug):
    return os.path.join(MISSIONS_DIR, slug)


def mission_yaml_path(slug):
    return os.path.join(mission_dir(slug), 'mission.yaml')


def tasks_dir(slug):
    return os.path.join(mission_dir(slug), 'tasks')


def task_path(slug, task_id):
    return os.path.join(tasks_dir(slug), f"{task_id}.md")


#: task の成果物の宣言 (`--deliverable`)。lint_plan.py の VALID_DELIVERABLES と同じ集合。
DELIVERABLE_VALUES = ('pr', 'file', 'none')


def try_read_queue_file(path, newline=None):
    """`(text, problem)` を返す。読めたら `problem` は None。

    **例外にしないのは、表示系の呼び出し元があるから**である。mission を並べて
    いる途中で 1 つ落ちると、健全な mission まで画面から消える (「1 枚の事故で
    全体を止めない」は、この repo が t009 以来ずっと同じ向きに倒している)。

    `read_queue_file()` は、これに `die()` を足しただけのもの。判定を 2 箇所に
    書かないための分け方で、**種類を確かめる規則そのものは 1 つ**である。
    """
    try:
        return _TASK_CARDS.read_regular_text(path, newline=newline), None
    except _TASK_CARDS.NotARegularFile as e:
        return None, (
            f"{path} is not a regular file ({e})\n"
            f"  hint: queue のファイルは通常ファイルだけです。"
            f"`ls -l {path}` で種類を確かめ、置き違えたものなら削除してください。")
    except OSError as e:
        return None, f"failed to read {path}: {e}"
    except UnicodeError as e:
        # `UnicodeDecodeError` は `OSError` ではなく `ValueError` の側にいるので
        # 上の except では捕まらない。t015 で `read_task_card()` について直した
        # のとまったく同じ漏れが、t017 で新しく作ったこちらに再現していた
        # (Codex 9 巡目 P2) —— 1 つの読めない mission.yaml が、隔離されずに
        # `status` の一覧そのものを中断させる。
        return None, (
            f"failed to decode {path}: {e}\n"
            f"  hint: queue のファイルは UTF-8 です。`file {path}` で確かめ、"
            f"必要なら `iconv -f <元の文字コード> -t utf-8` で書き直すこと。")
    except Exception as e:      # noqa: BLE001 — backstop。
        # 名前の分かっている失敗は上で個別に扱い (そのほうが直し方を書ける)、
        # **残り全部をここで受ける**。「今回の 1 件を足す」形は、次に読み取り
        # 経路へ新しい失敗が入った日に同じ止まり方をもう一度出す。
        return None, f"unexpected failure while reading {path}: {type(e).__name__}: {e}"


def read_queue_file(path, what):
    """queue のファイルを、**種類を確かめてから** 読む。読めなければ `die()`。

    固定パスで開く読み取りにも `lib_task_cards` のガードを当てる (Codex 8 巡目
    P2)。t016 で入れた判定は `tasks/` を *列挙して* 読む経路にしか無く、
    ここ (`load_task` / `load_mission`) は素の `open()` のままだった。

    列挙するかどうかは害の大きさを変えない。これらは `with_lock()` の内側で
    呼ばれるので、書き手のいない FIFO 1 枚で **キューロックを握ったまま**
    止まる —— 止まるのはその mission ではなく、`plan.sh` 全体である。

    待ち時間に上限を付けるのではなく種類で弾くのは、待てば読めるものが 1 つも
    無いから。queue のファイルは通常ファイルしかありえない。

    ※ `load_state()` には **同じ判定を入れていない**。明示的な取引で、理由は
      `knowledge/empty-vs-unobservable.md` §4 にある (そこが
      `tests/test_retirement.py` の回帰テストを成立させている唯一の停止点)。
    """
    text, problem = try_read_queue_file(path)
    if problem is not None:
        die(f"{what}: {problem}")
    return text


def load_mission(slug):
    path = mission_yaml_path(slug)
    if not os.path.exists(path):
        die(f"mission '{slug}' not found at {path}")
    text = read_queue_file(path, 'mission file')
    try:
        return parse_yaml(text, source=path)
    except ValueError as e:
        die(f"failed to parse {path}: {e}")


def save_mission(slug, data):
    """mission.yaml を書く。`with_lock()` の中でだけ呼べる。"""
    txn = _txn()
    txn.write_mission(slug, data)
    _AUDIT_OTHER_ROWS.append((slug, None))


def create_mission(slug, data):
    """**新規作成**の mission.yaml を書く (排他。init 用)。既存の mission.yaml は置き換えない (t037)。"""
    txn = _txn()
    try:
        txn.create_mission(slug, data)
    except _STORE.AlreadyExists as e:
        die(f"[plan.sh init] {e} — 何も書いていません")
    _AUDIT_OTHER_ROWS.append((slug, None))


def _load_task_from_path(path):
    """`path` の task card を `(meta, body)` にする。見つかる場所 (active mission /
    archive) を問わない —— 呼び出し側が解決済みのパスを渡す (`load_task()` /
    `cmd_reap_orphan_assignment`)。"""
    text = read_queue_file(path, 'task card')
    try:
        return parse_frontmatter(text, source=path)
    except ValueError as e:
        die(f"failed to parse {path}: {e}")


def load_task(slug, task_id):
    path = task_path(slug, task_id)
    if not os.path.exists(path):
        die(f"task '{task_id}' not found in mission '{slug}'")
    return _load_task_from_path(path)


def save_task(slug, task_id, meta, body):
    """task card を書く。`with_lock()` の中でだけ呼べる。

    監査ログの `from_status` は**書く直前にロックの中で読み直した**カードの status
    (無い・読めない = None)。`to_status` は書いた status。Result / 理由 / 本文は記録しない。
    """
    txn = _txn()
    try:
        prev_meta, _prev_body = txn.load_card(slug, task_id)
        from_status = prev_meta.get('status')
    except _STORE.StoreError:
        from_status = None
    txn.write_card(slug, task_id, meta, body)
    txn.record(slug, task_id, from_status, meta.get('status'),
               generation=meta.get('started_at'))
    _AUDIT_TASK_ROWS.append(task_id)


def create_task(slug, task_id, meta, body):
    """**新規作成**の task card を書く (排他: 既に在る・在るか確かめられないなら書かずに die)。

    `save_task` は上書きが前提 (status の遷移)。add のように「新しい card のつもり」で書く経路は
    こちら。回復が失敗して採番が古いままでも、既存の card を置き換えない (t037)。
    """
    txn = _txn()
    try:
        txn.create_card(slug, task_id, meta, body)
    except _STORE.AlreadyExists as e:
        die(f"[plan.sh] {e} — 何も書いていません")
    txn.record(slug, task_id, None, meta.get('status'), generation=meta.get('started_at'))
    _AUDIT_TASK_ROWS.append(task_id)


def list_tasks(slug, base_dir=None, quiet=False):
    """Return list of (meta, body) sorted by tNNN.

    読み取りの規則そのものは `scripts/lib_task_cards.py` にある —— parser、
    「識別子はファイル名であって frontmatter の `id` 欄ではない」、信用できない
    カードを `[破損]` として保留する形の 3 点セットで、dispatcher.sh も同じ
    モジュールを読む。ここはそれを mission の slug で呼ぶだけの薄い層である。

    別々のコードで同じ queue を読んでいたのが Codex 5 巡目 P2 の指摘で、そのとき
    ズレは「`plan.sh` は受理して ready と表示するカードで、dispatch サイクルが
    `KeyError` を出して全 mission の割り当てが止まる」という形で出た。

    quiet=True は「同じ実行の中で 2 回目以降に読む」呼び出し用。破損した task に
    ついての hint 付き警告は 1 回出れば十分で、コマンド本体と task-graph の生成が
    同じ警告を二重に出すと、読む側は 2 件壊れていると誤読する。
    """
    tdir = base_dir if base_dir else tasks_dir(slug)
    return _TASK_CARDS.list_task_cards(tdir, warn=None if quiet else _warn_task_card)


def _warn_task_card(msg):
    """lib_task_cards からの 1 件の警告を plan.sh の顔で出す。"""
    print(f"[plan.sh warn] {msg}", file=sys.stderr)


# ---------------------------------------------------------------------------
# Dependency readiness — 「依存が満たされた」の唯一の定義
# ---------------------------------------------------------------------------
#
# 規則の本体は scripts/lib_dep_rules.py にある。pull / task-graph / dispatcher
# の 3 者が同じ 1 つの定義を読むためで、経緯と「なぜフォールバックを置かない
# のか」はそのファイルの docstring に書いてある。
#
# 読み込みは `_load_scripts_module()` 経由 (どこから読むか・なぜ try で包まない
# かは、その定義の上のコメントにまとめてある)。

_DEP_RULES = _load_scripts_module('lib_dep_rules')
# PR の CI の記録 (dispatcher が registry/ci/ に書く) を読む口。plan.sh は gh を呼ばない・記録を書かない (knowledge/ci-status.md)。
_CI_STATUS = _load_scripts_module('lib_ci_status')
# board.html (止まっている所と依存の図) を描く純粋関数。依存の判定は持たず、ここ (plan.sh) が lib_dep_rules から作った値を渡す。
_TASK_BOARD = _load_scripts_module('lib_task_board')


def ci_status_line(slug, task_id, task):
    """status に出す CI の 1 行 / None (記録が無い・読めない・PR 無し・card の pr_number / scope と違う記録)。
    `task` は card の meta (pr_number / pr_repo / target_dir)。表示だけなので失敗は出さないだけ。"""
    try:
        rec = _CI_STATUS.read_record(registry_dir(), slug, task_id, pr_number=task.get('pr_number'),
                                     scope=_CI_STATUS.pr_scope(task))
        return _CI_STATUS.format_line(rec, time.time())
    except Exception:
        return None


def ci_task_graph_field(slug, task_id, task):
    try:
        rec = _CI_STATUS.read_record(registry_dir(), slug, task_id, pr_number=task.get('pr_number'),
                                     scope=_CI_STATUS.pr_scope(task))
        return _CI_STATUS.task_graph_ci(rec)
    except Exception:
        return None

HELD_DEP_STATUSES = _DEP_RULES.HELD_DEP_STATUSES
unmet_dependencies = _DEP_RULES.unmet_dependencies
find_dependency_cycle = _DEP_RULES.find_dependency_cycle
card_dependencies = _DEP_RULES.card_dependencies
declared_dependencies = _DEP_RULES.declared_dependencies

#: 「終了した」task の status (t009 / backlog #34: `reap-orphan-assignment` が
#: assignment を撤去してよい対象)。dispatcher.sh の `RELEASED_WORK_STATUSES` と同じ
#: 集合で、両方とも lib_task_status.RELEASED_WORK_STATUSES を参照する (1 か所)。
#: `needs_director` はこの集合には **含めない** (S4 まではここが `reap-orphan-assignment` の
#: 判定そのものだった)。撤去してよい status の集合は今は `lib_state_store.is_orphan_target()`
#: (手放し済み = この集合 ∪ needs_director ∪ worker の無い pending) が持ち、回復 (R-2) と
#: reap が同じ定義を使う: needs_director に遷移するコマンド (needs-director / retire) は自分で
#: assignment を撤去するので、それでも枠が残っているのは「そのコマンドが途中で落ちた」以外に
#: 説明の無い組で、card が正本として言っている (設計 §2.3)。
#: この集合は「手放し済み」の意味だけで、依存の解釈 (lib_dep_rules) や task-graph が使う。
ORPHAN_ASSIGNMENT_FINISHED_STATUSES = _TASK_STATUS.RELEASED_WORK_STATUSES


def held_dependency_hint(task_id, held, slug):
    """保留 (failed の依存) を見た人が、次に何を打てばよいか分かる 1 行。

    保留が「永久保留」という別の outage にならないための出口の案内。status
    (要約 / 詳細) と pull の診断が同じ文面を使う (別々に書くと、解除コマンドの
    綴りが片方だけ古くなる)。

    **`slug` は必須 (既定値なし)**。task ID は mission ごとの自動採番なので別 mission
    に同じ `tNNN` が普通にあり、`--mission` の無いコマンドは default_mission の
    task を解除する / skip する。出した文面をそのまま打つと別の task が解除され、
    意図した task は保留のまま —— 出口の案内が罠になる (Codex PR #217 P1)。
    呼び忘れを黙って許す既定値を置かず、渡し忘れた経路は呼んだ瞬間に落ちる。
    """
    return (
        f"HELD: 依存 {', '.join(held)} が failed — Director の判断待ち。"
        f"進めるなら `plan.sh release-dep {task_id} --mission {slug}` "
        f"(fix が要るなら task を足す / "
        f"中止なら `plan.sh update {task_id} --mission {slug} --status skipped`)"
    )


# ---------------------------------------------------------------------------
# herdr-task-graph 連携（任意の付加機能）
# ---------------------------------------------------------------------------
#
# active mission の全 task を herdr plugin `herdr-task-graph` の入力形式で
# 書き出す。crewvia はこの plugin が無くても完全に動く — 生成の失敗も、生成を
# 止めたことも、plan.sh の終了コードや動作を一切変えてはいけない。
#
# 生成を呼ぶのは queue を書き換えるサブコマンドの **後** (キューロックの外)。
# 常駐プロセスは増やさない。dispatcher のサイクルにも載せない — dispatcher が
# 死んでいる間こそ「今どうなっているか」を見たいのに、そこに載せると更新が
# 止まるため。

#: queue を書き換えるサブコマンド = 生成を呼ぶ経路。正は冒頭の usage 行と
#: 末尾の dispatch テーブル (tests/test_task_graph.py が突き合わせる)。
QUEUE_MUTATING_SUBCOMMANDS = {
    'init', 'add', 'pull', 'done', 'needs-director', 'fail', 'update', 'retry', 'reopen', 'release-dep',
    'retire', 'reap-orphan-assignment',
    'ready-for-verification', 'verifying', 'snapshot', 'verify-result', 'review', 'launch', 'archive',
}

#: queue を読むだけのサブコマンド = 生成を呼ばない経路。
#: `task-graph` 自身もここ (queue は書き換えず、生成物だけを書く)。
QUEUE_READONLY_SUBCOMMANDS = {
    'lint', 'status', 'resync', 'dashboard-data', 'task-graph', 'board', 'resolve-mission', 'store-check', 'history', 'pr-base', 'resolve-pr', 'ci-gate',
    'model-for',
}

#: crewvia の status → (plugin の status, title に付ける印)。
#: plugin 側は 6 状態 (done/running/blocked/ready/waiting/failed) しか持たない
#: ので、同じ状態に畳まれるものは印で見分ける。`pending` だけは依存の状態で
#: ready / waiting に分かれるため、ここではなく build_task_graph() が決める。
TASK_GRAPH_STATUS_MAP = {
    'done':                   ('done',    None),
    'verified':               ('done',    None),
    'skipped':                ('done',    '[skip]'),
    'in_progress':            ('running', None),
    'verifying':              ('running', None),
    'failed':                 ('failed',  None),
    'verification_failed':    ('failed',  '[検証NG]'),
    # (c) blocked_reason 付きで明示的に止められている
    'blocked':                ('blocked', '[停止]'),
    # (b) 人間の判断待ち。(a) 依存待ち (= waiting) とは plugin の状態そのもので
    #     分かれ、(c) とは印で分かれる。
    'needs_director':         ('blocked', '[要判断]'),
    'needs_human_review':     ('blocked', '[要判断]'),
    'ready_for_verification': ('blocked', '[要判断]'),
    # パース失敗。title は list_tasks が既に `[破損] ...` にしている。
    CORRUPT_TASK_STATUS:      ('failed',  None),
}

#: 表に無い status。done にも ready にも倒さない — 「進んでよい」と読める側に
#: 倒すと、知らない状態が黙って実行可能に見える。
TASK_GRAPH_UNKNOWN = ('blocked', '[status不明]')

#: ペインを持たない実行者に回る skill。`pane_match` は「この task が今どのペイン
#: で動いているか」を plugin に教える欄なので、ペインが存在しない実行者に対して
#: 名前を書くのは、当たらないだけでなく事実として誤りになる。
#:
#: `codex-review` は dispatcher が kai-review.sh を `nohup` + detached process
#: group で起動する (dispatcher.sh CODEX_REVIEW_SKILLS)。mux のペインは作られ
#: ないので、Kai-codex というペインはどこにも無い。QA t002 の指摘 F-1c は
#: `Kai-codex-worker` と書かれていたことだが、正しい名前に直すのではなく欄ごと
#: 出さないのが正解 —— 正しい名前に直しても、当たらないことは変わらない。
PANELESS_SKILLS = {'codex-review'}

#: pane_match を出してよい status (allowlist)。「この card にまだ Worker が
#: 就いている」と plan.sh 自身が言える状態だけを並べる。
#:
#: 除外側を数える書き方 (`TERMINAL_STATUSES に無ければ出す`) では足りない。
#: `cmd_fail` は **完了を記録しつつ `worker` 欄を残す** ので、`failed` の card は
#: 終わったあとも Worker 名を持ち続ける。`verification_failed` /
#: `corrupted` も同じで、いずれも TERMINAL_STATUSES には入っていない。crewvia は
#: Worker 名を使い回すので、それらに pane_match を出すと **無関係な task の
#: ペイン** を指す。`pending` は `--reset` が worker を消すので通常は空だが、
#: 残っていても「誰も就いていない」が正しい。
#:
#: 知らない status は出さない側に倒れる (allowlist なので既定が除外)。
#: 中身は lib_task_status の 2 集合の和: card がまだ Worker のものである status
#: (in_progress / ready_for_verification / verifying / needs_human_review —
#: assignment は撤去されない) と、判断待ち (needs_director — assignment は撤去される
#: が card の worker は残る。t001)。
TASK_GRAPH_PANE_STATUSES = (
    _TASK_STATUS.ASSIGNMENT_HOLDING_STATUSES | _TASK_STATUS.WAITS_ON_DIRECTOR_STATUSES
)


def task_graph_enabled():
    """停止スイッチ。`CREWVIA_TASK_GRAPH=0` で生成を完全に止める。

    生成は plan.sh の queue 変更経路すべてに乗り、全 Worker と両デーモンが叩く。
    「重い・壊れた」が分かったときに revert PR しか道が無い状態にしないための
    退避路であって、plugin の有無とは別の話。
    """
    return os.environ.get('CREWVIA_TASK_GRAPH', '1').strip().lower() not in (
        '0', 'false', 'off', 'no',
    )

#: assignment が無くても pane_match を出してよい status (`task_graph_assignment_holds`)。
#: `plan.sh needs-director` が assignment を外すので、判断待ちはここに入る。
TASK_GRAPH_PANE_WITHOUT_ASSIGNMENT = {'needs_director'}


def task_graph_repo_root():
    """生成物を置くリポジトリ。`CREWVIA_REPO_ROOT` を優先する。

    REPO_ROOT はスクリプトの位置 (`dirname $0/..`) で決まるので、Worker が
    worktree 側の plan.sh を叩くと worktree の registry を指す。そこに書くと、
    Director が開いているファイルは Worker の pull / done では一切更新されない
    — このミッションの中心価値だけが、隔離テストには映らない形で失われる。
    plan.sh は既に retirement_reservation() と cmd_done の bump-task-count で
    同じ優先順を使っている。
    """
    return os.environ.get('CREWVIA_REPO_ROOT') or REPO_ROOT


def task_graph_path():
    """生成物のパス。`CREWVIA_TASK_GRAPH_FILE` で上書きできる。

    既定は `<root>/registry/task-graph/tasks.json` — crewvia 側を正とし、plugin
    の config dir からここへ symlink させる (`HERDR_TASKS_FILE` は稼働中の
    herdr のペインに届かない: knowledge/task-graph.md)。plugin の config dir に直接書く
    案は採らない: 書き先が plugin の内部レイアウトに依存し、plugin が無い環境や
    別バージョンで壊れる。crewvia の中に置けば、plugin が無くても
    `plan.sh task-graph` の出力として意味を持つ。
    """
    explicit = os.environ.get('CREWVIA_TASK_GRAPH_FILE', '').strip()
    if explicit:
        return os.path.abspath(os.path.expanduser(explicit))
    return os.path.join(task_graph_repo_root(), 'registry', 'task-graph', 'tasks.json')


def task_graph_queue_matches_root():
    """今いじっている queue が、生成物を置くリポジトリの queue かどうか。

    本番では start.sh が `CREWVIA_QUEUE=$CREWVIA_REPO_ROOT/queue` を必ず export
    するので、この条件は常に成り立つ。成り立たないのは `CREWVIA_QUEUE` だけを
    別の場所に向けた実行 (隔離テストなど) で、そのとき本体の registry を
    上書きすると Director が開いているファイルにテスト用の queue が映る。
    書き先を明示された場合 (`CREWVIA_TASK_GRAPH_FILE`) は呼び出し側の意図が
    はっきりしているので、この判定は挟まない。
    """
    if os.environ.get('CREWVIA_TASK_GRAPH_FILE', '').strip():
        return True
    try:
        expected = os.path.join(task_graph_repo_root(), 'queue')
        return os.path.realpath(QUEUE_DIR) == os.path.realpath(expected)
    except OSError:
        return False


def _task_graph_worker(meta):
    """task の `worker` 欄を Worker 名として読む。無ければ None。

    `plan.sh update --worker null` が `worker: "null"` (引用符付きの文字列) を
    書く既知の事故があるので、文字列としての null も不在として扱う。
    """
    worker = meta.get('worker')
    if not isinstance(worker, str):
        return None
    worker = worker.strip()
    if not worker or worker.lower() in ('null', 'none', '~'):
        return None
    return worker


def task_graph_assignment_holds(worker, slug, task_id, status=None):
    """`queue/assignments/<worker>` が、いまこの task を指しているか。

    card の `worker` 欄は **履歴** で、crewvia は Worker 名を使い回す。だから
    「いまどのペインに居るか」を card だけから決めると、名前の使い回しの分だけ
    必ず誤る。`queue/assignments/<agent>` は crewvia が「存在 = busy / 不在 =
    idle」を表すために持っている一行の事実なので、pane_match の根拠はそちらに
    置く (status の allowlist との **AND**)。

    撤去を伴う判定ではないので classify_assignment() の世代照合までは要らない。
    ここで問うているのは「この名前の Worker が、いまこの card に就いているか」
    だけで、後任か先任かで pane の宛先は変わらない。

    読めない・無い・別の task を指している — どれも「分からない」ではなく
    **出さない** に倒す。pane_match が無ければ plugin はペインを結び付けない
    だけだが、間違った pane_match は無関係なペインを指す。

    唯一の例外 (t001 / backlog #13): `needs_director` の card は、assignment が
    **本当に無い** (ENOENT) ときも出す。`plan.sh needs-director` が assignment を
    外すので、判断待ちの Worker は常に「無い」— これを弾くと、Director がいちばん
    ペインに飛びたい node だけが実運用で pane_match を失う。代償は、名前を使い回した
    別の Worker が idle で居るとき、その pane を指しうること (別の task に就いて
    いれば assignment が指す先が違うので出ない)。読めない assignment は「無い」では
    ないので、この例外にも入らない。
    """
    if agent_name_problem(worker):
        return False
    path = os.path.join(ASSIGNMENTS_DIR, worker)
    # 素の open() だと、置き違えた FIFO 1 枚で task-graph の生成が返らなく
    # なる (t018)。読めないときは「出さない」に倒す —— 上の docstring の通り。
    text, problem = try_read_queue_file(path)
    if problem is not None:
        return status in TASK_GRAPH_PANE_WITHOUT_ASSIGNMENT and _is_enoent(path)
    return text.strip() == f'{slug}:{task_id}'


def _is_enoent(path):
    """`path` が本当に無いか。`EACCES` など観測できなかった場合は False
    (`exists()` は両者を潰すので使わない)。"""
    try:
        os.lstat(path)
    except FileNotFoundError:
        return True
    except OSError:
        return False
    return False


def break_dependency_cycles(nodes):
    """循環を閉じている辺だけを落とし、落とした側の title に印を残す。

    plugin の `load_config` は循環を見つけると `ValueError` を投げ、**ファイル
    全体** を拒否する。つまり 1 つの mission の循環が、他の mission も含めた
    全 DAG を表示不能にする。そして crewvia 側はいま循環を作れてしまう:
    `plan.sh lint` は FAIL にするが `plan.sh update --blocked-by` は rc=0 で
    通すので、普通の操作で可視化が全滅しうる。

    採ったやり方は、list_tasks が破損 task を `[破損]` 疑似ステータスで隔離する
    のと同じ —— **壊れているところだけを隔離して、残りは今までどおり見せる**。
    task は 1 つも消さず、落とすのは循環を閉じている辺だけにする。

    落とす辺は DFS の後退辺 (いま辿っている経路上の node に戻る辺) で決める。
    後退辺だけが循環を閉じるので、これを外せば必ず非循環になり、外す数も最小で
    済む。自己依存 (t001 → t001) も後退辺として同じ経路で落ちる。走査順は
    `nodes` の順 (= list_tasks の順) に固定なので、同じ入力なら必ず同じ結果。

    status は触らない。循環している task は実際に pull できない (依存が永久に
    満たされない) ので、辺を落とす前に決まった `waiting` が事実のまま正しい。
    落とした辺は `[循環依存: <id>]` として title に出す —— dangling を
    `[依存不明: ...]` で見せるのと同じで、消した情報を黙って消さないため。

    全 mission の node をまとめて渡してよい。`depends_on` は同じ slug で修飾されて
    いるので辺は mission をまたがず、どの mission の DFS も他の mission に入って
    いけない。つまり 1 回の走査が mission ごとの走査そのものであり、「壊れた
    mission だけを隔離する」はこの形でも変わらず成り立つ。
    """
    by_id = {n['id']: n for n in nodes}
    WHITE, GREY, BLACK = 0, 1, 2
    color = {node_id: WHITE for node_id in by_id}
    cut = {}

    for root in [n['id'] for n in nodes]:
        if color[root] != WHITE:
            continue
        color[root] = GREY
        stack = [(root, iter(list(by_id[root]['depends_on'])))]
        while stack:
            node_id, deps = stack[-1]
            descended = False
            for dep in deps:
                if dep not in by_id:
                    continue
                if color[dep] == GREY:
                    # 後退辺 — この辺が循環を閉じている。
                    cut.setdefault(node_id, set()).add(dep)
                elif color[dep] == WHITE:
                    color[dep] = GREY
                    stack.append((dep, iter(list(by_id[dep]['depends_on']))))
                    descended = True
                    break
            if not descended:
                color[node_id] = BLACK
                stack.pop()

    for node_id, dropped in cut.items():
        node = by_id[node_id]
        node['depends_on'] = [d for d in node['depends_on'] if d not in dropped]
        node['title'] = (
            '[循環依存: ' + ', '.join(sorted(dropped)) + '] ' + node['title']
        )
    return nodes


#: task が 1 件も無いときに置くプレースホルダの id。`<slug>:<tNNN>` 形式の実 id
#: とは別物にしてあるが、そもそも「他に node が 1 つも無い」ときにしか置かない
#: ので、id が衝突することは構造上ありえない。
TASK_GRAPH_EMPTY_ID = 'crewvia:no-active-tasks'


def task_graph_placeholder(slugs):
    """task が 0 件のときに置く、node 1 件だけのグラフの中身を返す。

    plugin は `tasks` が空だと `ValueError: tasks must be a non-empty array` で
    ファイル全体を拒否する。そして task 0 件は異常ではない —— **最後の mission
    を archive した直後、つまりミッションとミッションの間の普通の状態** がまさに
    それで、起動なら例外、稼働中なら `r` (reload) がエラー表示になる。通常運用で
    必ず通る状態なので、ここで壊れるのは許容できない。

    採れた道は 3 つあった。(1) ファイルを書かない、(2) 前回の内容を残す、
    (3) プレースホルダを 1 件置く。

    (1) と (2) は言い方が違うだけで、ディスク上の結果は同じ —— 画面には
    *もう存在しない* mission の DAG が、現在の姿として出たままになる。グラフは
    「今どうなっているか」を見るためのものなので、古い姿を現在として見せるのは、
    何も見せないより悪い。しかも直前が最後の mission の完了直後なら、全部 done
    の画面が次のミッションが始まるまで延々と残る。

    採ったのは (3)。ファイルは常に妥当で、常に現在を映し、「今は何も無い」が
    まさにそう読める形で出る。status は `blocked`: 実行可能に読める側 (`ready`)
    にも、完了したと読める側 (`done`) にも倒さない —— TASK_GRAPH_UNKNOWN と
    同じ理由で、偽の node が動かせる / 終わっていると見えるほうが害が大きい。
    """
    if not slugs:
        reason = 'active mission がありません'
    else:
        reason = 'active mission に task がありません (' + ', '.join(slugs) + ')'
    return {
        'id': TASK_GRAPH_EMPTY_ID,
        'title': '[表示する task なし] ' + reason,
        'depends_on': [],
        'status': 'blocked',
    }


#: mission slug 先頭の日付 (`YYYYMMDD-`) を落として短いタブ名にする。
_TASK_GRAPH_SLUG_DATE_RE = re.compile(r'^\d{8}-')


def task_graph_group_title(slug):
    """`groups[].title` に出す表示名 (herdr-task-graph 0.4.0 のタブ列)。

    mission.yaml の `title` は日本語の説明文 (例:
    「herdr-task-graph をミッションごとのページに分けて切り替える」) で、
    タブ幅に収まらない。機械的な要約は当てにならないので、確実に短く済む
    slug 由来にした —— 先頭の日付を落とすだけで `20260929-task-graph-pages`
    は `task-graph-pages` になる。日付が無い slug、日付だけの slug はそのまま
    (空にはしない)。
    """
    return _TASK_GRAPH_SLUG_DATE_RE.sub('', slug) or slug


#: id が使えなかった node に振り直す id の土台。実 id は `<slug>:<tNNN>` なので、
#: この形と衝突することはない。
TASK_GRAPH_UNUSABLE_ID = 'crewvia:id-unusable'


def _free_task_graph_id(base, used):
    """`used` に無い id を `base` から作る。"""
    candidate = base
    n = 1
    while candidate in used:
        n += 1
        candidate = f'{base}#{n}'
    return candidate


def isolate_untrustworthy_ids(nodes):
    """id を理由に plugin がファイル全体を捨てる 2 条件を、node を消さずに潰す。

    plugin の `load_config` は id が空でも重複していても **ファイル全体** を
    捨てる。1 枚のカードの事情で全 mission の DAG が消えるという、t010 の循環・
    空配列とまったく同じ型の巻き添えである。

    既知の発生源 (frontmatter の id の名乗り替え) は list_tasks が塞いだので、
    ここはその後ろに立つ最後の関門である。**今はここより手前で潰れている** —
    それでも置くのは、node を作る経路が増えたときに、増やした側が気付かないまま
    ファイル全体を落とせてしまう形を残さないため。ゲートを通る限り publish 物が
    契約を満たす、と言い切れることに意味がある。

    潰し方は隔離であって削除ではない。node は消さず、id を衝突しない形に振り直し、
    何が起きたかを title に残す。黙って落とすと、その task が DAG から消えた理由
    が誰にも分からなくなる。status は `blocked` に倒す —— どのカードなのか言えない
    node が `ready` (動ける) や `done` (終わった) に見えるほうが害が大きい。
    """
    used = {n.get('id') for n in nodes
            if isinstance(n.get('id'), str) and n.get('id')}
    seen = set()
    for node in nodes:
        node_id = node.get('id')
        if not isinstance(node_id, str) or not node_id:
            mark = '[id不正]'
            node_id = _free_task_graph_id(TASK_GRAPH_UNUSABLE_ID, used)
        elif node_id in seen:
            mark = f'[id重複: {node_id}]'
            node_id = _free_task_graph_id(node_id, used)
        else:
            seen.add(node_id)
            continue
        node['id'] = node_id
        node['title'] = mark + ' ' + str(node.get('title') or '')
        node['status'] = 'blocked'
        used.add(node_id)
        seen.add(node_id)
    return nodes


def drop_unresolvable_dependencies(nodes):
    """publish する node のどれも指していない辺を落とし、印を title に残す。

    plugin は解決できない `depends_on` でもファイル全体を捨てる。落とす理由は
    それだけで、落とした事実は隠さない —— 黙って消すと、依存が最初から無かった
    ように見える。status は触らない: 不明な依存は `unmet_dependencies()` の側で
    すでに「満たされていない」と数えられており、waiting のままが事実である。

    印に出す id は、同じ mission の中の依存なら `<slug>:` を外して見せる。
    mission をまたぐ依存だけが修飾付きで出るので、どちらなのかが一目で分かる。
    """
    known = {n['id'] for n in nodes}
    for node in nodes:
        deps = node.get('depends_on') or []
        missing = sorted({d for d in deps if d not in known})
        if not missing:
            continue
        node['depends_on'] = [d for d in deps if d in known]
        own = node['id'].rsplit(':', 1)[0] + ':'
        shown = [d[len(own):] if d.startswith(own) else d for d in missing]
        node['title'] = (
            '[依存不明: ' + ', '.join(shown) + '] ' + str(node.get('title') or '')
        )
    return nodes


def enforce_task_graph_contract(nodes, slugs):
    """publish の直前に立つ唯一のゲート。

    plugin の `load_config` は 4 つの理由で **ファイル全体** を捨てる —— 空の
    tasks、id が空 / 重複、解決できない `depends_on`、依存の循環。どれも 1 つの
    mission (ときに 1 枚のカード) の事情で起きるのに、巻き添えになるのは全
    mission の DAG である。

    **4 つの対処をここに集める理由**: t010 で 2 つ、Codex 4 巡目で 1 つと、理由は
    増え続けている。潰し方が別々の場所に書かれていると、次の 1 件が来たときに
    片方だけ直して穴が開く —— このミッションとその前のミッションで繰り返し起きた
    型そのものである。「ここを通った node は plugin が受け取れる」とゲート 1 つで
    言い切れる形にしておけば、次の 1 件もここに足すしかなくなる。

    順番には意味がある。

    1. **id** が先。以降の処理はどれも `{n['id']: n}` の形で node を引くので、
       重複が残っていると片方が黙って消える。
    2. **解決できない辺** を落としてから、
    3. **循環** を切る。循環の判定は辺が全部解決している前提で書いてある。
       切るのは後退辺だけなので、node は 1 つも減らない。
    4. **空** は最後。1〜3 は node を減らさないので、空になりうるのは入力が
       最初から空だったときだけである。
    """
    nodes = isolate_untrustworthy_ids(nodes)
    nodes = drop_unresolvable_dependencies(nodes)
    nodes = break_dependency_cycles(nodes)
    if not nodes:
        nodes = [task_graph_placeholder(slugs)]
    return nodes


_LIB_MUX = None


def task_graph_pane_id(worker):
    """Worker のペインの `pane_id`。確かに言えるときだけ返し、他は None。

    根拠は `registry/mux/<Worker>-worker.json` (start.sh が Worker 起動時に
    書く spawn 記録)。**herdr には触れない** — 記録と /proc を読むだけで、
    `lib_mux.recorded_herdr_pane_id()` が「記録の server がまだ生きているか」
    (= その pane id が今の server の世代のものか) まで見る。ロックも取らない
    (`.records.lock` を待つと、`retire --no-wait` 経由で watchdog が同期で
    待たされる)。書き手は in-place の書き込みなので半端な読み取りはあるが、
    JSON として読めなければ None になるだけ。

    None のとき呼び出し側は `pane_id` を書かず、従来の `pane_match` だけが残る。
    **どんな失敗でも生成全体を落とさない** — ペインへ飛べることは付加機能で、
    図が描けることのほうが上。
    """
    global _LIB_MUX
    try:
        if _LIB_MUX is None:
            _LIB_MUX = _load_scripts_module('lib_mux')
        return _LIB_MUX.recorded_herdr_pane_id(
            f'{worker}-worker', repo_root=task_graph_repo_root())
    except Exception as e:      # noqa: BLE001 — 上の docstring の通り。
        print(f'[plan.sh] task-graph: {worker} の pane_id を解決できない '
              f'({type(e).__name__}: {e}) — pane_match だけを書く', file=sys.stderr)
        return None


def build_task_graph(state):
    """active mission 全部を plugin の入力形式に変換する。

    ここは翻訳だけを行う。plugin が受け取れる形にする責任は
    `enforce_task_graph_contract()` が 1 つで持つ。

    id は `<slug>:<tNNN>` に修飾する。mission をまたぐと t001 が衝突するため。
    `depends_on` も同じ修飾で解決する (blocked_by は mission 内の id)。
    """
    # 同じ slug が 2 回並んでいても mission は 1 つ。state.yaml は復旧手順で手を
    # 入れるファイルなので、2 行になること自体は起こる。落とさずに素通しすると
    # **全 node が 2 つずつ** 出て、ファイルが丸ごと読めなくなる。
    slugs = []
    for s in (state.get('active_missions') or []):
        if s and s not in slugs:
            slugs.append(s)
    nodes = []
    # groups[].id と順番だけをここで確定する。0 件の mission を除くのは、その
    # mission が実際に 1 node も出さなかった (下の mission_nodes が空だった)
    # ときだけ —— enforce_task_graph_contract() は node を減らさないので
    # (循環は辺を切るだけ、id 重複は振り直すだけ)、この判定はゲート通過後の
    # 結果とも一致する。唯一の例外は「全 mission 合わせて 0 node」で、その
    # ときはプレースホルダ 1 件だけが出て、どの mission にも属さない —— ここで
    # 数えた populated_slugs も同じ結論 (空) になる。
    populated_slugs = []
    for slug in slugs:
        if not os.path.isdir(mission_dir(slug)):
            continue
        mission_nodes = []
        tasks = list_tasks(slug, quiet=True)
        done_ids = {m['id'] for (m, _) in tasks if m.get('status') in TERMINAL_STATUSES}
        task_statuses = {m['id']: m.get('status') for (m, _) in tasks}
        for (meta, _body) in tasks:
            task_id = meta.get('id')
            if not task_id:
                continue
            raw_status = meta.get('status')
            # 1 つも落とさない (`if d` で falsy を捨てると `[null]` が「依存なし」になる)。
            # 形の違う card は読み取りが隔離済みで、ここは 2 枚目の網。
            blocked_by = declared_dependencies(meta.get('blocked_by'))
            if raw_status == 'pending':
                # crewvia 側で READY を導出して明示的に書く。plugin の導出に
                # 委ねると、`failed` の依存を満たされた扱いにする crewvia の
                # 規則が伝わらず、QA FAIL 直後だけ WAIT と表示される。
                verdict = card_dependencies(meta, done_ids, task_statuses)
                if verdict.held:
                    # failed の依存は Director の判断待ち。plugin の 6 状態には
                    # 「判断待ち」が無いので blocked に畳み、印で理由を残す
                    # (needs_director と同じやり方)。waiting のままだと
                    # 「依存が終われば勝手に進む」と読めてしまう。
                    status = 'blocked'
                    marker = f"[保留: {', '.join(verdict.held)} が failed]"
                else:
                    status = 'waiting' if verdict.unmet else 'ready'
                    marker = None
            else:
                status, marker = TASK_GRAPH_STATUS_MAP.get(raw_status, TASK_GRAPH_UNKNOWN)

            title = meta.get('title') or task_id
            if marker:
                title = marker + ' ' + str(title)

            # depends_on は依存が無くても `[]` で必ず出す。省略が許されるかは
            # plugin の schema 次第だが、空リストはどちらの読み方でも通る。
            # 存在しない task への依存をここで落とさないのは、それが plugin の
            # 契約の話であって翻訳の話ではないから —— ゲートが落として印を残す。
            node = {
                'id': f'{slug}:{task_id}',
                # 画面に出す短い名前。plugin が `label` に対応していれば `id`
                # (`<slug>:tNNN`、長くて読めない) の代わりに使う。対応していない
                # 版は未知の欄として無視する。`id` は mission をまたぐ一意性と
                # 依存解決のためにそのまま残す。
                'label': str(task_id),
                # 複数 mission を並べると `label` (`tNNN`) は mission ごとの採番で
                # 重複する。plugin が `group` に対応していれば箱の右端に mission
                # slug の末尾が出て区別できる。対応していない版は未知の欄として
                # 無視する。slug は str なので、plugin の「group は文字列」の検証
                # (満たさないとファイル全体を拒否する) を破らない。
                'group': str(slug),
                'title': str(title),
                'depends_on': [f'{slug}:{d}' for d in blocked_by],
                'status': status,
            }
            worker = _task_graph_worker(meta)
            paneless = bool(set(meta.get('skills') or []) & PANELESS_SKILLS)
            if (worker and not paneless
                    and raw_status in TASK_GRAPH_PANE_STATUSES
                    and task_graph_assignment_holds(worker, slug, task_id, raw_status)):
                # crewvia のペイン名は `<AGENT_NAME>-<ROLE>` (start.sh)。Worker は
                # `<名前>-worker`。終わった task の worker 欄は履歴であって、今
                # そのペインが居る場所ではない (名前は使い回される)。だから
                # 「card がまだ Worker のものだと言っている」(status) と
                # 「公開中の assignment がこの task を指している」(事実) の
                # **両方** が揃ったときにだけ出す。片方でも欠ければ出さない。
                node['pane_match'] = f'{worker}-worker'
                # pane_match は live の herdr の snapshot には当たらない
                # (knowledge/task-graph.md §4-4) ので、spawn 記録の pane_id も
                # 書く。記録が無い・古い・読めないときは書かない (pane_match のまま)。
                pane_id = task_graph_pane_id(worker)
                if pane_id:
                    node['pane_id'] = pane_id
            if raw_status in _CI_STATUS.POLL_STATUSES:
                # PR の CI (dispatcher の記録)。plugin 0.3.0 は未知の欄を無視する。既存の欄は変えない
                ci = ci_task_graph_field(slug, task_id, meta)
                if ci:
                    node['ci'] = ci
            mission_nodes.append(node)

        if mission_nodes:
            populated_slugs.append(slug)
        nodes.extend(mission_nodes)

    nodes = enforce_task_graph_contract(nodes, slugs)

    if len(slugs) == 1:
        title = f'crewvia / {slugs[0]}'
    else:
        title = f'crewvia / {len(slugs)} missions'
    groups = [{'id': slug, 'title': task_graph_group_title(slug)}
              for slug in populated_slugs]
    return {'title': title, 'tasks': nodes, 'groups': groups}


#: publish の直列化ロックを待つ上限 (秒)。付加機能が本体を止めないための上限で
#: あって、直列化の強さではない。flock はプロセスの死で必ず外れるので、ここに
#: 引っかかるのは「publish の途中で生きたまま止まっている実行」がいるときだけ。
TASK_GRAPH_LOCK_WAIT_SECONDS = 10.0
TASK_GRAPH_LOCK_POLL_SECONDS = 0.02

#: 印を触るあいだだけ取る小さなロックを待つ上限 (秒)。本ロックと同じ理由で
#: **必ず有限** にする。保持時間はファイル 1 つの読み書きと flock の解放だけ
#: なので、ここに引っかかるのは「印の区間の中で生きたまま止まっている実行」が
#: 居るときだけである。
#:
#: 秒数を本ロックより小さく取るのは、`retire --no-wait` が watchdog の監視
#: ループから **同期で** 呼ばれるからである。watchdog は Worker の生死を見る
#: 唯一の主体なので、その 30 秒の subprocess タイムアウトまで持っていかれると、
#: その間 Worker を誰も見ていないことになる。最悪経路は「本ロック 10 秒 →
#: 印のロック → (取れた本ロックで publish) → 印のロック」なので、上限の合計は
#: 10 + 2 × 2 = 14 秒 + 走査 1 回分に収まる。
TASK_GRAPH_PENDING_LOCK_WAIT_SECONDS = 2.0

#: 読み直しを繰り返す上限。**通常運用では到達しない安全弁** であって、
#: 受け渡しの仕組みではない。読み直しが 1 回増えるのは「この publish の読み
#: 取りを *始めたあと* に新しい要求が置かれた」ときだけなので、ここに届くには
#: その並びが 32 回続く必要がある (= ロック待ちを諦めた実行が 32 回、毎回
#: 読み取り窓の中に飛び込んでくる)。届いてしまった場合も要求は **消さずに**
#: 残して手を引き、1 行報告する — 黙って落とす経路はどこにも作らない。
TASK_GRAPH_MAX_ROUNDS = 32


def _task_graph_lock_path(path):
    """生成物ごとの直列化ロック。書き先が違う実行同士は競合しない。"""
    return path + '.lock'


def _task_graph_pending_path(path):
    """「ロックを待ち切れず引き返した実行がいる」ことを表す印。"""
    return path + '.pending'


def _task_graph_pending_lock_path(path):
    """印を触るあいだだけ取る小さなロック。"""
    return path + '.pending.lock'


@contextlib.contextmanager
def task_graph_pending_lock(path, wait_seconds=None):
    """印の読み書きと、本ロックの解放とを、並べ替えさせないための小さなロック。

    守るのは印そのものではなく、印と本ロックの **順序** である。受け渡しが
    成立するかどうかは、次の 1 点だけに懸かっている:

        「印が無いことを確認して本ロックを解放する」(保持者) と
        「印を置く」(要求者) が、互いに割り込めないこと。

    割り込めると、確認と解放のあいだに置かれた印を保持者が見ないまま手を引き、
    要求者はもう誰も待っていないロックを諦めて帰る。その印は次に誰かが queue を
    触るまで誰にも消費されず、**最後の queue 変更が無期限に見えないまま残る**。

    そこで保持者は「確認 → 解放」をこのロックの中でまとめて行い、要求者は
    「印を置く」をこのロックの中で行う。どちらが先にこのロックを取ったかで
    順序が必ず決まるので、上の取りこぼしは構造として起きない。

    保持時間はファイル 1 つの読み書きと flock の解放だけで、**キューロックには
    一切触れない**。要求者はこのロックを持ったまま本ロックを待たない (持った
    ままにすると、本ロックの保持者が確認に入れず互いに待つ) 。

    待ちは有限
    ----------
    上の理屈は「このロックがすぐ空く」ことを前提にしているが、**前提が外れた
    ときの倒し方を持たないと、前提そのものが凶器になる**。短いはずのロックを
    期限なしで待つと、区間の中で生きたまま止まっている実行が 1 つ居るだけで、
    以降の queue 変更コマンドが全て無期限に詰まる。可視化は付加機能なので、
    倒す先は「グラフが少し古くなる」でなければならず、「plan.sh が待たされる」
    であってはならない。

    そこで取得は上限付きにし、**取れたかどうかを yield で返す**。取れなかった
    ときにどう倒すかは呼び出し側が決めるが、どちらの呼び出し側も
    **「印を消さない」に倒す** — 消してよいのは「無い」と確認できたときだけで、
    確認できていない以上、消せば要求者の最後の変更がそのまま落ちる。残せば
    次に queue を触った実行が拾うので、失われるのは即時性だけである。

    受け渡しの不変条件は壊れない。区間に入れた者同士の順序は従来どおり flock が
    決めており、上限を足しても「確認と解放が一区間に入る」ことは変わらない。
    変わるのは「区間に入れなかった者が居りうる」ことだけで、入れなかった者は
    印に一切触れないので、置かれた印が消えることも、消えた印が復活することも
    ない。
    """
    if wait_seconds is None:
        wait_seconds = TASK_GRAPH_PENDING_LOCK_WAIT_SECONDS
    lock_path = _task_graph_pending_lock_path(path)
    os.makedirs(os.path.dirname(lock_path) or '.', exist_ok=True)
    lf = open(lock_path, 'a+')
    acquired = False
    try:
        deadline = time.monotonic() + wait_seconds
        while True:
            try:
                fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
                break
            except OSError:
                pass
            if time.monotonic() >= deadline:
                break
            time.sleep(TASK_GRAPH_LOCK_POLL_SECONDS)
        yield acquired
    finally:
        try:
            if acquired:
                fcntl.flock(lf, fcntl.LOCK_UN)
        finally:
            lf.close()


def acquire_task_graph_lock(path, wait_seconds=None):
    """publish を直列化するロックを取る。待ち切れなければ None。

    `wait_seconds=0` は「1 回だけ試す」。要求を置いたあとに、いま保持者が
    居るのかどうかを確かめるために使う (下の refresh_task_graph を参照)。

    **キューロックとは別物で、キューロックの内側からは決して取らない。**
    生成がキューロックの外であることは構造テストで固定されているので、
    2 つのロックの順序が逆転する経路は存在しない。

    上限付きで待つのは、付加機能が本体の動作を変えないため。flock は
    プロセスが死ねば必ず外れるので、死んだ実行が plan.sh 全体を止めることは
    ないが、生きたまま止まっている実行に Worker が巻き込まれる道は塞ぐ。

    None が意味するのは「待ち切れなかった」だけである。ロックファイルを
    用意できない (書き先が壊れている等) は OSError のまま投げる — 生成の
    失敗として 1 行報告される方の経路であって、混ぜると書き先が壊れている
    ときに「publish が混んでいる」と読める嘘の診断が出る。
    """
    if wait_seconds is None:
        wait_seconds = TASK_GRAPH_LOCK_WAIT_SECONDS
    lock_path = _task_graph_lock_path(path)
    os.makedirs(os.path.dirname(lock_path) or '.', exist_ok=True)
    lf = open(lock_path, 'a+')
    deadline = time.monotonic() + wait_seconds
    while True:
        try:
            fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return lf
        except OSError:
            pass
        if time.monotonic() >= deadline:
            lf.close()
            return None
        time.sleep(TASK_GRAPH_LOCK_POLL_SECONDS)


def release_task_graph_lock(lf):
    try:
        fcntl.flock(lf, fcntl.LOCK_UN)
    finally:
        lf.close()


def task_board_path(graph_path):
    """board.html の書き先 = tasks.json の隣 (同じ dir・同じ停止スイッチ・同じ原子的な書き込み)。"""
    return os.path.join(os.path.dirname(graph_path), 'board.html')


def _task_id_sort_key(tid):
    """tNNN を番号順に (t2 < t10)。数字でない id は後ろに文字順。見た目だけ。"""
    m = re.fullmatch(r't(\d+)', str(tid))
    return (0, int(m.group(1)), '') if m else (1, 0, str(tid))


def build_task_board(state):
    """active mission 全部を board 用の dict にする。**queue は読むだけ**。

    依存の「満たされた / 保留」は `card_dependencies()` の答えをそのまま渡す (ここで再判定しない)。
    読めない card (`CORRUPT_TASK_STATUS`) は消さず `unreadable` として残す。
    出す欄は title / status / 依存 / worker / started_at / 理由の 1 行だけ (Result・本文・env は渡さない)。
    """
    slugs = []
    for s in (state.get('active_missions') or []):
        if s and s not in slugs:
            slugs.append(s)
    missions = []
    for slug in slugs:
        if not os.path.isdir(mission_dir(slug)):
            continue
        cards = list_tasks(slug, quiet=True)
        done_ids = {m['id'] for (m, _) in cards if m.get('status') in TERMINAL_STATUSES}
        statuses = {m['id']: m.get('status') for (m, _) in cards}
        tasks = []
        for (meta, _body) in cards:
            tid = meta.get('id') or '?'
            raw_status = meta.get('status')
            deps = [str(d) for d in declared_dependencies(meta.get('blocked_by'))]
            held, unmet = [], []
            if raw_status == 'pending':
                verdict = card_dependencies(meta, done_ids, statuses)
                held = [str(d) for d in verdict.held]
                unmet = [str(d) for d in verdict.unmet]
            # 理由は今の status に対応する欄だけ (古い needs_director_reason が card に残っていても出さない)。
            # needs_director_reason は needs_director への遷移でしか書かれず消されないので、後の status
            # (ready_for_verification / needs_human_review 等) では古い。出すのは WAITS_ON_DIRECTOR_STATUSES だけ
            # (集合リテラルをここに並べない)。
            if raw_status in _TASK_STATUS.WAITS_ON_DIRECTOR_STATUSES:
                reason = meta.get('needs_director_reason')
            elif raw_status == 'blocked':
                reason = meta.get('blocked_reason')
            else:
                reason = None
            reason = str(reason).splitlines()[0] if reason and str(reason).strip() else None
            started = meta.get('started_at')
            tasks.append({
                'id': str(tid),
                'title': str(meta.get('title') or tid),
                'status': str(raw_status),
                'worker': _task_graph_worker(meta),
                'started_at': str(started) if started else None,
                'reason': reason,
                'deps': deps,
                'held': held,
                'unmet': unmet,
                'unreadable': raw_status == CORRUPT_TASK_STATUS,
                'blocks': [],
            })
        # 止まっている task が塞ぐ下流 (列挙は lib_dep_rules の 1 か所)
        graph = {t['id']: t['deps'] for t in tasks}
        for t in tasks:
            if _TASK_BOARD.static_stuck_kind(t):
                t['blocks'] = sorted(_DEP_RULES.downstream_closure(graph, t['id']), key=_task_id_sort_key)
        missions.append({'slug': slug, 'tasks': tasks})
    return missions


#: 直近の write_task_board の失敗 (無ければ None)。自動の生成は読まず、明示の `plan.sh board` だけが見る。
_BOARD_WRITE_ERROR = None

#: 直近の refresh_task_graph が「ロックが取れず、保持者に読み直しを任せて何も書かずに
#: 引き返した」か。自動の生成では正しい (保持者が必ず読み直す) が、明示の `plan.sh board`
#: は「この呼び出しより後の queue が board.html に入った」と言えないので、これを見て
#: パスを印字せず非 0 で終わる。
_TASK_GRAPH_HANDED_OFF = False

#: 直近の refresh_task_graph が「読み直しの印も置けなかった」まま引き返したか。
#: 明示の `plan.sh board` が die の 1 行にこの事実を入れる (warn を別に出さない)。
_TASK_GRAPH_MARK_FAILED = False


def write_task_board(graph_path, state):
    """board.html を書く。失敗しても plan.sh の本体は止めない (tasks.json の失敗と同じ扱い)。"""
    global _BOARD_WRITE_ERROR
    _BOARD_WRITE_ERROR = None
    try:
        missions = build_task_board(state)
        page = _TASK_BOARD.render_board(missions, now_iso(), time.time())
        _atomic_write(task_board_path(graph_path), page)
    except (Exception, SystemExit) as e:
        _BOARD_WRITE_ERROR = e
        print(f"[plan.sh warn] board.html の生成に失敗しました: {e}", file=sys.stderr)


def refresh_task_graph(quiet_unmarked=False):
    """生成物を書き出す。読み取りごと直列化し、tmp + os.replace で置き換える。

    原子的な置換が防ぐのは「半端な JSON を読まれること」だけで、「先に queue を
    読んだ実行が後に書く」入れ替わりは防がない。入れ替わると published な
    グラフは古い姿に巻き戻る。そしてそれは一瞬では消えない: 巻き戻された変更が
    *最後の queue 変更* だった場合、次に誰かが queue を触るまで誤った running が
    居座る。「次のコマンドが直す」は、次のコマンドがある場合の話でしかない。

    そこでロックを取ってから queue を読む。後から入った実行は必ず前の実行の
    publish より後の queue を見るので、最後に書かれる姿は、その時点までに
    commit された queue 変更をすべて含む。ロックはこの生成物専用で、
    **キューロックの保持時間は 1 ミリ秒も伸びない**。

    待ち切れなかった実行は 1 バイトも書かず、読み直しの要求だけを置いて引き返す。
    今 publish している側の読み取りは自分の変更より前かもしれないからである。
    その要求は **必ず誰かに拾われる**。受け渡しは次の 2 つの出口しかなく、
    どちらか一方が必ず成立する:

      (a) 要求を置いたあとに本ロックを取れた → **自分で publish する**。
      (b) 取れなかった → そのとき本ロックを保持している実行が居る。その保持者の
          最終確認は必ずこの要求より後に来る (task_graph_pending_lock の不変
          条件) ので、**保持者が読み直す**。

    (b) が言えるのは、保持者が「要求が無いことの確認」と「本ロックの解放」を
    task_graph_pending_lock の中でまとめて行うからである。確認済みで解放前、
    という中途半端な状態を外から観測できないので、要求を置いた時点でまだ本
    ロックを持っている実行は、まだ確認していないことが確定する。

    読み直しが要るかどうかは、**要求が置かれた時刻と、この publish が queue を
    読み始めた時刻** の比較で決める。読み始めるより前に置かれた要求は、その
    要求者の queue 変更 (要求より前に commit 済み) をこの publish が必ず含む
    ので、消して終わってよい。だからラウンドが増えるのは「読み取り窓の中に
    新しい要求が飛び込んだ」ときだけで、増えたラウンドは毎回、最新の queue を
    publish するという必要な仕事をしている。
    """
    global _TASK_GRAPH_HANDED_OFF, _TASK_GRAPH_MARK_FAILED
    _TASK_GRAPH_HANDED_OFF = False
    _TASK_GRAPH_MARK_FAILED = False
    path = task_graph_path()
    lock = acquire_task_graph_lock(path)
    if lock is None:
        # 1 バイトも書かず、要求だけを残す。置けたかどうかに関わらず (a) を
        # 試す — 取れたなら自分で publish するのが最も確実な出口である。
        marked = _mark_task_graph_pending(path)
        lock = acquire_task_graph_lock(path, wait_seconds=0.0)
        if lock is None:
            if not marked:
                _TASK_GRAPH_MARK_FAILED = True
            if not marked and not quiet_unmarked:
                # (a) も (b) も成立しない唯一の形。印を置けていないので保持者は
                # 読み直さず、この実行の変更は次に queue を触った実行まで映ら
                # ない。**待ち続けるより古いグラフを選ぶ** — 可視化のために
                # plan.sh を止めないことが、この機能の唯一の約束である。
                print(
                    "[plan.sh warn] task-graph: publish を待ち切れず、読み直しの "
                    "要求も置けませんでした — 次の queue 変更まで古い姿が残りえます",
                    file=sys.stderr,
                )
            _TASK_GRAPH_HANDED_OFF = True
            return path  # (b) 保持者が居る。その保持者が必ず読み直す。

    released = False
    rounds = 0
    try:
        while True:
            rounds += 1
            # 読み取りを *始めた* 時刻。これより古い要求は、この publish に
            # 含まれていることが言える (要求者は queue を書き終えてから
            # ロックを待ち、諦めてから要求を置くため)。
            read_started = time.monotonic_ns()
            state = load_state()
            graph = build_task_graph(state)
            _atomic_write(path, json.dumps(graph, ensure_ascii=False, indent=2) + '\n')
            write_task_board(path, state)
            with task_graph_pending_lock(path) as in_section:
                if not in_section:
                    # 区間に入れなかった。**印には一切触れずに** 本ロックだけ
                    # 返す。ここで本ロックを握ったまま待ち続けると、止まるのは
                    # この 1 コマンドではなく、以降の全ての queue 変更コマンド
                    # になる (全員が本ロックの上限を払ったうえで同じ所に詰まる)。
                    #
                    # 消さないので要求は失われない。publish 自体はこの直前に
                    # 済んでいるので、残るのは「この瞬間より後に置かれたかも
                    # しれない要求の反映が、次の queue 変更まで遅れる」だけ。
                    released = True
                    release_task_graph_lock(lock)
                    print(
                        f"[plan.sh warn] task-graph: 読み直しの要求を確認できな "
                        f"かったので手を引きました "
                        f"({TASK_GRAPH_PENDING_LOCK_WAIT_SECONDS}s 待機) — "
                        f"要求は残してあります (次の queue 変更で反映されます)",
                        file=sys.stderr,
                    )
                    return path
                if not _task_graph_pending_outstanding(path, read_started):
                    # 未処理の要求は無い。消してから、同じ区間の中で解放する。
                    _clear_task_graph_pending(path)
                    released = True
                    release_task_graph_lock(lock)
                    return path
                if rounds >= TASK_GRAPH_MAX_ROUNDS:
                    # 病的な混み方。要求は **消さずに** 残して手を引く
                    # (次に queue を触った実行が拾う) + 1 行報告する。
                    released = True
                    release_task_graph_lock(lock)
                    print(
                        f"[plan.sh warn] task-graph: 読み直しが "
                        f"{TASK_GRAPH_MAX_ROUNDS} 回続いたので手を引きました "
                        f"— 読み直しの要求は残してあります "
                        f"(次の queue 変更で反映されます)",
                        file=sys.stderr,
                    )
                    return path
    finally:
        if not released:
            release_task_graph_lock(lock)


def _mark_task_graph_pending(path):
    """読み直しを頼む要求を置く。**置けたら True。** 置けなくても失敗させない。

    時刻は **単調時計** で書く。realtime だと NTP の巻き戻しで「読み取りより
    前に置かれた」と誤読し、未処理の要求を消してしまう。単調時計は同じ機体の
    全プロセスで同じ基準を持つので、プロセスをまたいだ比較にそのまま使える。

    区間に入れなかったときは **書かずに False を返す**。ロックの外から書くと、
    保持者の「確認 → 消去」のあいだに置いた印がそのまま消され、置けたつもりで
    要求が落ちる — 置かないより悪い。戻り値を見た呼び出し側が、(a) も成立
    しなかったときに 1 行報告する。
    """
    try:
        pending = _task_graph_pending_path(path)
        os.makedirs(os.path.dirname(pending) or '.', exist_ok=True)
        with task_graph_pending_lock(path) as in_section:
            if not in_section:
                return False
            with open(pending, 'w') as f:
                f.write(f"{os.getpid()} {time.monotonic_ns()}\n")
            return True
    except OSError as e:
        print(
            f"[plan.sh warn] task-graph: 読み直しの要求を書けませんでした ({e})",
            file=sys.stderr,
        )
        return False


def _task_graph_pending_outstanding(path, read_started):
    """まだ処理されていない読み直し要求があるか。**保持者が pending lock 内で呼ぶ。**

    要求が無ければ False。要求の時刻が読み取り開始より後なら True (この
    publish に入っていないかもしれない)。

    読めない・形が違う要求は True に倒す — 余分な読み直しが 1 回増えるだけで、
    失うものは何も無い。逆に「読めないから無かったことにする」と、要求者の
    最後の変更が消える。

    未来の時刻 (= 再起動をまたいで残った前の boot の残骸) は、要求として扱うと
    永久に True を返し続けるので、処理済みとして消す側に倒す。
    """
    # 「無い」= 要求なし。それ以外 (読めない) は要求が **あるかもしれない**
    # 側に倒す —— 取りこぼすと誰も読み直さなくなるため。区別は `ENOENT` の
    # 1 点だけで、`os.path.lexists()` は使わない (`EACCES` でも False になり、
    # 「要求なし」= 取りこぼす側へ倒れる)。
    text = _TASK_CARDS.read_regular_text_or_unreadable(
        _task_graph_pending_path(path))
    if _TASK_CARDS.is_missing(text):
        return False
    if _TASK_CARDS.is_unreadable(text):
        return True
    raw = text.split()
    try:
        marked = int(raw[1])
    except (IndexError, ValueError):
        return True
    if marked > time.monotonic_ns():
        return False  # この boot のものではない残骸
    return marked >= read_started


def _clear_task_graph_pending(path):
    try:
        os.unlink(_task_graph_pending_path(path))
    except OSError:
        pass


def maybe_refresh_task_graph(subcommand):
    """queue を書き換えたあとに生成を 1 回だけ呼ぶ。失敗しても何も壊さない。

    **キューロックの外から呼ぶこと。** ロック保持中に全 mission の走査を足すと、
    その分だけ全 Worker の pull が待たされる。
    """
    if subcommand not in QUEUE_MUTATING_SUBCOMMANDS:
        return
    if not task_graph_enabled():
        return  # 1 バイトも書かず、ログも出さない
    if not task_graph_queue_matches_root():
        print(
            f"[plan.sh warn] task-graph: CREWVIA_QUEUE ({QUEUE_DIR}) が "
            f"{task_graph_repo_root()}/queue ではないので生成しません "
            f"(書き先を指定するなら CREWVIA_TASK_GRAPH_FILE)",
            file=sys.stderr,
        )
        return
    try:
        refresh_task_graph()
    except (Exception, SystemExit) as e:
        # 黙って捨てない。ただし本体の終了コードには触らない。
        print(f"[plan.sh warn] task-graph の生成に失敗しました: {e}", file=sys.stderr)


# ---------------------------------------------------------------------------
# Locking
# ---------------------------------------------------------------------------

#: 「ロックを取れなかったので 1 バイトも書かなかった」を表す終了コード。
#: 1 (plan.sh 側の異常) とも 3 (前提不成立 = もう何も owed でない) とも区別する。
#: 呼び出し側 — 常駐デーモンの中で待てない経路 — は「次のサイクルで再試行」に
#: 倒せる。3 と混ぜると「もう用は無い」と読まれて後始末の義務が捨てられる。
LOCK_BUSY = 4


#: いま開いているトランザクション (`lib_state_store.Txn`)。`with_lock()` の間だけ入る。
_TXN = None
#: このトランザクションで書いた task card / それ以外 (mission.yaml・state.yaml・assignment) の行の候補。
#: 監査ログは 1 トランザクション = 1 遷移の行にしたいので、card を書いたトランザクションでは
#: card の行だけ (mission.yaml / state.yaml / assignment は `files` に出る)。card を書かなかった
#: トランザクション (init / review / launch / reap-orphan-assignment など) では、
#: task を名指す候補 (assignment) があればそれ、無ければ mission の行を 1 つ出す。
_AUDIT_TASK_ROWS = []
_AUDIT_OTHER_ROWS = []


def _txn():
    """queue へ書くコードが使う Txn。`with_lock()` の外で書こうとしたら実装の誤り —— 黙って
    ロック無しで書かず、その場で落とす (書き込みは全部トランザクションの中、が規約)。"""
    if _TXN is None:
        raise RuntimeError(
            "queue への書き込みは with_lock() の中でだけ行う (lib_state_store の transaction)")
    return _TXN


def audit_actor():
    """監査ログの `actor`。AGENT_NAME (Worker) が無ければ 'unknown' —— Director と
    デーモンは plan.sh から見分けられないので、推測で 'director' と書かない。"""
    return os.environ.get('AGENT_NAME') or 'unknown'


def with_lock(callback, nonblocking=False):
    """キューロックの下で callback を実行する。

    ロックは lib_state_store.transaction() が取る (`queue/.lock`。lib_retirement の
    queue_transaction と同じファイル)。callback が例外なしで終われば、その中で
    `save_task` / `save_mission` / `save_state` が積んだ監査ログの行を**ロックを離す前に**
    追記する。`die()` (SystemExit) や例外で抜けたときは本体の行を書かない
    (knowledge/state-store.md §4)。

    nonblocking=True は「待てない呼び出し側」専用の取得方法である。
    watchdog の retirement は監視ループの中から plan.sh を同期で呼ぶので、
    ブロッキング取得だと**混んでいるキュー 1 つが全 Worker の監視を止める**
    (marker 1 件につき subprocess timeout まで)。デーモンにとっては
    「取れなければ次のサイクルで」の方が正しく、待つ価値のある仕事が無い。
    取れなかった場合は exit LOCK_BUSY で返り、1 バイトも書かない。

    lib の例外は終了コードに写す: LockBusy → LOCK_BUSY (4)、それ以外の StoreError → 1。
    """
    global _TXN
    try:
        _STORE.ensure_dir(QUEUE_DIR)
    except _STORE.StoreError as e:
        die(f"cannot create queue dir {QUEUE_DIR}: {e}")
    try:
        with _STORE.transaction(QUEUE_DIR, op=SUBCOMMAND, actor=audit_actor(),
                                nonblocking=nonblocking) as txn:
            _TXN = txn
            del _AUDIT_TASK_ROWS[:], _AUDIT_OTHER_ROWS[:]
            try:
                _ensure_queue_dirs()
                result = callback()
                if not _AUDIT_TASK_ROWS and not txn.has_body_record and _AUDIT_OTHER_ROWS:
                    rows = (
                        [row for row in _AUDIT_OTHER_ROWS if row[1]]
                        or [row for row in _AUDIT_OTHER_ROWS if row[0]]
                        or _AUDIT_OTHER_ROWS
                    )
                    txn.record(rows[0][0], rows[0][1], None, None)
                return result
            finally:
                _TXN = None
    except _STORE.LockBusy:
        die(
            f"[plan.sh] queue lock {LOCK_FILE} is held by another process "
            f"— --no-wait なので待たずに諦めました (何も変更していません)",
            LOCK_BUSY,
        )
    except _STORE.LockFailed as e:
        die(
            f"{e}\n"
            f"  hint: check write permission on {QUEUE_DIR}, or remove a stale lock file."
        )
    except _STORE.StoreError as e:
        die(f"[plan.sh] {e}")


# ---------------------------------------------------------------------------
# Assignment files — execution identity
# ---------------------------------------------------------------------------
#
# queue/assignments/<agent> は「存在 = busy / 不在 = idle」という一行の事実を
# dispatcher に伝えるファイルである。中身は <mission>:<task> の 1 行で、hooks も
# 同じ 1 行を読んで TASK_ID を復元している。
#
# ただし <mission>:<task> は *実行* を指していない。crewvia は Worker 名を
# ポジションとして使い回すため、同じ card を同じ名前が pull し直すと、後任の
# assignment は先任のものとバイト単位で同一になる。「内容が一致したから消して
# よい」という判定はそこで壊れ、稼働中の後任の assignment を消してしまう。
# assignment を失った Worker は dispatcher から idle に見えるので、これは
# 「動いている Worker を殺す」経路である。
#
# そこで assignment には世代を添えたサイドカー <agent>.identity を並べ、
# 「この実行の assignment か」を内容ではなく実行アイデンティティで判定する。
# サイドカーを別ファイルに分けているのは、本体の 1 行フォーマットを読む既存の
# consumer (hooks/pre-tool-use.sh, hooks/post-tool-use.sh, dispatcher.sh) を
# 壊さないため。いずれも assignments ディレクトリを列挙せず名前で引くだけなので、
# 隣にファイルが増えても影響しない (<agent>.restarting という先例がある)。

ASSIGNMENTS_DIR = os.path.join(QUEUE_DIR, 'assignments')
IDENTITY_SUFFIX = _STORE.IDENTITY_SUFFIX

#: 「前提が外れたので 1 バイトも書かなかった」を表す終了コード。
#: 0 (書いた) とも 1 (plan.sh 側の異常 → 呼び出し側はリトライすべき) とも
#: 区別できるようにしてあるので、呼び出し側は保留に倒せる。
PRECONDITION_UNMET = 3

# classify_assignment() の判定結果。撤去してよいのは ASSIGN_MINE だけ。語彙と判定は
# lib_state_store (vNext 01a S3) が持つ。ここは同じ値を名前で参照するだけ。
ASSIGN_MINE = _STORE.ASSIGN_MINE                  # この実行が公開した assignment
ASSIGN_ABSENT = _STORE.ASSIGN_ABSENT              # そもそも公開されていない
ASSIGN_OTHER_TASK = _STORE.ASSIGN_OTHER_TASK      # 別の task を指している
ASSIGN_SUCCESSOR = _STORE.ASSIGN_SUCCESSOR        # 同じ task の別の実行 (後任) のもの
ASSIGN_UNVERIFIABLE = _STORE.ASSIGN_UNVERIFIABLE  # 世代を読めない (旧形式 / 破損)

#: assignments ディレクトリで別の意味を持つ suffix。Worker 名として使わせない。
RESERVED_AGENT_SUFFIXES = _STORE.RESERVED_AGENT_SUFFIXES

#: Worker 名が assignment ファイル名として使えない理由 (使えるなら None)。撤去 (unlink) の
#: 対象パスを組み立てる根拠でもあるので、ディレクトリを抜けられる名前を弾くのは公開側だけ
#: でなく撤去側の防御でもある。定義は lib_state_store の 1 か所。
agent_name_problem = _STORE.agent_name_problem


def require_valid_agent_name(agent):
    """不正な名前ならここで止める。**書き込みを 1 バイトも始める前に**呼ぶこと。

    公開側 (pull) の検証をロックの中の save_task() より後に置くと、card だけが
    in_progress になって assignment が無い状態で死ぬ — まさにこの PR が潰した
    「割れたトランザクション」を自分で作ることになる。
    """
    problem = agent_name_problem(agent)
    if problem:
        die(f"invalid agent name {agent!r}: {problem}")


def assignment_path(agent):
    require_valid_agent_name(agent)
    return os.path.join(ASSIGNMENTS_DIR, agent)


def assignment_identity_path(agent):
    return assignment_path(agent) + IDENTITY_SUFFIX


def publish_assignment(agent, mission, task_id, started_at, execution_id=None):
    """<agent> の assignment とその実行アイデンティティを公開する。

    呼び出し側はキューロックを保持していること (`with_lock()` の中)。サイドカーを先に
    書くのは、「存在 = busy」を意味する本体が、世代の分からない状態で一瞬でも観測され
    ないようにするため (順序は lib_state_store.Txn.publish_assignment が持つ)。
    """
    _txn().publish_assignment(agent, mission, task_id, started_at, execution_id=execution_id)
    _AUDIT_OTHER_ROWS.append((mission, task_id))


def classify_assignment(agent, mission, task_id, execution_id=None):
    """公開中の assignment が「この実行のもの」かを判定する (lib_state_store の判定そのもの)。

    execution_id:
      - 文字列 (ex-…) …… 呼び出し側が特定の試行を名指ししている。identity の `execution_id` と比べ、identity に
        ID が無ければ ASSIGN_SUCCESSOR、identity が読めなければ ASSIGN_UNVERIFIABLE を返し、決して「一致した」に倒さない。
        ロックを取る前に対象を決めた後始末は必ずこちらを使う。
      - None …… 呼び出し側は「いま card が示している実行」を対象にしている。
        同じロックの中で card を読んでから呼ぶ経路 (done / fail / update
        --reset) 専用。読みと書きの間に隙間が無く後任が割り込めないので、
        試行を問う必要がそもそも無い。
    """
    return _txn().classify_assignment(agent, mission, task_id, execution_id)


# ---------------------------------------------------------------------------
# 退役予約 — 退役中の Worker には assignment を公開しない
# ---------------------------------------------------------------------------
#
# watchdog の退役は「shutdown を伝える → 猶予 → SIGTERM → SIGKILL」で、決定と
# 実行の間に猶予期間ぶんの隙間がある。その隙間で Worker が自分で `plan.sh pull`
# を叩くと、**別の task を実行中の Worker にシグナルが飛ぶ**。pane の pid も
# created_at も変わらないので watchdog 側の identity チェックは通ってしまい、
# しかもその実行の後始末は古い退役要求の管轄外なので、新しい task は誰の管轄
# でもないまま in_progress で残る (Codex 5 巡目 P1-2)。
#
# dispatcher 側の除外 (t025) は「割り当てメッセージを送らない」だけで、Worker
# 自身の pull も、既に届いている指示も止められない。assignment を公開するのは
# ここ (キューロックの中) だけなので、予約を効かせる場所もここしかない。
#
# marker の中身は読まない。存在するかどうかだけを stat で見る — この判定は全
# Worker が叩く pull のロックの中に入るので、パースや列挙でロック保持時間を
# 伸ばしてはいけない。
RETIREMENT_SUFFIXES = ('.json', '.progress.json')


def retirement_reservation(agent):
    """`agent` に退役予約が立っているなら、その marker のパス。無ければ None。

    request (`<agent>.json`) と進行中 marker (`<agent>.progress.json`) の両方を
    見る。request だけを見ると、request が先に消える後始末の途中や、人間が
    request だけ消した状態で予約が外れてしまう。

    registry の場所は `registry_dir()` (= queue の隣)。Worker が worktree 側の
    plan.sh を叩いても CREWVIA_QUEUE は本体の queue を指すので、本体の registry を
    見る (memory: crewvia-worktree-repo-root-pitfall)。plan.sh の位置 (REPO_ROOT) の
    registry を見ると、queue だけを付け替えた隔離実行が本番の marker で pull を拒否される。
    """
    if not agent or agent_name_problem(agent):
        return None
    base = os.path.join(registry_dir(), 'retirements')
    for suffix in RETIREMENT_SUFFIXES:
        path = os.path.join(base, agent + suffix)
        if os.path.exists(path):
            return path
    return None


# 前世代の後始末待ち (t021)
# ---------------------------------------------------------------------------
#
# Worker 名は使い回される (名前はポジション)。前任の退役が終わる前に後任が起動
# すると、後任の最初の pull は前任の marker に当たって必ず 1 回空振りする —
# marker の pane_pid は前任のもので、後任のものではないのに、予約は名前だけで
# 効くからである (2026-09-23: watchdog が後始末を終えたのは後任の起動 5 秒後)。
#
# 拒否の既定は変えない。**「前任の pane が既に死んでいて、後始末だけが残って
# いる」ことを証明できたときだけ**、その後始末が終わるのを待って取り直す。
# 待つのは pull の判定を通ったあと (ロックの外) で、marker が消えたらロックを
# 取り直して判定を最初からやり直す — 待った結果を「通ってよい」の証拠に使わ
# ない。判断できない (読めない・phase が違う・pid が読めない・pid が生きている)
# ときは従来どおり拒否する。**待つことの誤りは 60 秒の遅れで済む** (待っても
# marker が消えなければ結局拒否する) ので、判定はこの向きに倒してよい。
#
# 60 秒の根拠: 後始末をするのは watchdog で、周期は 30 秒
# (watchdog.py DEFAULT_CHECK_INTERVAL)。terminated の marker は次の周期で settle
# されるので、最悪でも 1 周期 + plan.sh retire 1 回。その 2 周期ぶん。
# 上限を持つのは、後始末が進まない (cleanup_failed 等) marker のために pull を
# 永久に待たせないため。
PREDECESSOR_CLEANUP_WAIT_SECONDS = 60
PREDECESSOR_CLEANUP_POLL_SECONDS = 1.0


def _recorded_pid(value):
    """marker が記録した pid。使える値でなければ None (= 何の証拠にもならない)。"""
    if isinstance(value, bool):
        return None
    try:
        pid = int(value)
    except (TypeError, ValueError):
        return None
    return pid if pid > 0 else None


def _pid_is_gone(pid):
    """`ESRCH` (そういう process は無い) と**証明できる**ときだけ True。

    `EPERM` は「居るが signal を送れない」= 生きている。それ以外の失敗も
    「観測できなかった」で、死んだ証拠にしない。
    """
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def predecessor_cleanup_pending(agent):
    """`agent` の退役 marker が「死んだ前世代の後始末待ち」と証明できるなら True。

    条件は 3 つの AND: progress の phase が `terminated` (kill は済み、queue の
    後始末だけが残っている) / 記録された pane_pid が読める / その pid が死んで
    いる (`ESRCH`)。progress に pid が無いときは request の `spawn_identity` の
    pid を見る (watchdog の `_exit_evidence()` と同じ順序)。どれかが欠ければ
    False — 拒否の既定に戻る。

    marker の中身を読むので、**キューロックの中では呼ばない** (`retirement_reservation()`
    の注記)。読み取りは registry を開くコードの入口 (`lib_task_cards`) を通す。
    """
    if not agent or agent_name_problem(agent):
        return False
    base = os.path.join(registry_dir(), 'retirements')

    def _load(suffix):
        text = _TASK_CARDS.read_regular_text_or_unreadable(os.path.join(base, agent + suffix))
        if _TASK_CARDS.is_missing(text) or _TASK_CARDS.is_unreadable(text):
            return None
        try:
            doc = json.loads(text)
        except ValueError:
            return None
        return doc if isinstance(doc, dict) else None

    prog = _load('.progress.json')
    if prog is None or prog.get('phase') != 'terminated':
        return False
    pid = _recorded_pid(prog.get('pane_pid'))
    if pid is None:
        req = _load('.json') or {}
        identity = req.get('spawn_identity')
        pid = _recorded_pid(identity.get('pane_pid')) if isinstance(identity, dict) else None
    return pid is not None and _pid_is_gone(pid)


def retire_assignment(agent, mission, task_id, execution_id=None):
    """assignment を撤去する唯一の入口。キューロック保持が前提。

    撤去するのは「この実行のもの」と確定したときだけ。返り値は
    classify_assignment() の判定そのもので、呼び出し側はそれを見て続行するか
    保留に倒すかを決める。

    削除の失敗は今までどおり warn して続行する (card は既に書き終えている。ここで落とすと
    「card だけ進んで assignment が残る」を自分で作る)。残った枠は S4 の回復 (R-2) が拾う。
    """
    try:
        verdict = _txn().retire_assignment(agent, mission, task_id, execution_id)
    except _STORE.StoreWriteError as e:
        print(f"[plan.sh warn] failed to remove {e.path}: {e}", file=sys.stderr)
        verdict = ASSIGN_MINE
    if verdict == ASSIGN_MINE:
        _AUDIT_OTHER_ROWS.append((mission, task_id))
    return verdict


#: 直近の `recover_before` で、未完の reopen の intent を完了できなかった mission → 理由 (固定コード + 識別子だけ)。
#: pull がこの mission を選ばない / 名指しなら断る (他の mission と読み取り専用のコマンドは止めない)
_INTENT_BLOCKED = {}


def _complete_reopen_intents(slugs, skip_root=None):
    """各 mission の**未完の reopen の intent を最後まで実行する** (t059。設計 §4.3.1-4)。`with_lock()` の中でだけ呼ぶ。

    「回復は正本を書かない」(scripts/CLAUDE.md の回復の節) の**意図した例外**: intent は Director が決めた操作の続きで、状態から
    推測した修復ではない (一覧を作り直さない)。完了できない mission (intent が読めない・壊れている・一覧の card が読めない) は
    `_INTENT_BLOCKED` に理由を残して先へ進む。戻り値: 失敗した最初の `ControllerError` / `StoreError` (無ければ None)。
    """
    first = None
    for slug in dict.fromkeys(slugs):
        if not os.path.isdir(mission_dir(slug)):
            continue
        try:
            done = _CONTROLLER.recover_reopen_intents(
                _txn(), slug, skip_root=skip_root,
                before_write=lambda root, _slug=slug: _reactivate_done_mission(_slug, via=f'reopen {root} (recovery)', out=sys.stderr))
        except (_EXEC.ControllerError, _STORE.StoreError) as e:
            code = e.code if isinstance(e, _EXEC.ControllerError) else _EXEC.REOPEN_INTENT_INCOMPLETE
            _INTENT_BLOCKED[slug] = code
            print(f"[plan.sh warn] 未完の reopen の intent を完了できませんでした ({slug}): {e} — この mission の pull は止まります",
                  file=sys.stderr)
            first = first or e
            continue
        for intent, res in done:
            print(f"[plan.sh] 止まっていた reopen を intent に従って完了しました: {slug}/{intent['root']} "
                  f"(戻した下流 {len(res.reopened) + len(res.reset)} 件)", file=sys.stderr)
    return first


def recover_before(cards=(), agents=(), add_missions=(), archive_slugs=(), include_caller=True, intents=True,
                   intent_missions=()):
    """ロックを取った直後・**コマンドの前提検査より前**に、card を正本として projection
    (assignment / .identity) の食い違いを作り直す (vNext 01a S4。設計 §2.3・§2.5)。

    範囲は呼び出し側が渡す (名指しの card・呼び出し元の Worker の枠・R-3 の mission・R-4 の slug)。
    `with_lock()` の中でだけ呼ぶ。R-1〜R-4 が書くのは projection と派生値だけで、正本
    (status / worker / started_at) は書かない。修復・報告 1 件ごとの `op=recover` の行は lib が
    その場で監査ログに追記する (後でコマンド本体が `die` しても残る)。

    **回復は拒否を 1 つも足さない**: 表に無い食い違いは lib が stderr と監査ログに報告するだけで、
    コマンド本体は今の前提検査のまま受け付けるか拒否する。回復自体の書き込みが失敗しても
    (disk full・権限) コマンドは止めず警告する — 止めると、その状態から抜ける操作まで拒否して
    復旧の出口を消す。

    その後、範囲の mission の**未完の reopen の intent を最後まで実行する** (`_complete_reopen_intents`。`intents=False` で省く —
    `reopen` 自身は同じ root の intent を自分で扱う)。
    """
    caller = os.environ.get('AGENT_NAME', '').strip() if include_caller else ''
    scope = _STORE.Scope(
        cards=tuple(dict.fromkeys(cards)),
        agents=tuple(dict.fromkeys(a for a in (*agents, caller) if a)),
        add_missions=tuple(add_missions),
        archive_slugs=tuple(archive_slugs),
    )
    _INTENT_BLOCKED.clear()
    try:
        actions = _txn().recover(scope)
    except _STORE.StoreError as e:
        print(f"[plan.sh warn] 回復 (projection の作り直し) を完了できませんでした: {e}"
              f" — コマンド本体は続けます", file=sys.stderr)
        actions = []
    if intents:
        # 未完の reopen の intent は、本体の前に最後まで実行する (止まっている間に下流が動いても、一覧にある限り戻す)。
        # 完了できなくても本体は止めない (読み取り専用・他の mission・出口の操作まで塞がない)。止めるのは pull だけ
        _complete_reopen_intents([*(s for s, _t in scope.cards), *add_missions, *archive_slugs, *intent_missions])
    return actions


def describe_assignment_verdict(agent, verdict):
    """撤去を見送った理由を人間に説明する 1 行。"""
    return {
        ASSIGN_ABSENT: f"assignment/{agent} は存在しません",
        ASSIGN_OTHER_TASK: f"assignment/{agent} は別の task を指しています",
        ASSIGN_SUCCESSOR: f"assignment/{agent} は同じ task の別の実行 (後任) のものです",
        ASSIGN_UNVERIFIABLE: (
            f"assignment/{agent} の実行世代を確認できません"
            f" (旧形式か破損 — 世代が読めない以上、後任のものでないと断定できません)"
        ),
    }.get(verdict, f"assignment/{agent}: {verdict}")


# ---------------------------------------------------------------------------
# Slug generation
# ---------------------------------------------------------------------------

def generate_slug(title):
    date = datetime.now(timezone.utc).strftime('%Y%m%d')
    ascii_part = re.sub(r'[^a-z0-9]+', '-', title.lower()).strip('-')[:30]
    if ascii_part:
        base = f"{date}-{ascii_part}"
    else:
        h = hashlib.sha1(title.encode('utf-8')).hexdigest()[:8]
        base = f"{date}-{h}"
    # Avoid collisions
    slug = base
    n = 2
    while os.path.exists(mission_dir(slug)) or os.path.exists(os.path.join(ARCHIVE_DIR, slug)):
        slug = f"{base}-{n}"
        n += 1
    return slug


# ---------------------------------------------------------------------------
# Taskvia sync helpers (best-effort, standalone-compatible)
# ---------------------------------------------------------------------------

_TASKVIA_URL = os.environ.get('TASKVIA_URL', '').rstrip('/')
_TASKVIA_TOKEN = os.environ.get('TASKVIA_TOKEN', '')
_TASKVIA_TOKEN_WARNING_SHOWN = False


def _taskvia_request(method, path, payload=None):
    """HTTP call to Taskvia. Best-effort: never raises, logs warnings to stderr.
    Returns parsed response dict on success, None on failure.
    """
    global _TASKVIA_TOKEN_WARNING_SHOWN
    if _TASKVIA_URL and not _TASKVIA_TOKEN and not _TASKVIA_TOKEN_WARNING_SHOWN:
        print("[plan.sh] WARNING: TASKVIA_URL is set but TASKVIA_TOKEN is empty — Taskvia sync will be skipped.", file=sys.stderr)
        _TASKVIA_TOKEN_WARNING_SHOWN = True
    if not (_TASKVIA_URL and _TASKVIA_TOKEN):
        return None
    url = f"{_TASKVIA_URL}{path}"
    headers = {
        'Content-Type': 'application/json',
        'Authorization': f'Bearer {_TASKVIA_TOKEN}',
    }
    body = json.dumps(payload).encode() if payload is not None else None
    try:
        req = urllib.request.Request(url, data=body, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=10) as resp:
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        try:
            body_text = e.read().decode('utf-8', errors='replace')
        except Exception:
            body_text = '(unreadable)'
        print(f"[taskvia-sync] WARNING: {method} {path} HTTP {e.code}: {body_text}", file=sys.stderr)
        return None
    except Exception as e:
        print(f"[taskvia-sync] WARNING: {method} {path} failed: {e}", file=sys.stderr)
        return None


def _taskvia_enabled():
    """Return True if Taskvia credentials are configured."""
    return bool(_TASKVIA_URL and _TASKVIA_TOKEN)


def _load_taskvia_map(map_path):
    """`queue/.taskvia-map.json` を、種類を確かめてから読む (t018)。

    倒す先は `{}` でよい —— 中身は「crewvia の task id → Taskvia の id」の
    キャッシュで、失われても次の同期が作り直す (冪等)。閉じているのは
    「素の `open()` が FIFO で返らない」ほうであって、空との取り違えではない。
    """
    text, problem = try_read_queue_file(map_path)
    if problem is not None:
        return {}
    try:
        data = json.loads(text)
    except ValueError:
        return {}
    return data if isinstance(data, dict) else {}


def _update_taskvia_map(fn):
    """`queue/.taskvia-map.json` の読み直し + 更新 + 原子的書き込みを、専用ロックの下で行う (S5 / t020)。

    plan.sh (inline 同期) と taskvia-sync.sh (常駐) の 2 人が書くので、以前は片方の更新をもう片方が
    古い内容で上書きしえた (両者とも読んでから `open('w')`)。ロックは `queue/.lock` ではなく専用
    (`queue/.taskvia-map.json.lock`) — 前後に HTTP があり、正本ではない外部ミラーのキャッシュだから。
    読めない・壊れているときは、以前と同じく空から作り直す (次の同期が冪等に埋める)。
    失敗は警告して続行 (同期の副産物なので task の状態は止めない)。
    """
    map_path = os.path.join(QUEUE_DIR, '.taskvia-map.json')
    try:
        _STORE.locked_update_json(map_path, map_path + '.lock', fn, on_unreadable='reset')
    except _STORE.StoreError as e:
        print(f"[taskvia-sync] WARNING: .taskvia-map.json 更新失敗: {e}", file=sys.stderr)


def _taskvia_map_update(slug, task_id, status='pending'):
    """Update .taskvia-map.json after a successful inline sync.
    Keeps taskvia-sync.sh from re-registering tasks already pushed inline.
    """
    map_key = f"{slug}:{task_id}"

    def _set(task_map):
        task_map[map_key] = {'registered': True, 'status': status}
        return task_map

    _update_taskvia_map(_set)


def _taskvia_map_update_status(slug, task_id, status):
    """Update status of an existing .taskvia-map.json entry."""
    map_key = f"{slug}:{task_id}"

    def _set(task_map):
        entry = task_map.get(map_key)
        if isinstance(entry, dict):
            entry['status'] = status
        else:
            task_map[map_key] = {'registered': True, 'status': status}
        return task_map

    _update_taskvia_map(_set)


def _print_sync_summary(ok):
    """Print a one-line sync result to stdout (only when Taskvia is configured)."""
    if not _taskvia_enabled():
        return
    if ok:
        print("[taskvia-sync] ok")
    else:
        print("[taskvia-sync] failed — run scripts/taskvia-sync.sh to retry")


def taskvia_sync_init(slug, title):
    resp = _taskvia_request('POST', '/api/missions', {'slug': slug, 'title': title})
    return resp is not None


def taskvia_sync_add(slug, task_id, title, skills, priority, blocked_by):
    status = 'blocked' if blocked_by else 'pending'
    resp = _taskvia_request('POST', f'/api/missions/{slug}/tasks', {
        'id': task_id,
        'title': title,
        'status': status,
        'skills': skills,
        'priority': priority,
        'blocked_by': blocked_by,
    })
    if resp is not None:
        _taskvia_map_update(slug, task_id, status)
    return resp is not None


def taskvia_sync_pull(slug, task_id, assignee):
    resp = _taskvia_request('PATCH', f'/api/missions/{slug}/tasks/{task_id}', {
        'status': 'in_progress',
        'assignee': assignee,
        'started_at': now_iso(),
    })
    if resp is not None:
        _taskvia_map_update_status(slug, task_id, 'in_progress')
    return resp is not None


def taskvia_sync_done(slug, task_id, result):
    resp = _taskvia_request('PATCH', f'/api/missions/{slug}/tasks/{task_id}', {
        'status': 'done',
        'result': result,
        'completed_at': now_iso(),
    })
    if resp is not None:
        _taskvia_map_update_status(slug, task_id, 'done')
    _taskvia_unblock_dependents(slug, task_id)
    return resp is not None


def _taskvia_unblock_dependents(slug, completed_task_id):
    """completed_task_id の完了により blocked → pending に遷移すべきタスクを更新"""
    tasks = list_tasks(slug)
    done_ids = {m['id'] for (m, _) in tasks if m.get('status') in TERMINAL_STATUSES}
    done_ids.add(completed_task_id)
    for meta, _ in tasks:
        if not _TASK_STATUS.accepts('pull', meta.get('status')):
            continue
        bb = meta.get('blocked_by') or []
        if not bb:
            continue
        if completed_task_id not in bb:
            continue
        if all(dep in done_ids for dep in bb):
            _taskvia_request('PATCH', f'/api/missions/{slug}/tasks/{meta["id"]}', {
                'status': 'pending',
            })
            _taskvia_map_update_status(slug, meta['id'], 'pending')


def taskvia_sync_archive(slug):
    resp = _taskvia_request('DELETE', f'/api/missions/{slug}')
    return resp is not None


def registry_dir():
    """`registry/` の場所の唯一の定義 — **queue の隣** (`dirname(QUEUE_DIR)/registry`)。

    読み取り (`_load_workers_from_registry` / `registered_worker`) と書き込み
    (`done` の task_count 加算) の両方がここを呼ぶ。以前は読みが queue の隣、書きが
    `CREWVIA_REPO_ROOT` (無ければ plan.sh の位置) の registry で、`CREWVIA_QUEUE` だけを
    一時ディレクトリに向けたテストが **本番の task_count を加算した** (Ren が 7→402)。
    本番では start.sh が `CREWVIA_QUEUE=$CREWVIA_REPO_ROOT/queue` を必ず export するので
    両者は一致し、Worker が worktree から `done` しても queue は本番を指す = 本番の
    registry に書かれる (これは正しい)。queue を付け替えた実行は registry も一緒に付け替わる。
    """
    return os.path.join(os.path.dirname(os.path.abspath(QUEUE_DIR)), 'registry')


def _load_workers_from_registry():
    """Parse registry/workers.yaml and return list of worker dicts."""
    registry_path = os.path.join(registry_dir(), 'workers.yaml')
    if not os.path.exists(registry_path):
        return []
    workers = []
    current = None
    # registry/workers.yaml も固定パスのガードを通す (Codex 9 巡目 P2)。
    # 素の open() だと、置き違えた FIFO 1 枚で Worker 同期が返らなくなる。
    text, problem = try_read_queue_file(registry_path)
    if problem is not None:
        return []
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith('- name:'):
            if current is not None:
                workers.append(current)
            name = stripped[len('- name:'):].strip().strip('"\'')
            current = {'name': name, 'skills': [], 'task_count': 0}
        elif current and re.match(r'\s+skills:', line):
            m = re.search(r'\[([^\]]*)\]', line)
            if m:
                inner = m.group(1).strip()
                current['skills'] = [s.strip() for s in inner.split(',')] if inner else []
        elif current and re.match(r'\s+task_count:', line):
            m = re.search(r'task_count:\s*(\d+)', line)
            if m:
                current['task_count'] = int(m.group(1))
        elif current and re.match(r'\s+role:', line):
            current['role'] = line.split(':', 1)[1].strip()
        elif current and re.match(r'\s+last_active:', line):
            current['last_active'] = line.split(':', 1)[1].strip()
    if current is not None:
        workers.append(current)
    return workers


def registered_worker(agent):
    """registry/workers.yaml の `agent` の項目 (無ければ None)。

    読めない registry を黙って「登録なし」にしない: 警告を出す (Director の判定が効かない
    ことを、pull した本人が見えるように)。判定自体は通す — registry の事故で全 Worker の
    pull を止めない。
    """
    if not agent:
        return None
    workers = _load_workers_from_registry()
    registry_path = os.path.join(registry_dir(), 'workers.yaml')
    if not workers and os.path.exists(registry_path):
        print(f"[plan.sh pull] WARNING: {registry_path} を読めない (または空) ため、"
              f"{agent!r} の role / skills を registry から確かめられませんでした",
              file=sys.stderr)
    for w in workers:
        if w.get('name') == agent:
            return w
    return None


def pull_skills(cli_value, registered):
    """pull が使う Worker の skills: `--skills` → 環境変数 `SKILLS` → registry の順。

    空集合 (どれも無い) は「絞り込みなし」ではなく、呼び出し側が拒否する。
    """
    for source in (cli_value, os.environ.get('SKILLS'),
                   ','.join((registered or {}).get('skills') or [])):
        skills = {s.strip() for s in (source or '').split(',') if s.strip()}
        if skills:
            return skills
    return set()


def taskvia_sync_workers():
    """Sync all workers from registry/workers.yaml to Taskvia."""
    workers = _load_workers_from_registry()
    if not workers:
        return True
    ok = True
    for w in workers:
        payload = {
            'name': w['name'],
            'skills': w.get('skills', []),
            'task_count': w.get('task_count', 0),
        }
        if w.get('role'):
            payload['role'] = w['role']
        if w.get('last_active'):
            payload['last_active'] = w['last_active']
        resp = _taskvia_request('POST', '/api/workers', payload)
        if resp is None:
            ok = False
    return ok


# ---------------------------------------------------------------------------
# Argument parsing helper
# ---------------------------------------------------------------------------

#: サブコマンドごとの usage。`-h` / `--help` と、引数の誤りの両方がこれを出す。
#: 冒頭コメントの Usage と同じ内容 (tests/test_plan_strict_args.py が突き合わせる)。
USAGE = {
    'init': 'plan.sh init "<title>" [--mission <slug>] [--force] [--inactive]',
    'add': ('plan.sh add "<title>" [--mission <slug>] --skills <csv> [--blocked-by <csv>]\n'
            '                     [--priority high|medium|low] [--description <text>]\n'
            '                     [--target-dir <path>] [--idle-timeout <s>] [--max-timeout <s>]\n'
            '                     [--pr-number <N>] [--pr-repo <owner/name>] [--deliverable pr|file|none]'),
    'pull': ('plan.sh pull [--mission <slug>] [--skills <csv>] [--agent <name>]\n'
             '                    [--target-dir <path>] [--task <task_id>]\n'
             '                    (--agent も AGENT_NAME も空なら exit 1 で拒否)'),
    'done': ('plan.sh done <task_id> ("<result>" | --result-file <path|->) [--mission <slug>] [--pr <N>]\n'
             '                    [--no-pr "<理由>"] [--execution <id>]   (--pr / --no-pr は codex-review が待っているとき・deliverable: pr の task で必須)'),
    'needs-director': 'plan.sh needs-director <task_id> ("<理由>" | --result-file <path|->) [--mission <slug>] [--execution <id>]',
    'fail': ('plan.sh fail <task_id> [<handoff_path>] (--head <sha> | --no-head "<理由>")\n'
             '                     [--mission <slug>] [--execution <id>]'),
    'update': ('plan.sh update <task_id> [--mission <slug>] [--skills <csv>] [--blocked-by <csv>]\n'
               '                       [--priority high|medium|low] [--worker <name>] [--status <status>]\n'
               '                       [--description <text>] [--reset] [--pr-number <N>] [--pr-repo <owner/name|null>]\n'
               '                       [--deliverable pr|file|none] [--blocked-reason "<理由>"]\n'
               '                       [--idle-timeout <s>] [--max-timeout <s>] [--model-override haiku|sonnet|opus|none]\n'
               '       plan.sh update <task_id> --close-execution [--mission <slug>]'),
    'retry': ('plan.sh retry <task_id> --reason "<理由>" [--mission <slug>] [--over-cap "<理由>"]\n'
              '                     [--escalate-model | --no-escalate]   (retry は既定でモデルを上げない。--escalate-model のときだけ 1 段上げる)'),
    'reopen': ('plan.sh reopen <task_id> --reason "<理由>" --branch reuse --cause quality|mechanical [--mission <slug>]\n'
               '                       [--cascade none|reviews|all] [--over-cap "<理由>"] [--escalate-model | --no-escalate]\n'
               '  --cause (必須): quality = 設計の誤り・考え不足・要件の取り違え (モデルを 1 段上げる) /\n'
               '                  mechanical = CI の赤・構造ガード・テストの書き方・細かい境界値や入力検査 (上げない)'),
    'release-dep': 'plan.sh release-dep <task_id> [--dep <csv>] [--mission <slug>]',
    'retire': ('plan.sh retire <task_id> --agent <name> --execution <id>\n'
               '                       [--mission <slug>] [--outcome reset|needs-director]\n'
               '                       [--reason "<1 行>"] [--checkpoint <dir|none>] [--no-wait]'),
    'reap-orphan-assignment': 'plan.sh reap-orphan-assignment <agent> [--no-wait]',
    'ready-for-verification': 'plan.sh ready-for-verification <task_id> [--mission <slug>] [--execution <id>]',
    'verifying': 'plan.sh verifying <task_id> --verifier <name> [--mission <slug>] [--execution <id>]',
    'snapshot': 'plan.sh snapshot (<task_id> [--mission <slug>] | --self) --section-file <path|->',
    'verify-result': ('plan.sh verify-result <task_id> <pass|fail|needs_human_review>\n'
                      '                            [--mission <slug>] [--notes "<text>" | --notes-file <path|->]\n'
                      '                            [--execution <id>] [--no-escalate]   (fail は既定でモデルを 1 段上げる。--no-escalate で止める)'),
    'review': 'plan.sh review <mission_slug>',
    'launch': 'plan.sh launch <mission_slug>',
    'task-graph': 'plan.sh task-graph',
    'board': 'plan.sh board',
    'lint': 'plan.sh lint [<mission_slug> | --mission <slug>] [--strict]',
    'status': 'plan.sh status [--mission <slug>] [--all]',
    'archive': 'plan.sh archive <slug>',
    'resync': 'plan.sh resync (<slug> | --all)',
    'dashboard-data': 'plan.sh dashboard-data [--all]',
    'resolve-mission': 'plan.sh resolve-mission <task_id> [--mission <slug>]',
    'store-check': 'plan.sh store-check [--mission <slug>]',
    'history': 'plan.sh history <task_id> [--mission <slug>]',
    'pr-base': 'plan.sh pr-base [--mission <slug> --task <task_id>] [--diff-ref]',
    'resolve-pr': 'plan.sh resolve-pr <pr_number> [--target-dir <dir>]',
    'ci-gate': 'plan.sh ci-gate <pr_number> [--target-dir <dir> | --repo <owner/name>] [--since <epoch秒>]',
    'model-for': 'plan.sh model-for <task_id> --mission <slug>',
}

#: サブコマンドごとに受け付ける positional の数 (最小, 最大)。余剰は黙って捨てず拒否する
#: (`done t007 --agent X "結果"` で Result が `--agent` になった事故 / add の title に
#: 引数が紛れた事故 — どちらも余った・取り違えた positional を黙って受けたのが根)。
#: dispatch テーブルと同じキーを持つこと (tests/test_plan_strict_args.py が突き合わせる)。
POSITIONAL_ARITY = {
    'init': (1, 1), 'add': (1, 1), 'pull': (0, 0), 'done': (1, 2),
    'needs-director': (1, 2), 'fail': (1, 2), 'update': (1, 1), 'retry': (1, 1), 'reopen': (1, 1), 'release-dep': (1, 1),
    'retire': (1, 1), 'reap-orphan-assignment': (1, 1),
    'ready-for-verification': (1, 1), 'verifying': (1, 1), 'snapshot': (0, 1), 'verify-result': (2, 2),
    'review': (1, 1), 'launch': (1, 1), 'task-graph': (0, 0), 'board': (0, 0), 'lint': (0, 1),
    'status': (0, 0), 'archive': (1, 1), 'resync': (0, 1), 'dashboard-data': (0, 0),
    'resolve-mission': (1, 1), 'store-check': (0, 0), 'history': (1, 1), 'pr-base': (0, 0),
    'resolve-pr': (1, 1), 'ci-gate': (1, 1), 'model-for': (1, 1),
}

#: 使い方の誤りの終了コード。`pull` だけは 1 — `pull` の 2 は「タスクなし (idle)」で、
#: Worker は 2 を受けると 30 秒待って再試行する (agents/worker.md)。引数の誤りを 2 で返すと
#: 「壊れた呼び出し」が「ただのアイドル」として無限に再試行される。1 = 実エラー
#: (不正引数を含む、と worker.md が明記している)。
USAGE_EXIT = 2
PULL_USAGE_EXIT = 1
#: 使い方の誤りを exit 1 で返すサブコマンド。`pull` は 2 = idle のため。`pr-base` は呼び出し元が
#: `PR_BASE="$(plan pr-base)" || exit 1` と書き、「決められない」は全部 exit 1 (exit 2 は idle の意味。
#: knowledge/git-policy.md §3)。
PULL_USAGE_EXIT_SUBCOMMANDS = ('pull', 'pr-base', 'resolve-pr', 'ci-gate', 'model-for')


class UsageExit(SystemExit):
    """`-h` / 使い方の誤りによる終了。**何も書かずに**終わったことの印。

    末尾の dispatch は SystemExit のあとで task-graph を再生成する (途中まで書いて die() した
    実行の後でも DAG を最新にするため)。`--help` はそこで registry/ に 1 バイトも書いては
    ならないので、この型だけは再生成を飛ばす。
    """


#: `-x` / `--xxx` の形の語 (`--x=y` を含む)。**空白を含む語は option ではない** — Result や
#: title が `- 修正した` や `-3 件` のように `-` で始まるだけで拒否されないように。
_OPTION_LIKE = re.compile(r'^--?[A-Za-z][A-Za-z0-9_-]*(=.*)?$')


def _usage_text():
    return 'Usage: ' + USAGE.get(SUBCOMMAND, f'plan.sh {SUBCOMMAND} [args...]')


def _usage_exit(message):
    """使い方の誤り: メッセージと usage を stderr に出して終わる。何も書いていない。"""
    code = PULL_USAGE_EXIT if SUBCOMMAND in PULL_USAGE_EXIT_SUBCOMMANDS else USAGE_EXIT
    print(f"plan.sh {SUBCOMMAND}: {message}", file=sys.stderr)
    print(_usage_text(), file=sys.stderr)
    raise UsageExit(code)


def _durable_makedirs(path):
    """queue の下のディレクトリは `os.makedirs` ではなく lib の durable な作成 (作った dir の親を fsync) で作る。
    `os.makedirs` は fsync しないので、電源断で `missions/<slug>` のエントリごと消えうる。"""
    try:
        _STORE.ensure_dir(path)
    except _STORE.StoreError as e:
        die(f"[plan.sh] cannot create directory {path}: {e}")


def _committed_durability_failure(e):
    """`StoreWriteError` が「変更は済んだが、親 dir の fsync だけが失敗した」(`committed`) か。
    True のときは**続行する**: 済んだ変更を未完了扱いにして後続の書き込みを捨てると、state.yaml が
    移動後の dir を指したまま残る (元が無いので再試行でも直らない)。`Txn._write` と同じ扱い。"""
    return isinstance(e, _STORE.StoreWriteError) and e.committed and e.op == 'fsync_dir'


def _move_mission_dir(src, dst, label):
    """mission dir の退避 (archive / init --force)。rename 済み・親 dir の fsync 失敗 (`committed`) は
    警告して続行し、呼び出し側が state.yaml の更新まで**最後までやる** (exit code は 0)。
    rename 自体の失敗 (何も動いていない) は従来どおり die。"""
    try:
        _STORE.durable_rename(src, dst)
    except _STORE.StoreError as e:
        if not _committed_durability_failure(e):
            die(f"[plan.sh {label}] cannot move {src} → {dst}: {e}")
        print(f"[plan.sh {label}] warn: 移動は済みましたが、親ディレクトリの fsync に失敗しました "
              f"({e}) — 電源断に対する耐久性は確認できていません。state.yaml の更新は続行します",
              file=sys.stderr)


def _ensure_queue_dirs():
    """queue の骨組み。引数を検証し終えたあとにだけ作る (`--help` は何も作らない)。"""
    _durable_makedirs(os.path.join(QUEUE_DIR, 'missions'))
    _durable_makedirs(os.path.join(QUEUE_DIR, 'archive'))


def parse_opts(args, spec):
    """spec: dict of {flag: 'value' or 'bool'}. Returns (opts dict, positional list).

    厳格: 未知の option (`-` で始まる option らしい語) は拒否する。`--` 以降は全部 positional
    (`-` で始まる title / Result の逃げ道)。`-h` / `--help` は usage を出して exit 0 —
    どちらも queue / registry に 1 バイトも書かない。positional の数は
    POSITIONAL_ARITY で宣言し、過不足は拒否する。
    """
    opts = {}
    positional = []
    i = 0
    while i < len(args):
        a = args[i]
        if a == '--':
            positional.extend(args[i + 1:])
            break
        if a in ('-h', '--help'):
            print(_usage_text())
            raise UsageExit(0)
        if a in spec:
            kind = spec[a]
            if kind == 'value':
                if i + 1 >= len(args):
                    _usage_exit(f"option {a} requires a value")
                value = args[i + 1]
                if value in spec or _OPTION_LIKE.match(value):
                    # `--mission --skills x` — 値を打ち忘れて次の option を値に食った
                    # (空白を含む値 `--not-an-option text` は option の形ではないので通る)
                    _usage_exit(f"option {a} requires a value (got the option {value})")
                opts[a] = value
                i += 2
            else:
                opts[a] = True
                i += 1
        elif _OPTION_LIKE.match(a):
            hint = ""
            if '=' in a and a.split('=', 1)[0] in spec:
                hint = f" (`{a.split('=', 1)[0]} <値>` と空白で区切ること)"
            _usage_exit(
                f"unknown option {a!r}{hint}\n"
                f"  `-` で始まる値を positional として渡すなら `--` の後ろに置くこと")
        else:
            positional.append(a)
            i += 1
    low, high = POSITIONAL_ARITY.get(SUBCOMMAND, (0, len(positional)))
    if not low <= len(positional) <= high:
        want = f"{low}" if low == high else f"{low}〜{high}"
        _usage_exit(
            f"expected {want} positional argument(s), got {len(positional)}: {positional}\n"
            f"  空白を含む値 (title / result / reason) は 1 つの引数として引用符で囲むこと")
    # queue の骨組み (missions/ archive/) はここでは作らない。ここは本文の引数 (--result-file 等) を
    # 検査する**前**で、検査に落ちる呼び出しが queue に足跡を残していた (S5 / t020)。作るのは
    # `with_lock()` の中 (ロックを取った後 = 書く直前)。
    return opts, positional


# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------

def cmd_init(args):
    opts, positional = parse_opts(args, {'--mission': 'value', '--force': 'bool', '--inactive': 'bool'})
    if not positional:
        die("init requires a mission title")
    title = positional[0]
    force = opts.get('--force', False)
    inactive = opts.get('--inactive', False)
    sync_holder = [None]  # (slug, title)

    def _do():
        # R-4: 退避 (mission dir の rename) の途中で落ちて active_missions に残った slug を外す
        # (state を読む前)
        slug = opts.get('--mission')
        # `--force` は既存の mission を退避してから置き換える = 未完の reopen の intent ごと動く。置き換える mission は回復・確認の対象
        recover_before(archive_slugs=load_state().get('active_missions') or [], include_caller=False,
                       intent_missions=[slug] if slug and force else [])
        state = load_state()
        state_before = copy.deepcopy(state)
        if slug:
            existing = os.path.exists(mission_dir(slug))
            if existing and not force:
                die(f"mission '{slug}' already exists. Use --force to overwrite.")
            if existing:
                _die_if_intent_stuck_before_move(slug, 'init --force')
                # Non-destructive overwrite: move the previous mission to
                # archive/<slug>.overwritten-<timestamp>/ instead of rm -rf,
                # so worker output is never silently lost.
                ts = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
                backup_name = f"{slug}.overwritten-{ts}"
                _durable_makedirs(ARCHIVE_DIR)
                _move_mission_dir(mission_dir(slug), os.path.join(ARCHIVE_DIR, backup_name), 'init')
                print(
                    f"[plan.sh init] previous '{slug}' moved to archive/{backup_name}",
                    file=sys.stderr,
                )
                # Drop the slug from active_missions so save_state doesn't
                # leave a dangling reference if the rebuild below fails.
                active = state.get('active_missions') or []
                if slug in active:
                    active.remove(slug)
                state['active_missions'] = active
                if state.get('default_mission') == slug:
                    state['default_mission'] = active[0] if active else None
        else:
            slug = generate_slug(title)

        _durable_makedirs(tasks_dir(slug))
        mission = {
            'title': title,
            'slug': slug,
            'status': 'drafting',
            'created_at': now_iso(),
            'completed_at': None,
            'next_task_id': 1,
            'max_review_cycles': 3,
            # この印のある (= この機能より後に init された) mission だけ、lint が全 task に
            # deliverable の宣言を求める。印の無い既存 mission は求められない (t013)。
            'deliverable_required': True,
            'review': {
                'last_verdict': None,
                'cycle_count': 0,
                'reviewed_at': None,
                'reviewer': None,
            },
        }
        create_mission(slug, mission)

        if inactive:
            # dispatcher は active_missions だけを見る。ここで足さなければ、この mission の task は
            # 誰にも配られず、default_mission も動かない (使い捨て mission が本物の作業を
            # 押しのけない)。--force で同名の active mission を置き換えた場合の「active から外す」
            # だけは上で state に反映済みなので、変わったときだけ保存する。
            if state != state_before:
                save_state(state)
        else:
            active = state.get('active_missions') or []
            if slug not in active:
                active.append(slug)
            state['active_missions'] = active
            state['default_mission'] = slug
            save_state(state)
        sync_holder[0] = (slug, title)
        print(f"Initialized mission: {slug}")
        if inactive:
            print("  inactive: active_missions / default_mission は変えていません。"
                  "以降のコマンドは --mission を付けること")
        print(f"  title: {title}")
        print(f"  path:  {mission_dir(slug)}")

    with_lock(_do)
    if sync_holder[0]:
        ok = taskvia_sync_init(*sync_holder[0])
        _print_sync_summary(ok)
        taskvia_sync_workers()


def _parse_deliverable_opt(opts):
    """`--deliverable` の値を検証して返す (無ければ None)。不正値は exit 2 で、何も書かない。

    add / update が、queue に触れる前に呼ぶ (PR2 の厳格引数の規則)。
    """
    if opts.get('--deliverable') is None:
        return None
    value = opts['--deliverable'].strip()
    if value not in DELIVERABLE_VALUES:
        _usage_exit(f"--deliverable は {'|'.join(DELIVERABLE_VALUES)} のどれか (got {opts['--deliverable']!r})")
    return value


def _reject_unproducible_deliverable(skills, deliverable):
    """この skills では `deliverable` を作れないなら、exit 2 で拒否する (何も書かない)。

    add / update が card を**書く前**に呼ぶ。判定は lint_plan.deliverable_refusal() 1 か所
    (= `plan.sh lint` と同じ hook の判定)。ここに規則を書き写さない。
    deliverable が none / 未宣言なら何もしない。
    """
    if deliverable is None:
        return
    mod, config_dir = _load_lint_module()
    reason = mod.deliverable_refusal(skills, deliverable,
                                     os.path.join(config_dir, 'skill-permissions.yaml'))
    if reason:
        print(f"plan.sh {SUBCOMMAND}: skills {skills} では deliverable '{deliverable}' を作れません — "
              f"{reason} (何も書いていません)。文書を書く task は skills を docs にする、"
              f"調査だけなら deliverable を none にする", file=sys.stderr)
        raise UsageExit(USAGE_EXIT)


def _reject_dependency_cycle(slug, task_id, new_blocked):
    """`task_id` の blocked_by を `new_blocked` にすると循環ができるなら、exit 2 で拒否する。

    add / update が card を**書く前**に、書き換えと同じロックの中で呼ぶ (拒否したときは何も書かない)。
    循環の定義は `lib_dep_rules.find_dependency_cycle()` の 1 か所 (lint_plan.py と共有)。
    task_id がまだ card として無い (add) ときは、新しい task として graph に足す。
    読めない card は graph から外れる (循環の検査は、読めた範囲の依存で行う)。
    """
    graph = {}
    for meta, _body in list_tasks(slug, quiet=True):
        tid = meta.get('id')
        deps = meta.get('blocked_by')
        if isinstance(tid, str) and isinstance(deps, list):
            graph[tid] = [d for d in deps if isinstance(d, str)]
    graph[task_id] = list(new_blocked)
    cycle = find_dependency_cycle(graph)
    if cycle:
        print(f"plan.sh {SUBCOMMAND}: blocked_by が循環します: {' → '.join(cycle)} "
              f"(何も書いていません)", file=sys.stderr)
        raise UsageExit(USAGE_EXIT)


def _reactivate_done_mission(slug, mission=None, via='', out=None):
    """done の mission に未完了の task が戻ってきたら、mission を `in_progress` に戻す (vNext 02 PR-A)。

    `with_lock` の中だけで呼ぶ。dispatcher は mission.yaml の `status != done` で「全ミッション完了」を
    判定する (dispatcher.sh の all_done) ので、done のまま task を足すと idle Worker が退役する。
    done より前の値は残っていないため戻す値は `in_progress` 固定。`completed_at` は消す。
    `mission` を渡すと、その dict を書き換えて呼び出し元が保存する (二重書き込みを避ける)。
    戻したら True。done でなければ何もしない (False)。
    `out` は「戻した」の 1 行の出し先 (既定 stdout)。**回復の経路 (`_complete_reopen_intents`) は stderr を渡す**: pull は本体の前に
    回復を走らせ、stdout は JSON 1 つだけ (Worker・テストは stdout を JSON として読む)。
    """
    own = mission is None
    if own:
        mission = load_mission(slug)
    if mission.get('status') != 'done':
        return False
    mission['status'] = 'in_progress'
    mission['completed_at'] = None
    if own:
        save_mission(slug, mission)
    print(f"Reactivated: mission '{slug}' done -> in_progress ({via})", file=out if out is not None else sys.stdout)
    return True


def _default_cap_or_refuse(command):
    """`attempts.max_total` (既定の総試行数の上限)。壊れた config は既定値に倒さず拒否 (何も書かない)。"""
    try:
        return _HISTORY.load_default_max_attempts(
            os.path.join(REPO_ROOT, 'config', 'crewvia.yaml'),
            warn=lambda msg: print(f"[plan.sh {command}] warn: {msg}", file=sys.stderr))
    except _HISTORY.ConfigUnreadable as e:
        raise UsageExit(f"config が読めません ({e.code})。config/crewvia.local.yaml を直すか一時的に退避してください。"
                        "何も書いていません")


def _default_timeout_max_for_skills(skills):
    """`config/crewvia.yaml` の `timeout_max_per_skill:` から、この card の skills に合う
    timeout.max の既定値を解決する (t002 / 20261102-review-ci-timeout)。

    review skill の card が CI 完走待ち (pytest 実測 3975s) で feature_impl の既定 3600s に
    殺される事故 (2026-09-13 / 2026-11-02 再発) の恒久対応。`plan.sh add` が --max-timeout を
    明示しない card に自動で書き込む (呼び出し元が「明示値があれば上書きしない」を保証する)。

    複数 skill が異なる値にマッチしたら最も緩い (大きい) 方を採る
    (config/timeout-profiles.yaml 末尾の既存の解決規則を踏襲。新しい規則を増やさない)。
    config が読めない・`timeout_max_per_skill` が無い・型が壊れている・一致する skill が
    無ければ None (Worker 起動を止めない。既定は従来どおり feature_impl の 3600s のまま)。

    card の frontmatter と違う独自形式ではなく `lib_task_cards.parse_yaml` (の narrow subset)
    を使う — **1 段の flat map に留めているのはこの制約のため**: この parser は 2 段ネストした
    block map (`skill:\n    max: N`) の内側を黙って読み飛ばす (top レベルの正規表現が行頭の
    インデント無ししか拾わない)。`timeout_max_per_skill: {review: 7200}` のような flat scalar
    map だけがここで安全に読める (`attempts.max_total` と同じ深さ・同じパターン)。
    """
    data = _CONFIG.load_effective(REPO_ROOT)
    if _CONFIG.is_unreadable(data):
        raise UsageExit(f"config が読めません ({data.reason})。config/crewvia.local.yaml を直すか一時的に退避してください。"
                        "何も書いていません")
    mapping = data.get('timeout_max_per_skill')
    if not isinstance(mapping, dict):
        return None
    candidates = [v for s, v in mapping.items() if s in skills
                  and isinstance(v, int) and not isinstance(v, bool) and v > 0]
    return max(candidates) if candidates else None


def _parse_pr_repo_opt(opts, allow_clear):
    """`--pr-repo owner/name` → 小文字化した文字列 / None (指定なし) / '' (消す。update の null だけ)。
    形の検査は `lib_ci_status.pr_repo_of` の 1 か所 (取得側と同じ定義)。"""
    raw = opts.get('--pr-repo')
    if raw is None:
        return None
    raw = raw.strip()
    if allow_clear and raw.lower() in ('null', 'none', ''):
        return ''
    try:
        repo = _CI_STATUS.pr_repo_of({'pr_repo': raw})
    except ValueError:
        repo = None
    if not repo:
        die("--pr-repo must be owner/name" + (" (or 'null' to clear)" if allow_clear else ""))
    return repo


def cmd_add(args):
    opts, positional = parse_opts(args, {
        '--mission': 'value',
        '--skills': 'value',
        '--blocked-by': 'value',
        '--priority': 'value',
        '--description': 'value',
        '--target-dir': 'value',
        '--idle-timeout': 'value',
        '--max-timeout': 'value',
        '--pr-number': 'value',
        '--pr-repo': 'value',
        '--deliverable': 'value',
    })
    if not positional:
        die("add requires a task title")
    pr_repo = _parse_pr_repo_opt(opts, allow_clear=False)
    deliverable = _parse_deliverable_opt(opts)
    title = positional[0]
    sync_holder = [None]  # (slug, task_id, title, skills, priority, blocked_by)

    skills = [s.strip() for s in opts.get('--skills', '').split(',') if s.strip()]
    if not skills:
        die("--skills is required. Dispatcher cannot assign tasks without skills.")
    blocked_by = [s.strip() for s in opts.get('--blocked-by', '').split(',') if s.strip()]
    priority = opts.get('--priority', 'medium')
    if priority not in PRIORITY_ORDER:
        die(f"invalid priority '{priority}'. Use high|medium|low.")
    description = opts.get('--description', '')

    # --target-dir: Worker が起動時に cd する target project のパス。
    # 未指定なら None (crewvia 本体を触るタスク扱い)。
    # ~ 展開と絶対パス化をかけ、ディレクトリ存在確認を入れる。
    target_dir = opts.get('--target-dir')
    if target_dir:
        target_dir = os.path.abspath(os.path.expanduser(target_dir))
        if not os.path.isdir(target_dir):
            die(f"--target-dir does not exist or is not a directory: {target_dir}")
    else:
        target_dir = None

    # --pr-number: codex-review skill task で dispatcher が kai-review.sh に
    # 渡すための PR 番号。指定しない場合 None (frontmatter に pr_number 行を出さない)。
    pr_number = None
    if opts.get('--pr-number'):
        try:
            pr_number = int(opts['--pr-number'])
        except ValueError:
            die("--pr-number must be a positive integer")
        if pr_number <= 0:
            die("--pr-number must be a positive integer")

    # --idle-timeout / --max-timeout: タスクごとの timeout 秒数（省略可）
    timeout = {}
    if opts.get('--idle-timeout'):
        try:
            timeout['idle'] = int(opts['--idle-timeout'])
        except ValueError:
            die("--idle-timeout must be an integer number of seconds")
        if timeout['idle'] <= 0:
            die("--idle-timeout must be a positive integer number of seconds")
    explicit_max_timeout = opts.get('--max-timeout')
    if explicit_max_timeout:
        try:
            timeout['max'] = int(explicit_max_timeout)
        except ValueError:
            die("--max-timeout must be an integer number of seconds")
        if timeout['max'] <= 0:
            die("--max-timeout must be a positive integer number of seconds")
    else:
        # --max-timeout が明示されなければ skill 別既定で埋める (t002 / 20261102-review-ci-timeout)。
        # 明示値がある card には絶対に触らない (上の分岐が先に timeout['max'] を確定させているので
        # ここには来ない)。
        default_max = _default_timeout_max_for_skills(skills)
        if default_max is not None:
            timeout['max'] = default_max
    timeout = timeout if timeout else None

    def _do():
        state = load_state()
        slug = opts.get('--mission') or state.get('default_mission')
        if not slug:
            die("no active mission. Run 'plan.sh init' first or pass --mission.")
        if not os.path.exists(mission_dir(slug)):
            die(f"mission '{slug}' not found.")

        # R-3: 前回の add が card の後・next_task_id の前で落ちていれば採番を進める
        # (今は次の add が同じ tNNN を黙って上書きする)
        recover_before(add_missions=[slug], include_caller=False)
        _refuse_write_while_intent_pending(slug, 'add')   # --blocked-by の有無を問わない (新しい task は対象の下流になりうる)
        mission = load_mission(slug)
        task_num = int(mission.get('next_task_id') or 1)
        # 回復 (R-3) が失敗しても (警告だけで続行する設計) next_task_id は実在の card より遅れうる。
        # 採番を信じて書くと既存の card を上書きするので、**書き先の実在を確かめて**未使用の id まで進む
        # (t037)。見えない (ENOENT 以外) なら、空いていると証明できないので書かずに止める。
        skipped = []
        while True:
            cand = f"t{task_num:03d}"
            state_of = _txn().card_state(slug, cand)
            if state_of == 'absent':
                break
            if state_of != 'present':
                die(f"[plan.sh add] {slug}/{cand} の card が在るか確かめられません ({state_of}) — "
                    f"既存を上書きしないため、何も書かずに止めます")
            skipped.append(cand)
            task_num += 1
        if skipped:
            print(f"[plan.sh warn] next_task_id が実在の card より遅れていました — 既存の "
                  f"{', '.join(skipped)} は上書きせず {cand} に追加します", file=sys.stderr)
        task_id = f"t{task_num:03d}"
        _reject_dependency_cycle(slug, task_id, blocked_by)
        _reject_unproducible_deliverable(skills, deliverable)

        meta = {
            'id': task_id,
            'title': title,
            'skills': skills,
            'priority': priority,
            'status': 'pending',
            'blocked_by': blocked_by,
            'target_dir': target_dir,
            'worker': None,
            'started_at': None,
            'completed_at': None,
        }
        if timeout:
            meta['timeout'] = timeout
        if pr_number is not None:
            meta['pr_number'] = pr_number
        if pr_repo:
            meta['pr_repo'] = pr_repo
        if deliverable is not None:
            meta['deliverable'] = deliverable
        body = build_task_body(description, '')
        create_task(slug, task_id, meta, body)
        sync_holder[0] = (slug, task_id, title, skills, priority, blocked_by)

        mission['next_task_id'] = task_num + 1
        _reactivate_done_mission(slug, mission, via=f'add {task_id}')
        save_mission(slug, mission)
        suffix = f" [target: {target_dir}]" if target_dir else ""
        print(f"Added: {slug}/{task_id} — {title}{suffix}")

    with_lock(_do)
    if sync_holder[0]:
        ok = taskvia_sync_add(*sync_holder[0])
        _print_sync_summary(ok)


def mission_search_order(explicit, state):
    """`--mission` を省略したときに、どの mission をどの順で探すか。

    `--mission` があればそれだけ。無ければ active mission を **default_mission 優先** で。
    `pull` と `resolve-mission` の **唯一の定義** (t026): kai-review.sh が拒否記録を書く先の
    mission と、`plan.sh pull --task` が実際に task を取る mission が食い違うと、記録は
    別 mission の名前で書かれ、dispatcher は見つけられずに #11 の再 spawn ループが戻る。
    別々に解決しない。
    """
    if explicit:
        return [explicit]
    slugs = list(state.get('active_missions') or [])
    default = state.get('default_mission')
    if default and default in slugs:
        slugs.remove(default)
        slugs.insert(0, default)
    return slugs


#: task id が複数 mission に当たったときに、環境変数で mission を決めてよい status。
#: Worker が今その task を実行している (または検証中の) 間だけ。
_ENV_MISSION_STATUSES = _TASK_STATUS.EXECUTING_STATUSES


def _env_mission_for_task(task_id, matches):
    """`CREWVIA_MISSION_SLUG` が指す mission を、**自分の担当** と確かめられたときだけ返す。

    env だけを信じると、別の mission を担当していたときの残りの env (worktree の
    `.crewvia-env` を source したままのシェル) が、無関係な mission の同じ tNNN に届く。
    だから 3 つ全部を要求する: (1) その mission が候補に居る (2) card の worker が
    `AGENT_NAME` と一致 (3) card の status が in_progress / verifying。
    読めない card は「確かめられなかった」なので使わない (= 拒否の側に倒す)。
    """
    env_slug = os.environ.get('CREWVIA_MISSION_SLUG', '').strip()
    agent = os.environ.get('AGENT_NAME', '').strip()
    if not env_slug or not agent or env_slug not in matches:
        return None
    try:
        meta, _ = load_task(env_slug, task_id)
    except (Exception, SystemExit):
        return None
    if meta.get('worker') != agent or meta.get('status') not in _ENV_MISSION_STATUSES:
        return None
    return env_slug


def resolve_ambiguous_mission(command, task_id, matches):
    """`--mission` 省略で task id が複数 mission に当たったときの **唯一の解決**。

    done / fail / needs-director / update / ready-for-verification / verify-result が使う。
    task id は mission ごとの採番なので、Worker が取り違えて別 mission の同じ tNNN を
    書き換える事故を、拒否 (候補と打つべきコマンドを添えて) で潰す。ただし自分の担当と
    確かめられる mission が env にあるときだけ、それを使う (使ったことを stderr に 1 行)。
    """
    slug = _env_mission_for_task(task_id, matches)
    if slug:
        print(
            f"[plan.sh {command}] --mission 省略: CREWVIA_MISSION_SLUG={slug} を使います "
            f"({task_id} の worker={os.environ.get('AGENT_NAME')} が AGENT_NAME と一致し実行中)",
            file=sys.stderr,
        )
        return slug
    lines = [f"task '{task_id}' exists in multiple missions: {matches}. Use --mission."]
    lines.append("  どの mission か決められません。打つコマンド (引数は元のまま、--mission を足す):")
    for s in matches:
        lines.append(f"    plan.sh {command} {task_id} --mission {s} ...")
    die("\n".join(lines))


def agent_busy_elsewhere(agent, mission, task_id, slugs):
    """`agent` が、`mission/task_id` とは **別の** task を持っているなら、その説明 (1 行)。無ければ None。

    `pull --task` の二重割り当て拒否 (t009 / #22) の判定。2 つの証拠のどちらか一方でも
    別の task を指していれば「持っている」:

      * card: worker が `agent` で status が `in_progress` の card。
      * assignment: `queue/assignments/<agent>` が別の task を指していて、**その task が手放されて
        いない** (in_progress / needs_director / verifying ... 。完了・failed・pending・
        card が見つからない、は手放し済みの孤児)。

    needs_director / needs_human_review の card だけでは「持っている」にしない: Kai-codex
    (使い捨ての reviewer) は needs-director 後も名前が card に残り、それを持っていることにすると
    以後の codex-review が恒久的に取れなくなる (#13 の再発)。dispatcher が判断待ちの Worker に
    task を送らないのは dispatcher 側 (`worker_waits_on_director`) の話。
    孤児の assignment は次の `publish_assignment` が上書きする (codex_review_slot_busy と同じ扱い)。

    assignment が **読めない** ときは、別の task を指していないと証明できないので「持っている」に
    数える (上書きが、まさに防ぎたい事故の再現になる)。キューロックの中で呼ぶこと。
    """
    for slug in slugs:
        if not os.path.exists(mission_dir(slug)):
            continue
        for meta, _body in list_tasks(slug):
            if (meta.get('worker') == agent and meta.get('status') == 'in_progress'
                    and not (slug == mission and meta.get('id') == task_id)):
                return f"card {slug}/{meta.get('id')} が in_progress です"

    verdict = classify_assignment(agent, mission, task_id, None)
    if verdict == ASSIGN_UNVERIFIABLE:
        return describe_assignment_verdict(agent, verdict)
    if verdict != ASSIGN_OTHER_TASK:
        return None
    published = _TASK_CARDS.read_regular_text_or_unreadable(assignment_path(agent))
    if _TASK_CARDS.is_unreadable(published):
        return describe_assignment_verdict(agent, ASSIGN_UNVERIFIABLE)
    other_mission, _, other_task = published.strip().partition(':')
    if not other_mission or not other_task or not os.path.exists(mission_dir(other_mission)):
        return None   # 形が違う / mission が無い: 指す先が無い孤児
    released = _TASK_STATUS.RELEASED_WORK_STATUSES | {'pending'}
    for meta, _body in list_tasks(other_mission):
        if meta.get('id') == other_task:
            status = meta.get('status')
            if status in released or status == CORRUPT_TASK_STATUS:
                return None
            return f"assignment/{agent} が task {other_mission}/{other_task} (status={status}) を指しています"
    return None


def cmd_resolve_mission(args):
    """plan.sh resolve-mission <task_id> [--mission <slug>]

    その task が属する mission の slug を **1 行だけ** stdout に出す (読み取り専用)。
    `--mission` を省略したときの規則は `pull` と同じ (`mission_search_order()`):
    default_mission 優先で active mission を探し、最初に task を持つものを採る。
    kai-review.sh が「実効 mission」を pull の **前に** 1 度だけ解決して保持するのに使う (t026)。
    見つからなければ exit 1 (stdout には何も出さない)。
    """
    opts, positional = parse_opts(args, {'--mission': 'value'})
    if len(positional) != 1:
        die("resolve-mission requires exactly one <task_id>\\n"
            "Usage: plan.sh resolve-mission <task_id> [--mission <slug>]")
    task_id = positional[0]
    state = load_state()
    slugs = mission_search_order(opts.get('--mission'), state)
    for slug in slugs:
        if os.path.exists(task_path(slug, task_id)):
            print(slug)
            return
    die(f"task '{task_id}' not found in mission(s): {slugs}")


def _target_pr_base_from_record(slug, meta):
    """target_dir の task の PR base を、card の今の (最新の) 試行の record の `git` 欄から読む (§17.5)。読み取り専用。

    戻り値 `(kind, value)`: `('ok', <既定 branch>)` / `('legacy', None)` / `('fail', <理由>)`。
    新旧を分ける印は **`git.worktree` が null か** (`git` 欄の有無ではない: record の `git` は常に 5 キーで、worktree 無しで
    走った旧 task も全部 null の 5 キーを持つ)。
      (a) `git.worktree` が非 null で `git.pr_base` が `branch_name_problem` を通る → ok
      (b) card に試行が無い / record が無い / `git.worktree` が null → legacy (今までどおり `main`)
      (c) record が読めない・形が違う・id が不正、`git.worktree` が非 null なのに `pr_base` が null・空・不正 → fail
    """
    xid = meta.get('current_execution_id')
    if xid is None or xid == '':
        return ('legacy', None)
    if not _EXEC.is_execution_id(xid):
        return ('fail', 'current_execution_id の形が不正です')
    try:
        got = _STORE.read_execution_record(QUEUE_DIR, slug, xid)
    except _STORE.InvalidName:
        return ('fail', 'mission の識別子が不正です')
    if got[0] == 'absent':
        return ('legacy', None)
    if got[0] == 'unreadable':
        return ('fail', f'試行の record を読めません ({got[1]})')
    record = got[1]
    if _EXEC.record_shape_problem(record) is not None:
        return ('fail', '試行の record の形が不正です')
    git = record['git']
    if git.get('worktree') is None:
        return ('legacy', None)
    value = git.get('pr_base')
    if not isinstance(value, str) or _GIT_POLICY.branch_name_problem(value) is not None:
        return ('fail', 'record の git.pr_base が使えません (null・空・不正)')
    return ('ok', value)


def cmd_pr_base(args):
    """PR の base branch を 1 行出す (読み取り専用。ロックも取らない・queue を書かない)。

    エージェントが PR base を取る**唯一の入口** (knowledge/git-policy.md §3・§5)。env では渡さない。
    task の決め方は 2 つ:

      * 引数なし: 自分 (AGENT_NAME) の assignment (`<mission>:<task>`) の task。card が `in_progress` で
        `worker` が自分であることも確かめる (assignment と card の食い違いで別の task の base を返さない)。
      * `--mission <slug> --task <id>` (どちらかが指定されたら明示の形。両方必須・空も指定とみなして検証で拒否): 他人の task の PR を扱う Director / review の Worker 向け。
        AGENT_NAME・assignment・status・worker を見ない (所有者の検査をしない)。

    task が決まった後は共通: card に `target_dir` があれば、**今の試行の record の `git` 欄**を読む (§17.5。mission の
    `git:` は見ない): (a) `git.worktree` が非 null で `git.pr_base` が使える → それ・(b) record が無い / `git.worktree` が
    null (worktree 無しで走った旧 task) → `DEFAULT_PR_BASE` (D17)・(c) record が読めない / `git.worktree` が非 null なのに
    `pr_base` が使えない → exit 1 (main に倒さない)。target_dir が無ければ mission.yaml の `git:` の `pr_base` (Resolver)。
    `--diff-ref` は branch 名の代わりに diff の base の ref (`origin/<pr_base>`。旧 target task (b) だけ local の `main`)。

    **決められなければ exit 1・stdout 空**。`main` に倒さない (custom の `pr_base` の mission で PR の行き先を間違える)。
    active mission だけを見る: 退避済み (archive) の mission の task は exit 1 (PR を作る・付け替えるのは merge 前で、
    mission は active のはず)。
    """
    opts, _ = parse_opts(args, {'--mission': 'value', '--task': 'value', '--diff-ref': 'bool'})
    # 「指定されたか」は presence で見る (値の真偽ではない)。`--mission "" --task ""` を引数なしの形 (自分の
    # assignment) に倒すと、他の PR から取り出した識別子が空だったときに無関係な base を成功で返す。
    explicit = '--mission' in opts or '--task' in opts
    if explicit and not ('--mission' in opts and '--task' in opts):
        die("pr-base: --mission と --task は両方指定してください (片方だけでは引数なしの形に倒しません)")

    agent = ''
    if explicit:
        slug, task_id = opts['--mission'], opts['--task']
    else:
        agent = os.environ.get('AGENT_NAME', '')
        if not agent:
            die("pr-base: AGENT_NAME が空です (自分の task を決められません。他人の task なら --mission と --task)")
        require_valid_agent_name(agent)
        published = _TASK_CARDS.read_regular_text_or_unreadable(assignment_path(agent))
        if _TASK_CARDS.is_unreadable(published):
            die(f"pr-base: {agent} の assignment を読めません ({published.reason})。自分の task を決められません")
        slug, sep, task_id = published.strip().partition(':')
        if not sep or not slug or not _TASK_CARDS.TASK_ID_RE.fullmatch(task_id):
            die(f"pr-base: {agent} の assignment の形が違います。自分の task を決められません")

    # パスを組み立てる前に、mission と task の両方の識別子を検証する (`--mission ../archive/demo` で active な
    # mission の外の card を読ませない。assignment 由来の値も同じ関数を通す)。
    try:
        _GIT_POLICY.check_mission_slug(slug)
        _GIT_POLICY.check_task_id(task_id)
    except _GIT_POLICY.GitPolicyError as e:
        die(f"pr-base: 識別子が使えません: {_GIT_POLICY.format_policy_error(e)}")

    if not os.path.isdir(mission_dir(slug)):
        where = ' (退避済み。pr-base は active な mission だけを見ます)' if os.path.isdir(
            os.path.join(ARCHIVE_DIR, slug)) else ''
        die(f"pr-base: mission '{slug}' が active な mission に無い{where}")
    if not os.path.exists(task_path(slug, task_id)):
        die(f"pr-base: task '{task_id}' が mission '{slug}' に無い")
    meta, _body = load_task(slug, task_id)
    if not explicit:
        if meta.get('status') != 'in_progress' or (meta.get('worker') or '') != agent:
            die(f"pr-base: {slug}/{task_id} は {agent} が実行中の task ではありません "
                f"(status={meta.get('status')}, worker={meta.get('worker')})。assignment と card が食い違っています")

    if meta.get('target_dir'):
        kind, value = _target_pr_base_from_record(slug, meta)
        if kind == 'fail':
            die(f"pr-base: {slug}/{task_id}: target の task の PR base を決められません ({value})。"
                f"main に倒しません (worktree を作った task の base が読めないのは異常です)")
        if kind == 'legacy':
            # record が無い / worktree 無しで走った旧 task: 今までの挙動 (D17)。既定値を使う場所はここ 1 か所 (Resolver の定数)。
            print(_GIT_POLICY.DEFAULT_PR_BASE)
        else:
            print(f"{_GIT_POLICY.REMOTE}/{value}" if opts.get('--diff-ref') else value)
        return
    try:
        policy = _GIT_POLICY.load_git_policy(slug, queue_dir=QUEUE_DIR)
    except _GIT_POLICY.GitPolicyError as e:
        die(f"pr-base: mission '{slug}' の git policy を決められません: {_GIT_POLICY.format_policy_error(e)}")
    value = _GIT_POLICY.pr_base(policy)
    print(f"{_GIT_POLICY.REMOTE}/{value}" if opts.get('--diff-ref') else value)


def cmd_model_for(args):
    """task の**実効モデル** (`model_override` があればそれ、無ければ skills の既定) を 1 行出す。読み取り専用
    (ロックも取らない・queue を書かない)。start.sh の束ねた起動 (`CREWVIA_BIND_TASK`) が使う (設計 §4.3-3・§5)。

    **決められなければ exit 1・stdout 空** (既定に倒さない): mission / task の識別子が使えない・card が無い・読めない・
    `model_override` が別名でない・既定モデルが空 (CLI の既定) / config が読めない。識別子は `pr-base` と同じく
    パスにする前に `check_mission_slug` / `check_task_id` で検査する。"""
    opts, positional = parse_opts(args, {'--mission': 'value', '--source': 'bool'})
    if '--mission' not in opts:
        die("model-for: --mission <slug> が必要です", 1)
    slug, task_id = opts['--mission'], positional[0]
    try:
        _GIT_POLICY.check_mission_slug(slug)
        _GIT_POLICY.check_task_id(task_id)
    except _GIT_POLICY.GitPolicyError as e:
        die(f"model-for: 識別子が使えません: {_GIT_POLICY.format_policy_error(e)}")
    if not os.path.isdir(mission_dir(slug)):
        die(f"model-for: mission '{slug}' が active な mission に無い")
    if not os.path.exists(task_path(slug, task_id)):
        die(f"model-for: task '{task_id}' が mission '{slug}' に無い")
    meta, _body = load_task(slug, task_id)
    override, problem = _WORKER_MODEL.override_of(meta)
    if problem:
        die(f"model-for: {slug}/{task_id}: {problem}")
    cfg = _CONFIG.load_effective(REPO_ROOT)
    if _CONFIG.is_unreadable(cfg):
        die(f"model-for: config を読めません: {cfg.reason}")
    model = _MODEL.effective_model(os.path.join(REPO_ROOT, 'config', 'crewvia.yaml'), meta.get('skills') or [], override)
    if not model:
        die(f"model-for: {slug}/{task_id} の実効モデルを決められません (既定モデルが空)")
    # --source: 2 行目に出どころ (model.json の source と同じ語彙): card に model_override があれば override・無ければ skill。
    print(model)
    if opts.get('--source'):
        print('override' if override else 'skill')


def cmd_resolve_pr(args):
    """PR 番号から、その PR を作った task を `<mission_slug>/<task_id>` で 1 行だけ出す (読み取り専用。
    ロックも取らない・queue を書かない)。

    方針転換 (t006): PR 本文の `task:` 行を解析する方式は 3 巡のレビューで fail-open の抜けを出し続けた
    (shlex / クォート除去の穴)。`pr_number` は `plan.sh done --pr` で card の frontmatter に既に書かれて
    いるので、review task が走る時点 (実装 task が done 済み) ではキューに聞けば済む。`task:` 行そのものは
    人が PR を見て分かる表示として worker.md のテンプレートに残すが、判定の根拠にはしない。

    探す範囲は **active mission だけ** (`pr-base` と同じ規則。`knowledge/git-policy.md` §3)。`pr_number` が
    付く時点で実装 task は done 済みのはずで、mission はまだ active のはず — 退避済み (archive) にしか
    無い mission は見ない。**決められなければ `main` に倒す pr-base と同じ思想**で exit 1・stdout 空にする
    (既定の task に倒すと、別の task の stacked PR 判定を間違った task に対して行う事故になる)。

    候補は、この mission 群の全 task card のうち `pr_number == N` **かつ skills が `PR_PROPAGATION_SKILLS`
    (codex-review / review) と重ならない**ものだけ。`propagate_pr_number()` が実際に pr_number を書き込む
    下流の定義そのもの (`PR_PROPAGATION_SKILLS`) を再利用するので、伝播で同じ番号を持っただけの下流の
    codex-review / review の task は自然に除外される — これが課題 3「同じ pr_number を持つ card が複数ある
    場合にどれを返すか」の規則 (t006 retry / review P3-1)。

    **前は `deliverable == 'pr'` で絞っていたが、この欄は `deliverable_required` (t013) 印の付いた
    (= それより後に init された) mission にしか強制されない。** 古い mission の card は `deliverable` を
    宣言しないまま `done --pr` できる (done は `deliverable` が無ければ `--pr` を要求するだけで、
    フィールド自体は書かない宣言なしの経路がある) ので、その絞り込みでは候補が 0 件になり、古い mission の
    review が resolve-pr を使った途端に全部 Director へ上がる退行を起こしていた。`PR_PROPAGATION_SKILLS`
    による除外は `deliverable` の有無に関係なく働くのでこの退行が無い。

    候補はさらに `target_dir` で絞る (t006 retry / review P2)。PR 番号は 1 つの GitHub repo の中でしか
    一意でないが、card は repo を直接持たず `target_dir` が唯一の手がかり — 絞らずに全 active mission を
    見ると、crewvia 本体の task と TARGET_DIR の別 repo の task がたまたま同じ番号を持つ事故 (番号は repo
    ごとに独立に採番されるので珍しくない) で違う task を返しうる。既定は `pull` と同じ規則 (`--target-dir`
    flag > `TARGET_DIR` env var > None = crewvia 本体)。呼び出し元は `gh pr view <N>` を打った cwd と同じ
    repo の文脈でこのコマンドを呼ぶので、Worker の `TARGET_DIR` がそのまま正しい絞り込みになる (review task
    自身の `target_dir` は、対象 task と同じ値を Director が `add` 時に明示する運用)。

    候補が 1 件なら `<mission>/<task_id>` を出す。0 件・2 件以上はどちらも一意に決められないので exit 1・
    stdout 空 (`[破損]` の card は pr_number を持たないので候補にならない)。
    """
    opts, positional = parse_opts(args, {'--target-dir': 'value'})
    raw = positional[0]
    try:
        pr_number = int(raw)
    except ValueError:
        die(f"resolve-pr: PR 番号は整数で指定してください: {raw!r}")
    if pr_number <= 0:
        die(f"resolve-pr: PR 番号は正の整数にしてください: {pr_number}")

    # --target-dir flag > TARGET_DIR env var > None (crewvia 本体)。`pull` と同じ規則 (t006 retry / P2)。
    # 「渡されたか」と「値」を分けて見る: 渡されたのに空 (空白のみ含む) を省略扱いにすると、TARGET_DIR /
    # crewvia 本体に落ちて別 repo の同番号 PR の task を成功として返す (#339 の Codex P2)。
    # 呼び出し側の `--target-dir "$var"` で var が想定外に空のときは、答えを決められないので拒否 (何も書かない)。
    if '--target-dir' in opts:
        explicit_td = opts['--target-dir']
        if not explicit_td.strip():
            _usage_exit("--target-dir に空の値は渡せません "
                        "(省略すれば TARGET_DIR / crewvia 本体を見ます)")
        effective_target = os.path.abspath(os.path.expanduser(explicit_td))
    else:
        env_td = os.environ.get('TARGET_DIR', '').strip()
        effective_target = os.path.abspath(env_td) if env_td else None

    state = load_state()
    candidates = []
    for slug in list(state.get('active_missions') or []):
        for meta, _body in list_tasks(slug, quiet=True):
            if meta.get('pr_number') != pr_number:
                continue
            if set(meta.get('skills') or []) & set(PR_PROPAGATION_SKILLS):
                continue
            if (meta.get('target_dir') or None) != effective_target:
                continue
            candidates.append((slug, meta['id']))
    if len(candidates) != 1:
        die(f"resolve-pr: PR #{pr_number} の task を一意に決められません ({len(candidates)} 件: {candidates})")
    slug, task_id = candidates[0]
    print(f"{slug}/{task_id}")


def cmd_ci_gate(args):
    """PR の CI の門 (読み取り専用。ロックも取らない・queue も registry も書かない)。

    **Director が merge の直前に引く** (`agents/director.md` §12「merge 手順」)。通知 (`merge-ready` / `ci-green`) は
    「そのとき緑だった」という知らせで merge の瞬間の保証ではないので、引き直して **PASS 行の head をそのまま**
    `gh pr merge --match-head-commit` に渡す (gh で取り直すと門を通っていない head を merge しうる)。

    設計: `knowledge/ci-wait-operations.md` §2.2。通すとき exit 0 で `ci-gate: PASS PR #N head=<40 桁>` を 1 行、
    通さないとき **exit 1** で `ci-gate: DENY PR #N <理由の固定語>` を 1 行 (stdout)。使い方の誤り・記録が無い・
    gh が使えない・読めない、はすべて「通さない」(exit 1)。判定は `lib_ci_status.gate_verdict` の 1 か所
    (ここに条件を書き写さない)。PASS のときだけ 2 行目に承認 head の判定 `ci-gate: approved_head ok|no_approval|
    approved_head_mismatch` (`lib_ci_status.approval_verdict`。exit コードには効かない)。待ちを解く・done にする・Rule 5 / watchdog を黙らせることには使わない。

    記録は card の `pr_number` == N の task (active mission。`--target-dir` / `TARGET_DIR` / 無ければ crewvia 本体で
    絞る = `resolve-pr` と同じ規則) の `registry/ci/` の記録のうち `observed_at` が最も新しいもの。PR の現 head は
    門を引く瞬間に gh で取り直す。

    `--since <epoch 秒>` (`wait_ci_gate.sh` の待ち始め): それより前に取った `failed` の記録は結論にせず
    `DENY … failed_before_wait` (待つ側の語。`lib_ci_status.reason_for_wait`) にする。PASS には影響しない。
    """
    opts, positional = parse_opts(args, {'--target-dir': 'value', '--repo': 'value', '--since': 'value'})
    since = None
    if '--since' in opts:
        try:
            since = float(opts['--since'])
        except ValueError:
            _usage_exit("--since は epoch 秒の数値で指定してください")
    try:
        pr_number = int(positional[0])
    except ValueError:
        die(f"ci-gate: PR 番号は整数で指定してください: {positional[0]!r}")
    if pr_number <= 0:
        die(f"ci-gate: PR 番号は正の整数にしてください: {pr_number}")
    if '--target-dir' in opts:
        if not opts['--target-dir'].strip():
            _usage_exit("--target-dir に空の値は渡せません (省略すれば TARGET_DIR / crewvia 本体を見ます)")
        effective_target = os.path.abspath(os.path.expanduser(opts['--target-dir']))
    else:
        env_td = os.environ.get('TARGET_DIR', '').strip()
        effective_target = os.path.abspath(env_td) if env_td else None
    # 束ねる範囲 (repo, PR) は lib_ci_status.pr_scope の 1 か所。--repo owner/name があれば pr_repo の card だけを見る
    if '--repo' in opts:
        try:
            gate_probe = {'pr_repo': opts['--repo'] or None, 'target_dir': None}
            if not _CI_STATUS.pr_repo_of(gate_probe):
                raise ValueError('empty')
        except ValueError:
            _usage_exit("--repo は owner/name の形で指定してください")
        gate_scope = _CI_STATUS.pr_scope(gate_probe)
        effective_target = None
    else:
        gate_scope = _CI_STATUS.pr_scope({'target_dir': effective_target})
        gate_probe = {'target_dir': effective_target}

    def deny(reason):
        print(f"ci-gate: DENY PR #{pr_number} {reason}")
        sys.exit(1)

    try:
        state = load_state()
    except SystemExit:
        deny('unknown:state_unreadable')
    newest = None
    reviews = []
    for slug in list(state.get('active_missions') or []):
        for meta, _body in list_tasks(slug, quiet=True):
            if meta.get('pr_number') != pr_number or _CI_STATUS.pr_scope(meta) != gate_scope:
                continue
            if set(meta.get('skills') or ()) & set(_CI_STATUS.APPROVAL_SKILLS):
                reviews.append({'status': meta.get('status'), 'completed_at': meta.get('completed_at'),
                                'result': _HISTORY.result_section(_body)})
            rec = _CI_STATUS.read_record(registry_dir(), slug, meta['id'], pr_number=pr_number, scope=gate_scope)
            if rec is not None and (newest is None or rec['observed_at'] > newest['observed_at']):
                newest = rec
    if newest is None:
        deny('unknown:no_record')
    head, err = _CI_STATUS.fetch_pr_head(pr_number, cwd=effective_target or REPO_ROOT,
                                         repo_args=_CI_STATUS.scope_repo_args(gate_probe))
    ok, reason = _CI_STATUS.gate_verdict(newest, pr_head=head if err is None else None, now=time.time(), scope=gate_scope)
    if err is not None and not ok:
        reason = f'unknown:{err}'
    if not ok:
        deny(_CI_STATUS.reason_for_wait(reason, newest, since))
    print(f"ci-gate: PASS PR #{pr_number} head={head}")
    # 承認 head の判定 (設計 §2.5)。exit コードは CI の門のまま (PASS = 0)。承認が無い・違うことは 2 行目の固定語で知らせる
    approved, why = _CI_STATUS.approval_verdict(reviews, pr_head=head)
    print("ci-gate: approved_head " + ('ok' if approved else why))


#: pull の domain error → exit code (execution.md §4.4)。exit 2 は pull では「タスクなし (idle)」の意味なので、
#: Controller のどのコードも 2 にしない (memory pull-exit-2-is-idle-usage-errors-must-be-1)。照合の 3 つだけ 3。
_PULL_EXECUTION_EXIT_CODES = frozenset({
    _EXEC.EXECUTION_NOT_FOUND, _EXEC.EXECUTION_NOT_CURRENT, _EXEC.EXECUTION_ALREADY_TERMINAL})


#: `plan.sh retire` が exit 3 (PRECONDITION_UNMET) で返す理由のうち、Controller のコード (EXECUTION_* / STATE_INVALID) に無いもの。
#: watchdog (`lib_retirement.RETIRE_SETTLED_CODES` / `RETIRE_CHECKPOINT_CODE`) が stderr の最後の行のこの値で読み分ける。
APPROVED_HEAD_NOT_LAST = 'APPROVED_HEAD_NOT_LAST'
RETIRE_CHECKPOINT_INVALID = 'CHECKPOINT_INVALID'
RETIRE_STATUS_NOT_RETIRABLE = 'RETIRE_STATUS_NOT_RETIRABLE'
RETIRE_WORKER_MISMATCH = 'RETIRE_WORKER_MISMATCH'
RETIRE_ASSIGNMENT_UNVERIFIABLE = 'RETIRE_ASSIGNMENT_UNVERIFIABLE'


def _error_code_line(code):
    """機械が読む経路: stderr の**最後の行**に固定形式で出す (文言は変えてよいが、この 1 行の形は変えない)。"""
    return f"[plan.sh] error_code={code}"


def _pull_controller_die(e):
    """Controller の domain error を pull の終わり方に写す。固定コード + 位置・識別子だけ (card の中身は出さない)。"""
    code = 3 if e.code in _PULL_EXECUTION_EXIT_CODES else 1
    die(f"[plan.sh pull] {e.message}\n{_error_code_line(e.code)}", code)


def _execution_caller(opts):
    """done / fail / needs-director / ready-for-verification / verifying / verify-result が名乗る試行 (execution.md §5.2)。

    ID の出どころは **`--execution <id>` だけ**。env `CREWVIA_EXECUTION_ID` は読まない (E5 / execution.md §20.11): `.crewvia-env` は
    Director の reset や別 Worker の再 pull で新しい試行の ID に上書きされうるので、古い Worker が source して付け忘れると
    置き換えの試行を名乗って照合を通ってしまう。`--execution` が無ければ「名乗りなし」(active の試行があれば
    EXECUTION_REQUIRED exit 3)。agent 名は照合の根拠にしない (AC-04)。

    **「指定されたか」は presence で見る** (01b G3): `--execution ""` を名乗りなしに倒さない
    (`retire --execution ""` と同じく exit 1・何も書かない)。名乗った値の形が違えば Controller が
    `EXECUTION_NOT_FOUND` (exit 3) で拒否する。**ロックを取る前に呼ぶこと** (拒否は何も書かない)。
    """
    agent = os.environ.get('AGENT_NAME') or None
    if '--execution' in opts:
        value = opts['--execution']
        if not value.strip():
            die("[plan.sh] --execution には execution id (ex-…) が必要です。空の値は「名乗りなし」として扱いません"
                " (名乗らないなら --execution ごと外してください)。何も書いていません。")
        return _CONTROLLER.Caller(value, 'flag', agent)
    if os.environ.get('CREWVIA_EXECUTION_ID'):
        # 値は出さない。env を黙って無視すると「名乗ったはずなのに拒否された」理由が分からない
        print("[plan.sh] env の CREWVIA_EXECUTION_ID は名乗りに使いません。--execution <ex-…> で渡してください。",
              file=sys.stderr)
    return _CONTROLLER.NO_CALLER


#: 何も書かずに終わる照合の拒否 (E5 PR-2。execution.md §20.5 の 6)。UsageExit で出して task-graph を再生成しない
_NO_WRITE_REFUSALS = frozenset({
    _EXEC.EXECUTION_NOT_FOUND, _EXEC.EXECUTION_NOT_CURRENT, _EXEC.EXECUTION_ALREADY_TERMINAL, _EXEC.EXECUTION_REQUIRED,
    _EXEC.HISTORY_MISMATCH, _EXEC.HISTORY_AMBIGUOUS,
    _EXEC.ATTEMPT_ACTIVE, _EXEC.ATTEMPT_CAP, _EXEC.RETRY_NOT_ALLOWED,
    _EXEC.NOT_REOPENABLE, _EXEC.CASCADE_ACTIVE_DOWNSTREAM, _EXEC.CASCADE_SKIPPED_ON_PATH, _EXEC.CASCADE_FAILED_ON_PATH,
    _EXEC.CASCADE_NO_EXECUTION, _EXEC.CASCADE_UNREADABLE_CARDS, _EXEC.MISSION_ARCHIVED, _EXEC.REOPEN_INTENT_GRAPH_FROZEN})


#: 未完の reopen の intent がある mission での、plan.sh の全サブコマンドの扱い (t067。設計 §4.3.1)。**この表が唯一の判定**。
#: `allow` = 通す / `refuse` = 止める (サブコマンドが `_refuse_write_while_intent_pending` を自分のロックの中で呼ぶ) /
#: `own` = 本体の中に専用の扱いがある (reopen = 同じ root は続きを実行・別の root は拒否 / pull・archive = INCOMPLETE で止める)。
#: allowlist (通すものだけを列挙し、他は止める): 新しいサブコマンドは表に載せないと構造テストが赤になる。
_INTENT_FREEZE = {
    # 回復の出口・Worker の作業を失わせない報告・窓を閉じる側
    'reopen': 'own', 'retire': 'allow',
    'done': 'allow', 'fail': 'allow', 'needs-director': 'allow', 'ready-for-verification': 'allow',
    'verifying': 'allow', 'verify-result': 'allow',
    # 読み取り専用 (queue の card を書かない)
    'status': 'allow', 'history': 'allow', 'store-check': 'allow', 'lint': 'allow', 'snapshot': 'allow',
    'dashboard-data': 'allow', 'resolve-mission': 'allow', 'pr-base': 'allow', 'resolve-pr': 'allow', 'ci-gate': 'allow',
    'task-graph': 'allow', 'board': 'allow', 'resync': 'allow', 'model-for': 'allow',
    # card・intent に触れない (新しい mission の作成 / 有効化 / mission.yaml の review 状態 / registry の孤児 assignment)。
    # 『通す』の各行が mission dir の移動・置き換え・削除・state.yaml の書き換えを内部で起こさないかの表は設計 §4.3.1 (PR #308 fix 5):
    # init は `--force` で既存の mission を退避する = 本体の中で `_die_if_intent_stuck_before_move` が止める (他の形は新しい slug を作るだけ)。
    # archive は移動そのもの (own)。launch / review は mission.yaml の status 1 欄、reap-orphan-assignment は registry だけ
    'init': 'allow', 'launch': 'allow', 'review': 'allow', 'reap-orphan-assignment': 'allow',
    # 止める側: update の全部の形・add・release-dep・retry (別の reopen・pull・archive は own)
    'update': 'refuse', 'add': 'refuse', 'release-dep': 'refuse', 'retry': 'refuse',
    'pull': 'own', 'archive': 'own',
}


def _die_if_intent_stuck_before_move(slug, command):
    """mission dir を**動かす** (退避 / `init --force` の置き換え) 前に、その mission の未完の reopen の intent が残っていれば止める
    (PR #308 fix 5)。intent ごと退避先に移ると回復の経路 (`<slug>/reopen-intents/`) が消える。`recover_before(intent_missions=[slug])` の後に
    呼ぶ: 完了できる intent はそこで完了済みなので、ここに残るのは**完了できなかった intent**だけ。active かどうかを問わない。
    読めない intent も「ある」側に倒す。何も動かさない・固定コード・出口を出す。"""
    pending = slug in _INTENT_BLOCKED
    if not pending:
        try:
            pending = bool(_CONTROLLER.list_pending_intents(_txn(), slug))
        except _EXEC.ControllerError:
            pending = True
    if pending:
        die(f"[plan.sh {command}] mission '{slug}' に完了できない reopen の intent があります。何も動かしていません。"
            f"`plan.sh store-check` の reopen-intent-incomplete を見て直してから (同じ引数の `plan.sh reopen` を再実行)、やり直してください\n"
            f"{_error_code_line(_EXEC.REOPEN_INTENT_INCOMPLETE)}", 1)


def _refuse_write_while_intent_pending(slug, command, task_id=None):
    """未完の reopen の intent がある mission で、`_INTENT_FREEZE` が `refuse` のコマンドを拒否する (t067。t065 の「依存の形を変える
    書き込み」だけの拒否を、allowlist に広げた)。`with_lock()` の中で、`recover_before` の後・何かを書く前に呼ぶ。

    intent は保存した一覧で実行する。回復が止まっている間に、辺 (add / update --blocked-by / release-dep)・status (update --status
    skipped / in_progress)・試行 (retry) が動くと、一覧と経路が食い違い打ち直しを誤らせる (PR #308 の指摘は 4 巡ともこの形)。
    回復が完了できるなら `recover_before` が先に完了させているので、ここに来るのは**完了できなかった intent が残っているとき**だけ
    (`_INTENT_BLOCKED` に頼らず intent の dir を直に見る = 回復を省いた呼び出しでも同じ答え)。読めない intent も「ある」側に倒す。
    exit 3・何も書かない (`UsageExit` = task-graph を再生成しない)・固定コード・出口を出す。"""
    verdict = _INTENT_FREEZE.get(command)
    if verdict is None:
        die(f"[plan.sh {command}] _INTENT_FREEZE にサブコマンドが載っていません (内部エラー。何も書いていません)", 1)
    if verdict != 'refuse':
        return
    pending = slug in _INTENT_BLOCKED
    if not pending:
        try:
            pending = bool(_CONTROLLER.list_pending_intents(_txn(), slug))
        except _EXEC.ControllerError:
            pending = True
    if not pending:
        return
    where = f"{slug}/{task_id}" if task_id else slug
    print(f"[plan.sh {command}] {where}: 未完の reopen の intent がある mission では queue を書き換えられません (通すのは同じ reopen の再実行・"
          f"retire・Worker の報告・読み取りだけ)。何も書いていません。出口: 先に同じ引数の `plan.sh reopen` を再実行して完了させてください "
          f"(止めている task があれば `plan.sh store-check` の reopen-intent-blocked を見て、Director が card を直接片付けてから)\n"
          f"{_error_code_line(_EXEC.REOPEN_INTENT_GRAPH_FROZEN)}", file=sys.stderr)
    raise UsageExit(_EXEC.EXIT_CODES[_EXEC.REOPEN_INTENT_GRAPH_FROZEN])


def _controller_die(command, e):
    """Controller の domain error を終わり方に写す (pull 以外の全コマンド)。exit code は `lib_execution.EXIT_CODES`
    (遷移の拒否 `INVALID_TRANSITION` は今までの `REFUSED_TRANSITION` と同じ 2。照合の 3 つは 3)。stderr の**最後の行**に
    固定形式の `error_code=<CODE>` を出す。メッセージは固定の文言 + 識別子だけ (card の中身・名乗られた値は出さない)。"""
    prefix = '' if e.message.startswith("task '") else f"[plan.sh {command}] "
    text = f"{prefix}{e.message}\n{_error_code_line(e.code)}"
    if e.code in _NO_WRITE_REFUSALS:
        # 照合の拒否 4 つは何も書かない: 普通の SystemExit (die) だと末尾の dispatch が task-graph を再生成してしまう
        print(text, file=sys.stderr)
        raise UsageExit(_EXEC.EXIT_CODES[e.code])
    die(text, _EXEC.EXIT_CODES[e.code])


def _resend_conflict(command, slug, task_id, fields):
    """同じ ID の再送だが**中身が記録と違う**ときの終わり方 (exit 3・何も書かない。execution.md §4.4 / §16.10)。

    Controller の IDEMPOTENT は「同じ試行が同じ操作で終わっている」ことしか言わない。done の `--pr` / Result・fail の head /
    handoff・needs-director の reason が違うまま exit 0 を返すと、打ち直した Worker は直ったと読むが card は最初のまま
    (E3 の前は 2 回目はすべて exit 2 だった)。文言は固定で、出すのは項目名だけ (名乗られた値・card の中身は出さない)。
    コードは「その試行は既に終わっていて、別の中身への変更」の `EXECUTION_ALREADY_TERMINAL` (verify-result の conflict と同じ)。
    """
    code = _EXEC.EXECUTION_ALREADY_TERMINAL
    die(f"[plan.sh {command}] {slug}/{task_id}: 同じ試行の {command} は既に記録済みで、今回の指定は記録と違います"
        f" (違う項目: {', '.join(fields)})。同じ ID の再送は同じ中身だけ受け付けます。何も書いていません。\n"
        f"{_error_code_line(code)}", _EXEC.EXIT_CODES[code])


def _result_section_matches(body, result):
    """card の `## Result` が `result` と同じか (done の再送の比較)。

    done は `build_task_body(desc, result)` の後ろに、needs-director の `## Needs-Director 詳細` のような**末尾の節**を残す
    (`append_trailing_body_section`)。`parse_task_body` はそれも Result の一部として返すので、`result` の後ろが空か、
    `## ` で始まる節のときだけ同じとみなす (前方一致だけだと、記録より短い Result の再送が通る)。
    """
    stored = parse_task_body(body)[1]
    wanted = demote_section_headings(result).strip()     # 書き込みと同じ正規化 (行頭 `## ` は `###` で保存される)
    if not stored.startswith(wanted):
        return False
    rest = stored[len(wanted):]
    return rest == '' or (rest.startswith('\n') and rest.lstrip().startswith('## '))


def _done_resend_differences(meta, body, result, pr_number, no_pr_reason):
    """`done` の再送の要求と card の違う項目 (空なら同じ中身)。`--pr` も `--no-pr` も無い再送は PR について何も主張しない
    (最初の done も付けずに通った・Director が `update --pr-number` で入れた番号を持つ card がありうる)。"""
    diffs = []
    if pr_number is not None and meta.get('pr_number') != pr_number:
        diffs.append('--pr')
    if no_pr_reason is not None and (meta.get('no_pr_waiver') != no_pr_reason
                                     or meta.get('pr_number') not in (None, '')):
        diffs.append('--no-pr')
    if not _result_section_matches(body, result):
        diffs.append('Result')
    return diffs


def _fail_resend_differences(meta, head, no_head, handoff_path):
    """`fail` の再送の要求と card の違う項目。比べ方は書き込み (`_validate_fail_evidence`) と同じ正規化
    (理由の空白の畳み方・head の完全 SHA 化・handoff の normpath)。handoff を付けなかった再送は「handoff なし」の主張。"""
    diffs = []
    if (head is None) == (no_head is None):
        diffs.append('--head/--no-head')      # 最初の fail が通った形ではない (両方・どちらも無い)
    elif no_head is not None:
        if meta.get('fail_head_waiver') != ' '.join(str(no_head).split()) or meta.get('fail_head'):
            diffs.append('--no-head')
    else:
        full, _why = _resolve_head_commit(head)
        if full is None or meta.get('fail_head') != full:
            diffs.append('--head')
    recorded = os.path.normpath(handoff_path) if handoff_path else None
    if (meta.get('handoff_path') or None) != recorded:
        diffs.append('handoff_path')
    return diffs


def _load_task_for_report(command, slug, task_id):
    """報告コマンド (done / fail / needs-director / ready-for-verification / verifying / verify-result) が card を読む入口。

    **語彙に無い status の card・読めない card** (手書きの `cancelled`・壊れた frontmatter = `corrupted`) は、今までどおり
    「この status の task には使えません」で拒否する (exit 2・何も書かない。COMPAT-01)。Controller は card を厳密に読み、
    読めない card を `STATE_INVALID` (exit 1) にするので、その前に plan.sh の寛容な読み口で今の答えを保つ
    (新しい lib が今のコードより厳しくならないように。memory new-lib-stricter-than-legacy-path-breaks-compat)。
    `with_lock()` の中で呼ぶ。戻り値は (meta, body)。"""
    meta, body = load_task(slug, task_id)
    if meta.get('status') not in _TASK_STATUS.TASK_STATUSES:
        refuse_transition(command, task_id, meta.get('status'))
    return meta, body


def _retire_caller_slot(slug, task_id):
    """`AGENT_NAME` の枠 (この task を指すもの) を撤去する。Controller は **card の worker の枠**を撤去するので、
    ここは「card の worker ではない AGENT_NAME が持つ、この task を指す枠」(今までの done / fail / needs-director が
    していたこと) を保つための後始末 (既に撤去済みなら何もしない。他の task を指す・後任の枠は消さず警告するだけ)。
    `with_lock()` の中で、Controller の呼び出しの**後**に呼ぶ。"""
    agent_name = os.environ.get('AGENT_NAME', '')
    if agent_name:
        verdict = retire_assignment(agent_name, slug, task_id, None)
        if verdict not in (ASSIGN_MINE, ASSIGN_ABSENT):
            print(
                f"[plan.sh warn] {describe_assignment_verdict(agent_name, verdict)}"
                f" — 削除しませんでした ({agent_name} は別の作業に就いている可能性があります)",
                file=sys.stderr,
            )


def _pull_cas_ok(meta, agent, generation, execution_id):
    """card が**この pull の予約のまま**か (compare-and-set の条件)。

    新しい欄 (`current_execution_id == X` かつ `execution_status == reserved`) **と** 今までの欄 (in_progress・
    同じ worker・同じ `started_at`) の AND。旧形式の書き手 (rollback 中の旧コード・Director の手編集) は status / worker /
    started_at だけを動かし、execution の欄を更新しない。新しい欄だけで見ると、解放済みの予約 (pending・worker null) に
    `X / reserved` が残ったまま CAS が通り、Director の reset を上書きする (execution.md §6 の Codex 3 巡目 P1)。

    **E4b でも外さない** (execution.md §18.3): `started_at` の項は名乗りを世代で照合するものではなく、この pull 自身が
    書いた予約 (X) が card にそのまま残っているかを card 1 枚で確かめるもの。旧書き手が本番に残っていないことは
    **証明できない** (rollback で戻る。§9.3) ので、外す利得 (1 項) より外した後の穴 (reset の上書き) が大きい。"""
    return (meta.get('status') == 'in_progress'
            and (meta.get('worker') or '') == (agent or '')
            and meta.get('started_at') == generation
            and meta.get('current_execution_id') == execution_id
            and meta.get('execution_status') == _EXEC.RESERVED)


def _is_reserved_by(meta, agent):
    """card が `agent` の**予約だけ済んだ** (start していない) 試行か — 再開 (N8) の対象。

    in_progress・worker が自分・試行が ACTIVE かつ `reserved`。`running` は再開しない (JSON が渡った可能性があり、
    同じ名前の別プロセスが作業中かもしれない。出口は Director の `update --reset` / 退役)。DETACHED (旧コードが
    card を取り直した・手放した) は再開しない。試行の欄が壊れた card は対象にしない (読めない = 推測しない)。"""
    if not agent or meta.get('status') != 'in_progress' or (meta.get('worker') or '') != agent:
        return False
    if _EXEC.fields_problem(meta) is not None:
        return False
    return (_EXEC.attempt_view(meta, _TASK_STATUS.ASSIGNMENT_HOLDING_STATUSES) == _EXEC.ACTIVE
            and meta.get('execution_status') == _EXEC.RESERVED)


def _reserved_cards_of(agent, slugs):
    """`agent` の予約済み (start 前) の card を `[(slug, meta, body)]` で。`agent_busy_elsewhere` と同じ範囲
    (`mission_search_order` の slugs)。キューロックの中で呼ぶ。"""
    found = []
    for slug in slugs:
        if not os.path.exists(mission_dir(slug)):
            continue
        for meta, body in list_tasks(slug, quiet=True):
            if meta.get('id') and _is_reserved_by(meta, agent):
                found.append((slug, meta, body))
    return found


def _resume_reserved(slug, meta, body, agent, slugs):
    """自分の予約の再開 (N8)。**新しい試行を作らない** (attempt を増やさない)。キューロックの中で呼ぶ。

    やるのは枠 (assignment / identity) を card に合わせることだけ: 予約の途中 (card の後・枠の前) で死ぬと、
    card は新しい試行 Y・identity は前の試行 X のままになりうる。R-1 は枠が**無い**ときだけ作り直すので、
    食い違ったままの identity は `reported:generation_mismatch` のまま残る (E1 QA の O1)。**card が正本・枠は
    projection** なので、card の持ち主 (自分) が card の試行 Y で公開し直す (reserve が自分の古い枠を上書きするのと
    同じ書き込み)。別の task を指す枠・読めない枠は上書きしない (`agent_busy_elsewhere` が拒否する)。"""
    task_id = meta['id']
    busy = agent_busy_elsewhere(agent, slug, task_id, slugs)
    if busy:
        die(f"{agent} は既に別の task を持っています: {busy}。"
            f"task '{task_id}' は再開しません (assignment を上書きせず何も書いていません)。",
            PRECONDITION_UNMET)
    execution_id = meta['current_execution_id']
    verdict = classify_assignment_for_execution(agent, slug, task_id, execution_id)
    if verdict in (ASSIGN_ABSENT, ASSIGN_SUCCESSOR):
        publish_assignment(agent, slug, task_id, meta.get('started_at'), execution_id=execution_id)
    elif verdict != ASSIGN_MINE:
        die(f"{agent} の枠を {slug}/{task_id} のものと確かめられません ({verdict})。task '{task_id}' は再開しません "
            f"(何も書いていません)。", PRECONDITION_UNMET)


def classify_assignment_for_execution(agent, mission, task_id, execution_id):
    """`classify_assignment` の、試行 (execution_id) を名指しする版 (判定は lib_state_store の 1 か所。ID だけで比べる)。"""
    return _txn().classify_assignment(agent, mission, task_id, execution_id)


def _pull_result(slug, meta, body):
    """pull が stdout に出す JSON の元 (今までの欄。`task_slug` / `worktree_path` / `execution_id` / `attempt` は後で足す)。"""
    desc, _result = parse_task_body(body)
    out = {
        'mission': slug,
        'id': meta['id'],
        'title': meta['title'],
        'description': desc,
        'skills': meta.get('skills') or [],
        'priority': meta.get('priority', 'medium'),
        'blocked_by': meta.get('blocked_by') or [],
        'target_dir': meta.get('target_dir'),  # None for crewvia-local tasks
        # card の値をそのまま写す。reopen_count: 欄の無い古い card は 0 / pr_number: 未設定は None (欄は常に出す)
        'reopen_count': meta.get('reopen_count') or 0,
        'pr_number': meta.get('pr_number') or None,
    }
    # 段上げの印 (別名のときだけ。欄の無い card は今までと同じ JSON。壊れた値は pull 自体が断るのでここには来ない)
    if _MODEL.is_alias(meta.get('model_override')):
        out['model_override'] = meta['model_override']
    return out


def _pull_worker_model(agent):
    """pull した Worker の起動時のモデル (`registry/workers/<Name>/model.json` の `model`)。**書けるときだけ**文字列、それ以外は None。

    None = 記録が無い (PR-1 より前に起動した Worker)・読めない・壊れている・`--agent` が無い・モデルが空 (CLI の既定)。
    どれも card の `execution_model` を**書かない**だけで、pull は止めない (`unknown` のような値を作らない)。
    読めない (missing でない) ときは stderr に 1 行。registry の読み取りで queue ではないので、ロックの外で読む。"""
    if not agent:
        return None
    model, warning = _WORKER_MODEL.recorded_model(registry_dir(), agent)
    if warning:
        print(f"[plan.sh pull] warn: {warning}", file=sys.stderr)
    return model


def _pull_start(slug, task_id, agent, generation, execution_id, git_context, model=None):
    """pull の 2 つ目のロック: reserved → running (start)。card が**この pull の予約のまま** (`_pull_cas_ok`) のときだけ。
    戻り値: `(started, why)`。外れたら何も書かない (JSON を出させない)。`model` は Worker の記録のモデル (あれば card・record に写す)。"""
    outcome = {'started': False, 'why': '', 'code': _EXEC.TASK_ALREADY_RESERVED}

    def _do():
        recover_before(cards=[(slug, task_id)], include_caller=False)
        if agent:
            _txn().actor = agent
        # 1 回目のロックの後・このロックの前に reopen が intent を書いて途中で止まり、ここでも回復が失敗したとき、
        # 下流の task を始めてはいけない (I は done のまま = 古い土台)。予約は書き換えない (JSON を出さない。同じ Worker の
        # 再 pull は 1 回目のロックで同じ検査に当たる)。表: knowledge/vnext-02-attempt-reopen-checkpoint.md §4.3.1-4
        if slug in _INTENT_BLOCKED:
            outcome['why'] = '完了できない reopen の intent があります'
            outcome['code'] = _EXEC.REOPEN_INTENT_INCOMPLETE
            return
        if not os.path.exists(task_path(slug, task_id)):
            outcome['why'] = 'card が無くなっています'
            return
        meta, _body = load_task(slug, task_id)
        if not _pull_cas_ok(meta, agent, generation, execution_id):
            outcome['why'] = (f"card がこの pull の予約ではなくなっています "
                              f"(status={meta.get('status')}, worker={meta.get('worker')})")
            return
        try:
            result = _CONTROLLER.start_execution(_txn(), slug, task_id, execution_id, git_context, model=model)
        except _EXEC.ControllerError as e:
            outcome['why'] = f"Controller が拒否しました ({e.code})"
            return
        if result.idempotent:
            outcome['why'] = '試行は既に running です (別の pull が start 済み)'
            return
        outcome['started'] = True

    with_lock(_do)
    return outcome['started'], outcome['why'], outcome['code']


def _pull_git_context(slug, task_id, task_slug, worktree_path, pass_fds=(), target_base=None):
    """record の `git` に入れる値 (記録だけ。判断には使わない)。決められない欄は入れない。branch / PR base は Resolver から、
    `head_at_start` は worktree の HEAD (W2 で前の試行の commit が残った worktree を再利用したとき、どの commit から
    始めた試行かを後から追う)。base は観測 (`git show-ref`) が要るので記録しない。"""
    ctx = {'worktree': worktree_path}
    try:
        policy = _GIT_POLICY.load_git_policy(slug, queue_dir=QUEUE_DIR)
        ctx['branch'] = _GIT_POLICY.task_branch(policy, mission_slug=slug, task_id=task_id, task_slug=task_slug)
        # target repo の task は mission の `git:` の pr_base でなく、helper が観測した既定 branch (§17.3・§17.5)
        ctx['pr_base'] = target_base if target_base is not None else _GIT_POLICY.pr_base(policy)
    except _GIT_POLICY.GitPolicyError:
        pass        # worktree は作れている (= Resolver は通った)。記録の欄が欠けるだけ
    try:
        head = subprocess.run(['git', '-C', worktree_path, 'rev-parse', 'HEAD'], capture_output=True, text=True,
                              timeout=30, pass_fds=pass_fds)
    except (OSError, subprocess.SubprocessError):
        return ctx          # git が無い・止まった: 記録の欄が欠けるだけ (start を止めない。判断に使わない欄)
    if head.returncode == 0 and head.stdout.strip():
        ctx['head_at_start'] = head.stdout.strip()
    return ctx


def _pull_worktree_failed(slug, task_id, agent, generation, execution_id, category, detail):
    """worktree を作れなかった pull の出口 (GIT-05)。card を `needs_director` に送って exit 1 する。

    この関数は戻らない。stdout に JSON を出さない (Worker に「取れなかった」以外の読み方をさせない)。
    2 つ目のロックで、card が**この pull が書いた予約のまま** (`_pull_cas_ok`) のときだけ書く (compare-and-set)。
    書くときは試行を `failed` / `WORKSPACE_CREATE_FAILED` で閉じる (Controller の `fail_execution`)。その間に
    Director が reset した・別の Worker が取った場合は何も書かない。exit 3 (何も書いていない約束) と
    exit 2 (idle) は使わない。
    """
    reason = f"worktree を作れませんでした ({category}): {detail}"
    if category == 'P1':
        # mission.yaml の `git:` (または字下げミス 1 行) を Resolver が拒否した。task を pending に戻すだけでは
        # 同じ理由でまた止まるので、直し方を理由に書く (どのファイルの何行目かは detail にある。行の中身は出さない)。
        reason += (f" — mission.yaml を直してください (`plan.sh lint --mission {slug}` で同じ検査が通る)。"
                   f"直したら Director が `plan.sh update {task_id} --status pending --reset --mission {slug}` で戻します")
    outcome = {'wrote': False, 'why': ''}

    def _do():
        recover_before(cards=[(slug, task_id)], include_caller=False)
        if not os.path.exists(task_path(slug, task_id)):
            outcome['why'] = 'card が無くなっています'
            return
        meta, body = load_task(slug, task_id)
        if not _pull_cas_ok(meta, agent, generation, execution_id):
            outcome['why'] = (f"card がこの pull の予約ではなくなっています "
                              f"(status={meta.get('status')}, worker={meta.get('worker')})")
            return
        # `transition_to_needs_director` (needs-director コマンドとの共通の本体) と同じ書き込みを、試行の終端と
        # 同じ card の書き込みに入れる: needs_director_reason と長文の詳細は同じ card に、枠の撤去は Controller が行う。
        summary, full_text = split_long_freeform(reason)
        new_body = (body if full_text is None
                    else body.rstrip() + '\n\n## Needs-Director 詳細\n' + demote_section_headings(full_text.strip()) + '\n')
        if agent:
            _txn().actor = agent
        try:
            _CONTROLLER.fail_execution(
                _txn(), slug, task_id, _CONTROLLER.Caller(execution_id, 'flag', agent), _EXEC.WORKSPACE_CREATE_FAILED,
                to_status='needs_director', meta_updates={'needs_director_reason': summary}, body=new_body)
        except _EXEC.ControllerError as e:
            outcome['why'] = f"Controller が拒否しました ({e.code})"
            return
        outcome['wrote'] = True

    with_lock(_do)
    if outcome['wrote']:
        die(f"[plan.sh pull] {slug}/{task_id}: {reason}\n"
            f"[plan.sh pull] task を needs_director にしました。worktree を作らず、主 checkout で作業を始めてはいけません。"
            f"Director が原因を片付けて `plan.sh update {task_id} --status pending --reset --mission {slug}` で戻します。")
    die(f"[plan.sh pull] {slug}/{task_id}: {reason}\n"
        f"[plan.sh pull] 書き換えませんでした: {outcome['why']}。worktree は無いので作業を始めてはいけません。")


def cmd_pull(args):
    opts, _ = parse_opts(args, {
        '--mission': 'value',
        '--skills': 'value',
        '--agent': 'value',
        '--target-dir': 'value',
        '--task': 'value',   # specific task ID (dispatcher-assigned; bypasses skill/target/blocked filters)
    })
    agent = (opts.get('--agent') or os.environ.get('AGENT_NAME', '')).strip()
    specific_task = opts.get('--task')
    if not agent:
        # 誰が取るのか分からない pull は始めない。空のまま進むと card は in_progress・worker=null・
        # execution の agent=null・監査の actor=unknown になり、dispatcher が「仕事なし」と見て退役させる
        # (store-check の in_progress_without_worker)。**ロックを取る前・何かを読む前**に断る
        # (retirement_reservation('') / registered_worker('') に空を渡さない)。exit 2 は idle の意味
        # (Worker が無限に再試行する) なので使わず exit 1。
        # UsageExit (何も書かずに終わった印) で出す: 普通の SystemExit (die) だと末尾の dispatch が
        # task-graph を再生成してしまい、「1 バイトも書かない」に反する。
        print("pull requires the worker's name: pass --agent <name> or set AGENT_NAME. "
              "(agent が空のまま pull すると worker 不明の in_progress card ができるので、何も書かずに断ります。"
              "テスト用の `env -u AGENT_NAME` / `env -i` を pull に持ち込まないでください)", file=sys.stderr)
        raise UsageExit(1)
    # ここから下の「ロックの前の拒否」は、何も書かずに断る = UsageExit (die だと末尾の dispatch が task-graph を再生成する)。
    # exit 1 (exit 2 は idle の意味で Worker が無限に再試行する)。
    def _refuse_before_writing(message):
        print(message, file=sys.stderr)
        raise UsageExit(1)

    name_problem = agent_name_problem(agent)
    if name_problem:
        _refuse_before_writing(f"invalid agent name {agent!r}: {name_problem}")

    # Director は pull しない。判定は registry 上の role で — **`ROLE` 環境変数は見ない**:
    # dispatcher が spawn する kai-review.sh は Director の env を継承しうるので、env で
    # 判定すると Kai-codex が Director として拒否される (memory: crewvia-director-pull-pitfall)。
    registered = registered_worker(agent)
    if registered and registered.get('role', '').strip('"\' ').lower() == 'director':
        _refuse_before_writing(f"{agent!r} は registry/workers.yaml で role: director です。Director は task を pull しません "
            f"(Worker に割り当てる側)。`plan.sh status` で状態を見るか、Worker として起動し直してください。")

    # 自分の起動時のモデル (registry/workers/<Name>/model.json)。ロックの外・ロック 1 の前に読む (設計 §6。registry の記録で
    # queue ではない)。ロック 2 の start_execution(model=) まで持ち回る。
    worker_model = _pull_worker_model(agent)

    requested_skills = pull_skills(opts.get('--skills'), registered)
    if not requested_skills:
        _refuse_before_writing("pull requires the worker's skills: pass --skills <csv>, set the SKILLS environment "
            "variable, or register the agent's skills in registry/workers.yaml. "
            "(skills を空にすると skill の絞り込みが丸ごと無効になるので、黙って進めません)")

    # Determine effective target_dir for filtering:
    # --target-dir flag > TARGET_DIR env var > None (crewvia-local)
    explicit_td = opts.get('--target-dir')
    if explicit_td:
        effective_target = os.path.abspath(os.path.expanduser(explicit_td))
    else:
        env_td = os.environ.get('TARGET_DIR', '').strip()
        effective_target = os.path.abspath(env_td) if env_td else None

    chosen_holder = [None]
    started_holder = [None]   # この pull が書いた (再開では card の) started_at (start / worktree 失敗時の compare-and-set 用)
    execution_holder = [None]   # この pull が予約した (再開では card の) 試行: {'id', 'attempt', 'task_slug'}
    diag = {'reason': None, 'detail': ''}

    def _do():
        # 監査ログの actor は pull を打った Worker (`--agent`。env の AGENT_NAME より確か)。
        if agent:
            _txn().actor = agent
        # ロックの中で最初に見る。退役予約が立っている Worker には、この pull が
        # 1 バイトも書かずに引き返す — card を in_progress にしてから気付くと、
        # まさにこの PR が潰した「割れたトランザクション」を自分で作ることになる。
        reserved = retirement_reservation(agent)
        if reserved:
            diag['reason'] = 'retirement_reserved'
            diag['detail'] = (
                f'Worker {agent!r} は退役処理の対象です ({reserved})。'
                f'退役が終わるか、marker を手で削除するまで新しい task は割り当てません'
            )
            return

        state = load_state()
        slugs = mission_search_order(opts.get('--mission'), state)

        if not slugs:
            diag['reason'] = 'no_active_missions'
            diag['detail'] = 'state.yaml lists no active missions'
            return

        if specific_task and not opts.get('--mission'):
            # --task は「この task を取れ」なので、どの mission か曖昧なまま最初に当たった
            # mission で進めない (別 mission の同じ tNNN を in_progress にしてしまう)。
            holders = [s for s in slugs if os.path.exists(task_path(s, specific_task))]
            if len(holders) > 1:
                die(
                    f"task '{specific_task}' exists in multiple missions: {holders}. "
                    f"--mission が無いので決められません。打つコマンド:\n"
                    + "\n".join(f"    plan.sh pull --task {specific_task} --mission {s}" for s in holders)
                )

        # 回復 (S4 / 設計 §2.5): 選ぶより前に、この Worker の枠と、この Worker が持っている
        # card (pull の窓で落ちた残骸 = card は in_progress・枠が無い) と、名指しの card を
        # 正本に合わせる。範囲は「呼び出し元の Worker が worker の in_progress 等の card」
        # + 名指しの card だけ (queue 全体は走査しない)。
        named = []
        if agent:
            named += [(s, m['id']) for s in slugs if os.path.exists(mission_dir(s))
                      for (m, _b) in list_tasks(s, quiet=True)
                      if m.get('worker') == agent and m.get('id')
                      and m.get('status') in _TASK_STATUS.ASSIGNMENT_HOLDING_STATUSES]
        if specific_task:
            named += [(s, specific_task) for s in slugs if os.path.exists(task_path(s, specific_task))]
        recover_before(cards=named, agents=(agent,) if agent else (), intent_missions=slugs)
        # 未完の reopen の intent を完了できなかった mission は選ばない (名指しなら断る)。完了するまで、止まった cascade の
        # 途中 (I は done のまま下流が pending) の古い土台で下流を pull させない。他の mission は止めない
        if _INTENT_BLOCKED:
            named_blocked = [s for s in slugs if s in _INTENT_BLOCKED
                             and (opts.get('--mission') or not specific_task or os.path.exists(task_path(s, specific_task)))]
            slugs = [s for s in slugs if s not in _INTENT_BLOCKED]
            if named_blocked and (opts.get('--mission') or specific_task or not slugs):
                die(f"[plan.sh pull] mission {', '.join(named_blocked)} に、完了できない reopen の intent があります。何も書いていません。"
                    f"出口: 同じ引数で `plan.sh reopen` を再実行するか、`plan.sh store-check` の reopen-intent-incomplete を見て"
                    f" card / intent を直してください\n{_error_code_line(_EXEC.REOPEN_INTENT_INCOMPLETE)}", 1)

        # 再開 (N8。execution.md §6): この Worker が**予約だけして start に進めなかった**試行 (pull が準備中に死んだ)
        # を、新しい試行にせず同じ task・同じ試行のまま続ける。`--task` なしの pull は候補選びの前に探す
        # (`--task` の pull は下の in_progress 分岐が同じ判定をする)。2 枚以上は決められないので拒否する。
        resumable = None
        if agent and not specific_task:
            mine = _reserved_cards_of(agent, slugs)
            if len(mine) > 1:
                mine_ids = [f"{s}/{m.get('id')}" for s, m, _b in mine]
                die(f"{agent} は予約済みの task を複数持っています: "
                    f"{mine_ids}。"
                    f"どれを再開するか決められません (何も書いていません)。Director が `update --reset` で整理してください。",
                    PRECONDITION_UNMET)
            if mine and (mine[0][1].get('target_dir') or None) == effective_target:
                resumable = mine[0]

        # Diagnostic counters per slug
        scanned = 0
        pending_count = 0
        skill_mismatch = 0
        blocked_count = 0
        held_tasks = []   # [(slug, task_id, [failed dep ids])] — Director の判断待ち。
                          # slug を持つのは、別 mission に同じ tNNN があるため (解除の案内に要る)
        target_mismatch = 0
        model_mismatch = 0
        missing_dirs = []

        candidates = []
        for slug in slugs:
            if not os.path.exists(mission_dir(slug)):
                missing_dirs.append(slug)
                continue
            tasks = list_tasks(slug)
            scanned += len(tasks)
            done_ids = {m['id'] for (m, _) in tasks if m.get('status') in TERMINAL_STATUSES}
            task_statuses = {m['id']: m.get('status') for (m, _) in tasks}
            for (meta, body) in tasks:
                # --task: match by ID; skill/target filters are bypassed (dispatcher
                # has already verified them), but blocked_by is always enforced as
                # a defense-in-depth guard against dispatcher races or bugs.
                if specific_task:
                    if meta.get('id') != specific_task:
                        continue
                    st = meta.get('status')
                    if st in TERMINAL_STATUSES:
                        die(f"task '{specific_task}' is already {st} (use plan.sh status to review)")
                    if st == 'in_progress':
                        if agent and _is_reserved_by(meta, agent) and (meta.get('target_dir') or None) == effective_target:
                            resumable = (slug, meta, body)      # 自分の予約の再開 (N8。下で枠を整えて準備に進む)
                            break
                        die(
                            f"task '{specific_task}' is already in_progress "
                            f"(assigned to {meta.get('worker', '?')}). "
                            f"If the worker crashed, reset the task status manually.\n"
                            f"{_error_code_line(_EXEC.TASK_ALREADY_RESERVED)}"
                        )
                    if st != 'pending':
                        die(f"task '{specific_task}' has unexpected status: {st}")
                    # 割り当てを機械で照合する (t009 / #21 #22)。ここより前の検査が
                    # 「同じ task を既に持っている」(= 割り当てメッセージの二重着弾や、同名の
                    # 後任の取り直し) を扱う。ここから先は **別の** task の話で、
                    # 1 バイトも書かずに exit 3 (PRECONDITION_UNMET) で返る。
                    #
                    # (1) target_dir: skill の絞り込みは dispatcher が済ませているので迂回
                    #     するが、target は Worker の実効 target (--target-dir > TARGET_DIR) と
                    #     照合する。別 repo 用の Worker が crewvia 本体の task を取ると、
                    #     差し戻しても同じ Worker に再割り当てされた。自動 pull の絞り込みと
                    #     同じ比較 (下の Regular auto-selection flow)。
                    task_td = meta.get('target_dir') or None
                    if task_td != effective_target:
                        die(
                            f"task '{specific_task}' の target_dir は {task_td or '(crewvia 本体)'} ですが、"
                            f"この Worker の TARGET_DIR は {effective_target or '(crewvia 本体)'} です。"
                            f"取りません (何も書いていません)。"
                            f"Director は target_dir に合う Worker を起動して割り当ててください。",
                            PRECONDITION_UNMET,
                        )
                    # (1b) モデルの束ね (段上げ PR-2・設計 §4.3 の表): 段上げした task は束ねた Worker (CREWVIA_BIND_TASK) だけが取り、
                    #     束ねた Worker は他の task を取らない。判定は dispatcher と同じ lib_worker_model.worker_may_take (target_dir の
                    #     判定の後。コピーしない・env の停止スイッチは付けない)。壊れた model_override・読めない model.json も取らない。
                    may_take_model, why_not_model = _WORKER_MODEL.worker_may_take_for(
                        registry_dir(), agent, meta, slug)
                    if not may_take_model:
                        die(
                            f"task '{specific_task}' は、この Worker には割り当てません: {why_not_model}。"
                            f"取りません (何も書いていません)。",
                            PRECONDITION_UNMET,
                        )
                    # (2) 二重割り当て: 自分が別の task を持っている Worker は取らない。
                    #     assignment を上書きすると、先に持っていた task の assignment が消え、
                    #     dispatcher からは idle に見える。in_progress の card と assignment の
                    #     どちらか一方でも別の task を指していれば拒否する (孤児の assignment・
                    #     判断待ちだけの card は対象外、読めない assignment は拒否 —
                    #     agent_busy_elsewhere() が唯一の定義)。
                    if agent:
                        busy = agent_busy_elsewhere(agent, slug, specific_task, slugs)
                        if busy:
                            die(
                                f"{agent} は既に別の task を持っています: {busy}。"
                                f"task '{specific_task}' は取りません (何も書いていません)。"
                                f"先の task を done / needs-director で手放してから取り直してください。",
                                PRECONDITION_UNMET,
                            )
                    # Defense-in-depth: reject pull if any dependency is not yet done,
                    # even when --task bypasses skill/target filters.  This prevents
                    # a blocked task from being executed when the dispatcher sends a
                    # stale kickoff message (e.g. blocked_by race, parse glitch).
                    # A
                    # *failed* dep is HELD until the Director releases it
                    # (plan.sh release-dep): treating it as satisfied let a review
                    # task run right after its QA failed (t007 / backlog #9).
                    verdict = card_dependencies(meta, done_ids, task_statuses)
                    unmet = verdict.unmet
                    if verdict.held:
                        die(
                            f"task '{specific_task}' is held: {held_dependency_hint(specific_task, verdict.held, slug)}"
                            f" — cannot pull until the Director decides "
                            f"(blocked by unfinished dependencies: {unmet})"
                        )
                    if unmet:
                        die(
                            f"task '{specific_task}' is blocked by unfinished dependencies: "
                            f"{unmet} — cannot pull until all blocked_by tasks are done. "
                            f"(dispatcher should not have assigned this task yet)"
                        )
                    # Warn if worker skills don't fully cover the task's required skills
                    task_req = set(meta.get('skills') or [])
                    worker_skills = {s.strip() for s in requested_skills}
                    missing = task_req - worker_skills
                    if task_req and missing:
                        print(
                            f"WARNING: task '{specific_task}' requires skills {sorted(task_req)} "
                            f"but worker has {sorted(worker_skills) or '<none>'}; "
                            f"missing: {sorted(missing)}",
                            file=sys.stderr,
                        )
                    candidates.append((slug, meta, body))
                    break  # task IDs are unique within a mission
                # Regular auto-selection flow
                if not _TASK_STATUS.accepts('pull', meta.get('status')):
                    continue
                pending_count += 1
                if requested_skills and not set(meta.get('skills', [])).issubset(requested_skills):
                    skill_mismatch += 1
                    continue
                # Target-dir filtering:
                # (1) effective_target is None AND task target_dir is None → match (crewvia-local)
                # (2) effective_target is set AND task target_dir matches   → match
                # (3) otherwise → skip
                task_td = meta.get('target_dir')
                if effective_target is None:
                    if task_td is not None:
                        target_mismatch += 1
                        continue
                else:
                    if task_td != effective_target:
                        target_mismatch += 1
                        continue
                # モデルの束ね (段上げ PR-2): dispatcher と同じ判定。取れない task は候補にしない (束ねた Worker が
                # 他の task を取らない・既定の Worker が段上げ済みの task を取らない)。
                if not _WORKER_MODEL.worker_may_take_for(registry_dir(), agent, meta, slug)[0]:
                    model_mismatch += 1
                    continue
                # failed
                # deps HOLD the task until the Director releases them.
                verdict = card_dependencies(meta, done_ids, task_statuses)
                if verdict.unmet:
                    blocked_count += 1
                    if verdict.held:
                        held_tasks.append((slug, meta.get('id'), verdict.held))
                    continue
                candidates.append((slug, meta, body))

        if missing_dirs:
            print(
                f"[plan.sh pull] WARNING: state.yaml references missing mission "
                f"directories: {missing_dirs}",
                file=sys.stderr,
            )

        if resumable is not None:
            slug, meta, body = resumable
            # 再開も新規の割り当てと同じモデルの判定を通す (自動の resumable と明示の in_progress の 2 経路がここに合流する)。
            # 予約の後で model.json / model_override が変わった (別モデルで起動し直した・段上げされた) Worker が、
            # 今の規則では取れない task を再開しない。dispatcher と同じ lib_worker_model.worker_may_take (コピーしない)。
            _resume_ok, _resume_why = _WORKER_MODEL.worker_may_take_for(registry_dir(), agent, meta, slug)
            if not _resume_ok:
                die(
                    f"task '{meta.get('id')}' の予約は、この Worker には再開させません: {_resume_why}。"
                    f"再開しません (何も書いていません)。Director が `update --reset` で開き直してください。",
                    PRECONDITION_UNMET,
                )
            _resume_reserved(slug, meta, body, agent, slugs)
            started_holder[0] = meta.get('started_at')
            execution_holder[0] = {
                'id': meta['current_execution_id'], 'attempt': meta.get('execution_count'),
                'task_slug': meta.get('task_slug') or _EXEC.slugify_title(meta.get('title') or '', meta['id'])}
            chosen_holder[0] = _pull_result(slug, meta, body)
            return

        if not candidates:
            if specific_task:
                die(f"task '{specific_task}' not found in mission(s): {slugs}")
            if pending_count == 0:
                diag['reason'] = 'no_pending_tasks'
                diag['detail'] = f'{scanned} task(s) scanned across {len(slugs)} mission(s); none pending'
            elif model_mismatch and not (skill_mismatch or blocked_count or target_mismatch):
                diag['reason'] = 'no_model_match'
                diag['detail'] = (
                    f'{pending_count} pending task(s) found but none can be taken by this Worker (model binding: '
                    f'段上げ済みの task は CREWVIA_BIND_TASK で束ねた Worker だけが取り、束ねた Worker は他の task を取りません)'
                )
            elif skill_mismatch and not blocked_count and not target_mismatch and not model_mismatch:
                diag['reason'] = 'no_skill_match'
                diag['detail'] = (
                    f'{pending_count} pending task(s) found but none match skills '
                    f'{sorted(requested_skills) or "<any>"}'
                )
            elif target_mismatch and not skill_mismatch and not blocked_count and not model_mismatch:
                diag['reason'] = 'no_target_match'
                target_label = effective_target or '(crewvia-local)'
                diag['detail'] = (
                    f'{pending_count} pending task(s) found but none match target_dir '
                    f'{target_label!r}'
                )
            elif blocked_count and not skill_mismatch and not target_mismatch and not model_mismatch:
                diag['reason'] = 'all_blocked'
                diag['detail'] = f'{blocked_count} pending task(s) blocked by unmet dependencies'
                if held_tasks:
                    diag['detail'] += ' — ' + '; '.join(
                        f"[{s}/{t}] " + held_dependency_hint(t, h, s) for s, t, h in held_tasks)
            else:
                diag['reason'] = 'no_eligible_task'
                diag['detail'] = (
                    f'{pending_count} pending; {skill_mismatch} skill-mismatch; '
                    f'{target_mismatch} target-mismatch; {model_mismatch} model-binding; {blocked_count} blocked'
                )
                if held_tasks:
                    diag['detail'] += ' — ' + '; '.join(
                        f"[{s}/{t}] " + held_dependency_hint(t, h, s) for s, t, h in held_tasks)
            return

        # Priority-first sort: high-priority tasks across all active missions
        # win before any lower-priority work, regardless of which mission they
        # live in. Default-mission ordering is only a tiebreaker.
        slug_index = {s: i for i, s in enumerate(slugs)}
        candidates.sort(key=lambda c: (
            PRIORITY_ORDER.get(c[1].get('priority', 'medium'), 1),
            slug_index.get(c[0], 999),
            c[1].get('id', ''),
        ))

        slug, meta, body = candidates[0]
        # 選んだ card を指す枠 (逆引き) が残っていれば、書く前に片付ける: reset の途中で落ちて
        # 旧所有者の枠だけが残った card を別の Worker が取ると、旧所有者の枠が恒久に残る。
        recover_before(cards=[(slug, meta['id'])], include_caller=False)
        if agent:
            # 回復の成否に関係なく (フラグは持ち回さない — 1 コマンドで回復を 2 回呼ぶので、
            # 1 回目の失敗を 2 回目の成功が消す, t038)、publish_assignment が別の task を持つ
            # Worker の枠を上書きして先の task の projection を失わせないよう、書く直前に
            # 別の task を持っていないと確かめる (読めない枠は「持っている」扱い)。
            # 拒否は exit 1 (exit 2 は idle)。--task 経路の (2) と同じ agent_busy_elsewhere()。
            busy = agent_busy_elsewhere(agent, slug, meta['id'], slugs)
            if busy:
                die(f"{agent} は既に別の task を持っています: {busy}。"
                    f"task '{meta['id']}' は取りません (assignment を上書きせず何も書いていません)。"
                    f"先の task を done / needs-director で手放してから取り直してください。",
                    PRECONDITION_UNMET)
        # 予約 = pending → in_progress / (なし or terminal) → reserved を Controller 1 か所で行う。card がコミット点 →
        # record → identity → 枠の順で、**card の書き換えと同じトランザクション**の中 (assignment の公開をロックの外に
        # 出すと、(a) card が in_progress なのに assignment が無い瞬間が生まれて dispatcher に idle と誤認され、
        # (b) 後始末側の「判定してから消す」と直列化できない)。`started_at` は今どおり `now_generation()` (watchdog の
        # idle 時計の起点。時刻形であることは Controller が確かめる。execution.md §0)。
        try:
            # `agent_busy_elsewhere` を通した後なので、別の task を指す枠は孤児 (上書きしてよい。読めない枠は上で拒否済み)
            ctx = _CONTROLLER.reserve_task(_txn(), slug, meta['id'], agent or None, now=now_generation(),
                                           foreign_slot_checked=True)
        except _EXEC.ControllerError as e:
            _pull_controller_die(e)
        started_holder[0] = ctx.started_at
        execution_holder[0] = {'id': ctx.execution_id, 'attempt': ctx.attempt, 'task_slug': ctx.task_slug}
        chosen_holder[0] = _pull_result(slug, meta, body)

    # 退役予約で断られたとき、それが「死んだ前任の後始末待ち」と証明できれば、
    # 後始末が終わるのを待って**判定からやり直す** (t021)。待つのはロックの外:
    # 抱えたまま待つと、dispatcher・全 Worker の plan.sh・watchdog が同期で叩く
    # `retire --no-wait` が止まる。marker の中身を読む `predecessor_cleanup_pending()`
    # も同じ理由でロックの外。上限は PREDECESSOR_CLEANUP_WAIT_SECONDS。
    wait_deadline = time.monotonic() + PREDECESSOR_CLEANUP_WAIT_SECONDS
    waited = False
    while True:
        with_lock(_do)
        if chosen_holder[0] is not None or diag['reason'] != 'retirement_reserved':
            break
        if time.monotonic() >= wait_deadline or not predecessor_cleanup_pending(agent):
            if waited:
                diag['detail'] += (
                    f' (前任の後始末を {PREDECESSOR_CLEANUP_WAIT_SECONDS} 秒待ちましたが'
                    f'終わりませんでした)')
            break
        if not waited:
            waited = True
            print(
                f"[plan.sh pull] {agent} の前任の退役は kill まで済んでいて、後始末待ちです。"
                f"最大 {PREDECESSOR_CLEANUP_WAIT_SECONDS} 秒待って取り直します。",
                file=sys.stderr,
            )
        time.sleep(PREDECESSOR_CLEANUP_POLL_SECONDS)
        diag['reason'] = None
        diag['detail'] = ''

    if chosen_holder[0] is None:
        # exit 2 = "no task available" (idle / sleep & retry)
        # exit 1 is reserved for real errors raised via die()
        print(
            f"[plan.sh pull] no task available: {diag['reason']} — {diag['detail']}",
            file=sys.stderr,
        )
        sys.exit(2)

    # assignment は _do() の中 (キューロック内) で公開済み。ここから先の
    # Taskvia sync / worktree 作成は subprocess や HTTP を伴うので、ロックを
    # 抱えたまま実行してはいけない。
    task_id = chosen_holder[0]['id']
    mission_slug = chosen_holder[0]['mission']
    execution_id = execution_holder[0]['id']

    # 準備ロック (task ごと・待たない。execution.md §6.1): 同じ予約の pull が**準備中**なら、この pull は何も書かず・
    # worktree にも `.crewvia-env` にも触れずに引き返す (2 本とも同じ branch / path に `git worktree add` して、
    # 失敗側が成功側の start より先に G1 を書き両方失敗する、を作らない)。queue/.lock の**外側** (ロック 1 は外した後)。
    # 持ち主が死ねば kernel が外すので、準備中に殺された pull の後の再 pull は取れて再開できる。
    try:
        prepare_lock = _STORE.acquire_prepare_lock(QUEUE_DIR, mission_slug, task_id)
    except _STORE.LockBusy:
        die(f"[plan.sh pull] {mission_slug}/{task_id}: 同じ予約の pull が進行中です (何も書いていません)。"
            f"終わるまで待ってから取り直してください。\n{_error_code_line(_EXEC.TASK_ALREADY_RESERVED)}")
    except _STORE.StoreError as e:
        die(f"[plan.sh pull] {mission_slug}/{task_id}: 準備ロックを取れません: {e}")
    # 取れた後に card を読み直す (ロックなしの読み)。先の pull が start 済み・reset 済みなら無駄な worktree 操作をしない。
    # この読みは早期の打ち切りで、正しさは start の CAS が持つ (読みと CAS の間に変わっても CAS が外れて何も書かない)。
    if not _pull_cas_ok(load_task(mission_slug, task_id)[0], agent, started_holder[0], execution_id):
        die(f"[plan.sh pull] {mission_slug}/{task_id}: この pull の予約ではなくなっています (別の pull が進めた・"
            f"reset された)。何も書かず、worktree にも触れていません。\n{_error_code_line(_EXEC.TASK_ALREADY_RESERVED)}")

    ok = taskvia_sync_pull(chosen_holder[0]['mission'], chosen_holder[0]['id'], agent)
    _print_sync_summary(ok)

    # task_slug は最初の reserve で card に**固定**した値 (title を変えても branch / worktree は変わらない。
    # git-policy.md §10 の 1)。
    task_slug = execution_holder[0]['task_slug']
    worktree_path = None
    task_target_dir = chosen_holder[0].get('target_dir')

    # GIT-05: どの task も (crewvia 本体も target_dir の task も)、worktree を作れなかったら成功扱いにしない。
    # null の `worktree_path` を成功で返すと、Worker は cd せず主 checkout で作業を始める (事故 A。§17.1)。
    # 失敗は needs_director へ (pending に戻すと同じ Worker に配り直され続ける。knowledge/git-policy.md §1.2)。
    wt_failure = None   # (分類, 詳細)
    target_base = None  # target の task: helper が観測した既定 branch (2 行目)。record の git.pr_base に入る
    git_helpers = os.path.join(REPO_ROOT, 'scripts', 'git-helpers.sh')
    if not os.path.isfile(git_helpers):
        wt_failure = ('N2', 'scripts/git-helpers.sh が無いので worktree を作れません')
    elif task_target_dir and not (isinstance(task_target_dir, str) and os.path.isabs(task_target_dir)
                                  and os.path.isdir(task_target_dir)):
        wt_failure = ('T2', f'target_dir が存在する絶対パスの dir ではありません: {task_target_dir!r}')
    else:
        wt_cmd = (
            f'source {shlex.quote(git_helpers)} && '
            f'crewvia_create_worktree {shlex.quote(mission_slug)} '
            f'{shlex.quote(task_id)} {shlex.quote(task_slug)}'
            # target の task: 第 4 引数 = target repo の主 checkout (target モード。cwd も同じにする)
            + (f' {shlex.quote(task_target_dir)}' if task_target_dir else '')
        )
        wt = subprocess.run(
            ['bash', '-c', wt_cmd],
            capture_output=True, text=True, cwd=(task_target_dir or REPO_ROOT),
            # helper が Resolver に mission.yaml を読ませる。plan.sh 自身と同じ queue を指す。
            env={**os.environ, 'CREWVIA_QUEUE': QUEUE_DIR},
            # 準備ロックの記述子を子孫に持たせる: この python だけが SIGKILL されても、helper / git が生きている間は
            # ロックが外れない (外れると、再試行の pull が同じ予約を再開して**別の helper を同時に走らせる**)。
            pass_fds=(prepare_lock.fileno(),),
        )
        # git の警告 (fetch 失敗・local main fallback・既存 worktree の再利用) は成功時も残す。
        if wt.stderr.strip():
            print(wt.stderr.rstrip('\n'), file=sys.stderr)
        if wt.returncode != 0:
            err_lines = [l for l in wt.stderr.strip().splitlines() if l.strip()]
            last = err_lines[-1] if err_lines else f'exit {wt.returncode}'
            tag = re.search(r'\b([WPT][0-9])\b', last)
            wt_failure = (tag.group(1) if tag else 'W5', last)
        else:
            out_lines = wt.stdout.splitlines()
            candidate = out_lines[0].strip() if out_lines else ''
            if task_target_dir:
                # target モードは 2 行 (path / 既定 branch)。2 行目が無い・空・許可集合に入らないなら T1
                # (本体の `pr_base` を黙って使わない)
                base_line = out_lines[1].strip() if len(out_lines) >= 2 else ''
                if (len(out_lines) != 2 or not base_line
                        or _GIT_POLICY.branch_name_problem(base_line) is not None):
                    wt_failure = ('T1', f'target repo の既定 branch を helper から得られませんでした: {base_line!r}')
                else:
                    target_base = base_line
            if wt_failure is not None:
                pass
            elif not candidate or not os.path.isdir(candidate):
                wt_failure = ('N6', f'worktree の path を得られませんでした: {candidate!r}')
            else:
                env_file = os.path.join(candidate, '.crewvia-env')
                # Worker が source する最中に読まれうる (途中までの内容で mission を取り違える)。
                # ロックは要らない (worktree はこの task 専用) が、書き方は原子的にする。
                # 再利用 (W2) でも毎回書き直す。
                env_text = (
                    f'export CREWVIA_MISSION_SLUG={shlex.quote(mission_slug)}\n'
                    f'export CREWVIA_TASK_ID={shlex.quote(task_id)}\n'
                    f'export CREWVIA_TASK_SLUG={shlex.quote(task_slug)}\n'
                    # 試行の ID はここに書かない: 再 pull で上書きされる古い値を source して名乗る事故の元になる
                    # (名乗りは pull の JSON の execution_id を `--execution` で渡す。execution.md §20.11)。
                )
                try:
                    _STORE.atomic_write_text(env_file, env_text)
                    worktree_path = candidate
                except _STORE.StoreError as _e:
                    if _committed_durability_failure(_e):
                        print(f"[plan.sh pull] warn: {env_file} は書き込み済みですが、親ディレクトリの fsync に失敗しました "
                              f"({_e})", file=sys.stderr)
                        worktree_path = candidate
                    else:
                        wt_failure = ('N7', f'{env_file} を書けません ({_e})')

    if wt_failure is not None:
        _pull_worktree_failed(mission_slug, task_id, agent, started_holder[0], execution_id, *wt_failure)

    # start (reserved → running) は JSON を出す**前**にコミットする: reserved の試行では誰も作業を始めていない
    # (だから同じ Worker の再 pull が同じ試行を再開できる) という不変条件。CAS が外れたら何も書かず JSON も出さない。
    git_context = (_pull_git_context(mission_slug, task_id, task_slug, worktree_path,
                                      pass_fds=(prepare_lock.fileno(),), target_base=target_base)
                   if worktree_path is not None else None)
    started, why, why_code = _pull_start(mission_slug, task_id, agent, started_holder[0], execution_id, git_context,
                                         model=worker_model)
    if not started:
        die(f"[plan.sh pull] {mission_slug}/{task_id}: 開始 (start) できませんでした: {why}。書き換えていません。"
            f"JSON を出さないので、この pull の結果で作業を始めてはいけません。\n"
            f"{_error_code_line(why_code)}")
    prepare_lock.release()

    chosen_holder[0]['task_slug'] = task_slug
    chosen_holder[0]['worktree_path'] = worktree_path
    chosen_holder[0]['execution_id'] = execution_id
    chosen_holder[0]['attempt'] = execution_holder[0]['attempt']
    if worker_model is not None:
        chosen_holder[0]['execution_model'] = worker_model          # 今の試行を走らせたモデル (記録のある Worker だけ)
    # 前の試行の台帳の要約 (無ければ欄ごと省く)。読めない台帳は pull を止めず、黙りもしない (stderr に固定コードだけ)
    try:
        previous = _HISTORY.previous_attempt(_HISTORY.load_events(QUEUE_DIR, mission_slug, task_id), execution_id)
    except (_HISTORY.HistoryUnreadable, _STORE.InvalidName) as e:
        previous = None
        print(f"[plan.sh pull] warn: {mission_slug}/{task_id}: 台帳を読めないので previous_attempt を出しません"
              f" ({getattr(e, 'code', 'invalid_name')})", file=sys.stderr)
    if previous is not None:
        chosen_holder[0]['previous_attempt'] = previous

    # 名乗りの入手経路を pull の時点で見せる (Bash は呼び出しごとに env が消えるので、報告のたびに貼る形で言う。
    # stdout の JSON は変えない。execution.md §20.2)
    print(f"[plan.sh] 報告には --execution {execution_id} を付ける (done / fail / needs-director / ready-for-verification)",
          file=sys.stderr)
    print(json.dumps(chosen_holder[0], ensure_ascii=False))


# ---------------------------------------------------------------------------
# QA Gate validation helpers
# ---------------------------------------------------------------------------

def _validate_qa_gate(result_text, has_qa_checkpoints):
    """QA Gate セクションを解析して FAIL 理由を返す（空リスト = PASS）。

    Director Fix 1:
      - has_qa_checkpoints=True (frontmatter に qa_checkpoints あり)
          → ## QA Gate セクションは必須。欠落 = FAIL
      - has_qa_checkpoints=False (qa_checkpoints なし)
          → 後方互換: セクションがなければスキップ、あれば検証する
    """
    section_match = re.search(r'^##\s+QA\s+Gate\s*$', result_text, re.MULTILINE | re.IGNORECASE)
    if not section_match:
        if has_qa_checkpoints:
            return [
                "  [missing] ## QA Gate セクションがありません。"
                " qa_checkpoints が宣言されたタスクでは必須です。"
            ]
        # qa_checkpoints 未宣言の既存タスク → スキップ（後方互換）
        return []

    section_body = result_text[section_match.end():]

    fails = []
    pattern = re.compile(
        r'checkpoint:\s*(?P<name>[^|]+?)\s*\|\s*required:\s*(?P<req>yes|no)\s*\|'
        r'\s*result:\s*(?P<res>observed|not_run|failed)',
        re.IGNORECASE,
    )
    found_any = False
    for m in pattern.finditer(section_body):
        found_any = True
        req = m.group('req').lower()
        res = m.group('res').lower()
        name = m.group('name').strip()
        if req == 'yes' and res != 'observed':
            fails.append(f"  [{res}] {name}")

    if has_qa_checkpoints and not found_any:
        fails.append(
            "  [missing] ## QA Gate セクションにチェックポイント行がありません。"
            " 形式: checkpoint: <名前> | required: yes | result: observed"
        )

    return fails


def _validate_required_evidence(result_text, required):
    """required_evidence パターンの存在チェック。見つからないパターンのリストを返す。

    Director Fix 2: [EVIDENCE EXEMPTION: ...] は実装しない。
    証拠が出せない場合は Director が required_evidence: [] で作成するか、
    Worker が plan.sh needs-director を使うこと。
    """
    missing = []
    for pattern in (required or []):
        if pattern and pattern not in result_text:
            missing.append(f"  '{pattern}'")
    return missing


def _git_head_probe_dirs():
    """head を解決してよい repo の候補 (呼び出し元の cwd が先頭)。

    Worker の worktree / TARGET_DIR の別 repo / crewvia 本体。worktree は主 repo と
    object DB を共有するので、どれかで解決できれば「実在する commit」と言える。
    """
    dirs = []
    for d in (os.getcwd(), os.environ.get('TARGET_DIR', '').strip(),
              os.environ.get('CREWVIA_REPO_ROOT', '').strip(), REPO_ROOT):
        if d and os.path.isdir(d) and d not in dirs:
            dirs.append(d)
    return dirs


def _resolve_head_commit(head):
    """head (SHA / 略称) を実在する commit の完全な SHA に解決する。

    戻り値: (full_sha, None) か (None, 理由)。**解決できなかった理由を必ず返す** —
    「git が無い / repo でない」を「検証しない」に倒さないため。
    """
    if not re.fullmatch(r'[0-9a-fA-F]{7,64}', head or ''):
        return None, (f"--head '{head}' は commit SHA の形 (16 進 7〜64 桁) ではありません"
                      " (`git rev-parse HEAD` の出力を渡してください)")
    in_repo = False
    for d in _git_head_probe_dirs():
        try:
            inside = subprocess.run(
                ['git', '-C', d, 'rev-parse', '--is-inside-work-tree'],
                capture_output=True, text=True, timeout=10)
            if inside.returncode != 0:
                continue
            in_repo = True
            found = subprocess.run(
                ['git', '-C', d, 'rev-parse', '--verify', '--quiet', f'{head}^{{commit}}'],
                capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            continue
        full = found.stdout.strip()
        if found.returncode == 0 and re.fullmatch(r'[0-9a-f]{40,64}', full):
            return full, None
    if in_repo:
        return None, (f"--head '{head}' は、この repo に存在する commit ではありません"
                      " (打ち間違い / 別 repo の SHA / 曖昧な略称)")
    return None, ("git repo の中で実行されていないため --head を確かめられません"
                  " (検証対象が git 管理外なら --no-head \"<理由>\" で明示すること)")


def _handoff_names_head(handoff_path, full_sha):
    """handoff が **この head** について書かれていることの確認。(ok, 説明)

    古い handoff (別 head 時点) の再提出を弾く。handoff 内に、完全な SHA の先頭と
    一致する 16 進の語 (7 桁以上) が 1 つでもあれば通す。history として複数の SHA を
    並べた handoff も通るので、これは「別 head 専用の handoff をそのまま出す」を
    止めるための確認であって、内容の真正性の証明ではない。

    ファイルが無い (ENOENT) ときは通す: 無いものは「古い再提出」になり得ず、
    dispatcher 側も読めなければ警告する (ok=True, 説明=警告文)。
    読めない (ENOENT 以外) ときは **通さない** — 観測できなかったことを
    「結び付いている」の根拠にしない。
    """
    path = os.path.abspath(handoff_path)
    text = _TASK_CARDS.read_regular_text_or_unreadable(path)
    if _TASK_CARDS.is_missing(text):
        return True, (f"handoff ファイルがまだ存在しません: {path}"
                      " (Director への通知が中身なしになります)")
    if _TASK_CARDS.is_unreadable(text):
        return False, f"handoff を読めないため、この head に結び付いているか確かめられません: {path}"
    for token in re.findall(r'[0-9a-fA-F]{7,64}', text):
        if full_sha.startswith(token.lower()):
            return True, None
    return False, (f"handoff ({path}) が、報告する head {full_sha[:12]} に触れていません。"
                   " 別の head 時点の古い handoff を再提出していませんか?"
                   " handoff に検証した head (`git rev-parse HEAD`) を書き足すか、"
                   "今の作業で書き直してください")


def _validate_fail_evidence(meta, report):
    """FAIL の証拠を検証する。(エラー文 or None, card に書く欄の dict) を返す。

    **done の検証 (`_validate_qa_gate` / `_validate_required_evidence`) は流用しない。**
    それらは「PASS の証拠が揃っていること」を要求する。FAIL の理由が「PASS の証拠が
    出せない」ことであるのは普通で、流用すると required な checkpoint が
    `failed` / `not_run` の FAIL — つまり最も正当な FAIL — が報告できなくなる
    (別の outage)。qa_checkpoints / required_evidence を宣言した task でも、
    FAIL に課す証拠は宣言の有無で変えない: **検証対象の head (commit SHA)** と、
    handoff を付けるならその head に結び付いていること。

    証拠を出せない報告者 (検証対象が git 管理外など) のために `--no-head "<理由>"` がある。
    Director が `required_evidence: []` を置くのと同じく、**外から見える形**
    (card の fail_head_waiver 欄 + Result + stderr 警告) でだけ免除できる。

    **戻りの dict は「card に書く欄の全体」で、`handoff_path` を必ず含む** (t028)。
    検証を通った handoff は正規化した絶対パス、渡されなかったなら `None` — `None` の欄は
    呼び出し側が card から**消す**。「渡さなければ card に触れない」と読める形にすると、
    `update --status in_progress` で開き直した card に残っていた**古い** handoff_path が、
    head を検証されないまま FAIL の記録に混ざり、dispatcher がそれを読んで Director に
    通知する (Result は `handoff: none` なのに)。card に残る handoff_path を「この報告で
    検証したもの」だけにする、という不変条件を、この関数の戻り値 1 か所に置いてある。
    """
    head = report.get('head')
    no_head = report.get('no_head')
    handoff_path = report.get('handoff_path')
    # card に残す値。検証に使ったのと同一のパス (_handoff_names_head は abspath して読む)。
    # 相対パスはここより前で拒否済みなので、正規化するだけでよい。
    recorded_handoff = os.path.normpath(handoff_path) if handoff_path else None
    usage = ("  plan.sh fail <task_id> [<handoff_path>] --head <sha>\n"
             "  (検証対象が git 管理外: --no-head \"<理由 1 行>\")")
    if head is not None and no_head is not None:
        return "[plan.sh] --head と --no-head は同時に指定できません", {}
    if head is None and no_head is None:
        return ("[plan.sh] fail には検証対象の head (commit SHA) が必要です。\n"
                "古い handoff / 別の head の検証結果を FAIL として再提出できないようにするためです。\n"
                f"{usage}\n"
                "  例: plan.sh fail t001 --head \"$(git rev-parse HEAD)\""), {}
    if handoff_path and not os.path.isabs(handoff_path):
        # dispatcher.sh は相対パスを **registry の親 (main repo)** 基準で読む。ここ (Worker の
        # cwd = worktree) 基準で検証すると、別のファイルを検証して通す / 無いファイルを通す
        # 一方で、dispatcher は main repo の古い handoff を読む — 新設した stale-handoff 確認の
        # 迂回になる。基準を揃えるより、相対パスを受け付けない (--no-head でも同じ)。
        return (f"[plan.sh] handoff_path は絶対パスで渡してください (相対パス: {handoff_path})。\n"
                "dispatcher は相対パスを worktree ではなく main repo 基準で読むため、"
                "検証したファイルと通知に使われるファイルが食い違います。\n"
                "  HANDOFF_PATH=\"$(crewvia_handoff_path \"$AGENT_NAME\" \"$TASK_MISSION\" \"$TASK_ID\")\"  # scripts/git-helpers.sh"
                f"\n{usage}"), {}
    if no_head is not None:
        reason = ' '.join(str(no_head).split())
        if not reason:
            return "[plan.sh] --no-head には理由 (空でない 1 行) が必要です", {}
        return None, {'fail_head': None, 'fail_head_waiver': reason,
                      'handoff_path': recorded_handoff}

    full, why = _resolve_head_commit(head)
    if full is None:
        return f"[plan.sh] {why}\n{usage}", {}
    if handoff_path:
        ok, note = _handoff_names_head(handoff_path, full)
        if not ok:
            return f"[plan.sh] {note}\n{usage}", {}
        if note:
            print(f"[plan.sh warn] {note}", file=sys.stderr)
    return None, {'fail_head': full, 'fail_head_waiver': None,
                  'handoff_path': recorded_handoff}


def _gate_terminal_report(kind, meta, report):
    """Worker の結末報告 (done / fail) を検証する **唯一の入口**。

    「done は守るが fail は守らない」形の再発を、入口を 1 つにして防ぐ
    (backlog #8。qa_checkpoints / required_evidence は done だけを守っていた)。
    `meta['status']` を done / failed に書くコマンドは必ずここを通ること —
    `tests/test_fail_evidence.py` が AST で確かめる。

    kind='done': QA Gate → required_evidence (従来どおり。report['result'])
    kind='fail': `_validate_fail_evidence` (別の規則。理由はそこのコメント)

    戻り値: (エラー文 or None, card に書く欄の dict)。呼び出し側が die する。
    """
    if kind == 'done':
        result = report['result']
        task_id = report['task_id']
        # qa_checkpoints が frontmatter にある → ## QA Gate セクション必須
        # qa_checkpoints がない → 後方互換（スキップ）
        has_qa_checkpoints = bool(meta.get('qa_checkpoints'))  # None / [] は False
        qa_fails = _validate_qa_gate(result, has_qa_checkpoints)
        if qa_fails:
            reasons = '\n'.join(qa_fails)
            return (
                f"[plan.sh] QA gate FAIL — 以下のチェックポイントが not_run / failed または欠落しています:\n"
                f"{reasons}\n\n"
                f"plan.sh done をブロックします。\n"
                f"対処方法:\n"
                f"  1. チェックポイントを完遂して再度 plan.sh done を呼ぶ\n"
                f"  2. 完遂できない場合は以下で差し戻す:\n"
                f"     plan.sh needs-director {task_id} \"<理由>\""
            ), {}
        req_ev = meta.get('required_evidence')
        if isinstance(req_ev, list) and req_ev:
            ev_missing = _validate_required_evidence(result, req_ev)
            if ev_missing:
                missing_str = '\n'.join(ev_missing)
                return (
                    f"[plan.sh] required_evidence が result に見つかりません:\n"
                    f"{missing_str}\n\n"
                    f"plan.sh done をブロックします。\n"
                    f"証拠を result に含めてから再度実行するか、\n"
                    f"証拠が存在しない場合は以下で差し戻してください:\n"
                    f"  plan.sh needs-director {task_id} \"<理由>\""
                ), {}
        return None, {}
    if kind == 'fail':
        return _validate_fail_evidence(meta, report)
    raise ValueError(f"unknown terminal report kind: {kind!r}")


# ---------------------------------------------------------------------------
# needs-director command
# ---------------------------------------------------------------------------

_STDIN_PATH_RE = re.compile(r'^/(?:dev/(?:stdin|fd/0)|proc/(?:self|thread-self|\d+)/fd/0)$')


def _path_points_at_python_stdin(path):
    """`--result-file` の値が、この python 自身の標準入力 (= plan.sh のソースのヒアドキュメント) を指すか。

    plan.sh は python のコードを標準入力で渡すので、python から見た `/dev/stdin` 等は呼び出し元の標準入力ではなく
    plan.sh 自身 (約 8000 行)。そのまま読むと Result が plan.sh のソースになる (12-08 pw-elni t005)。呼び出し元の
    標準入力は `-` だけが読む (fd 3)。判定は名前 (`/dev/stdin` `/dev/fd/0` `/proc/<pid|self>/fd/0`) と、
    stat が fd 0 と同じ実体かどうか (別名・symlink 経由) の両方。1 か所。
    """
    if _STDIN_PATH_RE.match(os.path.normpath(path)):
        return True
    try:
        st, st0 = os.stat(path), os.fstat(0)
    except OSError:
        return False
    return (st.st_dev, st.st_ino) == (st0.st_dev, st0.st_ino)


def read_body_arg(opts, file_flag, inline, inline_desc):
    """Result / 理由 / notes の本文を、位置引数かファイル (`-` = 標準入力) から 1 つ受け取る (C1)。

    二重引用符の位置引数に入れた本文は、plan.sh が起動する**前**にシェルが展開する —— 文中の
    バッククォートや `$(...)` はコマンド置換で**実行される** (2026-09-28、Result 中の `pgrep` 待ちが
    実行されて Worker が 12 分止まった)。plan.sh の中では防げないので、展開の起きない経路
    (ファイル / 標準入力) を用意する。位置引数は後方互換で残す。

    どの失敗も `_usage_exit` (exit 2)。呼び出し側は queue を 1 バイトも書く前にここを通すこと。
    「読めない」を空の本文に潰さない (`Unreadable` は `.reason` を持つ)。
    `inline` は位置引数 / `--notes` で渡された本文 (無ければ None)、`inline_desc` はその呼び名。
    """
    path = opts.get(file_flag)
    if path is None:
        return inline
    if inline is not None:
        _usage_exit(f"{file_flag} と {inline_desc} は同時に指定できません")
    if path != '-' and _path_points_at_python_stdin(path):
        _usage_exit(f"{file_flag} {path}: 標準入力を指すパスは使えません (python から見た標準入力は plan.sh 自身)。"
                    f"標準入力から渡すなら {file_flag} - を使ってください")
    if path == '-':
        try:
            with os.fdopen(os.dup(3), 'rb') as f:
                raw = f.read()
        except OSError as e:
            _usage_exit(f"{file_flag} -: 標準入力を読めません ({e})")
        try:
            text = raw.decode('utf-8')
        except UnicodeDecodeError as e:
            _usage_exit(f"{file_flag} -: 標準入力が UTF-8 ではありません ({e})")
    else:
        text = _TASK_CARDS.read_regular_text_or_unreadable(path)
        if _TASK_CARDS.is_unreadable(text):
            _usage_exit(f"{file_flag} {path}: 読めません ({text.reason})")
    if not text.strip():
        _usage_exit(f"{file_flag} {path}: 本文が空です (空の Result を黙って記録しない)")
    return text.rstrip('\n')


def transition_to_needs_director(slug, task_id, meta, body, reason, caller, splitter=None):
    """card を `needs_director` に遷移させる (試行は `failed` / `NEEDS_DIRECTOR`)。`with_lock()` の中でだけ呼ぶ。

    遷移・照合・card の worker の枠の撤去は Controller の `fail_execution`。ここは reason の整形と body だけ
    (`AGENT_NAME` の枠の後始末 `_retire_caller_slot` は呼び出し側の `with_lock` のコールバックが行う)。
    返り値は (summary, full_text, idempotent) — 同じ ID の needs-director の再送は成功で何も書かない (`idempotent`)。
    呼び出し側が `ControllerError` を `_controller_die` で終わらせる。
    pull の G1 (worktree を作れなかった) は同じ書き込みを `WORKSPACE_CREATE_FAILED` で行う (`_pull_worktree_failed`)。
    """
    summary, full_text = (splitter or split_long_freeform)(reason)
    if full_text is not None:
        body = body.rstrip() + '\n\n## Needs-Director 詳細\n' + demote_section_headings(full_text.strip()) + '\n'
    # 順序は card (正本) が先・assignment (projection) が後 (Controller の中の順序)。逆にすると「in_progress なのに枠が無い」が
    # 生まれ、S4 の R-1 が枠を作り直す。撤去しないと、codex-review の Kai-codex のように「同時 1 実行」を assignment の
    # 有無で判定する側が、終わった run の assignment に恒久的に塞がれる (backlog #13)。判断待ちの Worker が
    # 「仕事なし」と読まれて退役されないことは dispatcher 側が card で見る (`worker_holds_work()`)。
    result = _CONTROLLER.fail_execution(_txn(), slug, task_id, caller, _EXEC.NEEDS_DIRECTOR, to_status='needs_director',
                                        meta_updates={'needs_director_reason': summary}, body=body)
    return summary, full_text, (result is not None and result.idempotent)


def cmd_needs_director(args):
    """plan.sh needs-director <task_id> "<理由>"

    in_progress タスクを needs_director 状態に遷移させる (試行は failed / NEEDS_DIRECTOR)。
    Director の介入を求める。呼び出し元は `--execution <id>` で今の試行を名乗る
    (違う試行なら exit 3。名乗らなければ E3 では通す)。
    - TERMINAL_STATUSES に含まれないため、後続 blocked_by は解除されない
    - Dispatcher は pending 以外の非終端ステータスと同じく割り当て対象外
    - AGENT_NAME の assignment (この task を指すもの) を撤去する (done / fail と同じ)。
      card の `worker` は残るので、dispatcher は判断待ちの Worker を「仕事あり」と読む
    """
    opts, positional = parse_opts(args, {'--mission': 'value', '--result-file': 'value',
                                         '--execution': 'value'})
    task_id = positional[0]
    reason = read_body_arg(opts, '--result-file',
                           positional[1] if len(positional) > 1 else None, '位置引数の理由')
    if reason is None:
        _usage_exit("needs-director requires <task_id> and <reason> (or --result-file <path|->)")
    caller = _execution_caller(opts)

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = [s for s in (state.get('active_missions') or [])
                       if os.path.exists(task_path(s, task_id))]
            if not matches:
                die(f"task '{task_id}' not found in any active mission.")
            if len(matches) > 1:
                slug = resolve_ambiguous_mission('needs-director', task_id, matches)
            else:
                slug = matches[0]

        recover_before(cards=[(slug, task_id)])
        if not os.path.exists(task_path(slug, task_id)):
            die(f"task '{task_id}' not found in mission '{slug}'.")

        meta, body = _load_task_for_report('needs-director', slug, task_id)
        try:
            summary, full_text, idempotent = transition_to_needs_director(
                slug, task_id, meta, body, reason, caller,
                splitter=split_result_file_reason if opts.get("--result-file") else None)
        except _EXEC.ControllerError as e:
            _controller_die('needs-director', e)
        if idempotent:
            # 理由が card と違う再送は成功にしない (exit 3・何も書かない。§16.10)。長い理由は先頭だけが frontmatter に入り、
            # 全文は本文の節にあるので、frontmatter の要約と全文の両方を比べる。
            if meta.get('needs_director_reason') != summary or (full_text is not None and demote_section_headings(full_text.strip()) not in body):
                _resend_conflict('needs-director', slug, task_id, ['reason'])
            print(f"[plan.sh] Task {task_id} → needs_director — already recorded (idempotent)")
            return
        _retire_caller_slot(slug, task_id)         # card の worker の枠は Controller が外した。AGENT_NAME の枠の後始末

        print(f"[plan.sh] Task {task_id} → needs_director")
        print(f"[plan.sh] Reason: {summary}")
        if full_text is not None:
            print(f"[plan.sh] 全文は task body の '## Needs-Director 詳細' セクションに保存しました。")
        print(f"[plan.sh] Director への通知: plan.sh status で確認してください")

    with_lock(_do)


#: `plan.sh done --pr` が PR 番号を伝える先の skill (t009 / #24)。`codex-review` は dispatcher が
#: kai-review.sh に PR 番号を渡すために必須、`review` は Worker が読むカードに書く。
PR_PROPAGATION_SKILLS = ('codex-review', 'review')

#: もう PR 番号を待っていない status (`codex_reviews_awaiting_pr` が数えない)。
PR_NOT_AWAITED_STATUSES = _TASK_STATUS.PR_NOT_AWAITED_STATUSES


def _is_pr_passthrough(meta):
    """この task を経由して、さらに下流 (blocked_by を逆にたどった先) へ PR 番号を伝えてよいか。

    `deliverable` が **明示的に宣言されていて** `file` か `none` の task だけが通過する
    (#29)。`deliverable: pr` (別の PR を作る task) と、宣言の無い task ("従来どおり直接
    依存だけ" の後方互換) はここで止まる — 自分自身は到達できても、その先へは伝わらない。
    """
    return 'deliverable' in meta and meta.get('deliverable') in ('file', 'none')


def _pr_dependents_index(slug):
    """`slug` の全 task から、伝播の探索に要る 3 つの索引を 1 回の走査で作る。

    `[破損]` の card は依存の向きを正しく読めないので、伝える先にも・通過点にも・
    祖先を数える対象にもしない (辺の両端から除く)。
    戻り値: `(dependents_of, tasks_by_id, bodies)`。
    `dependents_of[dep_id]` はその id を **直接** `blocked_by` に持つ task の meta の list。
    """
    tasks_by_id = {}
    bodies = {}
    for meta, body in list_tasks(slug):
        if meta.get('status') == CORRUPT_TASK_STATUS:
            continue
        tasks_by_id[meta['id']] = meta
        bodies[meta['id']] = body
    dependents_of = {}
    for meta in tasks_by_id.values():
        deps = meta.get('blocked_by')
        if not isinstance(deps, list):
            continue
        for dep in deps:
            if dep in tasks_by_id:
                dependents_of.setdefault(dep, []).append(meta)
    return dependents_of, tasks_by_id, bodies


def _reachable_pr_targets(task_id, dependents_of):
    """`task_id` の下流 (blocked_by を逆にたどった先) のうち、PR 番号が到達する task。

    直接の依存先 (level 1) は、自身の `deliverable` が何であれ必ず到達する (旧実装と
    同じ)。そこからさらに先へ進む (通過する) のは `_is_pr_passthrough()` が真の task
    だけ。戻り値は `{task_id: meta}` (探索順。同じ id には 1 度しか触れない —
    ダイヤモンド合流があっても二重処理しない)。
    """
    reached = {}
    queue = list(dependents_of.get(task_id, []))
    while queue:
        meta = queue.pop(0)
        tid = meta['id']
        if tid in reached:
            continue
        reached[tid] = meta
        if _is_pr_passthrough(meta):
            queue.extend(dependents_of.get(tid, []))
    return reached


def _pr_source_ancestors(task_id, tasks_by_id, memo, _visiting=frozenset()):
    """`task_id` の上流 (blocked_by) を、`_is_pr_passthrough()` の task を通過してたどり、
    見つかった `deliverable: pr` の task の id を集合で返す (グラフ全体から決まる、
    どの done 呼び出しからも独立した構造)。

    2 つ以上あれば「この task にはどの PR の番号を書けばよいか一意に決まらない」
    (#29 の合流点)。循環 (blocked_by に本来あってはならない) は空集合に倒し、
    無限再帰にしない。メモ化はグラフ全体を通じて 1 つの `memo` dict を使い回すこと
    (`propagate_pr_number` / `codex_reviews_awaiting_pr` の 1 回の呼び出しの中で共有する)。
    """
    if task_id in memo:
        return memo[task_id]
    if task_id in _visiting:
        return frozenset()
    meta = tasks_by_id.get(task_id)
    if meta is None:
        return frozenset()
    deps = meta.get('blocked_by')
    result = set()
    if isinstance(deps, list):
        next_visiting = _visiting | {task_id}
        for dep in deps:
            dep_meta = tasks_by_id.get(dep)
            if dep_meta is None:
                continue
            if dep_meta.get('deliverable') == 'pr':
                result.add(dep)
            elif _is_pr_passthrough(dep_meta):
                result |= _pr_source_ancestors(dep, tasks_by_id, memo, next_visiting)
            # else: 宣言の無い task はここで止まる (祖先を足さない)。
    result = frozenset(result)
    memo[task_id] = result
    return result


def propagate_pr_number(slug, task_id, pr_number):
    """`task_id` の下流 (blocked_by を逆にたどった先) の codex-review / review の task に
    `pr_number` を書く。直接の依存先だけでなく、`deliverable` が `pr` でないと明示
    宣言された task を通過した先の推移的な依存先にも書く (#29)。

    書き込む条件は 4 つの AND: `_reachable_pr_targets()` で到達する・skills に
    codex-review か review を含む・`pr_number` が **未設定** (Director が手で入れた値を
    上書きしない)・その task の上流 (pr でない task を通る経路) に `deliverable: pr` の
    task が **1 つだけ** (2 つ以上なら合流点で、どの PR か一意でないので書かない。
    理由は stderr に出す)。

    codex-review の task が `blocked` (PR 番号待ち) なら `pending` に戻す — 戻さないと、番号が
    入ったのに誰も dispatch しない。`blocked_reason` は消す (理由が済んだので)。review の task は
    番号だけで、status は触らない (止まっている理由が PR 番号とは限らないため)。

    Result の本文から番号を推測することはしない (明示フラグだけ)。キューロックの中で呼ぶこと。
    `[破損]` の card は書き戻すと壊れた中身を正規化してしまうので触らない (索引の時点で除く)。
    戻り値: `[(task_id, 'pr_number' | 'pr_number+unblocked')]`。
    """
    dependents_of, tasks_by_id, bodies = _pr_dependents_index(slug)
    reached = _reachable_pr_targets(task_id, dependents_of)
    memo = {}
    touched = []
    for tid, meta in reached.items():
        skills = set(meta.get('skills') or [])
        if not skills & set(PR_PROPAGATION_SKILLS):
            continue
        if meta.get('pr_number') not in (None, ''):
            continue
        ancestors = _pr_source_ancestors(tid, tasks_by_id, memo)
        if len(ancestors) >= 2:
            print(f"[plan.sh] PR #{pr_number} を {slug}/{tid} には書きませんでした"
                  f" (合流点: 上流に deliverable: pr の task が {len(ancestors)} 件"
                  f" — {', '.join(sorted(ancestors))} — どの PR か一意でないため)",
                  file=sys.stderr)
            continue
        # 上流が pr_repo (別 repo の PR) を持つなら、下流にも同じ pr_repo を伝える。
        # 伝えないと review / codex-review が crewvia の同じ番号の PR を見る (t001 / PR #388 の P2)。
        try:
            up_repo = _CI_STATUS.pr_repo_of(tasks_by_id.get(task_id) or {})
            down_repo = _CI_STATUS.pr_repo_of(meta)
        except ValueError:
            print(f"[plan.sh] PR #{pr_number} を {slug}/{tid} には書きませんでした"
                  f" (pr_repo の形が正しくない card があり repo を決められない)", file=sys.stderr)
            continue
        # 非対称 (上流が既定 repo = up_repo が無い・下流だけ pr_repo を明示) も衝突として拒否する
        # (t013 / PR #388 の P2): up_repo が無いからと素通りさせると、下流の無関係な pr_repo を
        # 残したまま上流の pr_number だけを書き、codex-review が別 repo の PR を見ることになる。
        if down_repo and down_repo != up_repo:
            print(f"[plan.sh] PR #{pr_number} を {slug}/{tid} には書きませんでした"
                  f" (pr_repo が食い違う: 上流 {up_repo or '(既定 repo)'} / この task {down_repo}"
                  f" — どちらが正しいか決められないため。直してから update --pr-number で)",
                  file=sys.stderr)
            continue
        meta['pr_number'] = pr_number
        if up_repo:
            meta['pr_repo'] = up_repo
        how = 'pr_number'
        if 'codex-review' in skills and meta.get('status') == 'blocked':
            meta['status'] = 'pending'
            meta.pop('blocked_reason', None)
            how = 'pr_number+unblocked'
        save_task(slug, tid, meta, bodies[tid])
        touched.append((tid, how))
    return touched


def pr_propagation_conflicts(slug, task_id, pr_number):
    """`propagate_pr_number()` が**書くはずだった**依存先のうち、既に**違う** pr_number を持つもの。

    done の D0 (a) (設計 §2.2): 「上流の deliverable: pr がこの task 1 つだけ」の依存先で番号が食い違う
    のは、どちらかが古い番号である以外に説明が無い。前の実行が D2 の途中で落ちて別の番号を残した・
    Director が自分の card の番号を書き換えた、のどちらでも、飛ばして done を通すと **正本は M・
    レビュー対象は N** で確定する (propagate は設定済みの依存先を飛ばす)。だから拒否する。
    合流点 (上流に pr の task が 2 つ以上) は propagate も書かないので対象外。
    戻り値: `[(task_id, 既にある pr_number)]`。キューロックの中で呼ぶこと。
    """
    dependents_of, tasks_by_id, _bodies = _pr_dependents_index(slug)
    reached = _reachable_pr_targets(task_id, dependents_of)
    memo = {}
    conflicts = []
    for tid, meta in reached.items():
        if not set(meta.get('skills') or []) & set(PR_PROPAGATION_SKILLS):
            continue
        existing = meta.get('pr_number')
        if existing in (None, '') or existing == pr_number:
            continue
        if len(_pr_source_ancestors(tid, tasks_by_id, memo)) >= 2:
            continue
        conflicts.append((tid, existing))
    return conflicts


def codex_reviews_awaiting_pr(slug, task_id):
    """`task_id` の下流 (直接・推移とも) で、PR 番号が要るのに未設定の codex-review task。

    `propagate_pr_number()` が実際に書き込む対象と **同じ規則** (`_reachable_pr_targets()` /
    `_is_pr_passthrough()` / 合流点の判定) で数える —— ここで「待っている」と言った
    task には、`--pr` を付けた done が実際に番号を届けられる、という対応を保つため
    (#29 / PR7 との整合)。合流点 (上流に deliverable: pr の task が 2 つ以上) は
    `--pr` を渡しても書かれないので、待っているとは数えない (付け忘れの拒否では
    ない — 本番確認のような合流 task は、個々の PR の done では永久に満たせない)。

    review の task は番号が無くても Worker が PR を探せるので、対象は codex-review だけ。
    終わった task (done / failed / skipped ...) は番号を待っていない。
    `[破損]` の card は読み違えないので数えない (拒否の根拠にできるのは、読めた card だけ)。
    キューロックの中で呼ぶこと。
    戻り値: 該当 task の id のリスト。
    """
    dependents_of, tasks_by_id, _bodies = _pr_dependents_index(slug)
    reached = _reachable_pr_targets(task_id, dependents_of)
    memo = {}
    waiting = []
    for tid, meta in reached.items():
        if meta.get('status') in PR_NOT_AWAITED_STATUSES:
            continue
        if 'codex-review' not in set(meta.get('skills') or []):
            continue
        if meta.get('pr_number') not in (None, ''):
            continue
        if len(_pr_source_ancestors(tid, tasks_by_id, memo)) >= 2:
            continue
        waiting.append(tid)
    return waiting


def _approved_head_unreadable(body, result):
    """done が書く Result を gate の読み口で読み直し、承認の形の行があるのに承認 head が読めない (None) なら True。

    書く本文の組み立て (`demote_section_headings` → `build_task_body`) → `lib_history.result_section` →
    `lib_ci_status.approved_head` は gate (dispatcher / ci-gate) が実際に読む経路そのもの。形の判定
    (`has_approval_line` / `approved_head`) は lib_ci_status の 1 か所で、ここに書き写さない。
    承認の形の行が無い Result (要修正の review・review 以外) は False (今までどおり通す)。"""
    if not _CI_STATUS.has_approval_line(result):
        return False
    desc, _ = parse_task_body(body)
    stored = _HISTORY.result_section(build_task_body(desc, demote_section_headings(result)))
    return _CI_STATUS.approved_head(stored) is None


def cmd_done(args):
    opts, positional = parse_opts(args, {'--mission': 'value', '--pr': 'value', '--no-pr': 'value',
                                         '--result-file': 'value', '--execution': 'value'})
    task_id = positional[0]
    result = read_body_arg(opts, '--result-file',
                           positional[1] if len(positional) > 1 else None, '位置引数の Result')
    if result is None:
        _usage_exit("done requires <task_id> and <result> (or --result-file <path|->)")
    # --pr は、何かを書き始める前に検証する。
    pr_number = None
    if opts.get('--pr') is not None:
        try:
            pr_number = int(opts['--pr'])
        except ValueError:
            die("--pr must be a positive integer")
        if pr_number <= 0:
            die("--pr must be a positive integer")
    no_pr_reason = None
    if opts.get('--no-pr') is not None:
        if pr_number is not None:
            _usage_exit("--pr と --no-pr は同時に指定できません")
        no_pr_reason = ' '.join(str(opts['--no-pr']).split())
        if not no_pr_reason:
            _usage_exit('--no-pr には理由 (空でない 1 行) が必要です')
    caller = _execution_caller(opts)
    sync_holder = [None]  # (slug, task_id, result)
    worker_holder = [None]  # worker name for registry bump (None = _do未実行, '' = worker未設定)

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = []
            for s in state.get('active_missions') or []:
                if os.path.exists(task_path(s, task_id)):
                    matches.append(s)
            if not matches:
                # Check archived missions to surface a more useful error if the
                # mission was archived between pull and done (race window).
                archived_matches = []
                if os.path.isdir(ARCHIVE_DIR):
                    for entry in os.listdir(ARCHIVE_DIR):
                        archived_task = os.path.join(ARCHIVE_DIR, entry, 'tasks', f"{task_id}.md")
                        if os.path.exists(archived_task):
                            archived_matches.append(entry)
                if archived_matches:
                    die(
                        f"task '{task_id}' exists only in archived mission(s) "
                        f"{archived_matches}. The mission was archived before this "
                        f"done report — re-activate the mission to record the result, "
                        f"or merge the result manually into the archived task file."
                    )
                die(f"task '{task_id}' not found in any active mission.")
            if len(matches) > 1:
                slug = resolve_ambiguous_mission('done', task_id, matches)
            else:
                slug = matches[0]

        recover_before(cards=[(slug, task_id)])
        if not os.path.exists(task_path(slug, task_id)):
            die(f"task '{task_id}' not found in mission '{slug}'.")

        meta, body = _load_task_for_report('done', slug, task_id)
        cur_status = meta.get('status')
        # ── 照合と遷移の検査は、何かを書く**前**に Controller で (dry_run。書き込みは下の D3 の `complete_execution`) ──
        # 派生値 (D1 / D2) をコミット点より前に書くので、書いた後で拒否になる窓を作らない。名乗った試行が今の試行でなければ
        # exit 3、遷移が通らなければ exit 2 (done は in_progress だけ。execution.md §4.3)。ID を名乗った同じ done の再送は
        # **成功 (exit 0・何も書かない)**。
        try:
            decision = _CONTROLLER.complete_execution(_txn(), slug, task_id, caller, to_status='done', dry_run=True)
        except _EXEC.ControllerError as e:
            if e.code == _EXEC.INVALID_TRANSITION and cur_status in _TASK_STATUS.WAITS_ON_DIRECTOR_STATUSES:
                reason = meta.get('needs_director_reason', '')
                die(
                    f"task '{task_id}' is in needs_director state (理由: {reason})\n"
                    f"Director が plan.sh update {task_id} --status in_progress --reset で"
                    f" 差し戻してから再度 plan.sh done を呼んでください。\n{_error_code_line(e.code)}",
                    REFUSED_TRANSITION,
                )
            _controller_die('done', e)
        if decision == _CONTROLLER.IDEMPOTENT:
            # 同じ ID の再送でも、--pr / --no-pr / Result が card と違えば成功にしない (exit 3・何も書かない。§16.10)
            diffs = _done_resend_differences(meta, body, result, pr_number, no_pr_reason)
            if diffs:
                _resend_conflict('done', slug, task_id, diffs)
            print(f"Done: {slug}/{task_id} — already completed (idempotent)")
            return

        # ── 承認 head の行が gate に読めない形の done は書かずに拒否 (D0 と同じ作法: exit 3・何も書かない) ──
        # gate (`lib_ci_status.approved_head`) は Result の最後の非空行だけを読む。2 行目に書いて所見を続けた done は
        # 承認したのに `no_approval` になる (#415 / #416 / #417)。Result の本文・sha は出さない。
        if _approved_head_unreadable(body, result):
            die(
                f"[plan.sh] {task_id}: Result に approved_head の行がありますが、gate が読む位置・形"
                f" (Result の最後の非空行が `approved_head: <40 桁の小文字 sha>`) ではありません。"
                f" このまま完了すると承認したのに merge-ready が出ず no_approval になります。何も書いていません。\n"
                f"  出口: approved_head 行を Result の最後の行に移し (形も確かめ)、同じ done を送り直してください。\n"
                f"{_error_code_line(APPROVED_HEAD_NOT_LAST)}",
                PRECONDITION_UNMET,
            )

        # ── 自分自身の card に既にある pr_number との食い違い (t095 / PR#236 8巡目 P2-1) ──
        # 成果物を作った task 自身の card にも pr_number を残す (下の done 処理の中)。既に
        # (`update --pr-number` 等で) 別の番号が入っている状態で違う番号が --pr で渡されたら、
        # 黙って上書きしない —— どちらが正しいか自動では決められず、間違った番号で上書きすると
        # 元の値が失われて後から気付けない。propagate_pr_number() が後続の card を
        # 「Director が手で入れた値を上書きしない」のと同じ判断 (族A: 読めない/決められない値を
        # 都合よく書き換えない)。同じ番号の再指定は冪等に許す。
        if pr_number is not None:
            existing_pr = meta.get('pr_number')
            if existing_pr not in (None, '') and existing_pr != pr_number:
                die(
                    f"[plan.sh] {task_id}: card には既に pr_number={existing_pr!r} が設定されています。"
                    f" --pr {pr_number} では上書きしません (書き間違いの可能性があるため)。"
                    f" 正しい番号か確認するか、plan.sh update {task_id} --pr-number {pr_number}"
                    f" --mission {slug} で明示的に書き換えてから done してください。"
                )

        # ── D0 (S4 / 設計 §2.2): 再実行が、前の実行の残した派生値と食い違ったまま完了させない ──
        # (b) 自分の card に pr_number があるのに --no-pr: 「PR なし」で確定すると、依存先に伝わった番号と
        #     食い違う。(a) 伝播先に違う pr_number が既にある: 上の食い違い検査は自分の card だけを見る。
        #     どちらも何も書かずに拒否する (exit 3)。出口は拒否メッセージに出す (`update --pr-number`)。
        if no_pr_reason is not None and meta.get('pr_number') not in (None, ''):
            die(
                f"[plan.sh] {task_id}: card には既に pr_number={meta.get('pr_number')!r} があります"
                f" (前の done が途中で落ちた・Director が設定した)。--no-pr (PR なし) では完了させません"
                f" (依存先に伝わった番号と食い違うため)。何も書いていません。\n"
                f"  PR があるなら: plan.sh done {task_id} \"<result>\" --pr {meta.get('pr_number')} --mission {slug}\n"
                f"  PR が無いなら先に番号を消す: plan.sh update {task_id} --pr-number null --mission {slug}",
                PRECONDITION_UNMET,
            )
        if pr_number is not None:
            conflicts = pr_propagation_conflicts(slug, task_id, pr_number)
            if conflicts:
                lines = [f"[plan.sh] {task_id}: --pr {pr_number} を伝える先に、違う pr_number が既にあります"
                         f" (前の done が途中で落ちて別の番号を残した・Director が番号を直した、のどちらか)。"
                         f"このまま完了すると、この task は #{pr_number}・レビュー対象は別の PR で確定します。"
                         f"何も書いていません。"]
                for dep_id, existing in conflicts:
                    lines.append(f"    {slug}/{dep_id}: pr_number={existing!r}")
                lines.append("  どちらの番号が正しいかは自動では決めません。正しい番号に揃えてから再度 done:")
                for dep_id, _existing in conflicts:
                    lines.append(f"    plan.sh update {dep_id} --pr-number {pr_number} --mission {slug}")
                die("\n".join(lines), PRECONDITION_UNMET)

        # ── PR 番号の付け忘れ (t036) ──────────────────────────────────────
        # この task を待つ codex-review に PR 番号が渡らないと、その task は pending のまま
        # 誰にも知らされず、Codex を通らずに merge されうる。--pr も --no-pr も無いなら、
        # 何も書かずに断る (fail の --head / --no-head と同じ作法)。
        if pr_number is None and no_pr_reason is None:
            # task 自身の宣言 (t013 / #31): `deliverable: pr` は PR を作る task なので、番号を待つ
            # codex-review が居なくても --pr が要る。宣言が読めない値 (手で書き換えた card) のときは
            # PR を作る task かどうか決められないので、同じく拒否する (「読めない」を「宣言なし」にしない)。
            #
            # t084 (Codex 6巡目 P2): `meta.get('deliverable')` は「キーが無い」と「キーはあるが値が
            # 明示的に null」を同じ None に潰す。**キーが無い** (この機能より前に書かれた card) のは
            # 「宣言なし」の正当な既定 (下の awaiting チェックにそのまま委ねる)。だが **キーがあって
            # 値が null** (`deliverable:` とだけ書いて値を書き忘れた・編集事故) は「宣言なし」に
            # 黙って倒さない —— まさにこの分岐が防ごうとしていた「読めない値」そのものであり、
            # `in` 演算子でキーの有無を別に確かめてから値を読む (5 巡目 t081 / lint_plan.py
            # `_mission_requires_deliverable` と同じ型の欠陥)。
            has_declaration = 'deliverable' in meta
            declared = meta.get('deliverable')
            if has_declaration and (declared == 'pr' or declared not in DELIVERABLE_VALUES):
                what = ("この task は deliverable: pr (PR を作る task) です" if declared == 'pr' else
                        f"card の deliverable が読めない値です ({declared!r}。valid: {'|'.join(DELIVERABLE_VALUES)})")
                die(
                    f"[plan.sh] {task_id}: {what}。--pr が無いと PR 番号が記録されず、後続の codex-review が"
                    f" 走らないまま merge されえます。何も書いていません。\n"
                    f"  PR を作った: plan.sh done {task_id} \"<result>\" --pr <N> --mission {slug}\n"
                    f"  PR を作らなかった: plan.sh done {task_id} \"<result>\" "
                    f"--no-pr \"<理由 1 行>\" --mission {slug}   (理由は card の no_pr_waiver に残る)\n"
                    f"  宣言が違う: plan.sh update {task_id} --deliverable {'|'.join(DELIVERABLE_VALUES)} --mission {slug}",
                    USAGE_EXIT,
                )
            awaiting = codex_reviews_awaiting_pr(slug, task_id)
            if awaiting:
                die(
                    f"[plan.sh] {task_id} を blocked_by に持つ codex-review task ({', '.join(awaiting)}) が"
                    f" PR 番号を待っています。--pr が無いと番号が伝わらず、codex-review が走らないまま"
                    f" merge されえます。何も書いていません。\n"
                    f"  PR を作った: plan.sh done {task_id} \"<result>\" --pr <N> --mission {slug}\n"
                    f"  PR を作らない task: plan.sh done {task_id} \"<result>\" "
                    f"--no-pr \"<理由 1 行>\" --mission {slug}",
                    USAGE_EXIT,
                )

        # ── QA Gate / required_evidence 検証 (fail と共通の入口) ──────────────
        err, _fields = _gate_terminal_report(
            'done', meta, {'result': result, 'task_id': task_id})
        if err:
            die(err)

        # ── 書く順序 (S4 / 設計 §2.2): 正本 (自分の card の done) が**コミット点**で、派生値
        # (依存先の pr_number) は正本より前に書く。どこで落ちても「done が起きなかった」か「起きた」の
        # どちらかで、起きた後の欠けは回復 (R-2) が拾う。旧順 (done → 伝播) は、done の後・伝播の前で
        # 落ちると「done なのに依存先に pr_number が無い」状態を作り、Director が `update --pr-number null`
        # で消した状態と区別できなかった。
        #   D1 自分の card に pr_number だけ (status はそのまま)  ← 番号を正本に永続化する
        #   D2 依存先へ pr_number を伝える                        ← 派生値
        #   D3 自分の card を done に                              ← コミット点
        #   D4 assignment の撤去                                   ← projection
        #   D5 mission の done                                     ← 派生値
        # D1 を先に置くのは、D2 の途中で落ちた後に**違う番号**で再実行されたとき、正本と依存先が別の
        # 番号で確定しないため (同じ番号なら D1 は冪等、違う番号は上の検査が拒否する)。
        if pr_number is not None and meta.get('pr_number') != pr_number:
            # 監査ログの行は 1 トランザクション 1 行 (D3 の save_task が書く) — ここは Txn を直接使う
            _txn().write_card(slug, task_id, {**meta, 'pr_number': pr_number}, body)

        # PR 番号を、この task を待っている codex-review / review の card に伝える (#24)。
        # done と同じトランザクションで行う: done だけ済んで番号が伝わっていない瞬間に
        # dispatcher が「pr_number が無い」と警告して止まるのを避ける。
        propagated = []
        if pr_number is not None:
            propagated = propagate_pr_number(slug, task_id, pr_number)

        done_updates = {}
        if pr_number is not None:
            # 成果物を作った task 自身の card にも番号を残す (B4 の本題。t095 / PR#236 8巡目
            # P2-1)。旧実装は propagate_pr_number() で後続の codex-review/review にだけ書き、
            # 成果物を作った側の card には PR への参照が一切残らなかった。食い違いの拒否は
            # 上の「自分自身の card に既にある pr_number との食い違い」で済んでいるので、
            # ここは単純に書くだけでよい (D1 で書き済みの同じ値)。
            done_updates['pr_number'] = pr_number
        if no_pr_reason is not None:
            done_updates['no_pr_waiver'] = no_pr_reason
        done_updates['completed_at'] = now_iso()
        trailing = keep_known_appendices(extract_trailing_body_section(body))
        desc, _ = parse_task_body(body)
        new_body = append_trailing_body_section(build_task_body(desc, demote_section_headings(result)), trailing)
        # D3 (コミット点): status・試行の終了コード (`DONE`)・completed_at / pr_number / Result を**同じ card の書き込み**で。
        # 枠の撤去 (D4。card の worker の枠) も Controller の中 (card の後)。
        try:
            _CONTROLLER.complete_execution(_txn(), slug, task_id, caller, to_status='done',
                                           meta_updates=done_updates, body=new_body, result_replaced=True)
        except _EXEC.ControllerError as e:
            _controller_die('done', e)
        worker_holder[0] = meta.get('worker') or ''  # capture worker for post-lock bump
        sync_holder[0] = (slug, task_id, result)

        if no_pr_reason is not None:
            print(f"[plan.sh warn] --no-pr で PR 番号なしの done を記録しました (理由: {no_pr_reason})"
                  f" — card の no_pr_waiver に残しました", file=sys.stderr)
        if pr_number is not None:
            if not propagated:
                print(f"[plan.sh] --pr {pr_number}: {task_id} を blocked_by に持つ、pr_number 未設定の "
                      f"codex-review / review task はありません (何も伝えていません)")
            for dep_id, how in propagated:
                print(f"[plan.sh] PR #{pr_number} → {slug}/{dep_id} "
                      f"({'pr_number を設定し blocked を pending に戻した' if how.endswith('unblocked') else 'pr_number を設定'})")

        # assignment の撤去は card の書き換えと同じトランザクションで行う (D4)。generation=None なのは、この経路が
        # 「いま card が示している実行」を同じロックの中で終了させているため (読みと書きの間に隙間が無い)。
        _retire_caller_slot(slug, task_id)

        # Mission complete?
        tasks = list_tasks(slug)
        if all(m.get('status') in TERMINAL_STATUSES for (m, _) in tasks):
            mission = load_mission(slug)
            mission['status'] = 'done'
            mission['completed_at'] = now_iso()
            save_mission(slug, mission)

        print(f"Done: {slug}/{task_id}")

    with_lock(_do)

    # assignment の撤去は _do() の中 (キューロック内) で完了している。
    # ここから先はキューの外側 — TARGET_DIR と Taskvia の後始末。
    agent_name = os.environ.get('AGENT_NAME', '')

    # Clean up crewvia-worker-{AGENT_NAME}.json from TARGET_DIR (Option D revert)
    # This file is created by start.sh at Worker startup to inject crewvia hooks without
    # modifying the target project's settings.local.json.
    target_dir = os.environ.get('TARGET_DIR', '').strip()
    if target_dir and agent_name:
        worker_settings = os.path.join(target_dir, '.claude', f'crewvia-worker-{agent_name}.json')
        if os.path.exists(worker_settings):
            try:
                os.remove(worker_settings)
                print(f"[plan.sh] crewvia worker settings cleaned up: {worker_settings}")
            except OSError as _e:
                print(f"[plan.sh warn] failed to remove worker settings {worker_settings}: {_e}", file=sys.stderr)

    # Auto-bump task_count in worker registry (Worker Step4 automation)
    # worker_holder[0] is None if _do didn't run, '' if no worker field, else worker name
    if worker_holder[0]:
        # registry は読み取りと同じ場所 (queue の隣。`registry_dir()`)。Worker が worktree から
        # `done` しても CREWVIA_QUEUE は本番 queue を指すので、本番の registry に書かれる。
        # CREWVIA_QUEUE だけを付け替えた隔離実行が本番の registry を書かないのもこれ。
        # lib は書き込み先ではなくコードなので、この plan.sh 自身の checkout のものを使う。
        _registry = os.path.join(registry_dir(), 'workers.yaml')
        _lib = os.path.join(REPO_ROOT, 'scripts', 'lib_registry.py')
        try:
            _result = subprocess.run(
                [sys.executable, _lib, 'bump-task-count', _registry, worker_holder[0]],
                check=True, capture_output=True, text=True
            )
            if _result.stdout.strip() == 'no-op':
                print(
                    f"[plan.sh warn] worker '{worker_holder[0]}' not found in registry"
                    f" — bump-task-count skipped (task '{task_id}')",
                    file=sys.stderr
                )
        except Exception as _e:
            print(
                f"[plan.sh warn] bump-task-count failed for '{worker_holder[0]}': {_e}",
                file=sys.stderr
            )
    elif worker_holder[0] is not None:
        # _do completed but task had no 'worker' field
        print(
            f"[plan.sh warn] task '{task_id}' has no 'worker' field — skipping bump-task-count",
            file=sys.stderr
        )

    if sync_holder[0]:
        ok = taskvia_sync_done(*sync_holder[0])
        _print_sync_summary(ok)


def cmd_fail(args):
    """plan.sh fail <task_id> [<handoff_path>] (--head <sha> | --no-head <理由>) [--mission <slug>]

    検証対象の head (commit SHA) を必須にする。証拠の要求と設計判断は
    `_gate_terminal_report` / `_validate_fail_evidence` を参照 (done と同じ入口を通る)。
    """
    opts, positional = parse_opts(args, {
        '--mission': 'value', '--head': 'value', '--no-head': 'value', '--execution': 'value',
    })
    if not positional:
        die("fail requires <task_id>")
    task_id = positional[0]
    handoff_path = positional[1] if len(positional) > 1 else None
    caller = _execution_caller(opts)
    knowledge_info = [None]  # populated inside _do if rework limit reached

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = []
            for s in state.get('active_missions') or []:
                if os.path.exists(task_path(s, task_id)):
                    matches.append(s)
            if not matches:
                die(f"task '{task_id}' not found in any active mission.")
            if len(matches) > 1:
                slug = resolve_ambiguous_mission('fail', task_id, matches)
            else:
                slug = matches[0]

        recover_before(cards=[(slug, task_id)])
        if not os.path.exists(task_path(slug, task_id)):
            die(f"task '{task_id}' not found in mission '{slug}'.")

        meta, body = _load_task_for_report('fail', slug, task_id)
        # ── 照合と遷移の検査 (証拠の検証より先。今までも status の拒否が先だった)。fail は in_progress と needs_director
        # (Director が判断待ちの task を諦める出口) だけ。同じ ID の fail の再送は成功 (exit 0・何も書かない) ──
        try:
            decision = _CONTROLLER.fail_execution(_txn(), slug, task_id, caller, _EXEC.WORKER_FAILED,
                                                  to_status='failed', dry_run=True)
        except _EXEC.ControllerError as e:
            _controller_die('fail', e)
        if decision == _CONTROLLER.IDEMPOTENT:
            # 証拠 (head / no-head / handoff) が card と違う再送は成功にしない (exit 3・何も書かない。§16.10)
            diffs = _fail_resend_differences(meta, opts.get('--head'), opts.get('--no-head'), handoff_path)
            if diffs:
                _resend_conflict('fail', slug, task_id, diffs)
            print(f"Failed: {slug}/{task_id} — already failed (idempotent)")
            return

        # ── 証拠の検証 (done と共通の入口。card は 1 バイトも書く前) ─────────────
        err, fields = _gate_terminal_report('fail', meta, {
            'head': opts.get('--head'),
            'no_head': opts.get('--no-head'),
            'handoff_path': handoff_path,
        })
        if err:
            die(err)

        # card に書く証拠の欄は fields が全部持っている。None は「この報告には無い」の意味で、
        # card から**消す** (t028)。handoff_path も同じ: 渡されなかったのに card の古い値を
        # 残すと、開き直し (`update --status in_progress` 等) で持ち越された別 head 時点の
        # handoff が検証されないまま failed の card に載り、dispatcher が読んで通知する。
        # 消す側 (ここ) を選んだのは、開き直す経路 (update --reset / --status / 手書き / 旧版の
        # card) の全部を塞ぐより、failed に至る唯一の入口で塞ぐ方が漏れないため。
        # 開き直す側の掃除は cmd_update が別に行う (card を failed 以外の間も綺麗に保つ)。
        recorded_handoff = fields.get('handoff_path')
        fail_updates = {'completed_at': now_iso()}
        fail_remove = []
        for key, val in fields.items():
            if val is None:
                fail_remove.append(key)     # 前回の FAIL の証拠を持ち越さない
            else:
                fail_updates[key] = val
        if fields.get('fail_head'):
            evidence = f"head: {fields['fail_head']}"
        else:
            evidence = f"head: none (--no-head: {fields['fail_head_waiver']})"
        trailing = keep_known_appendices(extract_trailing_body_section(body))
        desc, _ = parse_task_body(body)
        new_body = append_trailing_body_section(
            build_task_body(
                desc, f"FAILED — {evidence} — handoff: {recorded_handoff or 'none'}"),
            trailing
        )
        try:
            _CONTROLLER.fail_execution(_txn(), slug, task_id, caller, _EXEC.WORKER_FAILED, to_status='failed',
                                       meta_updates=fail_updates, meta_remove=fail_remove, body=new_body,
                                       result_replaced=True)
        except _EXEC.ControllerError as e:
            _controller_die('fail', e)
        print(f"Failed: {slug}/{task_id}")
        if fields.get('fail_head_waiver'):
            print(
                f"[plan.sh warn] --no-head で head なしの FAIL を記録しました"
                f" (理由: {fields['fail_head_waiver']}) — Director は検証対象を確認してください",
                file=sys.stderr,
            )

        # done と同じく、撤去は card の書き換えと同じトランザクションの中で。
        _retire_caller_slot(slug, task_id)

        # Rework learning loop: record in knowledge/director.md if rework limit was reached
        rework = meta.get('rework_count') or 0
        max_rework = meta.get('max_rework') or 3
        if rework >= max_rework:
            knowledge_info[0] = (task_id, slug, rework, max_rework, recorded_handoff)

    with_lock(_do)

    # Post-lock: write rework pattern to knowledge/director.md
    if knowledge_info[0]:
        _append_knowledge_director(*knowledge_info[0])


def _intent_blocker_findings(slug):
    """止まった reopen の intent を打ち直せない理由 (どの task がなぜ) を**書かずに**列挙する (fix 2 / t063)。入口の拒否規則を今の card に
    当てた結果 (`reopen_intent_blockers`)。読めない intent・card は `reopen-intent-incomplete` の行が既に出しているので足さない。"""
    txn = _STORE.Txn(QUEUE_DIR, op='diagnose', actor='diagnose')
    out = []
    try:
        pending = _CONTROLLER.list_pending_intents(txn, slug)
    except (_EXEC.ControllerError, _STORE.StoreError):
        return out                                            # 読めない・壊れた intent は incomplete の行が出している
    for name, intent in pending:
        try:
            blockers = _CONTROLLER.reopen_intent_blockers(txn, slug, intent)
        except (_EXEC.ControllerError, _STORE.StoreError):
            continue
        for d, code, st in blockers:                          # code は固定コード・name は検査済みの形・status は語彙の中だけ
            out.append(_STORE.Finding('reopen-intent-blocked', slug, d, None,
                                      f"intent={name} {code} status={_STORE._safe_status(st) or '<unknown>'}"))
    return out


def _model_override_findings(slug):
    """card の `model_override` が別名でないものを**書かずに**列挙する (段上げ PR-2・設計 §4.8)。dispatcher はこの task を割り当てず、
    pull は exit 3 で断る。出口は `plan.sh update <id> --model-override <別名>|none`。値そのものは出さない (型名だけ)。"""
    out = []
    if not os.path.isdir(mission_dir(slug)):
        return out
    for meta, _body in list_tasks(slug, quiet=True):
        _ov, problem = _WORKER_MODEL.override_of(meta)
        if problem:
            out.append(_STORE.Finding('model-override-invalid', slug, meta.get('id'), None,
                                      f"model_override is {type(meta.get('model_override')).__name__}, "
                                      f"expected one of {'|'.join(_MODEL.ESCALATION_LADDER)}"))
    return out


def cmd_store_check(args):
    """plan.sh store-check [--mission <slug>]

    queue の食い違いを**書かずに**列挙する (vNext 01a S4。設計 §2.5)。card を正本として、
    R-1〜R-4 が書くはずだったもの (`would-repair:R-n`) と、表に無い食い違い (`reported:<コード>`)、
    観測できなかった入力 (`unobservable_input`)・kill された書き手の残骸 (`stale_tmp`)・本体の無い
    `.identity` (`orphan_identity`) を出す。**ロックを取らない**ので、途中のトランザクションを食い違いと
    して 1 回見うる —— 2 回連続で出たものだけが本物。修復はここではしない (次のロック取得時に各コマンドが
    行う。本番の観察は読み取りだけ)。--mission はその mission の card と mission.yaml に絞る
    (枠・state・残骸は queue 全体のまま)。
    """
    opts, _ = parse_opts(args, {'--mission': 'value'})
    scope = _STORE.Scope.everything(QUEUE_DIR)
    only = opts.get('--mission')
    if only:
        scope = _STORE.Scope(
            cards=tuple(c for c in scope.cards if c[0] == only),
            agents=scope.agents,
            add_missions=(only,) if only in scope.add_missions else (),
            archive_slugs=scope.archive_slugs,
            unobservable=scope.unobservable,
        )
    findings = _STORE.diagnose(QUEUE_DIR, scope)
    # 試行の台帳 (報告だけ。直さない): 孤児・同定キーの重複・読めない・card の無い台帳
    history_slugs = (only,) if only else tuple(sorted({c[0] for c in scope.cards} | set(scope.add_missions)))
    for kind, mission, task, detail in _HISTORY.diagnose(QUEUE_DIR, history_slugs):
        findings.append(_STORE.Finding(kind, mission, task, None, detail))
    for slug in history_slugs:
        findings.extend(_intent_blocker_findings(slug))
        findings.extend(_model_override_findings(slug))
    for f in findings:
        fields = [f.kind]
        for key in ('mission', 'task', 'agent'):
            val = getattr(f, key)
            if val:
                fields.append(f"{key}={val}")
        if f.detail:
            fields.append(f"({f.detail})")
        print('  '.join(fields))
    by_kind = {}
    for f in findings:
        by_kind[f.kind] = by_kind.get(f.kind, 0) + 1
    print(f"store-check: {len(findings)} finding(s)"
          + (f" — {', '.join(f'{k}={v}' for k, v in sorted(by_kind.items()))}" if findings else ""))
    print("  (ロックを取らずに読んでいます。途中のトランザクションを 1 回見うるので、"
          "2 回連続で出たものだけが本物です。何も書いていません)")


def cmd_history(args):
    """plan.sh history <task_id> [--mission <slug>]

    試行の台帳 (`queue/missions/<m>/history/<task_id>/`。設計 §3.2) を seq 昇順で全部出す (読み取り専用・ロックなし)。
    1 件 = `==> <ファイル名>` の行 + frontmatter + 本文 (その試行の Result)。台帳が無ければ何も出さず exit 0。
    **読めない・解釈できない・名前と中身が食い違うファイルは飛ばさず** exit 1 (空に潰さない。固定コードとファイル名だけを出す)。
    `--mission` を省略したときの mission は `resolve-mission` と同じ規則 (card を持つ最初の active mission)。
    """
    opts, positional = parse_opts(args, {'--mission': 'value'})
    task_id = positional[0]
    state = load_state()
    slugs = mission_search_order(opts.get('--mission'), state)
    slug = next((s for s in slugs if os.path.exists(task_path(s, task_id))), None)
    if slug is None:
        if not opts.get('--mission'):
            die(f"task '{task_id}' not found in mission(s): {slugs}")
        slug = opts['--mission']
    try:
        events = _HISTORY.load_events(QUEUE_DIR, slug, task_id)
    except _STORE.InvalidName:
        die(f"[plan.sh history] mission slug / task id の形が不正です")
    except _HISTORY.HistoryUnreadable as e:
        where = f" ({e.name})" if e.name else ''
        die(f"[plan.sh history] {slug}/{task_id}: 台帳を読めません: {e.code}{where}。飛ばして続けません")
    for event in events:
        print(f"==> {event['name']}")
        print(_HISTORY.format_event(event), end='')


def cmd_status(args):
    opts, _ = parse_opts(args, {'--mission': 'value', '--all': 'bool'})
    state = load_state()

    if opts.get('--mission'):
        _print_mission_detail(opts['--mission'])
        return

    slugs = list(state.get('active_missions') or [])
    archived_slugs = []
    if opts.get('--all') and os.path.exists(ARCHIVE_DIR):
        for entry in sorted(os.listdir(ARCHIVE_DIR)):
            full = os.path.join(ARCHIVE_DIR, entry)
            if os.path.isdir(full) and os.path.exists(os.path.join(full, 'mission.yaml')):
                archived_slugs.append(entry)

    if not slugs and not archived_slugs:
        print("No active missions.")
        return

    if slugs:
        print(f"Active missions ({len(slugs)}):")
        print()
        for slug in slugs:
            _print_mission_summary(slug, archived=False)
            print()

    if archived_slugs:
        print(f"Archived missions ({len(archived_slugs)}):")
        print()
        for slug in archived_slugs:
            _print_mission_summary(slug, archived=True)
            print()


def _resolve_mission_base(slug):
    if os.path.exists(mission_dir(slug)):
        return mission_dir(slug), False
    archived = os.path.join(ARCHIVE_DIR, slug)
    if os.path.exists(archived):
        return archived, True
    return None, False


def _print_mission_summary(slug, archived=False):
    base = os.path.join(ARCHIVE_DIR, slug) if archived else mission_dir(slug)
    mission_path = os.path.join(base, 'mission.yaml')
    if not os.path.exists(mission_path):
        print(f"  {slug} — (mission.yaml missing)")
        return
    text, problem = try_read_queue_file(mission_path)
    if problem is not None:
        # 1 つの mission を読めなかっただけで、残りを画面から消さない。
        print(f"  {slug} — (mission.yaml unreadable: {problem})")
        return
    try:
        mission = parse_yaml(text, source=mission_path)
    except ValueError as e:
        print(f"  {slug} — (mission.yaml unparseable: {e})")
        return
    tasks = list_tasks(slug, base_dir=os.path.join(base, 'tasks'))
    total = len(tasks)
    done = sum(1 for (m, _) in tasks if m.get('status') == 'done')
    in_prog = [(m, b) for (m, b) in tasks if m.get('status') == 'in_progress']
    needs_dir = [(m, b) for (m, b) in tasks if m.get('status') == 'needs_director']
    corrupted = [(m, b) for (m, b) in tasks if m.get('status') == CORRUPT_TASK_STATUS]
    done_ids = {m['id'] for (m, _) in tasks if m.get('status') in TERMINAL_STATUSES}
    task_statuses = {m['id']: m.get('status') for (m, _) in tasks}
    held = []
    for (m, _) in tasks:
        if m.get('status') != 'pending':
            continue
        verdict = card_dependencies(m, done_ids, task_statuses)
        if verdict.held:
            held.append((m, verdict.held))

    title = mission.get('title', '(unnamed)')
    status = mission.get('status', 'in_progress')
    marker = '[archived] ' if archived else ''
    print(f"  {marker}{slug} — {title}")
    print(f"    Status: {status}  Progress: {done}/{total}")
    for (m, _) in in_prog:
        worker = m.get('worker') or '?'
        print(f"    🔄 {m['id']} {m['title']} ({worker})")
        ci = ci_status_line(slug, m['id'], m)
        if ci:
            print(f"       {ci}")
    for (m, _) in needs_dir:
        worker = m.get('worker') or '?'
        reason = m.get('needs_director_reason', '')
        reason_str = f" — {reason}" if reason else ''
        print(f"    🆘 {m['id']} {m['title']} ({worker}){reason_str}")
    for (m, _) in corrupted:
        err = m.get('parse_error', '')
        err_str = f" — {err}" if err else ''
        print(f"    💥 {m['id']} [破損]{err_str}")
    for (m, deps) in held:
        # 既定の status (要約) にも出す。保留は誰も自動では解かないので、
        # 詳細を開かないと見えない場所に置くと「永久保留」になる。
        print(f"    🛑 {m['id']} {m['title']} — {held_dependency_hint(m['id'], deps, slug)}")


def _print_mission_detail(slug):
    base, archived = _resolve_mission_base(slug)
    if not base:
        die(f"mission '{slug}' not found.")
    mission_path = os.path.join(base, 'mission.yaml')
    text = read_queue_file(mission_path, 'mission file')
    try:
        mission = parse_yaml(text, source=mission_path)
    except ValueError as e:
        die(f"failed to parse {mission_path}: {e}")
    tasks = list_tasks(slug, base_dir=os.path.join(base, 'tasks'))

    print(f"Mission: {mission.get('title', '(unnamed)')}")
    print(f"Slug:    {slug}{' [archived]' if archived else ''}")
    print(f"Status:  {mission.get('status', 'in_progress')}")
    print()

    done_ids = {m['id'] for (m, _) in tasks if m.get('status') in TERMINAL_STATUSES}
    task_statuses = {m['id']: m.get('status') for (m, _) in tasks}
    held_lines = []
    for (m, _) in tasks:
        st = m.get('status', 'pending')
        icon = STATUS_ICON.get(st, '❓')
        tid = m['id']
        title = m['title']
        bb = m.get('blocked_by') or []
        if st in ('done', 'verified'):
            worker = m.get('worker') or ''
            suffix = f"({worker}, 完了)" if worker else "(完了)"
        elif st == 'in_progress':
            worker = m.get('worker') or ''
            suffix = f"({worker}, 進行中)" if worker else "(進行中)"
        elif st == 'ready_for_verification':
            worker = m.get('worker') or ''
            suffix = f"({worker}, 検証待ち)" if worker else "(検証待ち)"
        elif st == 'verifying':
            suffix = "(検証中)"
        elif st == 'verification_failed':
            suffix = "(検証失敗)"
        elif st == 'needs_human_review':
            suffix = "(要人間レビュー)"
        elif st == 'skipped':
            suffix = "(スキップ)"
        elif st == 'needs_director':
            worker = m.get('worker') or ''
            reason = m.get('needs_director_reason', '')
            reason_str = f" — {reason}" if reason else ''
            suffix = f"({worker}, 要Director){reason_str}" if worker else f"(要Director){reason_str}"
        elif st == 'failed':
            worker = m.get('worker') or ''
            suffix = f"({worker}, 失敗)" if worker else "(失敗)"
        elif st == 'blocked':
            reason = m.get('blocked_reason', '')
            reason_str = f" — {reason}" if reason else ''
            suffix = f"(ブロック中){reason_str}"
        elif st == CORRUPT_TASK_STATUS:
            err = m.get('parse_error', '')
            err_str = f" — {err}" if err else ''
            suffix = f"(破損 — 手動修復が必要){err_str}"
        elif bb:
            # 表示も pull / dispatcher と同じ規則から (別に数えると、進める
            # task が blocked と出る / 保留が waiting に見える、という食い違いになる)。
            verdict = card_dependencies(m, done_ids, task_statuses)
            if verdict.held:
                suffix = f"(HELD: {', '.join(verdict.held)} が failed — Director の判断待ち)"
                held_lines.append(held_dependency_hint(tid, verdict.held, slug))
            elif verdict.unmet:
                suffix = f"(blocked: {', '.join(verdict.unmet)})"
            else:
                suffix = "(pending)"
        else:
            suffix = "(pending)"
        timeout_suffix = ''
        to = m.get('timeout')
        if isinstance(to, dict):
            parts = []
            if 'idle' in to:
                parts.append(f"idle={to['idle']}s")
            if 'max' in to:
                parts.append(f"max={to['max']}s")
            if parts:
                timeout_suffix = f" [{' '.join(parts)}]"
        # 今の試行 (active) の ID と attempt。Director が done / fail / retire に `--execution <id>` を渡すのに使う
        # (execution.md §5.3)。terminal の試行・legacy の card (欄なし) には出さない。
        exec_suffix = ''
        xid = m.get('current_execution_id')
        if (isinstance(xid, str) and _EXEC.is_execution_id(xid)
                and m.get('execution_status') in _EXEC.ACTIVE_STATUSES):
            exec_suffix = f" [{xid} attempt {m.get('execution_count')}]"
            # 走らせている Worker のモデル (記録のある Worker だけ。card の手編集で変な文字が来ても画面に出さない)
            xmodel = m.get(_EXEC.EXECUTION_MODEL_FIELD)
            if isinstance(xmodel, str) and re.fullmatch(r'[A-Za-z0-9._\[\]-]{1,64}', xmodel):
                exec_suffix += f" model={xmodel}"
        # 段上げの印 (別名のときだけ。壊れた値は store-check / lint が報告するので画面には出さない)
        override_suffix = f" model={m['model_override']}↑" if _MODEL.is_alias(m.get('model_override')) else ''
        print(f"[{icon}] {tid} {title} {suffix}{timeout_suffix}{exec_suffix}{override_suffix}")
        if st in _CI_STATUS.POLL_STATUSES:
            ci = ci_status_line(slug, tid, m)
            if ci:
                print(f"      {ci}")

    total = len(tasks)
    done_count = sum(1 for (m, _) in tasks if m.get('status') == 'done')
    print()
    print(f"Progress: {done_count}/{total} done")
    if held_lines:
        print()
        print("Held (failed の依存 — 自動では進まない):")
        for line in held_lines:
            print(f"  {line}")


def cmd_ready_for_verification(args):
    opts, positional = parse_opts(args, {'--mission': 'value', '--execution': 'value'})
    if not positional:
        die("ready-for-verification requires <task_id>")
    task_id = positional[0]
    caller = _execution_caller(opts)

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = []
            for s in state.get('active_missions') or []:
                if os.path.exists(task_path(s, task_id)):
                    matches.append(s)
            if not matches:
                die(f"task '{task_id}' not found in any active mission.")
            if len(matches) > 1:
                slug = resolve_ambiguous_mission('ready-for-verification', task_id, matches)
            else:
                slug = matches[0]

        recover_before(cards=[(slug, task_id)])
        if not os.path.exists(task_path(slug, task_id)):
            die(f"task '{task_id}' not found in mission '{slug}'.")

        _load_task_for_report('ready-for-verification', slug, task_id)
        # 試行は変えない (running のまま・枠は残る)。active な試行があれば名乗りを照合する
        try:
            _CONTROLLER.mark_task(_txn(), slug, task_id, caller, command='ready-for-verification',
                                  to_status='ready_for_verification')
        except _EXEC.ControllerError as e:
            _controller_die('ready-for-verification', e)
        print(f"Ready for verification: {slug}/{task_id}")

    with_lock(_do)


def _resolve_task_mission(command, task_id, state, explicit):
    """`--mission` が無ければ active な mission から task id で探す (ready-for-verification と同じ規則)。
    複数に当たれば `resolve_ambiguous_mission`。ロックの中で呼ぶこと。"""
    slug = explicit
    if not slug:
        matches = [s for s in state.get('active_missions') or []
                   if os.path.exists(task_path(s, task_id))]
        if not matches:
            die(f"task '{task_id}' not found in any active mission.")
        slug = (resolve_ambiguous_mission(command, task_id, matches)
                if len(matches) > 1 else matches[0])
    if not os.path.exists(task_path(slug, task_id)):
        die(f"task '{task_id}' not found in mission '{slug}'.")
    return slug


_VERIFIER_NAME_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,63}')


def cmd_verifying(args):
    """plan.sh verifying <task_id> --verifier <name> [--mission <slug>]

    ready_for_verification → verifying に進め、`verifier` 欄を書く。**verifier-dispatcher.sh の
    唯一の書き込み** (S5 / t020)。以前は dispatcher が card を丸ごと読んでロックなしで書き戻していた —
    読んでから書くまでの間に done / verify-result が進めた status を、古い内容で巻き戻せた。
    ここではロックの中で読み直し、元の status が ready_for_verification でなければ何も書かず拒否する。
    """
    opts, positional = parse_opts(args, {'--verifier': 'value', '--mission': 'value', '--execution': 'value'})
    if not positional:
        die("verifying requires <task_id>")
    task_id = positional[0]
    verifier = opts.get('--verifier')
    if not verifier:
        _usage_exit("verifying requires --verifier <name>")
    problem = _STORE.agent_name_problem(verifier)
    if problem or not _VERIFIER_NAME_RE.fullmatch(verifier):
        _usage_exit(f"--verifier {verifier!r}: Worker 名 (英数字と `_.-`、64 文字まで) を指定してください"
                    + (f" ({problem})" if problem else ""))
    caller = _execution_caller(opts)

    def _do():
        state = load_state()
        slug = _resolve_task_mission('verifying', task_id, state, opts.get('--mission'))
        _load_task_for_report('verifying', slug, task_id)
        try:
            _CONTROLLER.mark_task(_txn(), slug, task_id, caller, command='verifying', to_status='verifying',
                                  meta_updates={'verifier': verifier})
        except _EXEC.ControllerError as e:
            _controller_die('verifying', e)
        print(f"Verifying: {slug}/{task_id} (verifier={verifier})")

    with_lock(_do)


_SNAPSHOT_HEADING = '## Pre-Compact Snapshot'
_SNAPSHOT_RE = re.compile(r'## Pre-Compact Snapshot\n[\s\S]*?(?=\n## |\Z)')


def _snapshot_self_target(agent):
    """`snapshot --self` の書き込み先 (mission, task_id, execution_id)。ロックの中で呼ぶこと。

    AGENT_NAME の assignment (`mission:task`) が指す card が、(1) in_progress で (2) worker が自分で
    (3) classify_assignment が現在の試行について ASSIGN_MINE と答えるときだけ。1 つでも欠ければ
    書かずに拒否する (exit 1。task-graph も再生成しない)。env の task id は使わない — task は 1 セッションの
    中で変わり、hook の env には届かない (knowledge/vnext-02-attempt-reopen-checkpoint.md §5.6)。
    """
    def refuse(why):
        print(f"plan.sh snapshot --self: {why} (何も書いていません)", file=sys.stderr)
        raise UsageExit(PULL_USAGE_EXIT)

    problem = agent_name_problem(agent)
    if problem:
        refuse(f"AGENT_NAME {agent!r} は使えません ({problem})")
    published = _TASK_CARDS.read_regular_text_or_unreadable(assignment_path(agent))
    if _TASK_CARDS.is_unreadable(published):
        refuse(f"assignment/{agent} を読めない / 存在しません")
    mission, _, task_id = published.strip().partition(':')
    if not mission or not task_id or not os.path.exists(task_path(mission, task_id)):
        refuse(f"assignment/{agent} の指す card がありません")
    try:
        meta, _body = load_task(mission, task_id)
    except (Exception, SystemExit):
        refuse(f"{mission}/{task_id} の card を読めません")
    if meta.get('worker') != agent or meta.get('status') != 'in_progress':
        refuse(f"{mission}/{task_id} は {agent} が in_progress で持つ card ではありません")
    execution_id = meta.get('current_execution_id')
    if not isinstance(execution_id, str) or not execution_id:
        refuse(f"{mission}/{task_id} に現在の試行 (current_execution_id) がありません")
    verdict = classify_assignment(agent, mission, task_id, execution_id)
    if verdict != ASSIGN_MINE:
        refuse(describe_assignment_verdict(agent, verdict))
    return mission, task_id, execution_id


def cmd_snapshot(args):
    """plan.sh snapshot (<task_id> [--mission <slug>] | --self) --section-file <path|->

    card の本文の `## Pre-Compact Snapshot` 節を差し替える (無ければ末尾に足す)。**hooks/pre-compact.sh の
    唯一の書き込み** (S5 / t020)。frontmatter (status / worker / started_at ...) には触れない。
    以前は hook が card 全体をロックなし・in-place で書き戻していたので、hook が in_progress を読んだ後に
    done が完了すると、古い in_progress が復活した (knowledge/state-store.md §2.4-5)。

    `--self`: task を引数でなく `AGENT_NAME` の assignment から決める (hook の env には task が無い)。
    <task_id> / --mission とは併用できない。節の先頭に mission/task と execution_id の行を足す。
    """
    opts, positional = parse_opts(args, {'--section-file': 'value', '--mission': 'value', '--self': 'bool'})
    use_self = bool(opts.get('--self'))
    if use_self:
        if positional or opts.get('--mission'):
            _usage_exit("--self は <task_id> / --mission と併用できません")
    elif not positional:
        die("snapshot requires <task_id>")
    task_id = positional[0] if positional else None
    if opts.get('--section-file') is None:
        _usage_exit("snapshot requires --section-file <path|->")
    section = read_body_arg(opts, '--section-file', None, 'section')
    if not section.startswith(_SNAPSHOT_HEADING + '\n'):
        _usage_exit(f"--section-file の本文は '{_SNAPSHOT_HEADING}' の行で始まること")

    def _do():
        if use_self:
            slug, tid, execution_id = _snapshot_self_target(os.environ.get('AGENT_NAME', '').strip())
            written = (_SNAPSHOT_HEADING + '\n' + f"- mission_task: {slug}/{tid}\n- execution_id: {execution_id}\n"
                       + section[len(_SNAPSHOT_HEADING) + 1:])
        else:
            state = load_state()
            slug = _resolve_task_mission('snapshot', task_id, state, opts.get('--mission'))
            tid, written = task_id, section
        meta, body = load_task(slug, tid)
        if _SNAPSHOT_RE.search(body):
            body_new = _SNAPSHOT_RE.sub(lambda _m: written, body, count=1)
        else:
            body_new = body.rstrip('\n') + '\n\n' + written + '\n'
        save_task(slug, tid, meta, body_new)
        print(f"Snapshot: {slug}/{tid}")

    with_lock(_do)


_NOTE_HEADING_RE = re.compile(r'^(?=#)', re.MULTILINE)


def _escape_note_headings(notes):
    """notes の行頭の `#` を `\\#` にして、見出し (`## ` 節・`### ` 項目) として読まれないようにする (#382 P3-3)。

    `## Verification` の項目は `### <時刻>` で割り `## ` で節を切る読み手 (keep_known_appendices / result_section /
    _verification_recorded) が居る。notes の `## x` / `### y` がそのまま入ると節や項目が割れる。書き込みと再送の照合が
    通る `_verification_entry_tail` の 1 か所で変換する (読み手は変えない)。`\\#` は Markdown ではただの `#` の表示で、
    中身は失われない。`####` 以下への降格にしないのは、どの段も行頭 `#` のままで将来の `^#+` 読み手に割られるため。"""
    return _NOTE_HEADING_RE.sub('\\\\', notes)


def _verification_entry_tail(execution_tag, verdict, notes):
    """## Verification の 1 項目の、時刻の行より後ろ。再送の照合はこの全文一致 (試行・verdict・notes)。"""
    lines = [f"**Verdict:** {verdict}", f"**Execution:** {execution_tag}"]
    if notes:
        lines.append(f"**Notes:** {_escape_note_headings(notes)}")
    return '\n'.join(lines)


def _verification_recorded(body, execution_tag, verdict, notes):
    """この試行 (execution_tag)・この verdict・この notes の検証の記録が card に既にあるか。status や回数は見ない。"""
    marker = '## Verification\n'
    if marker not in body:
        return False
    tail = _verification_entry_tail(execution_tag, verdict, notes)
    for block in body.split(marker, 1)[1].split('\n### ')[1:]:
        _ts, _, rest = block.partition('\n')
        if rest.split('\n## ')[0].strip() == tail:
            return True
    return False


def cmd_verify_result(args):
    """
    Usage: plan.sh verify-result <task_id> <verdict> [--notes "..."] [--mission <slug>]
    verdict: pass | fail | needs_human_review

    Appends a verification entry to the ## Verification section of the task file.
    pass          → status: verified (terminal)
    fail          → rework_count += 1, status: in_progress (or needs_human_review if max_rework exceeded)
    needs_human_review → status: needs_human_review
    """
    opts, positional = parse_opts(args, {'--mission': 'value', '--notes': 'value',
                                         '--notes-file': 'value', '--execution': 'value', '--no-escalate': 'bool'})
    if len(positional) < 2:
        die("verify-result requires <task_id> <verdict>")
    task_id = positional[0]
    verdict = positional[1]
    VALID_VERDICTS = {'pass', 'fail', 'needs_human_review'}
    if verdict not in VALID_VERDICTS:
        die(f"verdict must be one of: {', '.join(sorted(VALID_VERDICTS))}")
    notes = read_body_arg(opts, '--notes-file', opts.get('--notes'), '--notes') or ''
    caller = _execution_caller(opts)

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = []
            for s in state.get('active_missions') or []:
                if os.path.exists(task_path(s, task_id)):
                    matches.append(s)
            if not matches:
                die(f"task '{task_id}' not found in any active mission.")
            if len(matches) > 1:
                slug = resolve_ambiguous_mission('verify-result', task_id, matches)
            else:
                slug = matches[0]

        recover_before(cards=[(slug, task_id)])
        if not os.path.exists(task_path(slug, task_id)):
            die(f"task '{task_id}' not found in mission '{slug}'.")

        meta, body = _load_task_for_report('verify-result', slug, task_id)

        # Build and append verification entry
        timestamp = now_iso()
        execution_tag = meta.get('current_execution_id') or '-'
        verification_entry = f"\n### {timestamp}\n" + _verification_entry_tail(execution_tag, verdict, notes) + '\n'

        if '## Verification' in body:
            body_new = body.rstrip() + '\n' + verification_entry
        else:
            body_new = body.rstrip() + '\n\n## Verification\n' + verification_entry

        # Status transition (遷移・照合・試行の終了は Controller。execution.md §4.2 / §4.3)
        #   pass               → 試行 running → completed (VERIFIED)・task verified (枠は残す。R-2 が後で消す)
        #   fail (< max)       → 試行 running → failed (VERIFICATION_REJECTED)・task pending・worker / started_at を null・枠撤去。
        #                        次の pull が**新しい試行** (attempt + 1) を予約する (今までは同じ Worker が in_progress のまま)
        #   fail (>= max) / needs_human_review → 試行は running のまま・task needs_human_review
        # 同じ ID の同じ verdict の再送 (pass / fail) は成功 (exit 0・何も書かない)。
        # ── 再送の確認は、rework_count を増やす・経路を選ぶより**前**に (t032 / Codex 2 巡目 P2) ──
        # 値を先に状態から計算して経路を選ぶと、同じ verdict の再送が (a) 上限の 1 つ手前: 2 回目に count が上限へ進み
        # 終わった試行を mark_task が拒否する (b) 上限: count と検証の記録が重複する。判定がもう記録されているかを先に確かめる:
        #   - fail: この試行が VERIFICATION_REJECTED で終わっている (Controller の dry_run が IDEMPOTENT)
        #   - needs_human_review の verdict / 上限に達した fail: task が既に needs_human_review で、
        #     (nhr の verdict なら常に・fail なら rework_count が既に上限以上のとき) 同じ判定の再送とみなす
        # どちらも照合 (名乗り) は dry_run が先に行う (違う試行の再送は拒否)。何も書かず exit 0。
        max_rework = meta.get('max_rework') or 3
        try:
            probe = _CONTROLLER.fail_execution(_txn(), slug, task_id, caller, _EXEC.VERIFICATION_REJECTED,
                                               to_status='pending', dry_run=True) if verdict == 'fail' else None
            # pass も同じ確認を先に行う (t034): 下の `complete_execution` の冪等 (`result_exec.idempotent`) は notes を見ずに
            # exit 0 を返すので、notes が違う pass の再送が飲まれていた。needs_human_review の verdict は上限後の追記を
            # 新しい項目として残す運用なので、status が needs_human_review のときだけ同じ probe を使う (t033)。
            if probe is None and (verdict == 'pass' or meta.get('status') == 'needs_human_review'):
                probe = _CONTROLLER.complete_execution(_txn(), slug, task_id, caller, to_status='verified', dry_run=True)
        except _EXEC.ControllerError as e:
            _controller_die('verify-result', e)
        # 「再送」の根拠は status / rework_count からの推測ではなく、**この試行に結び付いた検証の記録** (## Verification の
        # 項目の `**Execution:**` 行・verdict・notes) (t033 / Codex 3 巡目 P2)。同じ試行・同じ verdict・同じ notes の項目が
        # 既にあるときだけ再送。違う verdict / notes は新しい記録として残す。
        recorded = _verification_recorded(body, execution_tag, verdict, notes)
        if probe == _CONTROLLER.IDEMPOTENT:
            # 試行が既にこの verdict で終わっている。notes が違う 2 回目は黙って飲まず conflict (exit 3)
            if not recorded:
                _resend_conflict('verify-result', slug, task_id, ['notes'])     # 追記は Director が update で
            print(f"verify-result: {slug}/{task_id} (verdict={verdict}) — already recorded (idempotent)")
            return
        if verdict != 'pass' and meta.get('status') == 'needs_human_review' and probe is not None and recorded:
            print(f"verify-result: {slug}/{task_id} (verdict={verdict}) — already recorded (idempotent)")
            return
        rework_updates = {}
        if verdict == 'fail':
            rework = (meta.get('rework_count') or 0) + 1
            rework_updates = {'rework_count': rework}
        try:
            if verdict == 'pass':
                result_exec = _CONTROLLER.complete_execution(
                    _txn(), slug, task_id, caller, to_status='verified',
                    meta_updates={'completed_at': now_iso()}, body=body_new)
                new_status = 'verified'
            elif verdict == 'fail' and rework < max_rework:
                result_exec = _CONTROLLER.fail_execution(
                    _txn(), slug, task_id, caller, _EXEC.VERIFICATION_REJECTED, to_status='pending',
                    meta_updates=rework_updates, body=body_new,
                    escalate=not opts.get('--no-escalate'), model_config=_MODEL_CONFIG)
                new_status = 'pending'
            else:      # needs_human_review の verdict、または fail で rework が上限に達した
                if verdict == 'fail':
                    print(
                        f"rework_count ({rework}) >= max_rework ({max_rework}): "
                        f"escalating to needs_human_review"
                    )
                result_exec = _CONTROLLER.mark_task(
                    _txn(), slug, task_id, caller, command='verify-result', to_status='needs_human_review',
                    meta_updates=rework_updates, body=body_new)
                new_status = 'needs_human_review'
        except _EXEC.ControllerError as e:
            _controller_die('verify-result', e)
        if result_exec is not None and result_exec.idempotent:
            print(f"verify-result: {slug}/{task_id} (verdict={verdict}) — already recorded (idempotent)")
            return
        if verdict == 'fail' and new_status == 'pending':
            _retire_caller_slot(slug, task_id)

        # Check mission completion (only on pass→verified)
        if verdict == 'pass':
            tasks = list_tasks(slug)
            if all(m.get('status') in TERMINAL_STATUSES for (m, _) in tasks):
                mission = load_mission(slug)
                mission['status'] = 'done'
                mission['completed_at'] = now_iso()
                save_mission(slug, mission)

        print(f"verify-result: {slug}/{task_id} → {new_status} (verdict={verdict})")
        if verdict == 'fail' and new_status == 'pending':
            _print_model_change(slug, task_id, meta)

    with_lock(_do)


_MODE_ORDER = ['light', 'standard', 'strict']


def upgrade_mode(current, proposed):
    """Return the stricter of two verification modes (light < standard < strict)."""
    ci = _MODE_ORDER.index(current) if current in _MODE_ORDER else 0
    pi = _MODE_ORDER.index(proposed) if proposed in _MODE_ORDER else 0
    return _MODE_ORDER[max(ci, pi)]


def _parse_risk_flags(plan_review_path):
    """plan_review.md の `## Risk Flags` から [(task_id, recommended_mode)] を取り出す (card には触れない)。"""
    content, problem = try_read_queue_file(plan_review_path)
    if problem is not None:
        return []

    # Find ## Risk Flags section
    in_risk_flags = False
    current_task_id = None
    recommended_mode = None
    upgrades: list = []  # list of (task_id, mode)

    for line in content.splitlines():
        if re.match(r'^##\s+Risk\s+Flags', line, re.IGNORECASE):
            in_risk_flags = True
            continue
        if in_risk_flags:
            if re.match(r'^##', line):
                break  # Next section — stop
            m_task = re.match(r'^-\s+task:\s*(\S+)', line)
            if m_task:
                if current_task_id and recommended_mode:
                    upgrades.append((current_task_id, recommended_mode))
                current_task_id = m_task.group(1).strip()
                recommended_mode = None
                continue
            m_mode = re.match(r'\s+recommended_mode:\s*(\S+)', line)
            if m_mode and current_task_id:
                recommended_mode = m_mode.group(1).strip()

    if current_task_id and recommended_mode:
        upgrades.append((current_task_id, recommended_mode))
    return upgrades


def _apply_risk_flag_upgrades(slug, upgrades):
    """verification.mode の引き上げ。**`with_lock()` の中で呼ぶ** (S5 / t020)。

    以前は verdict のロックが外れた後に、ロックの外で card を読み (`load_task`)、別のロックで書いていた
    (`_write_upgrade`)。読んでから書くまでの間に done / verify-result が進めた card を、古い内容で
    巻き戻せた。読みも書きも verdict と同じトランザクションの中に置く。
    """
    _txn()      # ロックの外なら RuntimeError (規約)
    for task_id, proposed_mode in upgrades:
        if not os.path.exists(task_path(slug, task_id)):
            print(f"[risk-flags] task '{task_id}' not found in mission '{slug}' — skipping", file=sys.stderr)
            continue

        meta, body = load_task(slug, task_id)
        verification = meta.get('verification') or {}
        if not isinstance(verification, dict):
            verification = {}
        current_mode = verification.get('mode') or 'standard'
        new_mode = upgrade_mode(current_mode, proposed_mode)
        if new_mode != current_mode:
            verification['mode'] = new_mode
            meta['verification'] = verification

            save_task(slug, task_id, meta, body)
            print(
                f"[risk-flags] task '{task_id}': verification.mode {current_mode} → {new_mode} "
                f"(recommended_mode={proposed_mode})"
            )
        else:
            print(
                f"[risk-flags] task '{task_id}': verification.mode stays {current_mode} "
                f"(already >= recommended {proposed_mode})"
            )


def _append_knowledge_director(task_id, slug, rework_count, max_rework, handoff_path=None):
    """Append a rework-limit record to knowledge/director.md (create with header if absent)."""
    repo_root = os.path.dirname(QUEUE_DIR)
    knowledge_dir = os.path.join(repo_root, 'knowledge')
    os.makedirs(knowledge_dir, exist_ok=True)
    knowledge_path = os.path.join(knowledge_dir, 'director.md')
    header = (
        "# Director Knowledge Base\n\n"
        "Director が過去のミッション実績から学んだパターンを自動追記するファイル。\n"
        "計画精度改善のために参照すること。\n"
    )
    timestamp = now_iso()
    entry = (
        f"\n## {timestamp} — rework 上限到達: {task_id}\n"
        f"- mission: {slug}\n"
        f"- rework_count: {rework_count} / max_rework: {max_rework}\n"
        f"- handoff_path: {handoff_path or 'none'}\n"
    )
    try:
        if not os.path.exists(knowledge_path):
            with open(knowledge_path, 'w') as f:
                f.write(header)
        with open(knowledge_path, 'a') as f:
            f.write(entry)
        print(
            f"[knowledge] appended rework pattern to knowledge/director.md "
            f"(task={task_id}, rework={rework_count}/{max_rework})"
        )
    except OSError as e:
        print(f"WARNING: failed to write knowledge/director.md: {e}", file=sys.stderr)


def _load_lint_module():
    """Load lint_plan.py dynamically (same pattern as cmd_lint)."""
    import importlib.util, pathlib
    repo_root = os.path.dirname(QUEUE_DIR)
    lint_path = pathlib.Path(repo_root) / 'scripts' / 'lint_plan.py'
    spec = importlib.util.spec_from_file_location('lint_plan', lint_path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod, os.path.join(repo_root, 'config')


def _load_verdict_module():
    """Load lib_verdict.py dynamically, lazily, from inside cmd_review only.

    t010 (QA t008 FINDING-1/2/3): plan_review.md の verdict 抽出は
    scripts/lib_verdict.py に一本化した (wait_for_plan_review.sh も同じ
    関数を使う)。F1 (t002, mission 20260912-verdict-ci-launcher):
    以前はここで判定できなかった場合に normalize_plan_review_verdict.py が
    ファイル全体を走査して別表記を救済していたが、その経路が不変条件
    (判定は1点だけを完全一致で読む) を迂回する唯一の抜け道になっていたため
    削除した。別表記の救済は scripts/review-plan.sh の構造化出力経路
    (`claude --json-schema`) に一本化されている。

    重要: これをモジュールのトップレベルで `import` すると、review 以外の
    全サブコマンド (pull/done/needs-director 等) が、lib_verdict.py を
    持たない fixture 経由で plan.sh を実行するテスト (例:
    scripts/test_kai_review.sh は scripts/plan.sh だけをコピーした
    FIXTURE_REPO で `plan.sh needs-director` 等を呼ぶ) まで巻き込んで
    ImportError で壊してしまう。cmd_review の中でだけ、必要になった時点で
    遅延 import する (_load_lint_module と同じ「per-command 動的ロード」の
    考え方)。REPO_ROOT (sys.argv[3]) を使う — QUEUE_DIR ベースの repo_root
    (テストで scratch に差し替え可能、review-plan.sh のスタブ差し替えに使う
    ものと同じ) ではなく、常に「実際に起動された plan.sh 自身」の
    scripts/ ディレクトリから読む。stub 差し替えの対象ではない、判定
    ロジックの本体だからである。
    """
    import importlib.util, pathlib
    verdict_path = pathlib.Path(REPO_ROOT) / 'scripts' / 'lib_verdict.py'
    spec = importlib.util.spec_from_file_location('lib_verdict', verdict_path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def cmd_review(args):
    """
    Usage: plan.sh review <slug>

    1. Runs lint as a pre-step (FAIL → treated as revise, exit 1)
    2. Checks max_review_cycles
    3. Sets mission status to reviewing, increments cycle_count
    4. Invokes scripts/review-plan.sh <slug> (with CREWVIA_PLAN_REVIEW_RUN_ID)
    5. Reads the verdict review-plan.sh bound to plan_review.verdict for this
       run (never re-reads plan_review.md) and updates mission:
       - approve → status: ready
       - revise  → status: drafting, cycle_count++
       - reject  → status: drafting, cycle_count++
    """
    opts, positional = parse_opts(args, {})
    if not positional:
        die("review requires <mission_slug>")
    slug = positional[0]

    # --- Step 1: lint pre-check ---
    print(f"[review] running lint on '{slug}'...", file=sys.stderr)
    try:
        lint_mod, config_dir = _load_lint_module()
        lint_rc = lint_mod.lint_mission(slug, QUEUE_DIR, config_dir, strict=False)
    except Exception as e:
        die(f"lint failed to load: {e}")
    if lint_rc != 0:
        print(
            f"[review] lint FAIL — treating as revise. Fix lint errors before review.",
            file=sys.stderr,
        )
        sys.exit(1)
    print(f"[review] lint OK", file=sys.stderr)

    # --- Step 2: check mission status + cycle limit ---
    def _do_start():
        mission = load_mission(slug)
        cur_status = mission.get('status')
        allowed = ('drafting', 'ready')
        if cur_status not in allowed:
            die(
                f"mission '{slug}' status is '{cur_status}' — "
                f"only {allowed} missions can enter review"
            )
        review = mission.get('review') or {}
        if not isinstance(review, dict):
            review = {}
        cycle_count = review.get('cycle_count') or 0
        max_cycles = mission.get('max_review_cycles') or 3
        if cycle_count >= max_cycles:
            print(
                f"[review] ESCALATION: '{slug}' has reached max_review_cycles ({max_cycles}). "
                f"Director intervention required.",
                file=sys.stderr,
            )
            sys.exit(1)

        review['cycle_count'] = cycle_count + 1
        review['reviewed_at'] = now_iso()
        mission['review'] = review
        mission['status'] = 'reviewing'
        save_mission(slug, mission)
        print(f"[review] mission '{slug}' → reviewing (cycle {cycle_count + 1}/{max_cycles})")

    with_lock(_do_start)

    # --- Step 3: invoke review-plan.sh ---
    import subprocess
    import secrets
    repo_root = os.path.dirname(QUEUE_DIR)
    review_script = os.path.join(repo_root, 'scripts', 'review-plan.sh')
    verdict_file = os.path.join(MISSIONS_DIR, slug, 'plan_review.verdict')

    # t018 (mission 20260912-verdict-ci-launcher, QA t016 Finn E_A3): plan.sh は
    # plan_review.verdict が「今回の review-plan.sh 実行で書かれた」ことを
    # 自分で確認する。t015 時点では review-plan.sh 冒頭の `rm -f` だけが
    # 前 cycle の古い approve を消す唯一の仕組みで、rm も書き込みもせずに
    # exit 0 する review-plan.sh (差し替え・将来の改修ミス) があれば古い
    # approve がそのまま消費されていた。
    #   1. 実行ごとの識別子 (run_id) を作って環境変数で渡し、review-plan.sh は
    #      verdict と一緒に書く。Step 4 で一致しなければ fail-closed。
    #   2. 呼び出し前に自分でも古いファイルを消す (多重防御。消せなくても
    #      1 の照合で弾かれる)。
    review_run_id = secrets.token_hex(16)
    try:
        os.remove(verdict_file)
    except FileNotFoundError:
        pass
    except OSError as e:
        print(
            f"[review] WARNING: could not remove stale {verdict_file} ({e}); "
            f"the run id check still rejects it",
            file=sys.stderr,
        )
    review_env = dict(os.environ)
    review_env['CREWVIA_PLAN_REVIEW_RUN_ID'] = review_run_id

    print(f"[review] invoking review-plan.sh...", file=sys.stderr)
    proc = subprocess.run(['bash', review_script, slug], env=review_env)

    def _rollback_to_drafting(reason, refund_cycle=False):
        """P2: rollback mission from reviewing → drafting on failure.

        refund_cycle=True (t011, QA t009 FINDING-B): Step 2 (_do_start) が
        review-plan.sh 呼び出し前に cycle_count を先食いしているため、判定不能
        (reviewer の書式ミスで verdict が読めなかった) で打ち切った場合は
        その先食いを元に戻す。reviewer の書式ミスで Director が review cycle を
        失うのは筋が悪いため。
        """
        def _do_rollback():
            m = load_mission(slug)
            if m.get('status') == 'reviewing':
                m['status'] = 'drafting'
                if refund_cycle:
                    review = m.get('review') or {}
                    if not isinstance(review, dict):
                        review = {}
                    cc = review.get('cycle_count') or 0
                    if cc > 0:
                        review['cycle_count'] = cc - 1
                    m['review'] = review
                save_mission(slug, m)
                print(f"[review] rollback: mission '{slug}' → drafting ({reason})", file=sys.stderr)
        with_lock(_do_rollback)

    review_output = os.path.join(MISSIONS_DIR, slug, 'plan_review.md')

    if proc.returncode != 0:
        # t002: plan_review.md 自体は書かれているのにフォーマットだけが原因で
        # review-plan.sh がタイムアウトすることがある (別表記の verdict が
        # 構造化出力経路でも判定できなかったケース)。この場合
        # 判定内容自体は活かせる可能性が高く、cycle_count を無駄にもう1回消費
        # させるより Director に手動確認を促す方が安全側。
        if os.path.exists(review_output):
            _rollback_to_drafting(
                "review-plan.sh timed out but plan_review.md exists",
                refund_cycle=True,
            )
            die(
                f"review-plan.sh failed or timed out for mission '{slug}', but "
                f"{review_output} was written — inspect it by hand before re-running "
                f"review. If the verdict itself is legible but just in a non-standard "
                f"format, fix the format manually instead of consuming another review cycle."
            )
        _rollback_to_drafting("review-plan.sh failed")
        die(f"review-plan.sh failed or timed out for mission '{slug}'")

    # --- Step 4: read the verdict review-plan.sh bound to plan_review.verdict ---
    # t015 (mission 20260912-verdict-ci-launcher, Director 設計判断1 — QA t003
    # Finn FAIL-1 実測 / Kai-codex P1 TOCTOU への対応): plan.sh はもう
    # plan_review.md を独立に読み直さない。
    #
    # 旧実装 (t010〜t012) はここで scripts/lib_verdict.py の
    # extract_canonical_verdict() を plan_review.md に対して**独立に**再実行
    # していた。review-plan.sh 側で FINAL_VERDICT が確定してから
    # (mux_kill による) reviewer プロセスの終了までの間に plan_review.md の
    # 1行目が書き換わると、review-plan.sh が検証した値と plan.sh がここで
    # 読む値がずれてしまう — QA t003 (Finn) が「prose=revise で検証 →
    # mux_kill 中に reviewer が1行目を approve に再 Write、structured 出力の
    # 確認なしに approve が消費される」ことを decisive に実測した (T1/T1r)。
    #
    # 修正: review-plan.sh が確定した verdict だけを、review-plan.sh 以外の
    # 誰にも (plan-reviewer セッションにも mux_kill にも) 書き換えられない
    # 専用ファイル queue/missions/<slug>/plan_review.verdict に書かせ、
    # plan.sh はそれだけを消費する。plan_review.md はもう判定には使わない
    # (人間向けの記録としては残る)。
    if not os.path.exists(verdict_file):
        _rollback_to_drafting("no valid verdict (plan_review.verdict not found)", refund_cycle=True)
        die(
            f"No valid verdict found for mission '{slug}' — review-plan.sh did not "
            f"produce {verdict_file}. If {review_output} exists, inspect it by hand "
            f"(review-plan.sh may have refused to confirm a verdict without structured "
            f"output; see its stderr log for the reason)."
        )

    # newline='' (F2/FAIL-2 と同じ理由): 万一ファイルが破損していても改行
    # 変換で誤って読み取らないようにする。
    #
    # t018 (鮮度): 形式は 2 行ちょうど "<verdict>\nrun_id=<Step 3 で渡した識別子>\n"。
    # 識別子が一致しない (前 cycle の残骸・別の実行が書いたもの・識別子を知らない
    # 旧形式の 1 行ファイル) なら、値が正しくても消費せず fail-closed。
    # 読めない / UTF-8 として解釈できない場合も、mission を reviewing のまま
    # 残さないよう rollback してから止める。
    # 種類のガードも通す (t018)。`newline=''` は下の「2 行ちょうど」の検査が
    # 改行変換を前提にしていないため必須なので、ガード側にそのまま渡す。
    verdict_raw, problem = try_read_queue_file(verdict_file, newline='')
    if problem is not None:
        _rollback_to_drafting("plan_review.verdict is unreadable", refund_cycle=True)
        die(f"could not read {verdict_file} ({problem}) — refusing to guess (fail-closed).")
    verdict_lines = verdict_raw.split('\n')
    if (
        len(verdict_lines) != 3
        or verdict_lines[1] != f'run_id={review_run_id}'
        or verdict_lines[2] != ''
    ):
        _rollback_to_drafting(
            "plan_review.verdict was not written by this review run", refund_cycle=True
        )
        die(
            f"plan_review.verdict for mission '{slug}' was not written by this review run "
            f"(expected '<verdict>\\nrun_id={review_run_id}\\n', got {verdict_raw[:200]!r}) "
            f"— refusing a stale or foreign verdict (fail-closed)."
        )
    verdict = verdict_lines[0]

    # 防御的 allowlist チェック (review-plan.sh は既に enum 適合を検証済みの
    # 値しか書かないはずだが、ファイル破損・部分書き込み等に備えて plan.sh
    # 側でも独立に値そのものを検証する — plan_review.md の書式解析はしない、
    # 値の完全一致だけを見る「判定 unit を1つに絞る」原則の延長)。
    verdict_mod = _load_verdict_module()
    if verdict not in verdict_mod.CANONICAL_VERDICTS:
        _rollback_to_drafting("plan_review.verdict has an invalid value", refund_cycle=True)
        die(
            f"plan_review.verdict for mission '{slug}' has an unexpected value "
            f"({verdict_raw!r}) — refusing to guess (fail-closed)."
        )

    # --- Step 5: update mission based on verdict ---
    def _do_verdict():
        mission = load_mission(slug)
        review = mission.get('review') or {}
        if not isinstance(review, dict):
            review = {}
        review['last_verdict'] = verdict
        review['reviewed_at'] = now_iso()
        mission['review'] = review
        if verdict == 'approve':
            mission['status'] = 'ready'
            print(f"[review] verdict: approve → mission '{slug}' is now ready for launch")
        else:
            mission['status'] = 'drafting'
            print(
                f"[review] verdict: {verdict} → mission '{slug}' returned to drafting "
                f"(cycle {review.get('cycle_count', '?')} of {mission.get('max_review_cycles', 3)})"
            )
        save_mission(slug, mission)

        # --- Step 6: apply risk_flags → verification.mode upgrade (verdict と同じトランザクション) ---
        _apply_risk_flag_upgrades(slug, risk_upgrades)

    risk_upgrades = _parse_risk_flags(review_output)
    with_lock(_do_verdict)


def cmd_launch(args):
    """
    Usage: plan.sh launch <slug>

    Transitions mission from status: ready → in_progress, enabling workers to pull tasks.
    Rejects with an error if status is not ready (drafting/reviewing require plan.sh review first).
    """
    opts, positional = parse_opts(args, {})
    if not positional:
        die("launch requires <mission_slug>")
    slug = positional[0]

    def _do():
        mission = load_mission(slug)
        cur_status = mission.get('status')
        if cur_status != 'ready':
            die(
                f"mission '{slug}' status is '{cur_status}' — only 'ready' missions can be launched. "
                f"Run 'plan.sh review {slug}' first to get reviewer approval."
            )
        mission['status'] = 'in_progress'
        save_mission(slug, mission)
        print(f"Launched: '{slug}' is now in_progress — workers can pull tasks")

    with_lock(_do)


def cmd_task_graph(args):
    """Usage: plan.sh task-graph

    herdr-task-graph 用の tasks.json を今すぐ書き出してパスを印字する。
    queue は変更しない。普段は queue を書き換えるサブコマンドが自動で呼ぶので、
    これを使うのは初回のブートストラップと、生成結果を目で見たいときだけ。

    自動経路 (maybe_refresh_task_graph) と **同じ foreign-queue ガードを掛ける**。
    手動だけ素通りさせると、`CREWVIA_QUEUE` を付け替えて走る隔離 QA が 1 回
    叩くだけで、Director が見ているグラフがテスト用の queue の中身に化ける。
    自動経路と違って黙って引き返さず失敗させるのは、こちらは人が「今すぐ
    書き出せ」と言った実行だからで、何も起きないことの方が分かりにくい。
    """
    parse_opts(args, {})
    if not task_graph_enabled():
        print(
            "[plan.sh] CREWVIA_TASK_GRAPH=0 のため生成しません",
            file=sys.stderr,
        )
        return
    if not task_graph_queue_matches_root():
        die(
            f"[plan.sh] task-graph: CREWVIA_QUEUE ({QUEUE_DIR}) が "
            f"{task_graph_repo_root()}/queue ではありません。"
            f"このまま生成すると本体の生成物をこの queue の中身で上書きします。\n"
            f"  hint: この queue のグラフを見たいなら書き先を明示してください "
            f"(CREWVIA_TASK_GRAPH_FILE=<path> plan.sh task-graph)",
            PRECONDITION_UNMET,
        )
    print(refresh_task_graph())


def cmd_board(args):
    """Usage: plan.sh board

    board.html (止まっている所と依存の図) を今すぐ書き出してパスを印字する。tasks.json も同時に作り直す
    (同じ原子的な書き込み・同じ直列化)。queue は変更しない。開き方:
    terminal-browser で file://<パス> (knowledge/task-graph.md)。
    """
    parse_opts(args, {})
    if not task_graph_enabled():
        print("[plan.sh] CREWVIA_TASK_GRAPH=0 のため生成しません", file=sys.stderr)
        return
    if not task_graph_queue_matches_root():
        die(
            f"[plan.sh] board: CREWVIA_QUEUE ({QUEUE_DIR}) が "
            f"{task_graph_repo_root()}/queue ではありません。書き先を明示してください "
            f"(CREWVIA_TASK_GRAPH_FILE=<path> plan.sh board)",
            PRECONDITION_UNMET,
        )
    path = task_board_path(refresh_task_graph(quiet_unmarked=True))
    if _TASK_GRAPH_HANDED_OFF:
        # 自分は書かず保持者に任せた回。保持者が書き終えたかを確かめられないので、
        # 古いかもしれない board.html のパスを成功として返さない。
        unmarked = (
            "。読み直しの要求も置けませんでした (保持者は読み直さず、次の queue 変更まで古いままになりえます)"
            if _TASK_GRAPH_MARK_FAILED else ""
        )
        die(
            "[plan.sh] board: 別の生成が進行中でロックを取れず、board.html を書けませんでした "
            f"({TASK_GRAPH_LOCK_WAIT_SECONDS:g} 秒待機){unmarked}。しばらくして plan.sh board をやり直してください",
            1,
        )
    if _BOARD_WRITE_ERROR is not None:
        # 明示の board は「書けた」ときだけパスを返す (前の board.html のパスを印字しない)
        die(f"[plan.sh] board: board.html を書けませんでした: {_BOARD_WRITE_ERROR}", 1)
    print(path)


def cmd_lint(args):
    opts, positional = parse_opts(args, {'--strict': 'bool', '--mission': 'value'})
    slug = opts.get('--mission') or (positional[0] if positional else None)
    if not slug:
        state = load_state()
        active = state.get('active_missions') or []
        if not active:
            die("lint: no active missions and no --mission specified")
        slug = active[0]
    strict = bool(opts.get('--strict'))
    import importlib.util, pathlib
    repo_root = os.path.dirname(QUEUE_DIR)
    lint_path = pathlib.Path(repo_root) / 'scripts' / 'lint_plan.py'
    spec = importlib.util.spec_from_file_location('lint_plan', lint_path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    config_dir = os.path.join(repo_root, 'config')
    rc = mod.lint_mission(slug, QUEUE_DIR, config_dir, strict=strict)
    sys.exit(rc)


def cmd_archive(args):
    opts, positional = parse_opts(args, {})
    if not positional:
        die("archive requires <slug>")
    slug = positional[0]

    def _do():
        # 退避の対象は active かどうかに関わらず回復・確認の対象 (`--mission` で inactive の mission を reopen して止まった場合)
        recover_before(archive_slugs=load_state().get('active_missions') or [], include_caller=False, intent_missions=[slug])
        _die_if_intent_stuck_before_move(slug, 'archive')   # 止まった reopen を抱えたまま退避すると、回復の経路が消える
        state = load_state()
        src = mission_dir(slug)
        if not os.path.exists(src):
            die(f"mission '{slug}' not found.")
        _durable_makedirs(ARCHIVE_DIR)
        dst = os.path.join(ARCHIVE_DIR, slug)
        # ENOENT 以外 (EACCES で見えない) は「無い」と証明できない — exists() は False に潰すので lstat で (t037)
        dst_state = _txn().path_state('archive', slug)
        if dst_state != 'absent':
            die(f"archive target already exists: {dst}" if dst_state == 'present'
                else f"archive target を確かめられません ({dst_state}): {dst} — 何も動かしていません")
        _move_mission_dir(src, dst, 'archive')

        active = state.get('active_missions') or []
        if slug in active:
            active.remove(slug)
        state['active_missions'] = active
        if state.get('default_mission') == slug:
            state['default_mission'] = active[0] if active else None
        save_state(state)
        _AUDIT_OTHER_ROWS.append((slug, None))      # 監査ログの行は mission を名指す (state.yaml だけだと mission が空)
        print(f"Archived: {slug} → archive/{slug}")

    with_lock(_do)
    ok = taskvia_sync_archive(slug)
    _print_sync_summary(ok)


def _resync_one(slug):
    """Push one local mission + all its tasks to Taskvia (upsert, idempotent)."""
    if not os.path.exists(mission_dir(slug)):
        print(f"[resync] WARNING: mission '{slug}' not found locally, skipping.", file=sys.stderr)
        return

    mission = load_mission(slug)
    title = mission.get('title', slug)
    print(f"[resync] syncing mission: {slug}")

    # Upsert mission (POST; Taskvia returns existing record if slug already registered)
    _taskvia_request('POST', '/api/missions', {'slug': slug, 'title': title})

    tasks = list_tasks(slug)
    for meta, body in tasks:
        task_id = meta.get('id')
        if not task_id:
            continue
        if meta.get('status') == CORRUPT_TASK_STATUS:
            # A [破損] placeholder is purely a local display artifact
            # (list_tasks synthesizes it so one malformed tNNN.md can't take
            # the rest of the mission down — see CORRUPT_TASK_STATUS). It
            # must never leave the machine: syncing it out would overwrite
            # the real card's title/assignee/blocked_by on Taskvia with the
            # placeholder's blanked-out values, destroying information that
            # is still perfectly recoverable by just fixing the local file
            # (t013 P2 fix). Local-only consumers (_print_mission_summary /
            # _print_mission_detail / dashboard-data) are unaffected.
            print(f"[resync] skipping corrupted task {slug}/{task_id} (local display only, not synced)", file=sys.stderr)
            continue

        # Try to create the task; silently ignored if it already exists
        _taskvia_request('POST', f'/api/missions/{slug}/tasks', {
            'id': task_id,
            'title': meta.get('title', ''),
            'skills': meta.get('skills', []),
            'priority': meta.get('priority', 'medium'),
            'blocked_by': meta.get('blocked_by', []),
        })

        # Always PATCH to sync current status / assignee / result / timestamps
        status = meta.get('status', 'pending')
        patch: dict = {'status': status}
        if meta.get('worker'):
            patch['assignee'] = meta['worker']
        if meta.get('started_at'):
            patch['started_at'] = meta['started_at']
        if status == 'done':
            _, result_text = parse_task_body(body)
            if result_text:
                patch['result'] = result_text
            if meta.get('completed_at'):
                patch['completed_at'] = meta['completed_at']

        _taskvia_request('PATCH', f'/api/missions/{slug}/tasks/{task_id}', patch)

    print(f"[resync] done: {slug} ({len(tasks)} task(s) synced)")


def cmd_resync(args):
    """Resync local mission(s) to Taskvia.

    Usage:
      plan.sh resync <slug>    — resync a specific mission
      plan.sh resync --all     — resync all active missions
    """
    opts, positional = parse_opts(args, {'--all': 'bool'})
    if opts.get('--all'):
        state = load_state()
        slugs = state.get('active_missions') or []
        if not slugs:
            print("[resync] No active missions to resync.", file=sys.stderr)
            return
    elif positional:
        slugs = [positional[0]]
    else:
        die("resync requires <slug> or --all")

    for slug in slugs:
        _resync_one(slug)


# ---------------------------------------------------------------------------
# Dashboard data
# ---------------------------------------------------------------------------

def _mission_data(slug, archived=False):
    base = os.path.join(ARCHIVE_DIR, slug) if archived else mission_dir(slug)
    mission_path = os.path.join(base, 'mission.yaml')
    text, problem = try_read_queue_file(mission_path)
    if problem is not None:
        # JSON 出力。1 つ読めなくても残りの mission は出す (表示系と同じ向き)。
        mission = {}
    else:
        try:
            mission = parse_yaml(text, source=mission_path)
        except ValueError:
            mission = {}

    tasks_list = list_tasks(slug, base_dir=os.path.join(base, 'tasks'))
    done = sum(1 for (m, _) in tasks_list if m.get('status') == 'done')

    task_data = []
    for meta, body in tasks_list:
        description, _ = parse_task_body(body)
        task_data.append({
            'id': meta.get('id', '?'),
            'title': meta.get('title', '?'),
            'status': meta.get('status', 'pending'),
            'skills': meta.get('skills') or [],
            'worker': meta.get('worker'),
            'priority': meta.get('priority', 'medium'),
            'blocked_by': meta.get('blocked_by') or [],
            'description': description,
        })

    return {
        'slug': slug,
        'title': mission.get('title', '(unnamed)'),
        'status': mission.get('status', 'unknown'),
        'done': done,
        'total': len(tasks_list),
        'archived': archived,
        'tasks': task_data,
    }


def cmd_dashboard_data(args):
    """Output JSON with missions and tasks for the dashboard TUI.

    Usage: plan.sh dashboard-data [--all]
    """
    opts, _ = parse_opts(args, {'--all': 'bool'})
    state = load_state()

    missions = [
        _mission_data(slug)
        for slug in (state.get('active_missions') or [])
        if os.path.exists(mission_dir(slug))
    ]

    archived = []
    if opts.get('--all') and os.path.exists(ARCHIVE_DIR):
        for entry in sorted(os.listdir(ARCHIVE_DIR)):
            full = os.path.join(ARCHIVE_DIR, entry)
            if os.path.isdir(full) and os.path.exists(os.path.join(full, 'mission.yaml')):
                archived.append(_mission_data(entry, archived=True))

    print(json.dumps({'missions': missions, 'archived': archived}, ensure_ascii=False, indent=2))


def _set_aside_stale_handoff(handoff_path):
    """`update --reset` で古い handoff ファイルを同じパスから退避する (削除はしない)。

    handoff は `registry/handoffs/<agent>/<mission>/<task>_HANDOFF.md` (旧: `<agent>/<task>_HANDOFF.md`) の固定パスに書かれるので、
    差し戻した task を同名 Worker がやり直すと、前回のファイルがそのまま残って
    再提出できる。`<path>.stale-<UTC>` に改名して、情報は残しつつ「今回の handoff」
    とは別物にする。card の handoff_path は Worker が書いた値なので、
    **registry/handoffs の下にあるものしか動かさない** (任意のパスを改名しない)。
    退避に失敗しても reset は止めない (人間が card を見て打つコマンドなので、
    警告して手で片付けてもらう)。
    """
    # registry の場所は `registry_dir()` (queue の隣)。位置 (REPO_ROOT) や CREWVIA_REPO_ROOT の
    # registry を見ると、queue だけを付け替えた隔離実行が別の registry の handoff を改名する。
    repo_root = os.path.dirname(registry_dir())
    root = os.path.join(registry_dir(), 'handoffs')
    try:
        real_root = os.path.realpath(root)
        # 相対パスは dispatcher.sh と同じ基準 (registry の親 = repo root) で解く。cwd 基準だと
        # dispatcher が読むのと別のファイルを退避してしまい、古い handoff がそのまま残る。
        # (`plan.sh fail` は相対パスを受け付けないので、ここに来るのは古い card / 手書きの値)
        real = os.path.realpath(os.path.join(repo_root, handoff_path))
        if os.path.commonpath([real_root, real]) != real_root:
            print(f"[plan.sh] handoff は {root} の外にあるため動かしません: {handoff_path}",
                  file=sys.stderr)
            return
        if not os.path.isfile(real):
            return
        stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
        target = _reserve_unique_path(f"{real}.stale-{stamp}")
        os.replace(real, target)    # 置換されるのは、自分が O_EXCL で確保した空ファイルだけ
        print(f"[plan.sh] 古い handoff を退避しました: {target}")
    except (OSError, ValueError) as e:
        print(f"[plan.sh warn] 古い handoff を退避できませんでした ({handoff_path}): {e}"
              " — 手で片付けてください (同じパスの再提出を防ぐため)", file=sys.stderr)


def _reserve_unique_path(base):
    """`base` (衝突したら `base-1`, `base-2`, ...) を O_EXCL で作り、その名前を返す。

    `os.rename` / `os.replace` は既存の宛先を **黙って置換する**。秒精度のタイムスタンプ
    だけを名前にすると、同じ秒の 2 回目の退避が 1 回目の証拠を消す。「存在しなければ改名」は
    check-then-act で同じ穴が残るので、名前の確保そのものを原子的な O_EXCL にする。
    """
    for n in range(1000):
        candidate = base if n == 0 else f"{base}-{n}"
        try:
            fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            continue
        os.close(fd)
        return candidate
    raise OSError(f"退避先の名前を確保できませんでした: {base}")


# ---------------------------------------------------------------------------
# cmd_update — safe in-place task frontmatter editor
# ---------------------------------------------------------------------------


def _update_close_execution(opts, task_id):
    """`plan.sh update <id> --close-execution [--mission <slug>]` — Director 用の「閉じる手段」(execution.md §14.1 の決定 2)。

    done / fail / needs-director が試行を閉じない E2 の間にできた card (task は終わっているのに試行が running のまま残った。
    `store-check` の `reported:execution_active_on_finished_task`) と、Controller の外で card が手放された後に残った試行
    (DETACHED の active) を、**task に触れずに** `failed` / `ABANDONED_OUTSIDE_CONTROLLER` で閉じる (card → record の順。
    status / worker / started_at / 枠は 1 バイトも変えない)。閉じるものが無ければ exit 2 (`INVALID_TRANSITION`・何も書かない)。
    他の更新オプションとは併用できない (使い方の誤り。何も書かない)。ACTIVE な試行 (今の持ち主がいる) は閉じない。
    """
    others = [k for k in opts if k not in ('--mission', '--close-execution')]
    if others:
        _usage_exit(f"--close-execution は他の更新オプションと併用できません ({', '.join(sorted(others))})")
    if not re.fullmatch(r't\d+', task_id):
        die(f"invalid task_id '{task_id}': expected format tNNN (e.g. t001, t012)")

    def _do():
        state = load_state()
        slug = _resolve_task_mission('update', task_id, state, opts.get('--mission'))
        recover_before(cards=[(slug, task_id)])
        try:
            closed = _CONTROLLER.abandon_detached_execution(_txn(), slug, task_id)
        except _EXEC.ControllerError as e:
            _controller_die('update', e)
        print(f"Closed execution {closed.execution_id} of {slug}/{task_id}"
              f" (status={closed.status}, end_code={closed.end_code}); task は変更していません")

    with_lock(_do)


_MO_UNSET = object()      # `update --model-override` が渡されなかった印 (None = none = 消す と区別)


def cmd_update(args):
    """Update specific frontmatter fields of an existing task.

    Usage:
      plan.sh update <task_id> [--mission <slug>]
                               [--skills <csv>]
                               [--blocked-by <csv>]
                               [--priority high|medium|low]
                               [--worker <name>]
                               [--status <status>]
                               [--description <text>]
                               [--reset] [--blocked-reason "<理由>"]
                               [--idle-timeout <s>] [--max-timeout <s>]

    --blocked-reason: blocked の理由を card の `blocked_reason` に書く (CI 待ちの P3 12)。
    `--status blocked --blocked-reason "..."` の形が基本 (lint は blocked に理由を要求する)。
    検証は何かを書く前: 空・空白だけ・制御文字 (改行を含む)・501 字以上は拒否 (reopen / retry の理由と同じ
    `check_reason`。exit 2・何も書かない)。**更新後の status が blocked でない card への指定も拒否**
    (理由だけが残ると lint / task-graph / status が「止まっている」と誤読する)。既に blocked の card には
    単独で渡せる (理由の書き換え)。blocked でなくなる更新 (`--status pending` 等・`--reset`) は blocked_reason を消す。
    `--status blocked` に理由が無い (指定も既存も無い) と stderr に警告 (lint が FAIL にするので案内)。
    `add` には足さない: 作った瞬間に止めたい task は無く (止めるのは動いている mission の途中)、drafting では card を手書きできる。

    --idle-timeout / --max-timeout: 既存 card の timeout.idle / timeout.max を書き換える
    (t002 / 20261102-review-ci-timeout)。既存の timeout dict の片方だけを持つ値はもう片方を
    保つ (マージ)。壊れた値 (flow 形式の文字列等) を持つ card に対しても、指定した方は
    正しい block 形式で書き直される。これが無かった頃は frontmatter 直編集が唯一の手段で、
    `timeout: {max: 7200}` のような flow 形式を書くと `lib_task_cards.parse_yaml` が丸ごと
    1 本の文字列として読み、watchdog.py の `timeout.get("max")` が `AttributeError` になる
    罠があった。

    **既に watchdog が監視中 (in_progress) の task には効かない**: `WorkerMonitor.__init__`
    (scripts/watchdog.py) は `max_threshold` / `idle_threshold` を監視開始時に 1 回だけ
    card から読んで束縛し、以降の cycle では pr_number の照合 (`refresh_card_pr_number`)
    しか card を読み直さない。この update は card の `timeout:` を書き換えるので、Worker が
    `pending` に戻り再度 pull されて監視が新しく始まったとき (= 新しい `WorkerMonitor` が
    作られたとき) から効く。今まさに動いている Worker の上限をその場で引き上げたいときは
    効果が無い (`--reset` で status を pending に戻すと監視が作り直されるが、Worker 自身も
    作業を中断して再 pull することになる)。

    --reset sets: status=pending, worker=null, started_at=null, completed_at=null
    --reset と、status を動かす更新 (failed からの --status 等) は前回の FAIL の証拠
    (handoff_path / fail_head / fail_head_waiver) を card から消し、古い handoff ファイルを
    退避する (t028。knowledge/fail-evidence.md)。
    Body (Description / Result sections) is never modified by this command.

    前提の指定 (--expect-status / --expect-worker / --expect-started-at) は
    ここには無い。デーモンが自動で走らせる後始末は `plan.sh retire` 1 本に
    集約してあり、判定はその内側 — card の書き換えと同じロックの中 — で行う
    (t024)。`update` に同じ前提指定を並べて置くと、「どれを渡すか / 渡さないか」
    の判断が呼び出し側ごとに分かれ、1 つ緩めた場所から同じ型の事故が再発する。
    3 巡のレビューで出た P1 9 件はすべてその形だった。

    `update --reset` は**人間の手作業**用として残してある (Director が幽霊
    task を片付ける経路)。ガードが無いのは弱さではなく、人間が card を見て
    判断したうえで打つコマンドだからである。デーモンからは呼ばないこと。
    """
    opts, positional = parse_opts(args, {
        '--mission': 'value',
        '--skills': 'value',
        '--blocked-by': 'value',
        '--priority': 'value',
        '--worker': 'value',
        '--status': 'value',
        '--description': 'value',
        '--reset': 'bool',
        '--pr-number': 'value',
        '--pr-repo': 'value',
        '--deliverable': 'value',
        '--close-execution': 'bool',
        '--idle-timeout': 'value',
        '--max-timeout': 'value',
        '--blocked-reason': 'value',
        '--model-override': 'value',
    })

    if not positional:
        die("update requires a task_id (e.g. t005)")
    task_id = positional[0]
    if opts.get('--close-execution'):
        _update_close_execution(opts, task_id)
        return
    deliverable = _parse_deliverable_opt(opts)
    # 段上げの印 (card の model_override。PR-2)。別名 (haiku / sonnet / opus) か none (消す) だけ。何かを書く前に検査する
    # (exit 2・何も書かない)。Director の手で使う。`add` は受け付けない (最初から上げたいなら skills か env で。設計 §4.4)。
    model_override_update = _MO_UNSET
    if '--model-override' in opts:
        raw_mo = opts['--model-override']
        if raw_mo == 'none':
            model_override_update = None
        elif _MODEL.is_alias(raw_mo):
            model_override_update = raw_mo
        else:
            _usage_exit(f"--model-override は {'|'.join(_MODEL.ESCALATION_LADDER)}|none のどれかです (指定: {raw_mo!r})。何も書いていません")

    # Validate task_id format
    if not re.fullmatch(r't\d+', task_id):
        die(f"invalid task_id '{task_id}': expected format tNNN (e.g. t001, t012)")

    # Validate priority if given
    priority = opts.get('--priority')
    if priority and priority not in PRIORITY_ORDER:
        die(f"invalid priority '{priority}'. Use high|medium|low.")

    # Validate status if given
    status = opts.get('--status')
    valid_statuses = TASK_STATUSES
    if status and status not in valid_statuses:
        die(f"invalid status '{status}'. Valid statuses: {', '.join(sorted(valid_statuses))}")

    # Validate --idle-timeout / --max-timeout if given (add と同じ検証。t002)
    idle_timeout_opt = opts.get('--idle-timeout')
    if idle_timeout_opt:
        try:
            if int(idle_timeout_opt) <= 0:
                die("--idle-timeout must be a positive integer number of seconds")
        except ValueError:
            die("--idle-timeout must be an integer number of seconds")
    max_timeout_opt = opts.get('--max-timeout')
    if max_timeout_opt:
        try:
            if int(max_timeout_opt) <= 0:
                die("--max-timeout must be a positive integer number of seconds")
        except ValueError:
            die("--max-timeout must be an integer number of seconds")

    # --blocked-reason の値の検査はロックの前 (拒否は何も書かない。UsageExit は task-graph も再生成しない)
    blocked_reason_opt = None
    if '--blocked-reason' in opts:
        try:
            blocked_reason_opt = _CONTROLLER.check_reason(opts['--blocked-reason'], '--blocked-reason')
        except _EXEC.ControllerError as e:
            _usage_exit(e.message)

    # Holder for reset worker info (populated inside _do, used after with_lock)
    # [0] = old worker name, [1] = slug (for assignment content verification)
    reset_worker_holder = [None, None]
    stale_handoff_holder = [None]  # 証拠を消した card の handoff_path (ファイル退避用)
    # --reset を Controller に任せたとき: [枠の判定 (Controller が撤去する前に取った)]。None = 従来の直接書き込み
    reset_slot_holder = [None]

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            # --mission 省略: 従来は default_mission に黙って当てていた。task id が複数の
            # active mission に在ると、Director / Worker が意図しない mission の同じ tNNN を
            # 書き換える。複数に当たるときは done / fail と同じ規則で決める (曖昧なら拒否)。
            matches = [s for s in (state.get('active_missions') or [])
                       if os.path.exists(task_path(s, task_id))]
            if len(matches) > 1:
                slug = resolve_ambiguous_mission('update', task_id, matches)
            else:
                slug = state.get('default_mission')
        if not slug:
            die("no active mission. Pass --mission <slug> or set a default mission.")
        if not os.path.exists(mission_dir(slug)):
            die(f"mission '{slug}' not found.")

        # 回復は読み直しより前 (reset の途中で落ちた状態は、旧所有者の枠を逆引きでしか見つけられない)
        recover_before(cards=[(slug, task_id)])
        _refuse_write_while_intent_pending(slug, 'update', task_id)    # 全部の形 (t067)。以降の検証・書き込みより前
        meta, body = load_task(slug, task_id)
        old_status = meta.get('status')

        changed = []

        # ── 検証はすべて、何かを書く (--reset の Controller 呼び出し) より前に済ませる (t035 / PR #274 Codex P1)。
        # Controller は即座に書く (巻き戻さない) ので、後ろで die すると、拒否されたコマンドが生きている Worker の枠を
        # 奪い試行を閉じてしまう。ここから下で die してよい option は無い。
        new_blocked = None
        if opts.get('--blocked-by') is not None:
            raw = opts['--blocked-by'].strip()
            new_blocked = [s.strip() for s in raw.split(',') if s.strip()] if raw else []
            _reject_dependency_cycle(slug, task_id, new_blocked)
        if opts.get('--skills') is not None or deliverable is not None:
            # skills か deliverable を動かすときだけ、動かした後の組み合わせで作れるかを確かめる
            # (card の書き込み・--reset の Controller 呼び出しより前)
            eff_skills = ([s.strip() for s in opts['--skills'].split(',') if s.strip()]
                          if opts.get('--skills') is not None else meta.get('skills'))
            eff_deliverable = deliverable if deliverable is not None else meta.get('deliverable')
            _reject_unproducible_deliverable(eff_skills if isinstance(eff_skills, list) else [],
                                             eff_deliverable)
        if model_override_update is not _MO_UNSET and model_override_update is not None:
            # codex-review は kai-review.sh が走らせ、束ねも override も使わない (設計: codex-review には欄を書かない)。
            # 書くと pull がモデル判定で止まる。none (消す) は通す。--reset の Controller 呼び出しより前 (拒否は何も書かない)・
            # --skills で変わった後の skills で見る
            _mo_skills = ([s.strip() for s in opts['--skills'].split(',') if s.strip()]
                          if opts.get('--skills') is not None else meta.get('skills'))
            if 'codex-review' in set(_mo_skills if isinstance(_mo_skills, list) else []):
                _usage_exit(f"{task_id} は skills に codex-review を含むので --model-override は付けられません。何も書いていません")
        pr_number_update = _UNSET = object()
        if opts.get('--pr-number') is not None:
            raw_pr = opts['--pr-number'].strip()
            if raw_pr.lower() in ('null', 'none', ''):
                pr_number_update = None
            else:
                try:
                    pr_number_update = int(raw_pr)
                except ValueError:
                    die("--pr-number must be a positive integer (or 'null' to clear)")
                if pr_number_update <= 0:
                    die("--pr-number must be a positive integer (or 'null' to clear)")

        pr_repo_update = _parse_pr_repo_opt(opts, allow_clear=True)

        # 更新後の status (--reset は pending、次に --status が上書き)。blocked でない card に理由だけ付けない
        final_status_plan = status if status else ('pending' if opts.get('--reset') else old_status)
        if blocked_reason_opt is not None and final_status_plan != 'blocked':
            _usage_exit(f"--blocked-reason は status が blocked になる更新にだけ付けられます"
                        f" (更新後の status: {final_status_plan})。"
                        f" `plan.sh update {task_id} --status blocked --blocked-reason \"...\"` の形で")

        reset_by_controller = False
        if opts.get('--reset'):
            # Capture old worker BEFORE nulling it (needed to clean up assignment file)
            reset_worker_holder[0] = meta.get('worker')
            reset_worker_holder[1] = slug
            problem = _EXEC.fields_problem(meta)
            if problem:
                # 試行の欄が壊れた card: Controller は STATE_INVALID で止まるが、`--reset` は Director が壊れた card を
                # 片付ける出口なので塞がない (新しい lib が今のコードより厳しくならない。COMPAT-01)。試行は閉じずに
                # task だけ戻し、欄は残す (次の reserve / store-check が壊れた欄を報告する)。
                print(f"[plan.sh warn] {slug}/{task_id}: 試行の欄が壊れています ({problem}) —"
                      f" 試行は閉じず、task だけ pending に戻します", file=sys.stderr)
                meta['status'] = 'pending'
                meta['worker'] = None
                meta['started_at'] = None
                meta['completed_at'] = None
            else:
                # 試行 (Execution) の解放・失敗は Controller の 1 回の呼び出し (card → record → 枠。execution.md §4.2):
                # reserved → released / running → failed (RESET_BY_DIRECTOR)、DETACHED で active なら
                # ABANDONED_OUTSIDE_CONTROLLER。試行のない card は task の遷移だけ。
                old_worker = meta.get('worker')
                if isinstance(old_worker, str) and old_worker:
                    reset_slot_holder[0] = classify_assignment(old_worker, slug, task_id, None)
                try:
                    _CONTROLLER.reset_task(_txn(), slug, task_id, _CONTROLLER.NO_CALLER,
                                           meta_updates={'completed_at': None})
                except _EXEC.ControllerError as e:
                    _controller_die('update', e)
                reset_by_controller = True
                meta, body = load_task(slug, task_id)       # Controller が書いた card から続ける (古い meta で書き戻さない)
            changed.append('reset(status=pending,worker=null,started_at=null,completed_at=null)')

        if opts.get('--skills') is not None:
            new_skills = [s.strip() for s in opts['--skills'].split(',') if s.strip()]
            meta['skills'] = new_skills
            changed.append(f"skills={new_skills}")

        if new_blocked is not None:
            meta['blocked_by'] = new_blocked
            changed.append(f"blocked_by={new_blocked}")
            # 外れた依存の解除が残ると、同じ id を後で付け直したときに
            # 「解除した覚えのない依存」が最初から解除済みになる。
            # 形の違う released_deps (読み取りが隔離する card) は、ここで捨てる。
            # 反復すると `TypeError` / mapping のキーを解除と読む — この直後に
            # blocked_by を組み直す操作なので、捨てても解除が増える方向には働かない。
            old_released = meta.get('released_deps')
            if _TASK_CARDS.released_deps_problem(old_released):
                old_released = []
            kept = [d for d in (old_released or []) if d in new_blocked]
            if kept:
                meta['released_deps'] = kept
            elif 'released_deps' in meta:
                del meta['released_deps']

        if priority:
            meta['priority'] = priority
            changed.append(f"priority={priority}")

        if opts.get('--worker') is not None:
            worker_val = opts['--worker']
            meta['worker'] = None if worker_val.lower() in ('null', 'none', '') else worker_val
            changed.append(f"worker={'null' if meta['worker'] is None else meta['worker']}")

        if status:
            meta['status'] = status
            changed.append(f"status={status}")

        # blocked_reason: 理由の書き込み / blocked でなくなったら消す (propagate_pr_number の unblock と同じ規則)
        if blocked_reason_opt is not None:
            meta['blocked_reason'] = blocked_reason_opt
            changed.append(f"blocked_reason={blocked_reason_opt}")
        elif meta.get('status') != 'blocked' and 'blocked_reason' in meta:
            del meta['blocked_reason']
            changed.append('blocked_reason=cleared')
        elif meta.get('status') == 'blocked' and not (
                isinstance(meta.get('blocked_reason'), str) and meta['blocked_reason'].strip()):
            print(f"[plan.sh warn] {slug}/{task_id}: status blocked に blocked_reason が無い — lint が FAIL にします。"
                  f" `plan.sh update {task_id} --mission {slug} --blocked-reason \"...\"` で理由を足してください",
                  file=sys.stderr)

        # 前回の FAIL の証拠 (handoff / head) を持ち越さない。古い handoff が同じ固定パスに
        # 残ると、やり直しの FAIL としてそのまま再提出できてしまう (backlog #8 の誘因)。
        # **--reset だけでなく status を動かす経路すべて** (t028): `--status in_progress` /
        # `--status pending` で開き直しても card に証拠が残ると、次の `fail` が handoff を
        # 渡さないとき古い値が failed の card に載り、dispatcher が読んで通知していた。
        # 証拠が生き残るのは「failed のまま failed」(同じ FAIL の再記録) だけ — 逆に
        # 「failed 以外 → failed」は FAIL の報告 (`plan.sh fail`) を経ていないので、card に
        # 載っている証拠は今回の FAIL のものではない。status を触らない更新 (priority 等) は
        # 証拠に関与しない。ファイルの退避は card の保存後に行う (退避であって削除ではない)。
        keeps_evidence = not opts.get('--reset') and (
            not status or (status == 'failed' and old_status == 'failed'))
        if not keeps_evidence:
            stale_handoff_holder[0] = meta.get('handoff_path')
            for stale_key in ('handoff_path', 'fail_head', 'fail_head_waiver'):
                if stale_key in meta:
                    del meta[stale_key]
                    changed.append(f'{stale_key}=cleared')

        if opts.get('--description') is not None:
            # Replace Description section while preserving Result section
            _, result_text = parse_task_body(body)
            body = build_task_body(opts['--description'], result_text)
            changed.append('description=<updated>')

        if pr_number_update is not _UNSET:
            if pr_number_update is None:
                if 'pr_number' in meta:
                    del meta['pr_number']
                changed.append('pr_number=null')
            else:
                meta['pr_number'] = pr_number_update
                changed.append(f"pr_number={pr_number_update}")

        if pr_repo_update is not None:
            if pr_repo_update == '':
                meta.pop('pr_repo', None)
                changed.append('pr_repo=null')
            else:
                meta['pr_repo'] = pr_repo_update
                changed.append(f"pr_repo={pr_repo_update}")

        if deliverable is not None:
            meta['deliverable'] = deliverable
            changed.append(f"deliverable={deliverable}")

        if model_override_update is not _MO_UNSET:
            if model_override_update is None:
                # none: 印と、段上げの通知の数・fingerprint (PR-3 が書く欄。PR-2 では書き手が無いが、消す口はここ 1 つ) を一緒に消す
                for k in ('model_override', 'model_at_cap_count', 'model_at_cap_execution'):
                    meta.pop(k, None)
                changed.append('model_override=none')
            else:
                meta['model_override'] = model_override_update
                changed.append(f"model_override={model_override_update}")

        if idle_timeout_opt or max_timeout_opt:
            # 既存の timeout dict とマージする (--max-timeout だけ渡したら idle は保つ)。
            # 既存値が壊れている (flow 形式が str として読まれた等) ときは dict でないので
            # 捨てて新しく作る — これが plan.sh update で壊れた timeout を直す唯一の経路 (t002)。
            existing_timeout = meta.get('timeout')
            new_timeout = dict(existing_timeout) if isinstance(existing_timeout, dict) else {}
            if idle_timeout_opt:
                new_timeout['idle'] = int(idle_timeout_opt)
                changed.append(f"timeout.idle={new_timeout['idle']}")
            if max_timeout_opt:
                new_timeout['max'] = int(max_timeout_opt)
                changed.append(f"timeout.max={new_timeout['max']}")
            meta['timeout'] = new_timeout

        if not changed:
            print(f"update {slug}/{task_id}: nothing to do (no fields specified)", file=sys.stderr)
            return

        # --reset だけなら Controller が書き終えている (同じ内容をもう一度書かない = 監査の行も 1 本)
        if not (reset_by_controller and len(changed) == 1):
            save_task(slug, task_id, meta, body)
        print(f"Updated: {slug}/{task_id} — {', '.join(changed)}")

        # task を未完了に戻す経路 (--status pending|in_progress / --reset) では、done の mission も戻す。
        # 判定は入力の option でなく**書いた後の task の確定 status**で: `--reset --status done` は
        # reset の pending を明示の status が上書きし、task は終端のまま。それで mission を戻すと
        # 全 task が終端なのに in_progress が残る (Codex 1 巡目 P2)。
        # (status の集合リテラルは lib_task_status の外に書かない: tests/test_task_status_single_definition.py)
        final_status = meta.get('status')
        if ((opts.get('--reset') or status is not None)
                and (final_status == 'pending' or final_status == 'in_progress')):
            _reactivate_done_mission(slug, via=f'update {task_id}')

        # Dispatcher Rule 5 の誤報を防ぐため、差し戻した Worker の assignment も
        # 撤去する。以前はこれを with_lock() の *外* で行っていたため、ロックを
        # 離してから削除するまでの間に同名 Worker が pending になった card を
        # pull すると、後任の assignment が「内容が一致する」という理由だけで
        # 消えていた (Codex P1)。card の書き換えと同じトランザクションに入れた
        # ことで、その隙間そのものが無くなっている。
        if stale_handoff_holder[0]:
            _set_aside_stale_handoff(stale_handoff_holder[0])

        old_worker = reset_worker_holder[0]
        reset_slug = reset_worker_holder[1]
        if opts.get('--reset') and old_worker and reset_slug:
            # Controller が撤去済みなら、撤去前に取った判定で同じ報告を出す (従来の出力を変えない)
            verdict = (reset_slot_holder[0] if reset_by_controller
                       else retire_assignment(old_worker, reset_slug, task_id, None))
            if verdict == ASSIGN_MINE:
                print(f"[plan.sh] Removed stale assignment: {old_worker} → {reset_slug}:{task_id}")
            elif verdict != ASSIGN_ABSENT:
                print(
                    f"[plan.sh warn] {describe_assignment_verdict(old_worker, verdict)}"
                    f" — 削除しませんでした ({old_worker} は別の作業に就いている可能性があります)",
                    file=sys.stderr,
                )

    with_lock(_do)


_MODEL_CONFIG = os.path.join(REPO_ROOT, 'config', 'crewvia.yaml')


def _cause_exit(message):
    """差し戻しの種類・段上げの上書きの誤り: exit 3・何も書かない (既定に黙って倒さない)。task-graph も再生成しない。"""
    print(f"plan.sh {SUBCOMMAND}: {message}", file=sys.stderr)
    print(_usage_text(), file=sys.stderr)
    raise UsageExit(3)


def _escalation_flags(opts, command, cause=None):
    """`--escalate-model` / `--no-escalate` の検査 (ロックの前)。同時指定・cause との食い違いは exit 3。戻り値: `(escalate_model, no_escalate)`。"""
    esc, no = bool(opts.get('--escalate-model')), bool(opts.get('--no-escalate'))
    if esc and no:
        _cause_exit('--escalate-model と --no-escalate は同時に指定できません。何も書いていません')
    if cause == 'mechanical' and esc:
        _cause_exit('--cause mechanical と --escalate-model は食い違います (機械的な直しは上げない。上げるなら --cause quality)。何も書いていません')
    if cause == 'quality' and no:
        _cause_exit('--cause quality と --no-escalate は食い違います (上げないなら --cause mechanical)。何も書いていません')
    return esc, no


def _print_model_escalation(plan, out=None):
    """差し戻しの出力の 1 行 (設計 §4.7)。plan は Controller の決定 (v1 の intent の完了は None = 何も出さない)。"""
    if plan is None:
        return
    out = out or sys.stdout
    code = plan['code']
    if code == 'escalated':
        print(f"  モデル: {plan['model_from']} → {plan['escalate_to']}（段上げ）。{plan['escalate_to']} で走らせるには、"
              f"dispatcher の no_worker 通知の起動コマンド (CREWVIA_BIND_TASK 付き) で Worker を起動してください", file=out)
    elif code == 'at_cap':
        extra = '。2 回目なので次に dispatcher が Director に通知します' if plan['at_cap_count'] == 2 else ''
        print(f"  モデル: {plan['escalate_to']} のまま（上限）。{plan['at_cap_count']} 回目の opus での差し戻し{extra}", file=out)
    else:
        print(f"  段上げしない（理由: {code}）", file=out)


def _print_model_change(slug, task_id, before):
    """retry / verify-result fail の出力: 書く前の card (`before`) と今の card の `model_override` / `model_at_cap_count` を比べて 1 行。
    決定そのもの (Controller) ではなく card に実際に書かれた結果を見せる (上げなかったときは何も出さない)。"""
    try:
        after, _b = load_task(slug, task_id)
    except SystemExit:
        return
    old, new = before.get('model_override'), after.get('model_override')
    if new != old and _MODEL.is_alias(new):
        print(f"  モデル: {old if _MODEL.is_alias(old) else '既定'} → {new}（段上げ）")
    elif after.get('model_at_cap_count') != before.get('model_at_cap_count') and _MODEL.is_alias(new):
        count = after.get('model_at_cap_count')
        extra = '。2 回目なので次に dispatcher が Director に通知します' if count == 2 else ''
        print(f"  モデル: {new} のまま（上限）。{count} 回目の opus での差し戻し{extra}")


def cmd_retry(args):
    """plan.sh retry <task_id> --reason "<理由>" [--mission <slug>] [--over-cap "<理由>"]

    終わった試行の task を理由つきで pending に戻す (vNext 02 PR-E。設計 `knowledge/vnext-02-attempt-reopen-checkpoint.md` §3.3)。
    遷移元は failed / needs_director / needs_human_review / verification_failed (`lib_task_status.ACCEPTS_FROM['retry']`)。
    実体は Controller の `reopen_task(kind='retry')`: 台帳 (`history/tNNN/`) に retry を 1 ファイル足してから card を書く。
    拒否 (試行が active・遷移元でない・総試行数の上限) は exit 3・何も書かない。`update --reset` は残してある (理由が要らない差し戻し)。
    """
    opts, positional = parse_opts(args, {'--mission': 'value', '--reason': 'value', '--over-cap': 'value',
                                         '--escalate-model': 'bool', '--no-escalate': 'bool'})
    task_id = positional[0]
    if not re.fullmatch(r't\d+', task_id):
        _usage_exit(f"invalid task_id '{task_id}': expected format tNNN (e.g. t001, t012)")
    if '--reason' not in opts:
        _usage_exit('--reason "<理由>" が必要です (理由は台帳に残ります)')
    escalate_model, no_escalate = _escalation_flags(opts, 'retry')
    # 検証はロックの前 (拒否は何も書かない。UsageExit は task-graph も再生成しない)
    try:
        reason = _CONTROLLER.check_reason(opts['--reason'], '--reason')
        over_cap = _CONTROLLER.check_reason(opts['--over-cap'], '--over-cap') if '--over-cap' in opts else None
    except _EXEC.ControllerError as e:
        _usage_exit(e.message)

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = [s for s in (state.get('active_missions') or []) if os.path.exists(task_path(s, task_id))]
            if not matches:
                die(f"task '{task_id}' not found in any active mission. Pass --mission <slug>.")
            slug = resolve_ambiguous_mission('retry', task_id, matches) if len(matches) > 1 else matches[0]
        if not os.path.exists(mission_dir(slug)):
            die(f"mission '{slug}' not found.")
        recover_before(cards=[(slug, task_id)])
        _refuse_write_while_intent_pending(slug, 'retry', task_id)
        default_cap = _default_cap_or_refuse('retry')
        try:
            before, _b = load_task(slug, task_id)
        except SystemExit:
            before = {}
        try:
            previous = _CONTROLLER.reopen_task(_txn(), slug, task_id, kind='retry', reason=reason, over_cap=over_cap,
                                               default_max_attempts=default_cap, escalate_model=escalate_model,
                                               no_escalate=no_escalate, model_config=_MODEL_CONFIG)
        except _EXEC.ControllerError as e:
            _controller_die('retry', e)
        print(f"Retried: {slug}/{task_id} — pending (attempt {previous.attempt} は {previous.end_code or previous.status} で終了。"
              f"次の pull が attempt {previous.attempt + 1} を発行します)")
        _print_model_change(slug, task_id, before)
        _reactivate_done_mission(slug, via=f'retry {task_id}')

    with_lock(_do)


def _reopen_shelved_hint(task_id, slug_opt):
    """退避済み (archive 済み) mission の task なら、その mission の slug (見つからなければ None)。reopen は退避の restore を
    しない (設計 §4.5)。ロックの中で呼ぶ。"""
    if slug_opt:
        return slug_opt if (not os.path.exists(mission_dir(slug_opt))
                            and os.path.isdir(os.path.join(ARCHIVE_DIR, slug_opt))) else None
    try:
        names = sorted(os.listdir(ARCHIVE_DIR))
    except OSError:
        return None
    for name in names:
        if os.path.exists(os.path.join(ARCHIVE_DIR, name, 'tasks', f"{task_id}.md")):
            return name
    return None


def cmd_reopen(args):
    """plan.sh reopen <task_id> --reason "<理由>" --branch reuse [--mission <slug>] [--cascade none|reviews|all] [--over-cap "<理由>"]

    確定した結果 (done / verified / skipped) の task を理由つきで pending に戻し、下流の古い結果を無効化する
    (vNext 02 PR-F。設計 `knowledge/vnext-02-attempt-reopen-checkpoint.md` §4)。実体は Controller の `reopen_task(kind='reopen')`。
    `--branch reuse` は必須 (merge 済みの PR の task は v1 で扱わない。plan.sh は gh を呼ばない = Director が確認して明示する)。
    拒否 (遷移元・active・上限・実行中の下流・経路上の skipped・退避済み mission) は exit 3・何も書かない。
    途中で止まったら、次に queue を書くコマンド (pull を含む) が intent の続きを完了する。同じ引数の再実行でも完了する (`store-check` の `reopen-intent-incomplete` が印)。
    """
    opts, positional = parse_opts(args, {'--mission': 'value', '--reason': 'value', '--over-cap': 'value',
                                         '--cascade': 'value', '--branch': 'value', '--cause': 'value',
                                         '--escalate-model': 'bool', '--no-escalate': 'bool'})
    task_id = positional[0]
    if not re.fullmatch(r't\d+', task_id):
        _usage_exit(f"invalid task_id '{task_id}': expected format tNNN (e.g. t001, t012)")
    if '--reason' not in opts:
        _usage_exit('--reason "<理由>" が必要です (理由は台帳に残ります)')
    if '--branch' not in opts:
        _usage_exit('--branch reuse が必要です (merge 済みの PR の task の reopen は扱いません。'
                    '未 merge の PR の task であることを確認して、同じ branch・同じ PR を使う指定を明示してください)')
    if opts['--branch'] != 'reuse':
        _usage_exit("--branch は reuse だけです (merge 済みの PR の task の reopen は扱いません。新しい task を足してください)")
    # 差し戻しの種類は必須 (exit 3・何も書かない)。無い・他の値を既定に倒さない
    cause = opts.get('--cause')
    if cause not in _MODEL.CAUSES:
        _cause_exit('--cause quality|mechanical が必要です (指定: ' + (repr(cause) if cause is not None else 'なし') + ')。'
                    'quality = 設計の誤り・考え不足・要件の取り違え (モデルを 1 段上げる) / '
                    'mechanical = CI の赤・構造ガード・テストの書き方・細かい境界値や入力検査 (上げない)。何も書いていません')
    escalate_model, no_escalate = _escalation_flags(opts, 'reopen', cause)
    try:
        cascade = _CONTROLLER.check_cascade(opts.get('--cascade'))
        reason = _CONTROLLER.check_reason(opts['--reason'], '--reason')
        over_cap = _CONTROLLER.check_reason(opts['--over-cap'], '--over-cap') if '--over-cap' in opts else None
    except _EXEC.ControllerError as e:
        _usage_exit(e.message)

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = [s for s in (state.get('active_missions') or []) if os.path.exists(task_path(s, task_id))]
            if not matches:
                shelved = _reopen_shelved_hint(task_id, None)
                if shelved:
                    _controller_die('reopen', _EXEC.ControllerError(
                        _EXEC.MISSION_ARCHIVED, f"mission '{shelved}' は archive 済みです (task '{task_id}')。"
                        f"archive 済み mission の task は reopen しません。新しい mission に新しい task を足してください"))
                die(f"task '{task_id}' not found in any active mission. Pass --mission <slug>.")
            slug = resolve_ambiguous_mission('reopen', task_id, matches) if len(matches) > 1 else matches[0]
        if not os.path.exists(mission_dir(slug)):
            if _reopen_shelved_hint(task_id, slug):
                _controller_die('reopen', _EXEC.ControllerError(
                    _EXEC.MISSION_ARCHIVED, f"mission '{slug}' は archive 済みです。archive 済み mission の task は reopen しません。"
                    f"新しい mission に新しい task を足してください"))
            die(f"mission '{slug}' not found.")
        recover_before(cards=[(slug, task_id)], intents=False)
        # 未完の intent (t059): 他の root のものは先に完了する。同じ root のものは**この reopen の続き** — 引数が同じなら
        # 完了して成功を報告し、違う reason / cascade なら拒否する (何も書かない)。一覧を作り直さない
        failed = _complete_reopen_intents([slug], skip_root=task_id)
        if failed is not None:
            die(f"[plan.sh reopen] {slug}: 他の reopen の未完の intent を完了できません ({failed})。何も書いていません。"
                f"`plan.sh store-check` の reopen-intent-incomplete を見て直してください\n"
                f"{_error_code_line(_EXEC.REOPEN_INTENT_INCOMPLETE)}", 1)
        res = None
        try:
            mine = [i for _n, i in _CONTROLLER.list_pending_intents(_txn(), slug) if i['root'] == task_id]
            if mine:
                intent = mine[0]
                # v2 の intent は種類 (cause) も決定の一部。v1 (欄なし) は種類を持たない = 比べない
                differs = [name for name, same in (('reason', intent['reason'] == reason), ('cascade', intent['cascade'] == cascade),
                                                   ('over_cap', intent['over_cap'] == over_cap),
                                                   ('cause', intent.get('model') is None or intent['model']['cause'] == cause))
                           if not same]
                if differs:
                    raise _EXEC.ControllerError(
                        _EXEC.HISTORY_MISMATCH,
                        f"task '{task_id}': 止まっている reopen の intent があり、今回の指定と違います (違う欄: {', '.join(differs)})。"
                        f"同じ引数で再実行してください。何も書いていません", mission=slug, task=task_id)
                res = _CONTROLLER.execute_reopen_intent(
                    _txn(), slug, intent, resumed=True,
                    before_write=lambda: _reactivate_done_mission(slug, via=f'reopen {task_id} (resume)'))
        except _EXEC.ControllerError as e:
            _controller_die('reopen', e)
        if res is None:
            default_cap = _default_cap_or_refuse('reopen')
            mission_cards = list_tasks(slug, quiet=True)
            graph = {m['id']: m.get('blocked_by') for m, _b in mission_cards if m.get('id')}
            # 読めない・壊れた card (`[破損]` の pseudo-task。走査の失敗も 1 件) は `blocked_by=[]` の孤立 node に置き換わるので、そこを通る
            # 経路が graph から消える。下流の閉包が分からないまま成功させない (id だけを Controller に渡す = 拒否の文面にも中身を出さない)
            unreadable = [m.get('id') or '?' for m, _b in mission_cards if m.get('status') == CORRUPT_TASK_STATUS]
            try:
                res = _CONTROLLER.reopen_task(
                    _txn(), slug, task_id, kind='reopen', reason=reason, over_cap=over_cap, default_max_attempts=default_cap,
                    cascade=cascade, graph=graph, unreadable=unreadable, cause=cause, escalate_model=escalate_model,
                    no_escalate=no_escalate, model_config=_MODEL_CONFIG,
                    before_write=lambda: (_reopen_stop_hint(task_id, sys.stderr),
                                          _reactivate_done_mission(slug, via=f'reopen {task_id}')))
            except _EXEC.ControllerError as e:
                _controller_die('reopen', e)
        prev = res.execution
        print(f"Reopened: {slug}/{task_id} — pending (attempt {prev.attempt} の結果を見直します。"
              f"次の pull が attempt {prev.attempt + 1} を発行します)")
        _print_model_escalation(res.model_plan)
        if res.reopened:
            print(f"  下流を pending に戻した (cascade={cascade}): {', '.join(res.reopened)}")
        if res.reset:
            print(f"  実行中だった下流の試行を閉じて pending に戻した: {', '.join(res.reset)}")
        if res.unreleased:
            print(f"  released_deps から {task_id} を外した: {', '.join(res.unreleased)}")
        if res.already:
            print(f"  intent の一覧にあるが、実行の時点で戻す必要が無かった task: {', '.join(res.already)}")
        if res.stale:
            print(f"  古い結果に基づく下流 (戻していません。Director が判断してください): {', '.join(res.stale)}")
        if res.stale_runnable:
            print(f"  警告: {task_id} の再完了を待たずに、戻していない古い中間の結果で走りうる pending の下流: "
                  f"{', '.join(res.stale_runnable)} (--cascade reviews|all で中間を戻すか、Director が止めてください)")
        if res.resumed:
            print("  再実行で完了: 途中で止まっていた reopen を intent に従って完了しました")
        if res.reopened or res.reset:
            _reopen_stop_hint(task_id, sys.stdout)

    with_lock(_do)


def _reopen_stop_hint(task_id, out):
    """reopen は原子的でない (戻す task の一覧を intent に書いてから、下流 → I の順に 1 task ずつ書く。設計 §4.3.1)。途中で止まっても、
    次に queue を書く plan.sh コマンド (pull を含む) がロックの直後に intent を最後まで実行する。Director の出口は同じ引数の
    再実行 (intent を完了して成功を報告する)。止まったかは `plan.sh store-check` の reopen-intent-incomplete で分かる。"""
    print(f"  (途中で止まっても、次に queue を書く plan.sh コマンドが intent の続きを完了します。急ぐなら `plan.sh reopen {task_id}` を"
          f"**同じ引数で再実行**してください。止まったかは `plan.sh store-check` の reopen-intent-incomplete で分かります)", file=out)


def cmd_release_dep(args):
    """Director が「failed の依存を持つこの task を進めてよい」と明示的に決める。

    Usage:
      plan.sh release-dep <task_id> [--dep <csv>] [--mission <slug>]

    failed の依存を持つ task は保留 (HELD) になり、pull / dispatch は拒否する
    (t007 / backlog #9)。これはその出口: 対象の依存を card の `released_deps` に
    記録する。`blocked_by` は消さない — DAG に「この task はあの依存に由来する」
    という履歴が残り、release した事実も card から読める。

    --dep を省略すると、**今 failed で解除されていない依存すべて**が対象。--dep で
    名指しした依存は、その task の `blocked_by` に無ければ拒否する (打ち間違いが
    解除に見えてしまうため)。まだ failed でない依存を名指しすると「もし failed に
    なっても待たない」という事前解除になる (今の依存は待ったまま)。

    対象は pending の task だけ。走り出した task の依存を解除しても意味が無く、
    黙って card を書き換えると Worker の実行中に前提が変わる。
    """
    opts, positional = parse_opts(args, {'--mission': 'value', '--dep': 'value'})
    if not positional:
        die("release-dep requires a task_id (e.g. t005)")
    task_id = positional[0]
    if not re.fullmatch(r't\d+', task_id):
        die(f"invalid task_id '{task_id}': expected format tNNN (e.g. t001, t012)")

    def _do():
        state = load_state()
        slug = opts.get('--mission') or state.get('default_mission')
        if not slug:
            die("no active mission. Pass --mission <slug> or set a default mission.")
        if not os.path.exists(mission_dir(slug)):
            die(f"mission '{slug}' not found.")

        recover_before(cards=[(slug, task_id)], include_caller=False)    # 完了できる intent は先に完了する (止まっているときだけ下で拒否)
        _refuse_write_while_intent_pending(slug, 'release-dep', task_id)
        meta, body = load_task(slug, task_id)
        st = meta.get('status')
        if st != 'pending':
            die(f"task '{task_id}' is {st}, not pending — release-dep applies only to a "
                f"pending task held by a failed dependency")

        # `load_task()` は生の card を返すので、形の違う `released_deps` (読み取りが
        # `[破損]` に隔離する card) はここで初めて見える。Director が「解除する」と
        # 言っている場面なので、隔離のまま断らず、不正な値は捨てて書き直す —— さもないと
        # 隔離が保留の出口 (この command) を塞ぐ。捨てるのは解除の**記録**で、保留を
        # 外す方向には働かない (捨てた分は、下で名指し / 既定で選び直される)。
        problem = _TASK_CARDS.released_deps_problem(meta.get('released_deps'))
        if problem:
            print(f"[plan.sh warn] {slug}/{task_id}: {problem} — 不正な released_deps は"
                  f"捨てて書き直します", file=sys.stderr)
            meta['released_deps'] = []

        # `load_task()` は生の card なので、形の違う `blocked_by` (読み取りが `[破損]` に
        # 隔離する card) もここでは見える。解除は保留を外す権限なので、何の依存を解除
        # するのか読めない card では断る (`released_deps` と違い、捨てて書き直しはしない:
        # `blocked_by` は依存の**宣言そのもの**で、捨てると制約が消える)。出口は
        # `plan.sh update <id> --blocked-by ...`。
        bb_problem = _TASK_CARDS.blocked_deps_problem(meta.get('blocked_by'))
        if bb_problem:
            die(f"task '{task_id}': {bb_problem}. 先に "
                f"`plan.sh update {task_id} --mission {slug} --blocked-by <ids>` で"
                f"直すこと — release-dep は依存の宣言を読み違えたまま解除しない")
        blocked_by = declared_dependencies(meta.get('blocked_by'))
        tasks = list_tasks(slug, quiet=True)
        done_ids = {m['id'] for (m, _) in tasks if m.get('status') in TERMINAL_STATUSES}
        task_statuses = {m['id']: m.get('status') for (m, _) in tasks}

        if opts.get('--dep') is not None:
            wanted = [d.strip() for d in opts['--dep'].split(',') if d.strip()]
            if not wanted:
                die("--dep is empty. Name the dependency to release (e.g. --dep t003).")
            stray = [d for d in wanted if d not in blocked_by]
            if stray:
                die(f"task '{task_id}' does not depend on {stray} "
                    f"(blocked_by: {blocked_by}) — nothing released")
        else:
            wanted = card_dependencies(meta, done_ids, task_statuses).held
            if not wanted:
                die(f"task '{task_id}' has no held dependency — nothing to release "
                    f"(blocked_by: {blocked_by}). "
                    f"HELD は failed の依存があるときだけ。plan.sh status で確認")

        released = list(meta.get('released_deps') or [])
        added = [d for d in wanted if d not in released]
        meta['released_deps'] = released + added
        save_task(slug, task_id, meta, body)
        after = card_dependencies(meta, done_ids, task_statuses)
        if added:
            print(f"Released: {slug}/{task_id} — {', '.join(added)} "
                  f"(released_deps={meta['released_deps']})")
        else:
            print(f"Released: {slug}/{task_id} — already released ({', '.join(wanted)})")
        if after.unmet:
            print(f"  まだ待つ依存: {after.unmet}")

    with_lock(_do)


# ---------------------------------------------------------------------------
# cmd_retire — 実行アイデンティティで束縛した単一のガード付きトランザクション
# ---------------------------------------------------------------------------

#: retire が終了扱いにできる唯一の状態。
#:
#: 「終わっている状態」を列挙して弾くのではなく、**まだ自分で結末を書いていない
#: 実行**だけを通す形にしてある。列挙は必ず漏れる: needs_director /
#: ready_for_verification / verification_failed はどれも Worker 自身が書いた
#: 結末で、worker も started_at もそのまま残るため、列挙から漏れた瞬間に
#: 「世代まで一致する reset」が成立して結末が消える。
#: これは呼び出し側 (lib_retirement) が持っていた `--expect-status in_progress`
#: を API の内側に取り込んだものでもある (t024)。
#: 集合は lib_task_status.ACCEPTS_FROM['retire'] (S1 で `RETIRE_RETIRABLE_STATUS` から移した)。


def cmd_retire(args):
    """plan.sh retire <task_id> --agent <name> --execution <id>
                                [--mission <slug>] [--outcome reset|needs-director]
                                [--reason "<1 行>"] [--checkpoint <dir|none>] [--no-wait]

    「この実行 (mission, task, worker, 試行の ID) を終了扱いにして後始末する」を
    1 つの操作として提供する。card の status 書き換えと assignment の撤去は
    同じキューロックの中で行われ、どちらも起きるか、どちらも起きないかのどちらか。

    なぜ個別のフィールド指定ではなく 1 本の API なのか
    ----------------------------------------------------
    呼び出し側 (watchdog の retirement 等) は、ロックを取る *前* に「この
    Worker を終了させる」と決める。決定から着弾までの間に card は動きうる:
    Worker が最後に plan.sh done を通していたかもしれないし、人間が差し戻して
    同名の後任が pull し直したかもしれない。呼び出し側が status / worker /
    試行を個別に渡す形だと、どれを渡すか・渡さないかの判断が呼び出し側ごとに
    分かれ、1 つ緩めた場所から同じ型の事故が再発する。判定を 1 箇所に集約し、
    緩める余地を API から無くしてある。

    `--execution` が必須なのはそのためである。status と worker は、
    人間が差し戻して同名 Worker が pull し直すと元の値にそのまま戻る (crewvia は
    名前をポジションとして使い回す)。「この実行」を名指しできるのは試行の ID
    (`--execution <ex-…>`。`plan.sh status` が進行中の行に出す値・退役 marker の
    `task_execution_id`) だけである。E4b で世代 (`started_at`) での名指し
    (`--started-at`) と旧形式 marker の読み口は外した (渡すと未知のオプションで exit 1)。
    ID が card の今の試行と違えば不一致 (`started_at` は見ない)。

    終了させた試行は Controller が閉じる (reserved → released / running → failed、
    どちらも終了コード `RETIRED`)。同じ ID の再送 (watchdog が card の書き込みの後に
    死んで打ち直す) は exit 0・何も書かない。

    証拠が足りないときの倒し方
    --------------------------
    前提が 1 つでも外れた場合、また assignment の世代を証明できない場合は、
    1 バイトも書かずに exit 3 (PRECONDITION_UNMET) で返る。前提を弱めて
    実行する経路は用意しない — 呼び出し側は保留に倒し、Director に上げること。

    終了させられるのは in_progress の実行だけ
    -----------------------------------------
    status が in_progress 以外の card は、その実行が**自分で結末を書いた**
    ものである (done / failed はもちろん、needs_director /
    ready_for_verification / verification_failed も同じ)。いずれも worker と
    started_at はそのまま残るので、世代まで一致する reset が成立してしまう。
    ここで通してしまうと、Director に上げたはずの card が pending に戻る。
    以前は呼び出し側が `update --expect-status in_progress` として持っていた
    ガードで、t024 でこの API の内側に取り込んだ。
    """
    opts, positional = parse_opts(args, {
        '--mission': 'value',
        '--agent': 'value',
        '--execution': 'value',
        '--outcome': 'value',
        '--reason': 'value',
        '--checkpoint': 'value',
        '--no-wait': 'bool',
    })

    if not positional:
        die("retire requires a task_id (e.g. t005)")
    task_id = positional[0]
    if not re.fullmatch(r't\d+', task_id):
        die(f"invalid task_id '{task_id}': expected format tNNN (e.g. t001, t012)")

    agent = (opts.get('--agent') or '').strip()
    if not agent:
        die("retire requires --agent <name> (終了させる実行の Worker 名)")
    require_valid_agent_name(agent)

    # 証拠 (試行の ID) は省略不可。省略を許すと「名前だけで束縛された後始末」に戻ってしまう。
    # 「指定されたか」は presence で見る (01b G3): `--execution ""` を名乗りなしに倒さない。
    if '--execution' not in opts:
        die(
            "retire requires --execution <id>\n"
            "  終了させる試行を名指ししてください。plan.sh status の進行中の行の ex-…、または退役 marker の task_execution_id。\n"
            "  読めなかった場合は retire を呼ばず、Director に上げること —\n"
            "  名前だけで束縛された後始末は、同名の後任の実行を巻き込みます。"
        )
    execution_id = opts['--execution'].strip()
    if not execution_id:
        die("[plan.sh retire] --execution には execution id (ex-…) が必要です。空の値は「名乗りなし」として"
            "扱いません。何も書いていません。")

    outcome = (opts.get('--outcome') or 'reset').strip()
    if outcome not in ('reset', 'needs-director'):
        die(f"invalid --outcome '{outcome}'. Use reset|needs-director.")

    reason = opts.get('--reason')
    if outcome == 'needs-director' and not (reason or '').strip():
        die("--outcome needs-director requires --reason \"<1 行の理由>\"")

    # --checkpoint <dir|none> (vNext 02 PR-G。設計 §5.5): 退役の直前に保存した worktree の checkpoint。ロックの前・何も書く前に
    # 検査する (別の試行の dir を指せない: `lib_checkpoint.verify` が meta.json の execution_id と dir 名を照合する)。
    # 「指定されたか」は presence で見る: `--checkpoint ""` を none に倒さない。無ければ今まで通り (台帳の checkpoint_dir は空)。
    checkpoint_dir = None
    if '--checkpoint' in opts:
        raw = opts['--checkpoint'].strip()
        if not raw:
            die("[plan.sh retire] --checkpoint には <dir> か none が必要です。空の値は none として扱いません。何も書いていません。")
        if raw != 'none':
            # 退役の直前の worktree の保存 (保存するのは watchdog 側の lib_retirement)。plan.sh が使うのは `verify` だけ
            _ck = _import_scripts_module('lib_checkpoint')
            try:
                _ck.verify(raw, execution_id)
            except _ck.CheckpointError as e:
                # 専用の固定コード: watchdog は「後始末は要らない」ではなく「checkpoint だけ捨てて同じ試行の retire をやり直す」と読む
                die(f"[plan.sh retire] --checkpoint の dir を検証できません ({e})。別の試行の dir・壊れた dir は渡せません。"
                    f"何も書いていません。\n{_error_code_line(RETIRE_CHECKPOINT_INVALID)}", PRECONDITION_UNMET)
            checkpoint_dir = os.path.normpath(raw)

    def _do():
        state = load_state()
        slug = opts.get('--mission')
        if not slug:
            matches = [s for s in (state.get('active_missions') or [])
                       if os.path.exists(task_path(s, task_id))]
            if not matches:
                die(f"task '{task_id}' not found in any active mission.")
            if len(matches) > 1:
                die(f"task '{task_id}' exists in multiple missions: {matches}. Use --mission.")
            slug = matches[0]
        recover_before(cards=[(slug, task_id)], agents=(agent,))
        if not os.path.exists(task_path(slug, task_id)):
            die(f"task '{task_id}' not found in mission '{slug}'.")

        meta, body = load_task(slug, task_id)

        # ── 前提の確認。ここから下で 1 バイトでも書く前に、全部通す。 ──────
        prefix = f"[plan.sh retire] 前提が外れています ({slug}/{task_id}): "
        suffix = " — 何も変更していません"

        # 試行の欄が壊れた card は照合の根拠にならない。名乗りがあっても世代に倒さず止める (停止か報告)。
        fields_problem = _EXEC.fields_problem(meta)
        if fields_problem:
            die(f"{prefix}試行の欄が壊れています ({fields_problem}){suffix}\n{_error_code_line(_EXEC.STATE_INVALID)}",
                PRECONDITION_UNMET)
        view = _EXEC.attempt_view(meta, _TASK_STATUS.ASSIGNMENT_HOLDING_STATUSES)

        # 同じ ID の再送: watchdog が card の書き込みの後・progress の更新の前に死ぬと打ち直す。その試行が **retire で**
        # 終わっていれば成功 (何も書かない)。worker / status の検査より前 (終わった card は pending で worker が空)。
        if (execution_id is not None and view == _EXEC.TERMINAL
                and execution_id == meta.get('current_execution_id')
                and _EXEC.IDEMPOTENT_OPERATION.get(meta.get('execution_end_code')) == 'retire'):
            print(f"Retired: {slug}/{task_id} — execution {execution_id} は既に退役済みです (idempotent)")
            return

        cur_status = meta.get('status')
        if not _TASK_STATUS.accepts('retire', cur_status):
            die(f"{prefix}status が '{cur_status}' です"
                f" (終了させられるのは {sorted(_TASK_STATUS.ACCEPTS_FROM['retire'])} の実行だけ —"
                f" それ以外は実行自身が書いた結末なので、巻き戻しません){suffix}\n{_error_code_line(RETIRE_STATUS_NOT_RETIRABLE)}",
                PRECONDITION_UNMET)

        cur_worker = meta.get('worker')
        if cur_worker != agent:
            die(f"{prefix}worker は {cur_worker!r} で、{agent!r} ではありません{suffix}\n{_error_code_line(RETIRE_WORKER_MISMATCH)}",
                PRECONDITION_UNMET)

        # 照合の規則は lib_execution.execution_matches の 1 か所 (ID だけ。世代は見ない)。
        matched, _check = _EXEC.execution_matches(view, meta, execution_id=execution_id)
        if matched != _EXEC.MATCH:
            die(f"{prefix}指定された execution はこの task の今の試行ではありません"
                f" (同じ task の別の実行です){suffix}\n{_error_code_line(_EXEC.EXECUTION_NOT_CURRENT)}", PRECONDITION_UNMET)

        # assignment は「この実行のもの」と確定したときだけ撤去する。存在しない
        # 場合 (既に片付いた card の取り残し) は撤去すべきものが無いだけなので
        # 続行してよいが、それ以外 — 特に世代を証明できない場合 — は保留に倒す。
        # identity の ID と比べる (判定は lib_state_store の 1 か所。identity に ID が無ければ保留)。
        verdict = classify_assignment_for_execution(agent, slug, task_id, execution_id)
        if verdict not in (ASSIGN_MINE, ASSIGN_ABSENT):
            die(f"{prefix}{describe_assignment_verdict(agent, verdict)}{suffix}\n{_error_code_line(RETIRE_ASSIGNMENT_UNVERIFIABLE)}",
                PRECONDITION_UNMET)

        # ── ここから書き込み。前提は全部通っている。 ──────────────────────
        # 試行の終了・task の遷移・枠の撤去は Controller の 1 回の呼び出し (card → record → 枠)。照合は上で終えている
        # (同じロックの中)。ACTIVE の試行にはその card 自身の ID を名乗らせる (試行のない / DETACHED の card は
        # task の遷移だけ。execution.md §4.2)。
        caller = (_CONTROLLER.Caller(meta['current_execution_id'], 'flag', os.environ.get('AGENT_NAME') or None)
                  if view == _EXEC.ACTIVE else _CONTROLLER.NO_CALLER)
        updates, new_body = None, None
        if outcome == 'reset':
            to_status = 'pending'
            applied = 'status=pending, worker=null, started_at=null, completed_at=null'
            updates = {'completed_at': None}
        else:
            summary, full_text = split_long_freeform(reason)
            to_status = 'needs_director'
            updates = {'needs_director_reason': summary}
            if full_text is not None:
                new_body = body.rstrip() + '\n\n## Needs-Director 詳細\n' + demote_section_headings(full_text.strip()) + '\n'
            applied = f'status=needs_director, needs_director_reason={summary}'
        try:
            if view == _EXEC.ACTIVE and meta.get('execution_status') == _EXEC.RESERVED:
                _CONTROLLER.release_execution(_txn(), slug, task_id, caller, _EXEC.RETIRED,
                                              to_status=to_status, meta_updates=updates, body=new_body,
                                              checkpoint_dir=checkpoint_dir)
            else:
                _CONTROLLER.fail_execution(_txn(), slug, task_id, caller, _EXEC.RETIRED,
                                           to_status=to_status, meta_updates=updates, body=new_body,
                                           checkpoint_dir=checkpoint_dir)
        except _EXEC.ControllerError as e:
            _controller_die('retire', e)

        print(f"Retired: {slug}/{task_id} — {agent} @ {execution_id}")
        print(f"[plan.sh] {applied}")
        if verdict == ASSIGN_ABSENT:
            print(f"[plan.sh] assignment/{agent} は既にありませんでした")

    with_lock(_do, nonblocking=bool(opts.get('--no-wait')))


def cmd_reap_orphan_assignment(args):
    """plan.sh reap-orphan-assignment <agent> [--no-wait]

    `queue/assignments/<agent>` が、既に手放された (=「終了した」)
    task を指すだけの孤児なら撤去する。`plan.sh retire` が「まだ in_progress の
    実行を強制終了する」ためのものなのに対し、こちらは逆 —— **task は既に
    決着している**のに、その決着を付けた経路 (`update --status <status>` を
    `--reset` を経ずに使う等) が assignment を撤去し忘れた取り残しを片付ける
    (t009 / backlog #34)。

    孤児ができる経路 (Result 参照):
      - kai-review.sh が `plan.sh done` / `needs-director` のどちらも呼ばずに
        終わる (プロセスが外部から kill される・未捕捉の異常終了)。task は
        in_progress のまま止まり、Director が後から手動で決着を付けても
        (下の経路) assignment はそのまま残る。
      - Director が `plan.sh update <id> --status <終端 status>` のように
        **`--reset` を経ない**経路で card を終端 status に動かす。`update`
        が assignment を撤去するのは `--reset` のときだけ (cmd_update 参照) —
        素の `--status` はカードの status だけを書き換え、assignment には触れない。

    消してよいのは「読めて、`lib_state_store.is_orphan_target()` (手放し済み ∪ needs_director ∪
    worker の無い pending。回復の R-2 と同じ 1 つの定義) に入っている task を指す」ときだけ
    (S4 / t016 で needs_director と worker の無い pending を足した — 撤去するコマンド自身が
    書く status で、そのコマンドが途中で落ちた以外に説明が無い)。以下はすべて
    保留 (1 バイトも書かずに exit `PRECONDITION_UNMET`):
      - assignment が読めない (壊れている / 種類が違う)
      - `mission:task` の形でない
      - 指す task が見つからない (mission が無い、active dir にも退避先にも card が無い)
      - 指す task が決着していない (in_progress / blocked / ready_for_verification 等) — まだ
        本当に走っているかもしれないので触らない

    mission が archive 済み (`queue/archive/<slug>/tasks/<task>.md`) でも掃除の
    対象は変わらない —— archive はまさに「もう決着した」ミッションの代表例で、
    ここで active dir だけを見て「見つからない」に倒すと、B3 が本来消したかった
    孤児 (最後のミッションが完了した直後に archive された経路) がここでも
    保留に落ちる (t117)。active dir → archive dir の順で探す。

    dispatcher が毎サイクル呼ぶ前提の安さ: 読み直しはキューロックの中で 1 回
    だけ (assignment ファイル 1 個 + task card 1 個)。列挙は行わない。
    """
    opts, positional = parse_opts(args, {'--no-wait': 'bool'})
    if not positional:
        die("reap-orphan-assignment requires <agent> (e.g. Kai-codex)")
    agent = positional[0]
    require_valid_agent_name(agent)

    def _do():
        # このコマンド自身が R-2 (孤児の枠を消す) の実行なので、別に回復は走らせない (二重に走ると
        # 出力が変わる)。消してよい status の集合は lib の is_orphan_target と同じ 1 つの定義
        # (手放し済み ∪ needs_director ∪ worker の無い pending。設計 §2.3)。
        # キューロックの中で読み直す (不変条件: 読み直してから消す)。
        raw = _TASK_CARDS.read_regular_text_or_unreadable(assignment_path(agent))
        if _TASK_CARDS.is_missing(raw):
            print(f"[plan.sh] assignment/{agent} は既にありません — 何もしません")
            return
        if _TASK_CARDS.is_unreadable(raw):
            die(f"[plan.sh reap-orphan-assignment] assignment/{agent} を読めません"
                f" — 証拠が無いので消しません", PRECONDITION_UNMET)

        raw = raw.strip()
        slug, sep, task_id = raw.partition(':')
        if not sep or not slug or not task_id:
            die(f"[plan.sh reap-orphan-assignment] assignment/{agent} の形が"
                f" 'mission:task' ではありません ({raw!r}) — 消しません",
                PRECONDITION_UNMET)

        card_path = task_path(slug, task_id)
        if not os.path.exists(card_path):
            # t117: mission が active dir に無くても archive 済みかもしれない
            # (最後のミッションが完了 → archive された直後、というのが B3 が
            # 本来消したかった孤児の形そのもの)。
            archived_path = os.path.join(ARCHIVE_DIR, slug, 'tasks', f"{task_id}.md")
            if not os.path.exists(archived_path):
                die(f"[plan.sh reap-orphan-assignment] assignment/{agent} が指す"
                    f" task {slug}/{task_id} が見つかりません (active dir にも"
                    f" archive dir にも無い) — 消しません", PRECONDITION_UNMET)
            card_path = archived_path

        meta, _body = _load_task_from_path(card_path)
        status = meta.get('status')
        if not _STORE.is_orphan_target(status, meta.get('worker')):
            die(f"[plan.sh reap-orphan-assignment] assignment/{agent} が指す"
                f" task {slug}/{task_id} は status={status!r} — 終了していないので"
                f"消しません", PRECONDITION_UNMET)

        # 撤去は retire_assignment (= classify_assignment) を通す。世代を問わない
        # (generation=None) のは、ここでの判断が「いま公開中の assignment の中身が
        # この task を指しているか」だけで、後任か先任かは問うていないため
        # (task_graph_assignment_holds と同じ立場)。読み直しと同じロックの中で
        # 呼ぶので、上で読んだ raw と classify_assignment が見る中身の間に
        # 他プロセスの書き込みが割り込む隙間は無い。
        verdict = retire_assignment(agent, slug, task_id, None)
        if verdict != ASSIGN_MINE:
            die(f"[plan.sh reap-orphan-assignment] {describe_assignment_verdict(agent, verdict)}"
                f" — 消しません", PRECONDITION_UNMET)

        print(f"[plan.sh] Reaped orphan assignment: {agent} → {slug}:{task_id} (status={status})")

    with_lock(_do, nonblocking=bool(opts.get('--no-wait')))


# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

dispatch = {
    'init': cmd_init,
    'add': cmd_add,
    'pull': cmd_pull,
    'done': cmd_done,
    'needs-director': cmd_needs_director,
    'fail': cmd_fail,
    'update': cmd_update,
    'retry': cmd_retry,
    'reopen': cmd_reopen,
    'release-dep': cmd_release_dep,
    'retire': cmd_retire,
    'reap-orphan-assignment': cmd_reap_orphan_assignment,
    'ready-for-verification': cmd_ready_for_verification,
    'verifying': cmd_verifying,
    'snapshot': cmd_snapshot,
    'verify-result': cmd_verify_result,
    'review': cmd_review,
    'launch': cmd_launch,
    'task-graph': cmd_task_graph,
    'board': cmd_board,
    'lint': cmd_lint,
    'status': cmd_status,
    'archive': cmd_archive,
    'resync': cmd_resync,
    'dashboard-data': cmd_dashboard_data,
    'resolve-mission': cmd_resolve_mission,
    'store-check': cmd_store_check,
    'history': cmd_history,
    'pr-base': cmd_pr_base,
    'model-for': cmd_model_for,
    'resolve-pr': cmd_resolve_pr,
    'ci-gate': cmd_ci_gate,
}

if SUBCOMMAND not in dispatch:
    print(f"Unknown subcommand: {SUBCOMMAND}", file=sys.stderr)
    print(f"Available: {', '.join(dispatch)}", file=sys.stderr)
    sys.exit(1)


def _exit_code_of(exc):
    """SystemExit が運ぶ終了コード。code は int / str / None のいずれでもありうる。"""
    code = exc.code
    if isinstance(code, int):
        return code
    return 0 if code is None else 1


# 生成はここ — キューロックの外、コマンドが終わったあと。
# 失敗した実行のあとでも呼ぶ: 途中まで書いて die() したケースがありうるので、
# 「成功したときだけ」に絞ると DAG がその分だけ古いまま残る。
# 例外は LOCK_BUSY (ロックを取れず 1 バイトも書かずに引き返した実行) で、
# これは watchdog が監視ループの中から同期で叩く経路。何も書いていないと
# 分かっている実行のあとに全 mission を走査し直すのは、キューが混んでいる
# まさにその瞬間に足す純粋な無駄になる。
try:
    dispatch[SUBCOMMAND](ARGS)
except SystemExit as _e:
    # UsageExit (`--help` / 引数の誤り) は何も書いていない: 再生成もしない
    if _exit_code_of(_e) != LOCK_BUSY and not isinstance(_e, UsageExit):
        maybe_refresh_task_graph(SUBCOMMAND)
    raise
else:
    maybe_refresh_task_graph(SUBCOMMAND)
PYEOF
