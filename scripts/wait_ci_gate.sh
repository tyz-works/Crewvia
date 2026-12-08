#!/usr/bin/env bash
# wait_ci_gate.sh <pr> [--repo owner/name | --target-dir dir] [--timeout 秒] [--interval 秒]
#
# `plan.sh ci-gate` を繰り返し、結論の出ない判定の間は待つ。PASS か結論の出た DENY で最後の行を出して終わる。
# 出力は plan.sh ci-gate の行そのまま (PASS の head をそのまま gh pr merge --match-head-commit に渡す)。
# 門の判定は plan.sh ci-gate の 1 か所 (ここで条件を書き写さない)。「結論が出るまで引き直す」だけで、
# 待ちを解く・done にする・Rule 5 を黙らせることには使わない。
#
# 待つ (結論が出ていない) 理由の固定語 (lib_ci_status.gate_verdict の返す語): running / none / stale /
#   head_mismatch / no_required_check / unknown:no_record。それ以外の DENY (failed・no_required_check_config・
#   他の unknown:*) は結論として即終了。語は case の完全一致で分ける (部分一致の羅列にしない)。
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

t0=$SECONDS
while :; do
  out=$("$SCRIPT_DIR/plan.sh" ci-gate "$pr" ${extra[@]+"${extra[@]}"} 2>/dev/null); rc=$?
  lines=$(printf '%s\n' "$out" | grep -a '^ci-gate: ')
  last=$(printf '%s\n' "$lines" | head -n 1)
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$lines"      # PASS 行と approved_head 行
    exit 0
  fi
  reason=${last#"ci-gate: DENY PR #$pr "}
  case "$reason" in
    running|none|stale|head_mismatch|no_required_check|unknown:no_record) ;;   # 待つ
    *) echo "${last:-ci-gate: DENY PR #$pr unknown:no_output}"; exit 1 ;;
  esac
  if [ $((SECONDS - t0)) -ge "$timeout" ]; then
    echo "wait_ci_gate: ${timeout} 秒で結論が出なかった (最後の判定: ${last})"; exit 3
  fi
  sleep "$interval"
done
