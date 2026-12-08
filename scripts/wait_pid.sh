#!/usr/bin/env bash
# wait_pid.sh <pid> [--timeout 秒]
#
# 名前ではなく pid で終わりを待つ。`pgrep -f` で待たない: Monitor 自身のコマンド行が名前に一致し、
# 対象が終わっても待ちが終わらない (自己一致)。pid の再利用は /proc/<pid>/stat の starttime で見分ける
# (最初に見た starttime と変わったら元のプロセスは終わっている)。
#
# 起動側の書き方:
#   long_cmd & echo $! > /tmp/job.pid        # 先に pid を記録してから
#   bash scripts/wait_pid.sh "$(cat /tmp/job.pid)" --timeout 3600
#
# exit: 0 = 終わった (または最初から居ない) / 1 = timeout / 2 = 使い方の誤り
set -uo pipefail

usage() { echo "usage: bash $0 <pid> [--timeout 秒]" >&2; exit 2; }
pid=""; timeout=""
while [ $# -gt 0 ]; do
  case "$1" in
    --timeout) [ $# -ge 2 ] || usage; timeout="$2"; shift 2 ;;
    -*) usage ;;
    *) [ -z "$pid" ] || usage; pid="$1"; shift ;;
  esac
done
case "$pid" in ''|*[!0-9]*) usage ;; esac
[ "$pid" -ge 1 ] || usage
if [ -n "$timeout" ]; then case "$timeout" in *[!0-9]*) usage ;; esac; fi

# /proc/<pid>/stat の「state starttime」を "S 12345" の形で返す。comm に空白・括弧が入りうるので
# 最後の ')' の後ろから数える (')' の後ろの先頭が state = 3 番目、starttime = 22 番目 = 20 個目)。
statline() {
  local s root=/proc
  # WAIT_PID_PROC_ROOT はテスト専用: CREWVIA_MUX_TEST_ISOLATION が立つときだけ読む (本番では無視)
  if [ -n "${CREWVIA_MUX_TEST_ISOLATION:-}" ] && [ -n "${WAIT_PID_PROC_ROOT:-}" ]; then root=$WAIT_PID_PROC_ROOT; fi
  s=$(cat "$root/$1/stat" 2>/dev/null) || return 1
  s=${s##*) }
  set -- $s
  echo "$1 ${20}"
}

first=$(statline "$pid") || { echo "wait_pid: pid $pid は既に居ない"; exit 0; }
start=${first#* }
t0=$SECONDS
while :; do
  cur=$(statline "$pid") || { echo "wait_pid: pid $pid が終了した"; exit 0; }
  if [ "${cur#* }" != "$start" ]; then
    echo "wait_pid: pid $pid は再利用された (元のプロセスは終了した)"; exit 0
  fi
  if [ "${cur%% *}" = "Z" ]; then echo "wait_pid: pid $pid が終了した (zombie)"; exit 0; fi
  if [ -n "$timeout" ] && [ $((SECONDS - t0)) -ge "$timeout" ]; then
    echo "wait_pid: pid $pid は ${timeout} 秒で終わらなかった (timeout)"; exit 1
  fi
  sleep 1
done
