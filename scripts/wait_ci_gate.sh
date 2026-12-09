#!/usr/bin/env bash
# wait_ci_gate.sh <pr> [--repo owner/name | --target-dir dir] [--timeout 秒] [--interval 秒]
#
# `plan.sh ci-gate` を繰り返し、結論の出ない判定の間は待つ。PASS か結論の出た DENY で最後の行を出して終わる。
# 出力は plan.sh ci-gate の行そのまま (PASS の head をそのまま gh pr merge --match-head-commit に渡す)。
# 門の判定は plan.sh ci-gate の 1 か所 (ここで条件を書き写さない)。「結論が出るまで引き直す」だけで、
# 待ちを解く・done にする・Rule 5 を黙らせることには使わない。
#
# 待ち始めより古い failed の記録 (gh run rerun の直後など) は結論にしない: `--since` を渡し、plan.sh が failed_before_wait にする。
#   待ち始めの後に取り直された failed は結論 (dispatcher が最長 5 分で取り直す)。
#
# 待つ (結論が出ていない) 理由の判定は lib_ci_status.gate_reason_is_waitable の 1 か所 (running / none / stale /
#   head_mismatch / no_required_check / unknown:no_record と、一過性の取得失敗 unknown:gh_timeout / gh_unavailable /
#   gh_exit_N)。ここに語を書き写さない。それ以外の DENY (failed・no_required_check_config・他の unknown:*) は結論として即終了。
#   plan.sh の stderr は捨てず、結論で終わるとき (使い方の誤りの理由を含む) に stderr へ流す。
#
# exit: 0 = PASS / 1 = 結論の出た DENY / 2 = 使い方の誤り / 3 = timeout (最後の判定を 1 行出す)
set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
usage() { echo "usage: bash $0 <pr> [--repo owner/name | --target-dir dir] [--timeout 秒] [--interval 秒]" >&2; exit 2; }
pr=""; timeout=5400; interval=30; extra=()
while [ $# -gt 0 ]; do
  case "$1" in
    --repo|--target-dir) [ $# -ge 2 ] || usage; extra+=("$1" "$2"); shift 2 ;;
    --timeout) [ $# -ge 2 ] || usage; timeout="$2"; shift 2 ;;
    --interval) [ $# -ge 2 ] || usage; interval="$2"; shift 2 ;;
    -*) usage ;;
    *) [ -z "$pr" ] || usage; pr="$1"; shift ;;
  esac
done
for v in "$pr" "$timeout" "$interval"; do
  case "$v" in ''|*[!0-9]*) usage ;; esac
done
[ "$pr" -ge 1 ] && [ "$interval" -ge 1 ] || usage

waitable() {   # 0 = 待つ / 1 = 結論 (判定は lib_ci_status 側)
  python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import lib_ci_status as c; sys.exit(0 if c.gate_reason_is_waitable(sys.argv[2]) else 1)' "$SCRIPT_DIR" "$1"
}
t0=$SECONDS; first=1
since=$(date +%s)   # 待ち始め。これより前に取った failed の記録は結論にしない (再実行の直後。lib_ci_status.reason_for_wait)
while :; do
  out=$("$SCRIPT_DIR/plan.sh" ci-gate "$pr" ${extra[@]+"${extra[@]}"} --since "$since" 2>&1); rc=$?   # stderr も取る (ファイルは作らない)
  lines=$(printf '%s\n' "$out" | grep -a '^ci-gate: ')
  last=$(printf '%s\n' "$lines" | head -n 1)
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$lines"      # PASS 行と approved_head 行
    exit 0
  fi
  reason=${last#"ci-gate: DENY PR #$pr "}
  if [ -z "$last" ] || ! waitable "$reason"; then
    printf '%s\n' "$out" | grep -a -v '^ci-gate: ' | grep -a -v '^$' >&2
    echo "${last:-ci-gate: DENY PR #$pr unknown:no_output}"; exit 1
  fi
  if [ "$first" -eq 1 ] && [ "$reason" = "unknown:no_record" ]; then
    echo "wait_ci_gate: PR #$pr の記録がまだ無い (PR 番号・--repo / --target-dir の打ち間違いなら止めて確かめる)。待つ"
  fi
  first=0
  if [ $((SECONDS - t0)) -ge "$timeout" ]; then
    echo "wait_ci_gate: ${timeout} 秒で結論が出なかった (最後の判定: ${last})"; exit 3
  fi
  sleep "$interval"
done
