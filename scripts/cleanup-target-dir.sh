#!/usr/bin/env bash
# cleanup-target-dir.sh — 旧版の start.sh が TARGET_DIR (他 repo) に残した crewvia の残骸を列挙・撤去する
#
# 背景 (knowledge/git-policy.md §17.9 / 事故 B):
#   旧版の start.sh は Worker の起動のたびに target repo の作業ツリーへ書いていた。今の start.sh は
#   target に何も書かない (置き場所は crewvia 側の registry/workers/<名前>/) が、旧版が残したものは
#   target に残っている。git status が dirty になり、target 側の cron が止まる。
#     (a) .claude/crewvia-worker-<名前>.json   (hook の絶対パス。done に至らなかった Worker の分)
#     (b) .claude/settings.local.json で、キーが systemPrompt だけ・値が crewvia の Worker プロンプトの
#         先頭 (「# Worker Identity」) で始まるもの (~38KB のプロンプト。他のキーがあれば crewvia のものとは
#         見なさず触らない)
#
# 使い方 (**既定は --list = 何も消さない**。以前は引数だけで即削除だったので挙動が変わっている):
#   bash scripts/cleanup-target-dir.sh <TARGET_DIR> [AGENT_NAME]             # 列挙だけ (--list と同じ)
#   bash scripts/cleanup-target-dir.sh <TARGET_DIR> [AGENT_NAME] --list
#   bash scripts/cleanup-target-dir.sh <TARGET_DIR> [AGENT_NAME] --apply     # 実際に削除する
#
#   AGENT_NAME を付けると (a) をその Worker の分だけに絞り、(b) は対象にしない。
#
# --apply が削除するのは次の全部を満たすときだけ (他 repo への書き込みなので、Director がユーザーの了承を
# 得てから実行する。Worker が勝手に実行しない):
#   - その repo に生きた Worker が居ない (registry/workers/*/target_dir.json が指す Worker のうち生きている
#     もの、または cwd が TARGET_DIR 配下の claude プロセス)。生きた Worker の有無を観測できないときも断る
#   - (b) は git で tracked でない (`git ls-files --error-unmatch` が失敗する)
#   - 削除後に .claude/ が空になれば rmdir する (空でなければ残す)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${CREWVIA_REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

MODE="list"
TARGET=""
AGENT=""
for arg in "$@"; do
  case "$arg" in
    --list)  MODE="list" ;;
    --apply) MODE="apply" ;;
    -*)      echo "ERROR: 未知のオプション: $arg" >&2; exit 2 ;;
    *)
      if [[ -z "$TARGET" ]]; then TARGET="$arg"
      elif [[ -z "$AGENT" ]]; then AGENT="$arg"
      else echo "ERROR: 引数が多すぎます: $arg" >&2; exit 2
      fi ;;
  esac
done

if [[ -z "$TARGET" ]]; then
  echo "Usage: $0 <TARGET_DIR> [AGENT_NAME] [--list|--apply]   (既定 --list: 何も消さない)" >&2
  exit 1
fi
if [[ ! -d "$TARGET" ]]; then
  echo "ERROR: TARGET_DIR が存在しません: $TARGET" >&2
  exit 1
fi
TARGET="$(cd "$TARGET" && pwd -P)"
CLAUDE_DIR="$TARGET/.claude"

if [[ ! -d "$CLAUDE_DIR" ]]; then
  echo "INFO: .claude ディレクトリが存在しません: $CLAUDE_DIR — クリーンアップ不要"
  exit 0
fi

# --- 列挙 ---
CANDIDATES=()   # 削除対象のパス
SKIPPED=()      # 触らないもの (理由つき)

if [[ -n "$AGENT" ]]; then
  f="$CLAUDE_DIR/crewvia-worker-${AGENT}.json"
  [[ -f "$f" ]] && CANDIDATES+=("$f")
else
  while IFS= read -r -d '' f; do
    CANDIDATES+=("$f")
  done < <(find "$CLAUDE_DIR" -maxdepth 1 -name 'crewvia-worker-*.json' -print0 2>/dev/null)

  SL="$CLAUDE_DIR/settings.local.json"
  if [[ -f "$SL" ]]; then
    VERDICT="$(python3 -I - "$SL" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    print(f"skip:読めない ({type(e).__name__})"); raise SystemExit
if not isinstance(d, dict):
    print("skip:JSON の object ではない")
elif set(d) != {"systemPrompt"}:
    print("skip:systemPrompt 以外のキーがある (crewvia のものとは見なさない)")
elif not (isinstance(d["systemPrompt"], str) and d["systemPrompt"].startswith("# Worker Identity")):
    print("skip:systemPrompt が crewvia の Worker プロンプトで始まらない")
else:
    print("crewvia")
PYEOF
)" || VERDICT="skip:判定の python が失敗"
    if [[ "$VERDICT" == "crewvia" ]]; then
      if git -C "$TARGET" ls-files --error-unmatch -- ".claude/settings.local.json" >/dev/null 2>&1; then
        SKIPPED+=("$SL — git で tracked (触らない)")
      else
        CANDIDATES+=("$SL")
      fi
    else
      SKIPPED+=("$SL — ${VERDICT#skip:}")
    fi
  fi
fi

for s in "${SKIPPED[@]+"${SKIPPED[@]}"}"; do
  echo "SKIP: $s"
done

if [[ ${#CANDIDATES[@]} -eq 0 ]]; then
  echo "INFO: crewvia の残骸は見つかりません — クリーンアップ不要"
  exit 0
fi

for c in "${CANDIDATES[@]}"; do
  echo "FOUND: $c"
done

if [[ "$MODE" == "list" ]]; then
  echo "(--list: 何も削除していません。削除するときは --apply を付ける。Director がユーザーの了承を得てから)"
  exit 0
fi

# --- --apply: 生きた Worker が居ないことを確かめる (観測できなければ断る) ---
REG="$REPO_ROOT/registry"
ALIVE_OUT=""
# テスト専用の継ぎ目: CREWVIA_MUX_TEST_ISOLATION が立っているときだけ、生きている Worker の一覧を env で差し替える
# (mux の無い CI でも --apply の挙動を試せるように。本番では読まれない = 本番で設定しても無視される)。
if [[ "${CREWVIA_MUX_TEST_ISOLATION:-}" == "1" && -n "${CREWVIA_CLEANUP_TEST_ALIVE+x}" ]]; then
  ALIVE_OUT="$CREWVIA_CLEANUP_TEST_ALIVE"
elif ! ALIVE_OUT="$(python3 "$SCRIPT_DIR/lib_worker_target.py" alive "$REG" 2>/dev/null)"; then
  echo "ERROR: 生きている Worker を観測できませんでした — 何も削除しません" >&2
  exit 3
fi
IFS=',' read -r -a ALIVE <<< "$ALIVE_OUT"
for w in "${ALIVE[@]+"${ALIVE[@]}"}"; do
  [[ -z "$w" ]] && continue
  rec="$REG/workers/$w/target_dir.json"
  [[ -f "$rec" ]] || continue
  td="$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])).get("target_dir"); print(v or "")' "$rec" 2>/dev/null || true)"
  if [[ -n "$td" && "$(cd "$td" 2>/dev/null && pwd -P || true)" == "$TARGET" ]]; then
    echo "ERROR: この repo に生きた Worker が居ます ($w) — 何も削除しません" >&2
    exit 3
  fi
done
# cwd がこの repo 配下の claude プロセス
for p in /proc/[0-9]*; do
  cwd="$(readlink "$p/cwd" 2>/dev/null || true)"
  [[ "$cwd" == "$TARGET" || "$cwd" == "$TARGET"/* ]] || continue
  cmdline="$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null || true)"
  if [[ "$cmdline" == *claude* ]]; then
    echo "ERROR: この repo を cwd にした claude プロセスが居ます (pid ${p#/proc/}) — 何も削除しません" >&2
    exit 3
  fi
done

for c in "${CANDIDATES[@]}"; do
  rm -- "$c"
  echo "✅ 削除: $c"
done
rmdir "$CLAUDE_DIR" 2>/dev/null && echo "✅ 空になった .claude/ を削除: $CLAUDE_DIR" || true
