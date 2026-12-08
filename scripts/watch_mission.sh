#!/usr/bin/env bash
# watch_mission.sh <slug> [--interval 秒]
#
# mission の全 task の status を見張り、変化したときだけ 1 行出す (Monitor 向け)。
#   HH:MM t001=in_progress t002=pending ...
# 起動時に現状を 1 行出す (Monitor の 30 分切れで張り直しても同じ出力から再開できる)。
# 全 task が終端 (lib_task_status.TERMINAL_STATUSES) になったら最後の 1 行 (`DONE ...`) を出して exit 0。
#
# exit: 0 = 全 task 終端 / 1 = mission が無い・archive 済み / 2 = 使い方の誤り
# card は lib_task_cards.list_task_cards だけで読む (sed / grep で開かない)。読めない card は
# `tNNN=UNREADABLE` と出し、終端とも pending とも数えない。
#
# 使い方 (Monitor):  Monitor に `bash scripts/watch_mission.sh <slug>` をそのまま渡す。
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
QUEUE="${CREWVIA_QUEUE:-$ROOT/queue}"

usage() { echo "usage: bash $0 <slug> [--interval 秒]" >&2; exit 2; }
slug=""; interval=20
while [ $# -gt 0 ]; do
  case "$1" in
    --interval) [ $# -ge 2 ] || usage; interval="$2"; shift 2 ;;
    -*) usage ;;
    *) [ -z "$slug" ] || usage; slug="$1"; shift ;;
  esac
done
[ -n "$slug" ] || usage
case "$interval" in ''|*[!0-9]*) usage ;; esac
[ "$interval" -ge 1 ] || usage
case "$slug" in */*|.*) echo "watch_mission: slug の形が不正: $slug" >&2; exit 2 ;; esac

exec python3 -I - "$SCRIPT_DIR" "$QUEUE" "$slug" "$interval" <<'PY'
import os, sys, time
script_dir, queue, slug, interval = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
sys.path.insert(0, script_dir)
import lib_task_cards as tc
import lib_task_status as ts

mission_dir = os.path.join(queue, 'missions', slug)
tasks_dir = os.path.join(mission_dir, 'tasks')


def snapshot():
    """(行, 全終端か)。None = mission が無い。"""
    try:
        os.stat(mission_dir)
    except FileNotFoundError:
        return None          # ENOENT だけが「無い」。EACCES 等は例外のまま (読めないを無いに潰さない)
    cards = tc.list_task_cards(tasks_dir, warn=lambda m: None)
    parts, all_terminal = [], bool(cards)
    for meta, _body in cards:
        st = meta.get('status')
        label = 'UNREADABLE' if st == tc.CORRUPT_TASK_STATUS else str(st)
        if st not in ts.TERMINAL_STATUSES:
            all_terminal = False
        parts.append(f"{meta.get('id')}={label}")
    return (' '.join(parts) if parts else '(task なし)'), all_terminal


def say(s):
    print(s, flush=True)


last = None
while True:
    snap = snapshot()
    if snap is None:
        archived = os.path.isdir(os.path.join(queue, 'archive', slug))
        say(f"{time.strftime('%H:%M')} mission {slug} は" + (" archive 済み" if archived else " 見つからない"))
        sys.exit(1)
    line, done = snap
    if done:
        say(f"{time.strftime('%H:%M')} DONE {line}")
        sys.exit(0)
    if line != last:
        say(f"{time.strftime('%H:%M')} {line}")
        last = line
    time.sleep(interval)
PY
