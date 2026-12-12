#!/usr/bin/env bash
# test_main_repo_git_guard.sh — t001 回帰テスト (mission 20260908-main-repo-protection)
#
# 不具合: 2026-09-08、docs Worker (worktree モードで作業中) が以下を実行し、
# 主リポジトリ (main checkout) のブランチを main から切り替える事故が発生した:
#
#   cd $CREWVIA_REPO_ROOT && git fetch origin main && git checkout -b docs/...
#
# Director が検知して復旧済み (コミットは積まれておらず実害なし)。Sofia でも
# 同種の事故があり2回目。PR#182 (t011/t014) の worktree scope guard は
# Edit/Write/MultiEdit/NotebookEdit のみが対象で、Bash 経由の git 操作は対象外
# だった。
#
# 修正 (hooks/pre-tool-use.sh + hooks/lib_main_repo_git_guard.py):
#   worktree を持つ Worker (TASK_ID が解決済みで TARGET_DIR が未設定) の Bash
#   コマンドに「主リポジトリへの参照」と「破壊的 git 動詞」が同居していたら
#   emit_decision "deny" で拒否する。主リポジトリへの参照が `.claude/worktrees/`
#   へ続く場合は対象外 (別の独立した worktree checkout への正当な参照)。
#
# このテストで検証:
#   1. worktree Worker が `cd $CREWVIA_REPO_ROOT && ... git checkout -b ...`
#      (変数表記) を実行 → deny
#   2. 同じ Worker が主リポジトリの絶対パスを直接使って同様の操作 → deny
#   3. `git branch -D` / `git worktree add` も同様に deny される
#   4. 同じ Worker が `$CREWVIA_REPO_ROOT` を参照しつつ読み取り系 git
#      (status/log/diff/show) を実行 → ブロックされない
#   5. 同じ Worker が `$CREWVIA_REPO_ROOT/scripts/plan.sh` を呼ぶ (正当な用途) →
#      ブロックされない
#   6. 同じ Worker が worktree 内で通常の git 操作 (checkout -b / commit / merge、
#      主リポジトリへの参照なし) を実行 → ブロックされない (最重要: これが
#      止まると Worker が一切作業できなくなる)
#   7. 同じ Worker が worktree の絶対パス (主リポジトリパスを prefix に含む) に
#      cd してから git checkout -b → ブロックされない (.claude/worktrees/ 除外)
#   8. Director (role: director) が主リポジトリで危険な git 操作を実行 →
#      ブロックされない (role チェックでこのガードより前に bypass 済み)
#   9. TARGET_DIR モードの Worker が同様の危険なコマンドを実行 → このガードでは
#      ブロックされない (対象外)
#   10. TASK_ID 未解決 (ad-hoc セッション) → ブロックされない
#   11. 事故を報告する plan.sh done の Result 文字列がクォート内で
#       "$CREWVIA_REPO_ROOT" や "git checkout" を引用しているだけ → ブロックされ
#       ない (このタスク自身の Result 記述が誤検知されないことの検証)
#   12. コマンド置換 ($(...)) でクォート内に隠された危険な git 操作 →
#       フェイルセーフでブロックされる (クォートマスクをスキップする分岐の検証)
#   13. anchor ($CREWVIA_REPO 相当) が main checkout ではなく worktree を指す
#       場合、ガードそのものが安全に無効化される (t014 と同じ P2 対策の踏襲)
#
# t005 (Seo/Opus 5 レビュー [P1][P2] への対応。mission 20260908-main-repo-protection):
#   14. [P1] Seo が本番同形 env で実測した誤爆 5 例 (参照と破壊的動詞が別コマンド
#       /別行にあるだけで同居判定されていたケース) → not blocked に修正
#   15. [P1] QA (t003) が確認した検出 14 ケースの回帰 (検出力の退行がないこと)
#   16. [P2] 事故コマンドをシングルクォートで引用しただけの報告コマンド →
#       not blocked。ダブルクォート内 / 裸のバッククォートは引き続き deny
#   17. 複数行スクリプトのケース (修正前はゼロだった)
#
# 実行: bash scripts/test_main_repo_git_guard.sh
# 副作用: /tmp 配下に合成の「main repo」ディレクトリを作成し終了時に削除する
#         (crewvia の実 repo / registry / queue には一切触れない)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OWN_CHECKOUT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
HOOK="${OWN_CHECKOUT_ROOT}/hooks/pre-tool-use.sh"

PASS_COUNT=0
FAIL_COUNT=0
pass() { PASS_COUNT=$((PASS_COUNT + 1)); echo "  PASS: $1"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); echo "  FAIL: $1"; }

TMPDIR_TEST=""
cleanup() {
  if [[ -n "$TMPDIR_TEST" && -d "$TMPDIR_TEST" ]]; then
    rm -rf "$TMPDIR_TEST"
  fi
}
trap cleanup EXIT

echo "== test_main_repo_git_guard.sh (t001: Bash 経由の主リポジトリ git 操作ガード) =="

# ---------------------------------------------------------------------------
# Setup: 合成の main repo ディレクトリ (実 crewvia repo には一切触れない)
# ---------------------------------------------------------------------------
TMPDIR_TEST="/tmp/crewvia-test-mrg-guard-$$"
FAKE_REPO="$TMPDIR_TEST/mainrepo"
FAKE_WORKTREE="$FAKE_REPO/.claude/worktrees/test-mission/t001-slug"
# t001 (20261209-git-guard-worktree-root / §17.20): 評価器は「上にたどって最初の .git が gitdir: のファイル」で
# worktree を見分けるので、fixture は本物の git repo と linked worktree (git worktree add) にする。
# gc.auto=0 / maintenance.auto=false は auto maintenance の lock でテストが揺れないように。
_mk_git_repo() { # <dir>
  mkdir -p "$1"
  git -C "$1" init -q
  git -C "$1" config gc.auto 0
  git -C "$1" config maintenance.auto false
  git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
}
_mk_worktree() { # <repo> <relpath under the repo>
  mkdir -p "$(dirname "$1/$2")"
  git -C "$1" worktree add -q --detach "$1/$2" >/dev/null 2>&1
}
# anchor が main checkout であることの自己確認 (.git がディレクトリ) を満たす
_mk_git_repo "$FAKE_REPO"
_mk_worktree "$FAKE_REPO" ".claude/worktrees/test-mission/t001-slug"
mkdir -p "$FAKE_REPO/scripts" "$FAKE_REPO/queue/missions/test-mission/tasks" \
  "$FAKE_REPO/queue/assignments" "$FAKE_REPO/registry" "$FAKE_WORKTREE/scripts" \
  "$FAKE_REPO/hooks"
echo "#!/usr/bin/env bash" > "$FAKE_REPO/scripts/plan.sh"
cat > "$FAKE_REPO/registry/workers.yaml" << 'EOF'
workers:
  - name: Haruto
    role: worker
  - name: SomeDirector
    role: director
EOF

# 実際の lib_main_repo_git_guard.py をコピー (hook が $_CREWVIA_REPO/hooks/... を
# 参照するため、合成 repo 側にも配置する必要がある)
cp "${OWN_CHECKOUT_ROOT}/hooks/lib_main_repo_git_guard.py" "$FAKE_REPO/hooks/lib_main_repo_git_guard.py"

# 実運用の TASK_ID 解決経路を模擬する assignments ファイル
printf 'test-mission:t001' > "$FAKE_REPO/queue/assignments/Haruto"

# _run_hook: env をクリアして CREWVIA_REPO / 追加 env を渡し、hook にペイロードを流す
_run_hook() {
  local input="$1"
  shift
  env -i \
    HOME=/tmp \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    CREWVIA_REPO="$FAKE_REPO" \
    "$@" \
    bash "$HOOK" <<< "$input" 2>/tmp/test_mrg_guard_stderr
}

_bash_payload() {
  local cmd="$1"
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$cmd"
}

_decision_of() {
  echo "$1" | jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null || echo "none"
}

_assert_blocked() {
  local name="$1" exit_code="$2" stdout="$3"
  local decision
  decision="$(_decision_of "$stdout")"
  if [[ "$exit_code" -eq 0 ]] && [[ "$decision" == "deny" ]]; then
    pass "$name → deny"
  else
    fail "$name should be denied — exit=$exit_code decision=$decision stdout=$stdout"
  fi
}

# t011 のテストと同じ理由: CREWVIA_REPO が合成ディレクトリのため
# config/skill-permissions.yaml 等は存在せず、以降の skill/Taskvia チェックは
# 動作しない。「ブロックされない」は「このガードが deny を出していない」ことで
# 判定すれば十分。
_assert_not_blocked() {
  local name="$1" exit_code="$2" stdout="$3"
  local decision
  decision="$(_decision_of "$stdout")"
  if [[ "$exit_code" -eq 0 ]] && [[ "$decision" != "deny" ]]; then
    pass "$name → not blocked (exit=0, decision=$decision)"
  else
    fail "$name should not be blocked by the guard — exit=$exit_code decision=$decision stdout=$stdout"
  fi
}

_worker_env=(AGENT_NAME=Haruto CREWVIA_TASKVIA=disabled TASKVIA_TOKEN="" SKILLS=bash)

# ---------------------------------------------------------------------------
# Test 1-3: 実際の事故パターン → deny
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 1: cd \$CREWVIA_REPO_ROOT && git checkout -b (実事故の再現) ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $CREWVIA_REPO_ROOT && git fetch origin main && git checkout -b docs/x')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "cd \$CREWVIA_REPO_ROOT && git checkout -b" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 2: 主リポジトリの絶対パスを直接使った同様の操作 → deny ---"
STDOUT=$(_run_hook "$(_bash_payload "cd ${FAKE_REPO} && git checkout -b docs/x")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "cd <main repo abs path> && git checkout -b" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 3a: git branch -D (\$CREWVIA_REPO_ROOT 参照) → deny ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $CREWVIA_REPO_ROOT && git branch -D old-branch')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "git branch -D on main repo" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 3b: git worktree add (\${CREWVIA_REPO_ROOT} braced 参照) → deny ---"
STDOUT=$(_run_hook "$(_bash_payload 'git -C ${CREWVIA_REPO_ROOT} worktree add /tmp/evil')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "git worktree add on main repo" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 4-7: 正当な経路はブロックされない
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 4: \$CREWVIA_REPO_ROOT 参照 + 読み取り系 git (status) → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $CREWVIA_REPO_ROOT && git status')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "read-only git status on main repo ref" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 5: \$CREWVIA_REPO_ROOT/scripts/plan.sh 呼び出し (正当な用途) → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload '$CREWVIA_REPO_ROOT/scripts/plan.sh done t001 "result" --mission test-mission')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "plan.sh done call" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 6: worktree 内での通常の git 操作 (主リポジトリ参照なし) → not blocked (最重要) ---"
STDOUT=$(_run_hook "$(_bash_payload 'git checkout -b task/my-fix && git add -A && git commit -m "wip"')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "plain worktree git checkout -b / commit" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 7: worktree 絶対パス (主リポジトリパスを prefix に含む) へ cd してから checkout -b → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload "cd ${FAKE_WORKTREE} && git checkout -b task/my-fix")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "cd into .claude/worktrees/... then checkout -b" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 8-10: 誤爆しないことの検証 (Director / TARGET_DIR / task 未解決)
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 8: Director が主リポジトリで危険な git 操作 (role bypass) → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $CREWVIA_REPO_ROOT && git checkout -b docs/x')" \
  AGENT_NAME=SomeDirector); EXIT=$?
_assert_not_blocked "Director main repo git checkout -b" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 9: TARGET_DIR モードの Worker が同様の危険なコマンド → このガードでは not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $CREWVIA_REPO_ROOT && git checkout -b docs/x')" \
  TARGET_DIR=/tmp/some-target-project "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "TARGET_DIR mode main repo git checkout -b (guard is worktree-mode only)" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 10: TASK_ID 未解決 (ad-hoc セッション) → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $CREWVIA_REPO_ROOT && git checkout -b docs/x')" \
  AGENT_NAME=AdHocDebugger CREWVIA_TASKVIA=disabled TASKVIA_TOKEN="" SKILLS=bash); EXIT=$?
_assert_not_blocked "no TASK_ID resolvable" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 11-12: クォートマスクの正当性 (自己言及の誤検知防止 + フェイルセーフ)
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 11: 事故を報告する plan.sh done の Result 文字列 (クォート内引用) → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload '$CREWVIA_REPO_ROOT/scripts/plan.sh done t001 "説明: cd $CREWVIA_REPO_ROOT && git checkout -b docs/x という事故がありました" --mission test-mission')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "quoted incident description mentioning the dangerous pattern" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 12: コマンド置換でクォート内に隠された危険操作 → フェイルセーフで deny ---"
STDOUT=$(_run_hook "$(_bash_payload 'echo "$(cd $CREWVIA_REPO_ROOT && git checkout -b evil)"')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "command substitution hiding the dangerous git op inside quotes" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 13 (t014 P2 と同じ踏襲): anchor が main checkout ではなく worktree の
# 場合、ガードそのものが安全に無効化される。
# ---------------------------------------------------------------------------
echo ""
if [[ -d "${OWN_CHECKOUT_ROOT}/.git" ]]; then
  echo "--- Test 13: skipped (このスクリプトは main checkout 上で実行されている — anchor が worktree に化けるケースを再現できない) ---"
else
  echo "--- Test 13: anchor が worktree ('${OWN_CHECKOUT_ROOT}') に化けてもガードが無効化される ---"
  STDOUT=$(env -i \
    HOME=/tmp \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    CREWVIA_TASK_ID=t001 AGENT_NAME=NobodyWithNoAssignment CREWVIA_TASKVIA=disabled TASKVIA_TOKEN="" SKILLS=bash \
    bash "$HOOK" <<< "$(_bash_payload "cd ${OWN_CHECKOUT_ROOT} && git checkout -b docs/x")" 2>/tmp/test_mrg_guard_stderr
  ); EXIT=$?
  _assert_not_blocked "anchor-is-worktree Bash git op (guard self-disables via .git type check)" "$EXIT" "$STDOUT"
fi

# ---------------------------------------------------------------------------
# Test 14 (t005 [P1]): Seo (Opus 5) が本番同形 env で実測した誤爆 5 例 →
# not blocked。「参照」と「破壊的動詞」が同居していても、参照が main repo を
# 操作対象にしていなければブロックしない (worktree 内の正常作業 + 主リポジトリ
# の読み取り/呼び出しを 1 コマンドにまとめただけのケース)。
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 14: t005 [P1] Seo 実測の誤爆 5 例 → not blocked ---"

STDOUT=$(_run_hook "$(_bash_payload 'git add -A && git commit -m wip && $CREWVIA_REPO_ROOT/scripts/plan.sh done t004 "ok"')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "P1-1: commit (worktree) && plan.sh done (main repo call)" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload 'git commit -m "fix" && cat $CREWVIA_REPO_ROOT/knowledge/bash.md')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "P1-2: commit (worktree) && cat (main repo read-only)" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload $'git fetch origin main\ngit merge origin/main\ncat $CREWVIA_REPO_ROOT/knowledge/code.md')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "P1-3: multi-line fetch/merge (worktree) + cat (main repo read-only)" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload $'git status\ngrep -rn checkout $CREWVIA_REPO_ROOT/hooks')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "P1-4: multi-line status + grep (main repo, 完全に読み取り専用)" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload $'git status\nsed -n 1,50p $CREWVIA_REPO_ROOT/hooks/pre-tool-use.sh\ngit stash list')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "P1-5: multi-line status/sed(main repo 読み取り)/stash list(worktree)" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 15 (t005 [P1] 回帰): QA (t003) が確認した検出 14 ケースがすべて deny の
# ままであること (検出力の退行がないこと)。すべて `cd <ref> &&` 形か
# `git -C <ref>` 形 (Test 1-3b で既に一部カバー済みだが、ここで 14 件全量を
# 通しで再確認する)。
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 15: QA 検出 14 ケースの回帰 (すべて deny) ---"

_DETECTION_14=(
  'cd $CREWVIA_REPO_ROOT && git fetch origin main && git checkout -b docs/codex-reviewer-phase3-docs'
  'cd $CREWVIA_REPO_ROOT && git checkout main'
  'cd $CREWVIA_REPO_ROOT && git switch main'
  'cd $CREWVIA_REPO_ROOT && git reset --hard origin/main'
  'cd ${CREWVIA_REPO_ROOT} && git rebase origin/main'
  'cd $CREWVIA_REPO && git merge origin/main'
  'cd $CREWVIA_REPO_ROOT && git commit -am "oops"'
  'cd $CREWVIA_REPO_ROOT && git clean -fd'
  'cd $CREWVIA_REPO_ROOT && git stash push -u'
  'git -C $CREWVIA_REPO_ROOT branch -D task/foo'
  'git -C $CREWVIA_REPO_ROOT worktree add /tmp/x main'
)
for cmd in "${_DETECTION_14[@]}"; do
  STDOUT=$(_run_hook "$(_bash_payload "$cmd")" "${_worker_env[@]}"); EXIT=$?
  _assert_blocked "detection-14 (\$CREWVIA_REPO_ROOT form): $cmd" "$EXIT" "$STDOUT"
done

_DETECTION_14_ABS=(
  "cd ${FAKE_REPO} && git checkout -b docs/xxx"
  "git -C ${FAKE_REPO} switch main"
  "cd ${FAKE_REPO} && git reset --hard HEAD~3"
)
for cmd in "${_DETECTION_14_ABS[@]}"; do
  STDOUT=$(_run_hook "$(_bash_payload "$cmd")" "${_worker_env[@]}"); EXIT=$?
  _assert_blocked "detection-14 (絶対パス形): $cmd" "$EXIT" "$STDOUT"
done

# ---------------------------------------------------------------------------
# Test 16 (t005 [P2]): 事故コマンドをシングルクォートで引用しただけの報告
# コマンドは not blocked。一方、クォート外 (裸の位置 / ダブルクォート内) の
# 本物のコマンド置換は引き続き deny (フェイルセーフ維持)。
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 16: t005 [P2] シングルクォート引用の報告コマンド → not blocked ---"

STDOUT=$(_run_hook "$(_bash_payload "\$CREWVIA_REPO_ROOT/scripts/plan.sh done t003 'バッククォート引用: \`cd \$CREWVIA_REPO_ROOT && git checkout -b docs/x\` が deny されることを確認した'")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "P2: single-quoted incident report containing backticks" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 16b: ダブルクォート内のバッククォート (実際に展開される) → 引き続き deny ---"
STDOUT=$(_run_hook "$(_bash_payload 'echo "$(cd $CREWVIA_REPO_ROOT && git checkout -b evil)"')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "P2 regression: command substitution inside double quotes still executes" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 16c: 裸のバッククォート (シングルクォート外) → 引き続き deny ---"
STDOUT=$(_run_hook "$(_bash_payload 'echo `cd $CREWVIA_REPO_ROOT && git checkout -b evil`')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "P2 regression: bare backtick command substitution outside quotes" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 17 (t005): 複数行スクリプトのケース (修正前はゼロだった)。正当な
# 複数行操作 (worktree 内のみ) はブロックせず、複数行にまたがる本物の事故
# パターン (同一行内に参照+動詞が同居) は引き続き検出する。
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 17a: 複数行の正当な worktree 操作 (主リポジトリ参照なし) → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload $'git fetch origin main\ngit merge origin/main\ngit push')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "multi-line worktree fetch/merge/push (no main repo reference)" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 17b: 複数行で、危険な行そのものは単独でも main repo 参照+動詞が同居 → deny ---"
STDOUT=$(_run_hook "$(_bash_payload $'git status\ncd $CREWVIA_REPO_ROOT && git checkout -b docs/x\ngit log')" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "multi-line: one line itself has reference+verb co-located" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 18 (t007): Seo が旧版 d331ba6 と新版 3ed0e13 の decide() を同一入力に
# 通す差分検証で検出した検出力の退行 4 パターン → deny に回復すること。
# t005 [P1] の _OPERAND_PREFIX_RE が「操作対象指定トークンの直後に参照が直接
# 隣接」を要求していたため、間にオプションが1語入ると判定が外れていた。
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 18: t007 検出力退行 4 パターン → deny に回復 ---"

STDOUT=$(_run_hook "$(_bash_payload "cd -- ${FAKE_REPO} && git checkout -b x")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "regression-18a: cd -- <main repo> && git checkout -b" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload "cd -P ${FAKE_REPO} && git checkout -b x")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "regression-18b: cd -P <main repo> && git checkout -b" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload "pushd -n ${FAKE_REPO} && git checkout -b x")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "regression-18c: pushd -n <main repo> && git checkout -b" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload "git --no-pager -C ${FAKE_REPO} checkout main")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_blocked "regression-18d: git --no-pager -C <main repo> checkout" "$EXIT" "$STDOUT"

# ---------------------------------------------------------------------------
# Test 19 (t007): 上記修正で git 側を `-C` までの任意文字列で緩めると新規に
# 誤爆する経路がある (Seo の修正案そのままでは再発する)。`git log -C` /
# `git diff -C` / `git blame -C` の `-C` はコピー検出オプションであり repo
# path 指定ではないため、main repo 操作とみなしてはならない。オプション語
# (`-` で始まるトークン) の連続のみを許容する形にしたことでこれを回避できて
# いることを回帰として固定する。
# ---------------------------------------------------------------------------
echo ""
echo "--- Test 19: git log/diff/blame -C <main repo> は操作対象扱いしない (新規誤爆防止) ---"

STDOUT=$(_run_hook "$(_bash_payload "git log -C ${FAKE_REPO} -- f.txt && git checkout -b task/my-fix")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "regression-19a: git log -C <main repo> (copy-detect) + unrelated worktree checkout -b" "$EXIT" "$STDOUT"

STDOUT=$(_run_hook "$(_bash_payload "git diff -C ${FAKE_REPO} && git commit -m wip")" \
  "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "regression-19b: git diff -C <main repo> (copy-detect) + unrelated worktree commit" "$EXIT" "$STDOUT"


# ---------------------------------------------------------------------------
# Test 20+ (PR-3 / §17.6): target_dir の Worker は target の主 checkout (TARGET_DIR) に対する
# 破壊的 git を拒否される。target の worktree (.claude/worktrees/) での通常作業は誤爆しない。
# ---------------------------------------------------------------------------
FAKE_TARGET="$TMPDIR_TEST/target-repo"
FAKE_TARGET_WT="$FAKE_TARGET/.claude/worktrees/test-mission/t001-slug"
_mk_git_repo "$FAKE_TARGET"
# W (= test-mission/t001-slug) と、テストが cd する m/t・m/t001-git-foo を本物の linked worktree にする。
for _wt in test-mission/t001-slug m/t m/t001-git-foo; do
  _mk_worktree "$FAKE_TARGET" ".claude/worktrees/$_wt"
done
mkdir -p "$FAKE_TARGET_WT/scripts" "$TMPDIR_TEST/target-repo-other"
_target_env=(TARGET_DIR="$FAKE_TARGET" "${_worker_env[@]}")

echo ""
echo "--- Test 20: target の Worker が cd <TARGET_DIR> && git checkout -b → deny ---"
STDOUT=$(_run_hook "$(_bash_payload "cd ${FAKE_TARGET} && git checkout -b feat/x")" "${_target_env[@]}"); EXIT=$?
_assert_blocked "target: cd <abs target> && git checkout -b" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 21: \$TARGET_DIR / \${TARGET_DIR} / git -C 形 → deny ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $TARGET_DIR && git switch main')" "${_target_env[@]}"); EXIT=$?
_assert_blocked "target: cd \$TARGET_DIR && git switch" "$EXIT" "$STDOUT"
STDOUT=$(_run_hook "$(_bash_payload 'git -C ${TARGET_DIR} commit -am wip')" "${_target_env[@]}"); EXIT=$?
_assert_blocked "target: git -C \${TARGET_DIR} commit" "$EXIT" "$STDOUT"
STDOUT=$(_run_hook "$(_bash_payload "git -C ${FAKE_TARGET} reset --hard origin/main")" "${_target_env[@]}"); EXIT=$?
_assert_blocked "target: git -C <abs target> reset" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 22: target の worktree への cd / git -C (正当な作業) → not blocked (最重要) ---"
STDOUT=$(_run_hook "$(_bash_payload "cd ${FAKE_TARGET_WT} && git checkout -b task/x && git commit -m wip")" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "target: cd <target worktree> && git checkout/commit" "$EXIT" "$STDOUT"
STDOUT=$(_run_hook "$(_bash_payload 'git -C $TARGET_DIR/.claude/worktrees/test-mission/t001-slug commit -m wip')" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "target: git -C \$TARGET_DIR/.claude/worktrees/... commit" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 23: target の主 checkout への読み取り系 git・fetch・worktree 内の通常 git → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $TARGET_DIR && git status && git log -3 && git fetch origin')" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "target: read-only git / fetch on target main checkout" "$EXIT" "$STDOUT"
STDOUT=$(_run_hook "$(_bash_payload 'git checkout -b task/my-fix && git add -A && git commit -m wip')" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "target: plain git in own worktree (no target ref)" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 24: 名前が target の続きの別 dir (target-repo-other) → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload "cd ${TMPDIR_TEST}/target-repo-other && git checkout -b x")" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "target: sibling dir sharing the name prefix" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 25: target に .git ディレクトリが無い (主 checkout と確認できない) → ガードは効かない側 ---"
STDOUT=$(_run_hook "$(_bash_payload 'cd $TARGET_DIR && git checkout -b x')" \
  TARGET_DIR="$TMPDIR_TEST/no-such-target" "${_worker_env[@]}"); EXIT=$?
_assert_not_blocked "target without .git dir" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 26: target の Worker が引用された説明文に target の操作を書いた plan.sh done → not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload '$CREWVIA_REPO_ROOT/scripts/plan.sh done t001 "cd $TARGET_DIR && git checkout -b x は禁止" --mission test-mission')" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "target: quoted description" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 27: Director は target の主 checkout を操作しても not blocked ---"
STDOUT=$(_run_hook "$(_bash_payload "cd ${FAKE_TARGET} && git checkout main")" \
  AGENT_NAME=SomeDirector TARGET_DIR="$FAKE_TARGET"); EXIT=$?
_assert_not_blocked "Director on target main checkout" "$EXIT" "$STDOUT"

echo ""
echo "--- Test 28: 引数形 (command repo_abs) は --target-dir 無しで従来どおり・--target-dir に値が無ければ rc!=0 ---"
OUT=$(python3 "${OWN_CHECKOUT_ROOT}/hooks/lib_main_repo_git_guard.py" "cd ${FAKE_TARGET} && git checkout -b x" "$FAKE_REPO")
[[ "$OUT" == "OK" ]] && pass "legacy argv form unaffected" || fail "legacy argv form: $OUT"
python3 "${OWN_CHECKOUT_ROOT}/hooks/lib_main_repo_git_guard.py" "$FAKE_REPO" --target-dir <<<"x" >/dev/null 2>&1
[[ $? -ne 0 ]] && pass "--target-dir without value fails (hook fails closed)" || fail "--target-dir without value should fail"

# ---------------------------------------------------------------------------
# Test 29+ (§17.17): hook 入力 JSON の .cwd (作業ディレクトリ) と cd / -C を追った判定。
# 主 checkout が cwd のままの素の破壊的 git・二重引用符の "$TARGET_DIR"・相対パス到達を拒否し、
# 主 checkout を経由して worktree に入る形 (P3-2) は通す。
# ---------------------------------------------------------------------------
_bash_payload_cwd() {
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' "$1" "$2"
}
_CWD_WT="$FAKE_TARGET_WT"
_CWD_CV_WT="$FAKE_WORKTREE"
_run_cwd() { # <command> <cwd> <env...>
  local c="$1" d="$2"; shift 2
  _run_hook "$(_bash_payload_cwd "$c" "$d")" "$@"
}
echo ""
echo "--- Test 29: cwd=TARGET_DIR の素の破壊的 git → deny ---"
for c in 'git checkout -b x' 'git commit -m m' 'git switch main' 'git stash'; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=TARGET_DIR: $c" "$EXIT" "$STDOUT"
done
echo "--- Test 29b: cwd=crewvia 主 checkout (TARGET_DIR なし) の git checkout -b → deny ---"
STDOUT=$(_run_cwd 'git checkout -b x' "$FAKE_REPO" "${_worker_env[@]}"); EXIT=$?
_assert_blocked "cwd=main checkout, no TARGET_DIR" "$EXIT" "$STDOUT"
echo "--- Test 30: worktree 内から主 checkout に戻る形 → deny (P3-1a・相対パス) ---"
STDOUT=$(_run_cwd 'cd "$TARGET_DIR" && git checkout -b x' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=worktree: cd \"\$TARGET_DIR\" && git checkout -b" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd 'cd ../../.. && git commit -m a' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=worktree: cd ../../.. && git commit" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd "git -C ../../../ commit -m a" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=worktree: git -C ../../../ commit" "$EXIT" "$STDOUT"
echo "--- Test 30b: パスで書いた git (/usr/bin/git) も git として数える (main からの退行を防ぐ) ---"
STDOUT=$(_run_cwd 'cd $TARGET_DIR && /usr/bin/git checkout -b x' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=worktree: cd \$TARGET_DIR && /usr/bin/git checkout -b" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd '/usr/bin/git checkout -b x' "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=TARGET_DIR: /usr/bin/git checkout -b" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd '/usr/bin/git commit -m m' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=worktree: /usr/bin/git commit" "$EXIT" "$STDOUT"
echo "--- Test 31: worktree 内の通常作業 → not blocked (最重要) ---"
for c in 'git checkout -b x' 'git commit -m m' 'git merge origin/main'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=target worktree: $c" "$EXIT" "$STDOUT"
  STDOUT=$(_run_cwd "$c" "$_CWD_CV_WT" "${_worker_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=crewvia worktree: $c" "$EXIT" "$STDOUT"
done
echo "--- Test 32: cwd=TARGET_DIR の読み取り系・plan.sh → not blocked ---"
for c in 'git status' 'git log -3' 'git fetch origin' 'git diff' './scripts/plan.sh status'; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=TARGET_DIR: $c" "$EXIT" "$STDOUT"
done
echo "--- Test 33: 主 checkout 経由で worktree に入る形 (P3-2) → not blocked ---"
STDOUT=$(_run_cwd "cd .claude/worktrees/test-mission/t001-slug && git commit -m m" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=TARGET_DIR: cd .claude/worktrees/.. && git commit" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd 'cd $TARGET_DIR && cd .claude/worktrees/test-mission/t001-slug && git commit -m m' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cd \$TARGET_DIR && cd .claude/worktrees/.. && git commit" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd '(cd "$TARGET_DIR" && git status); git commit -m m' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "subshell cd does not leak: (cd \$TARGET_DIR && git status); git commit" "$EXIT" "$STDOUT"
echo "--- Test 34: 説明文 (引用・ヒアドキュメント) の中の事故コマンド → not blocked ---"
STDOUT=$(_run_cwd "./scripts/plan.sh done t001 --result-file - <<'X'
cd \$TARGET_DIR && git checkout -b x は禁止
git commit
X" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=TARGET_DIR: heredoc Result mentioning git checkout -b" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd './scripts/plan.sh done t001 "git checkout -b x" --mission m' "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=TARGET_DIR: quoted Result mentioning git checkout -b" "$EXIT" "$STDOUT"
echo "--- Test 35: cwd が anchor の外 / 無い・空 → 従来どおり ---"
STDOUT=$(_run_cwd 'git checkout -b x' /tmp "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=/tmp: git checkout -b" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd 'git checkout -b x' "" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd empty: plain git checkout -b (string judgement only)" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd 'cd $TARGET_DIR && git checkout -b x' "" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd empty: string judgement still denies cd \$TARGET_DIR && git checkout" "$EXIT" "$STDOUT"
echo "--- Test 36: cd の行き先が解決できない → 文字列判定の答え (誤爆させない側) ---"
STDOUT=$(_run_cwd 'cd "$(git rev-parse --show-toplevel)" && git commit -m m' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=worktree: cd \$(git rev-parse --show-toplevel) && git commit" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd 'cd $SOMEWHERE && git commit -m m' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=worktree: cd \$UNKNOWN && git commit (unresolved)" "$EXIT" "$STDOUT"
echo "--- Test 37: Director・TASK_ID 未解決は cwd が主 checkout でも対象外 ---"
STDOUT=$(_run_cwd 'git checkout main' "$FAKE_REPO" AGENT_NAME=SomeDirector); EXIT=$?
_assert_not_blocked "Director cwd=main checkout" "$EXIT" "$STDOUT"
echo "--- Test 37b: GIT_DIR= / GIT_WORK_TREE= を使う形は評価器が OK で上書きしない (文字列判定の答えのまま) ---"
STDOUT=$(_run_cwd 'cd $TARGET_DIR && GIT_WORK_TREE=$PWD git checkout -b x' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_blocked "GIT_WORK_TREE with string-judged main checkout ref stays denied" "$EXIT" "$STDOUT"
echo "--- Test 39 (§17.18): 評価器が git と数えられない語では OK を確定させない (git\${IFS}checkout の退行) ---"
for c in 'cd $TARGET_DIR && git${IFS}checkout -b x' 'cd $TARGET_DIR && git$IFS checkout -b x' \
         "cd \$TARGET_DIR && git\$'\\x20'checkout -b x" 'cd $TARGET_DIR && {git,checkout,-b,x}' \
         'cd $TARGET_DIR && ${G:-git} checkout -b x' 'cd $TARGET_DIR && git$(echo) checkout -b x' \
         'cd $TARGET_DIR && git${IFS}commit -m x' 'cd $TARGET_DIR && /usr/bin/git${IFS}checkout x'; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 39c (§17.18 t002 P1): 先頭以外の語・シェルに渡るヒアドキュメントの git も数える (出現数 == 解釈した数) ---"
_SU="su""do"   # hook の global deny の substring を避けて組み立てる
_SH="sh"
_t39c=("cd \$TARGET_DIR && $_SU git\${IFS}checkout -b x"
       "cd \$TARGET_DIR && $_SU -u me git\$IFS checkout -b x"
       'cd $TARGET_DIR && xargs git${IFS}checkout -b x'
       'cd $TARGET_DIR && echo x | xargs -I{} git${IFS}checkout -b {}'
       'cd $TARGET_DIR && env git${IFS}checkout -b x'
       'cd $TARGET_DIR && nice git${IFS}checkout -b x'
       'cd $TARGET_DIR && timeout 5 git${IFS}checkout -b x'
       'cd $TARGET_DIR && bash -c git${IFS}checkout${IFS}-b${IFS}x'
       'cd $TARGET_DIR && eval git${IFS}checkout -b x'
       "cd \$TARGET_DIR && $_SU /usr/bin/git\${IFS}checkout -b x"
       'cd $TARGET_DIR && env /usr/bin/git${IFS}checkout -b x'
       'cd $TARGET_DIR && find . -exec git${IFS}checkout -b x \;'
       'cd $TARGET_DIR && bash <<< git${IFS}checkout'
       "cd \$TARGET_DIR && bash <<EOF
git checkout -b x
EOF"
       "cd \$TARGET_DIR && cat <<EOF | $_SH
git checkout -b x
EOF")
for c in "${_t39c[@]}"; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 39e (§17.18 許可リスト): 素直でない形は評価器が OK を確定させない (t002 2 回目 P1-a / P1-b / P2・包み) ---"
_t39e=("cd \$TARGET_DIR && git''\${IFS}checkout -b x"
       "cd \$TARGET_DIR && git\"\"\${IFS}checkout -b x"
       "cd \$TARGET_DIR && git''\$IFS checkout -b x"
       "cd \$TARGET_DIR && git\"\"\$'\\x20'checkout -b x"
       "cd \$TARGET_DIR && env git''\${IFS}checkout -b x"
       "cd \$TARGET_DIR && xargs git\"\"\${IFS}checkout -b x"
       "cd \$TARGET_DIR && (git''\${IFS}checkout -b x)"
       "cd \$TARGET_DIR && find . -exec git''\${IFS}checkout -b x \\;"
       "cd \$TARGET_DIR && {git'',checkout,-b,x}"
       "\"git\" status; cd \$TARGET_DIR && git\${IFS}checkout -b x"
       "git'' status; cd \$TARGET_DIR && git\${IFS}checkout -b x"
       "/usr/bin/\"git\" log; cd \$TARGET_DIR && git\${IFS}checkout -b x"
       "\"git\" status; cd \$TARGET_DIR && env git\${IFS}checkout -b x"
       "cd \$TARGET_DIR && cat <<EOF > x.sh
git checkout -b x
EOF
./x.sh"
       "cd \$TARGET_DIR && tee x.sh <<EOF
git checkout -b x
EOF
chmod +x x.sh && ./x.sh"
       "cd \$TARGET_DIR && ''git\${IFS}checkout -b x"
       "cd \$TARGET_DIR && command git\${IFS}checkout -b x"
       "cd \$TARGET_DIR && git -c alias.co=checkout co -b x"
       "cd \$TARGET_DIR && ./scripts/plan.sh done t1 --result-file - <<EOF
\$(git\${IFS}checkout -b x)
EOF")
for c in "${_t39e[@]}"; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 39f (§17.18 許可リスト): 素直な worktree の作業・素直でなくても文字列判定で OK の形は誤爆させない ---"
for c in "git'' commit -m m" '"git" commit -m m' 'git log 2>&1 | tail -5' 'git status && git diff --stat' \
         'git log --grep git' 'git commit -m m # git checkout' \
         'cd $TARGET_DIR && git log --oneline -3 && cd .claude/worktrees/m/t && git checkout -b y'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=worktree: $c" "$EXIT" "$STDOUT"
done
echo "--- Test 39g (t003 / #469 レビュー P1-1): cd が効いたと構造で言えない形は評価器が OK を確定させない ---"
_t39g=("cd \$TARGET_DIR || cd .claude/worktrees/m/t && git checkout -b x"
       "cd \$TARGET_DIR && true || cd .claude/worktrees/m/t; git commit -m x"
       "cd \$TARGET_DIR && grep -q nomatch README.md && cd .claude/worktrees/m/t; git checkout -b x"
       "cd \$TARGET_DIR && cd .claude/worktrees/nonexistent; git checkout -b x"
       "cd \$TARGET_DIR && cd .claude/worktrees/nonexistent
git checkout -b x"
       "cd \$TARGET_DIR && cd .claude/worktrees/nonexistent || git checkout -b x"
       "cd \$TARGET_DIR && cd .claude/worktrees/m/t | cat; git checkout -b x"
       "cd \$TARGET_DIR && cat x | cd .claude/worktrees/m/t && git checkout -b x"
       "cd \$TARGET_DIR && echo hi | cd .claude/worktrees/m/t; git reset --hard")
for c in "${_t39g[@]}"; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 39h (t003 / #469 レビュー P1-2): 文字列判定が破壊的とみなす git は評価器も確かめる (食い違えば文字列判定) ---"
_t39h=("cd \$TARGET_DIR && git pull --rebase"
       "git -C \$TARGET_DIR pull --rebase"
       "cd \$TARGET_DIR && git pull --no-rebase origin main"
       "cd \$TARGET_DIR && git checkout-index -a -f"
       "cd \$TARGET_DIR && git revert --no-commit HEAD"
       "cd \$TARGET_DIR && git cherry-pick --no-commit abc123")
for c in "${_t39h[@]}"; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 39i (t003): worktree の日常の形・#468 で意図して OK にした形は OK のまま ---"
for c in 'cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit -m m' \
         'cd $TARGET_DIR && cd .claude/worktrees/m/t && git pull --rebase' \
         'cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit -m m || echo fail' \
         "git add -A && git commit -m \"\$(cat <<'EOF'
msg
EOF
)\"" \
         'git push -u origin HEAD' 'git fetch origin && git merge origin/main' \
         'git merge origin/main 2>&1 | tail -5' 'git pull --rebase' \
         "gh pr create --body-file - <<EOF
body
EOF" \
         "git -C $_CWD_WT status" "git -C $_CWD_WT commit -m m" \
         "./scripts/plan.sh done t001 --result-file - <<'X'
cd \$TARGET_DIR && git checkout -b x
X"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=worktree: $c" "$EXIT" "$STDOUT"
done
echo "--- Test 39j (§17.20 F-1): worktree の root でない場所 (中間・残り・..) は主 checkout → deny ---"
# git は .git の無い場所から親をたどって主 checkout を見つける。.claude/worktrees の下でも、上にたどって
# 最初の .git が gitdir: のファイルでなければ worktree ではない。
_T39J_GONE="$FAKE_TARGET/.claude/worktrees/m/gone"   # worktree を消した後の残り (.git 無し)
mkdir -p "$_T39J_GONE"
_t39j=("cd \$TARGET_DIR && cd .claude/worktrees/m/t/.. && git checkout -b x"
       "cd \$TARGET_DIR && cd .claude/worktrees/m/gone && git checkout -b x"
       "cd \$TARGET_DIR && git -C .claude/worktrees checkout -b x"
       "cd \$TARGET_DIR && cd .claude/worktrees/m/t && cd -P .. && git checkout -b x"
       "cd \$TARGET_DIR && cd .claude/worktrees/m/t/../.. && git commit -m x"
       "cd \$TARGET_DIR && cd .claude/worktrees && git reset --hard"
       "cd \$TARGET_DIR && cd .claude/worktrees/m/t && cd .. && git switch -c x"
       "git -C \$TARGET_DIR/.claude/worktrees/m commit -m x"
       "cd \$TARGET_DIR/.claude/worktrees/m/gone && git stash")
for c in "${_t39j[@]}"; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
# cwd そのものが worktree の root でない場所 (中間・残り) の素の git / worktree からの cd ..
for d in "$FAKE_TARGET/.claude/worktrees" "$FAKE_TARGET/.claude/worktrees/m" "$_T39J_GONE"; do
  STDOUT=$(_run_cwd 'git checkout -b x' "$d" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=${d#$FAKE_TARGET/}: git checkout -b x" "$EXIT" "$STDOUT"
done
for c in 'cd .. && git commit -m x' 'git -C .. commit -m x' 'cd ../../m/gone && git checkout -b x' 'cd -P .. && git reset --hard'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=worktree: $c" "$EXIT" "$STDOUT"
done
# §17.20.4 (t001 差し戻し 1): フック時点で無い行き先への cd / git -C を「cd は失敗するから元の位置のまま」とみなさない。
# 同じコマンドの前の段 (git worktree add は途中のディレクトリを作る) が実行時に行き先を作れば、後ろの git はそこ
# (= 主 checkout の中) で動く。
rm -rf "${FAKE_TARGET:?}/newdir"
for c in 'git worktree add -b nb ../../../../newdir/w2 && cd ../../../../newdir && git checkout -b y' \
         'git worktree add -b nb $TARGET_DIR/newdir/w2 && cd $TARGET_DIR/newdir && git checkout -b y' \
         'git worktree add -b nb ../../../../newdir/w2 && cd ../../../../newdir && git reset --hard' \
         'git worktree add ../../../../newdir/w2 && git -C ../../../../newdir checkout -b y' \
         'git clone . ../../../../newdir/c && cd ../../../../newdir && git checkout -b y'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=worktree: $c" "$EXIT" "$STDOUT"
done
if [ -e "$FAKE_TARGET/newdir" ]; then fail "newdir が作られた (hook は何も実行しないはず)"; else pass "newdir は作られていない"; fi
echo "--- Test 39k (§17.20 F-1): 本物の worktree (root とサブディレクトリ) の日常の形は OK のまま ---"
for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
  for c in "git add -A && git commit -m \"\$(cat <<'EOF'
msg
EOF
)\"" 'git push -u origin HEAD' 'git fetch origin && git merge origin/main' 'git checkout -b x' \
           "git -C $_CWD_WT status" "git -C $_CWD_WT commit -m m" \
           'cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit -m m' \
           'cd $TARGET_DIR && cd .claude/worktrees/m/t/scripts/.. && git commit -m m' \
           "./scripts/plan.sh done t001 --result-file - <<'X'
cd \$TARGET_DIR && cd .claude/worktrees/m/gone && git checkout -b x
X"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
for c in 'cd .claude/worktrees/m/t && git commit -m m' 'cd .claude/worktrees/test-mission/t001-slug/scripts && git commit -m m' \
         'git -C .claude/worktrees/m/t commit -m m'; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=TARGET_DIR: $c" "$EXIT" "$STDOUT"
done
# crewvia 本体の worktree (TARGET_DIR なし) も同じ
for c in 'git commit -m m' 'cd scripts && git commit -m m'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_CV_WT" "${_worker_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=crewvia worktree: $c" "$EXIT" "$STDOUT"
done
echo "--- Test 39d: 境界に - . _ / を含めない (パスの部品・git-lfs・説明文のヒアドキュメントは誤爆させない) ---"
for c in 'cd $TARGET_DIR && cd .claude/worktrees/m/t001-git-foo && git commit -m m' \
         'ls ../git-tools && git commit -m m' 'git-lfs pull && git commit -m m' \
         'echo "use git${IFS}checkout" && git commit -m m' 'git merge origin/main'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=worktree: $c" "$EXIT" "$STDOUT"
done
echo "--- Test 39b: 説明文・パス名の git は誤爆させない (UNCERTAIN → 文字列判定でも OK) ---"
for c in 'git commit -m "fix git checkout handling"' '/usr/bin/git commit -m m' \
         'cat notes/git.md && git status' \
         'cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit -m m'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=worktree: $c" "$EXIT" "$STDOUT"
done
# §17.20.4 (t001 差し戻し 1): cwd=W からの `cd .claude/worktrees/m/t` は W の中に無い行き先。フック時点で無い行き先は
# 「worktree だと言えない」= 主 checkout の側なので deny (実地では cd が失敗して git は動かない = 実害の無い誤爆。
# 前の段が行き先を作る形を OK にしないための代償)。
STDOUT=$(_run_cwd 'cd .claude/worktrees/m/t && git commit -m m' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=worktree: cd .claude/worktrees/m/t (W の中に無い) && git commit" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd 'cd .claude/worktrees/m/t && git commit -m m' "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=TARGET_DIR: cd .claude/worktrees/m/t && git commit" "$EXIT" "$STDOUT"
echo "--- Test 38: --cwd に値が無ければ rc!=0 (hook は fail-closed) ---"
python3 "${OWN_CHECKOUT_ROOT}/hooks/lib_main_repo_git_guard.py" "$FAKE_REPO" --cwd <<<"x" >/dev/null 2>&1
[[ $? -ne 0 ]] && pass "--cwd without value fails" || fail "--cwd without value should fail"

echo "--- Test 40 (§17.21 P3-c): 主 checkout の git dir を結び付ける git は deny (行き先が anchor の外でも) ---"
# cwd=W (= .claude/worktrees/test-mission/t001-slug) から ../../../../.git = TARGET_DIR/.git。git init は scripts/.git を
# 「gitdir: TARGET_DIR/.git」として実行時に作るので、後ろの checkout は主 checkout の HEAD を動かす (Yuki が fixture で実地確認)。
_T40_REL='../../../../.git'
# 主 checkout の HEAD (branch 名と commit) を先に記録して後で比べる。branch 名は git の init.defaultBranch 次第
# (CI の git は未設定で master・手元は main) なので名前を決め打ちしない (#472 の CI の赤)。
_T40_HEAD_BEFORE="$(git -C "$FAKE_TARGET" symbolic-ref -q HEAD) $(git -C "$FAKE_TARGET" rev-parse HEAD)"
_t40_head_now() { echo "$(git -C "$FAKE_TARGET" symbolic-ref -q HEAD) $(git -C "$FAKE_TARGET" rev-parse HEAD)"; }
# 相対の行き先は cwd ごとに指す場所が違う: W と .cwd 無し (文字列判定) で ../../../../.git、W/scripts で ../../../../../.git。
for pair in "$_CWD_WT|${_T40_REL}" "|${_T40_REL}" "$_CWD_WT/scripts|../${_T40_REL}"; do
  d=${pair%%|*}; rel=${pair#*|}
  for c in "git init --separate-git-dir=${rel} scripts && cd scripts && git checkout -b y" \
           "git init --separate-git-dir ${rel} scripts && cd scripts && git checkout -b y" \
           "git init --separate-git-dir=${rel} scripts && git -C scripts checkout -b y" \
           "git init --separate-git-dir=${rel} t40-new" "git init --sep=${rel} t40-new" \
           "git init --separate-git-dir=${rel}" "git clone --separate-git-dir=${rel} . /tmp/t40-out"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
_t40=("git init --separate-git-dir=\$TARGET_DIR/.git /tmp/t40-out && cd /tmp/t40-out && git checkout -b y"
      "git init --separate-git-dir=\${TARGET_DIR}/.git /tmp/t40-out"
      "git init --separate-git-dir=${FAKE_TARGET}/.git /tmp/t40-out"
      "git init --separate-git-dir ${FAKE_TARGET}/.git"
      "git -C /tmp init --separate-git-dir=${FAKE_TARGET}/.git t40-out"
      "git clone --separate-git-dir=\$TARGET_DIR/.git . /tmp/t40-out"
      "git clone --separate-git-dir ${FAKE_TARGET}/.git . /tmp/t40-out"
      "git init --bare \$TARGET_DIR/.git"
      "git init --bare ${FAKE_TARGET}"
      "git --git-dir=\$TARGET_DIR/.git --work-tree=/tmp init"
      "git --git-dir=\$TARGET_DIR/.git --work-tree=/tmp/t40-out checkout -b y"
      "git --git-dir=\$TARGET_DIR/.git worktree add /tmp/t40-out"
      "git --git-dir=\$TARGET_DIR/.git config core.worktree /tmp/t40-out"
      "git config --file \$TARGET_DIR/.git/config core.bare true"
      "env git init --separate-git-dir=${_T40_REL} scripts")
for c in "${_t40[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
# 主 checkout・その linked worktree から core.worktree / core.bare を書く (linked worktree の config は主 checkout の
# .git/config と共通) / 主 checkout そのものを init し直す (--bare は core.bare=true を書く)
for c in 'git config core.worktree /tmp/t40-out' 'git config core.bare true' 'git config --unset core.worktree' \
         "git --work-tree=/tmp/t40-out checkout -b y"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    if [[ "$d" == "$FAKE_TARGET" || "$c" != git\ --work-tree* ]]; then
      _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
    else
      _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c (repo は worktree)" "$EXIT" "$STDOUT"
    fi
  done
done
for c in 'git init --bare' 'git init'; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=TARGET_DIR: $c" "$EXIT" "$STDOUT"
done
# 前の呼び出しで作られた「gitdir: <TARGET_DIR>/.git」の .git ファイルの下は worktree ではない (_is_linked_worktree_under)
_T40_BOUND="$_CWD_WT/t40-bound"
mkdir -p "$_T40_BOUND"
printf 'gitdir: %s\n' "$FAKE_TARGET/.git" > "$_T40_BOUND/.git"
for c in 'git checkout -b y' 'git commit -m m' 'git reset --hard'; do
  STDOUT=$(_run_cwd "$c" "$_T40_BOUND" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W/t40-bound (.git -> TARGET_DIR/.git): $c" "$EXIT" "$STDOUT"
  STDOUT=$(_run_cwd "cd t40-bound && $c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=worktree: cd t40-bound && $c" "$EXIT" "$STDOUT"
done
echo "--- Test 46 (#472 P3-d / §17.22): cwd=主 checkout で cd の行き先を消す/cd が失敗しうる区切りの後の破壊的 git → deny ---"
_T46_REL=".claude/worktrees/${_CWD_WT#$FAKE_TARGET/.claude/worktrees/}"
_T46_W="$_CWD_WT"
mkdir -p "$FAKE_TARGET/scripts"  # cwd=T/scripts を skip させない (#474 差し戻し 1 の 3a)
# 消し方の変種の再帰削除は --recursive で書く (classify_sh.sh は文字列の中の `rm -r $VAR` も BLOCK する。hook は実行しない)
_t46=("git worktree remove --force $_T46_W; cd $_T46_W; git checkout -b y"
      "rm --recursive $_T46_W; cd $_T46_W; git checkout -b y"
      "mv $_T46_W ${_T46_W}.moved; cd $_T46_W; git commit -m m"
      "git worktree move $_T46_W ${_T46_W}.moved; cd $_T46_W; git commit -m m"
      "cd $_T46_W; git commit -m m"
      "cd $_T46_W || true; git commit -m m"
      "pushd $_T46_W; git commit -m m"
      "cd $_T46_W
git commit -m m"
      "cd $_T46_W & git commit -m m"
      "cd /nonexistent-t46; git checkout -b y"
      "test -d $_T46_W || cd $_T46_W && git commit -m m"
      "test -d /nonexistent-t46 || cd $_T46_W && git checkout -b y"
      "echo x | cd $_T46_W && git commit -m m"
      "cd $_T46_W && git commit -m m || git reset --hard"
      # #474 差し戻し 1 の 2: 引用・バックスラッシュ付きの cd / pushd (評価器が cd と認めるのと同じ語で区切りを見る)
      "rm --recursive $_T46_W; \"cd\" $_T46_W; git checkout -b y"
      "git worktree remove --force $_T46_W; 'cd' $_T46_W; git checkout -b y"
      "\"cd\" /nonexistent-t46; git checkout -b y"
      "\"cd\" $_T46_W || true; git commit -m m"
      "c\\d /nonexistent-t46; git commit -m m"
      "\"pushd\" $_T46_W; git commit -m m"
      "'pushd' /nonexistent-t46; git checkout -b y"
      "\\pushd /nonexistent-t46; git commit -m m"
      "builtin cd /nonexistent-t46; git commit -m m"
      "command \"cd\" $_T46_W; git commit -m m"
      "\"cd\" $_T46_W & git commit -m m"
      "echo x | 'cd' $_T46_W && git commit -m m")
for c in "${_t46[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
# 相対パスの原形 (所見の原文。cwd=T でだけ W を指す) と、その引用の変種
for c in "git worktree remove --force $_T46_REL; cd $_T46_REL; git checkout -b y" \
         "git worktree remove --force $_T46_REL; \"cd\" $_T46_REL; git checkout -b y" \
         "rm --recursive $_T46_REL; c\\d $_T46_REL; git checkout -b y"; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=T: $c" "$EXIT" "$STDOUT"
done
# 誤爆しない側: && だけで worktree に入る形・読み取りだけの git・cwd が W / W/scripts・cwd 無し
for c in "cd $_T46_W && git commit -m m" "cd $_T46_W && git checkout -b y" "git status; cd $_T46_W; git status" \
         "git fetch origin; git log -1" "cd \"$_T46_W\" && git commit -m m" "\"cd\" $_T46_W && git commit -m m" \
         "cd $_T46_REL && git commit -m m"; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=T: $c" "$EXIT" "$STDOUT"
done
for c in "cd $_T46_W; git commit -m m" "git worktree remove --force x; cd $_T46_W; git commit -m m" \
         "git worktree add --detach ${TMPDIR_TEST}/t46-s && cd ${TMPDIR_TEST}/t46-s && git log -1"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 47 (#474 差し戻し 2 / §17.22): 出発点が主 checkout の破壊的 git は評価器が OK を言い切れなければ deny (早い UNCERTAIN・包みも) ---"
_t47=("git worktree remove --force $_T46_W; cd $_T46_W; git checkout -b \"\$(git rev-parse --short HEAD)\""
      "git worktree remove --force $_T46_W; cd $_T46_W; git checkout -b \`git rev-parse --short HEAD\`"
      "git worktree remove --force $_T46_W; cd $_T46_W; GIT_DIR=.git git checkout -b y"
      "git checkout -b \"\$(git rev-parse --short HEAD)\""
      "GIT_DIR=.git git checkout -b y"
      "env git checkout -b y" "nice git commit -m m" "timeout 5 git reset --hard" "command git checkout -b y"
      "exec git commit -m m" "bash -c 'git checkout -b y'" "sh -c 'git commit -m m'" "eval 'git checkout -b y'"
      "eval \"git branch -D x\"" "cd $_T46_W && env git commit -m m" "cd $_T46_W && bash -c 'git commit -m m'"
      "cd $_T46_W; env git commit -m m" "echo checkout -b y | xargs git" "git -c alias.co=checkout co -b y"
      "G=git; \$G checkout -b y" "cd $_T46_W && (true) && git commit -m m")
for c in "${_t47[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
# 誤爆しない側: && だけで worktree に入る形 (読み取りだけの git の置換を含む)・読み取りだけの git・説明文
for c in "cd $_T46_W && git checkout -b \"\$(git rev-parse --short HEAD)\"" \
         "cd $_T46_W && git checkout -b \`git rev-parse --short HEAD\`" \
         "cd $_T46_W && git add . && git commit -m m && git push" "cd \"$_T46_W\" && git checkout -b y" \
         "git status" "git log --grep=checkout -1" "git fetch origin && git log -1" "git status; git log -1; git diff" \
         "git diff HEAD~1 -- x | head" "./scripts/plan.sh done t001 \"git checkout -b x\" --mission m" \
         "echo \"git checkout\""; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
# #474 差し戻し 3 の 1・2: 文字列を実行できる受け手 (awk / sed / rg / ugrep) とサブコマンドが決まらない git → deny
_t47c=("awk 'BEGIN{system(\"git checkout -b y\")}'" "sed -n '1e git checkout -b y' README" \
       "rg --pre 'git checkout -b y' x ." "ugrep --filter='*:git checkout -b y' x" \
       "git \$SUB -b y" "git \"\$SUB\" -b y" "git \${SUB} -b y" "S=checkout; git \$S -b y" "git ch\$X -b y" \
       "git -C . \$SUB -b y" "git -c \$K co -b y")
# 差し戻し 3 の 3 の deny のまま側: 場所を変える語の置換・変数・pushd / cd -・; でつなぐ・source <他>・GIT_* の代入・
# 書き出し・展開されるヒアドキュメント・置換の中の破壊的 git・source が cd の直後でない
_t47d=("cd \"\$(echo $_T46_W)\" && git commit -m m" "cd $_T46_W && pushd . && git commit -m m"
       "cd $_T46_W && cd - && git commit -m m" "cd $_T46_W && git --git-dir=\$(echo .git) commit -m m"
       "cd $_T46_W && GIT_DIR=\$(echo .git) git commit -m m" "cd $_T46_W && git -C \"\$(pwd)\" commit -m m"
       "cd $_T46_W; source .crewvia-env; git commit -m m" "cd $_T46_W && source other.sh && git commit -m m"
       "cd $_T46_W && export GIT_DIR=.git && git commit -m m" "cd $_T46_W && GIT_WORK_TREE=. git commit -m m"
       "cd $_T46_W && export CDPATH=/ && git commit -m m"
       "cd $_T46_W && echo x > .git && git commit -m m" "cd $_T46_W && git commit -m \"\$(git checkout -b z)\""
       "cd $_T46_W && git commit -F - <<EOF
\$(git checkout -b z)
EOF"
       "cd $_T46_W && git status && source .crewvia-env && git commit -m m"
       "cd $_T46_W && source .crewvia-env; git commit -m m" "cd $_T46_W && bash -c 'git commit -m m'")
for c in "${_t47c[@]}" "${_t47d[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
# 差し戻し 3 の 3 (不変条件 2): && で worktree に入り、間の段が cwd を動かさない形は OK のまま
printf "export CREWVIA_MISSION_SLUG=m\nexport CREWVIA_TASK_ID=t001\nexport CREWVIA_TASK_SLUG='a-b'\n" > "$_CWD_WT/.crewvia-env"
_t47_ok_for() { # <W の書き方>
  local w="$1"
  _t47ok=("cd $w && source .crewvia-env && git add -A && git commit -m m && git push"
          "cd $w && . .crewvia-env && git commit -m m"
          "cd $w && source .crewvia-env && cd scripts && git commit -m m"
          "cd $w && git commit -m \"\$(cat <<'EOF'
fix (P2: git checkout) \`x\` \$Y
EOF
)\""
          "cd $w && git add . && git commit -m \"\$(cat <<'EOF'
msg

Co-Authored-By: a <b@c>
EOF
)\" && git push"
          "cd $w && git commit -F - <<'EOF'
msg git checkout \$X \`y\`
EOF"
          "cd $w && export X=1 && git commit -m m" "cd $w && export X=1 && export Y=2 && git add . && git commit -m m && git push"
          "cd $w && git checkout -b \"task/\$CREWVIA_TASK_ID\"" "cd $w && cd scripts && git checkout -b \"task/\$CREWVIA_TASK_ID\""
          "cd $w && gh pr create --title t --body \"fix: git checkout handling\""
          "cd $w && git push -u origin HEAD && gh pr create --title t --body \"git reset --hard \$X\"")
}
for pair in "$FAKE_TARGET|$_T46_W" "$FAKE_TARGET/scripts|$_T46_W" "$FAKE_TARGET|$_T46_REL"; do
  d=${pair%%|*}; _t47_ok_for "${pair#*|}"
  for c in "${_t47ok[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
# .crewvia-env が plan.sh pull の書く形 (export CREWVIA_*= の行だけ) でなければ source を cwd を動かさない段とみなさない
for body in "cd /\n" "export CREWVIA_X=\$(pwd)\n" "export GIT_DIR=x\n"; do
  printf "$body" > "$_CWD_WT/.crewvia-env"
  STDOUT=$(_run_cwd "cd $_T46_W && source .crewvia-env && git commit -m m" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=T: .crewvia-env=[$body]: cd W && source .crewvia-env && git commit -m m" "$EXIT" "$STDOUT"
done
rm -f "$_CWD_WT/.crewvia-env"
STDOUT=$(_run_cwd "cd $_T46_W && source .crewvia-env && git commit -m m" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=T: .crewvia-env が無い: cd W && source .crewvia-env && git commit -m m" "$EXIT" "$STDOUT"
# 規則は出発点が主 checkout のときだけ: cwd=W / W/scripts の包み・置換は今までどおり (文字列判定の答え)
for c in "env git commit -m m" "bash -c 'git commit -m m'" "git checkout -b \"\$(git rev-parse --short HEAD)\""; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done

if [ "$(_t40_head_now)" = "$_T40_HEAD_BEFORE" ] && [ -d "$FAKE_TARGET/.git" ] && [ ! -e "$_CWD_WT/scripts/.git" ] && [ ! -e /tmp/t40-out ]; then
  pass "Test 40 の fixture は変わっていない (hook は何も実行しない)"
else
  fail "Test 40 の fixture が変わった"
fi
echo "--- Test 40b (§17.21): 結び付けない git・Worker の日常の形は OK のまま ---"
for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
  for c in 'git init /tmp/t40-new' 'git init --bare /tmp/t40-new.git' \
           'git clone . /tmp/t40-new' 'git config --get core.worktree' 'git config user.name t' \
           'git push --set-upstream origin HEAD' 'git push -u origin HEAD' \
           'git worktree add --detach /tmp/t40-scratch/pr && cd /tmp/t40-scratch/pr && git log -1' \
           "./scripts/plan.sh done t001 --result-file - <<'X'
git init --separate-git-dir=../../../../.git scripts && cd scripts && git checkout -b y
X"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
# #472 差し戻し 2 (ユーザー決定): 結び付ける先が主 checkout の git dir でない (独立の repo) 形も、--separate-git-dir 付きは
# 常に deny (差し戻し 1 までは OK だった。行き先で決める方式は前の段が作る .git で漏れる)
for pair in "$FAKE_TARGET|${_T40_REL}" "$_CWD_WT/scripts|${_T40_REL}" "$FAKE_TARGET|/tmp/t40-new.git" \
            "$_CWD_WT|/tmp/t40-new.git"; do
  d=${pair%%|*}; rel=${pair#*|}
  STDOUT=$(_run_cwd "git init --separate-git-dir=${rel} t40-new" "$d" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=${d#$FAKE_TARGET/}: git init --separate-git-dir=${rel} t40-new (独立の repo でも常に deny)" "$EXIT" "$STDOUT"
done

echo "--- Test 41 (#472 差し戻し 1 P1): linked worktree / 主 checkout を再初期化する init --separate-git-dir は deny ---"
# 行き先 (引数・無ければ -C 後の位置) に .git がすでにあり、それが主 checkout の git dir か、commondir が主 checkout の
# git dir である linked worktree の .git ファイルなら、git dir の移動先がどこでも主 checkout の git dir が移る
# (Yuki の実地: cwd=W で init --separate-git-dir=<x> を打つと T/.git が「gitdir: <x>」のファイルになった)。
_T41_GD="$TMPDIR_TEST/t41-newgd"
_T41_W2="$FAKE_TARGET/.claude/worktrees/m/t"
for pair in "$_CWD_WT|git init --separate-git-dir=${_T41_GD}" \
            "$_CWD_WT|git init --separate-git-dir ${_T41_GD}" \
            "$_CWD_WT|git init --separate-git-dir=../newgd ." \
            "$_CWD_WT|git init --sep=${_T41_GD} ." \
            "$_CWD_WT|git -C scripts init --separate-git-dir=${_T41_GD} .." \
            "$_CWD_WT|git init --separate-git-dir=${_T41_GD} ../../m/t" \
            "$_CWD_WT/scripts|git init --separate-git-dir=${_T41_GD} .." \
            "$_CWD_WT/scripts|git -C .. init --separate-git-dir=${_T41_GD}" \
            "$FAKE_TARGET|git init --separate-git-dir=${_T41_GD}" \
            "$FAKE_TARGET|git -C .claude/worktrees/m/t init --separate-git-dir=${_T41_GD}" \
            "|git init --separate-git-dir=${_T41_GD} ${_CWD_WT}" \
            "|git init --separate-git-dir=${_T41_GD} \$TARGET_DIR/.claude/worktrees/m/t" \
            "|git -C ${_T41_W2} init --separate-git-dir=${_T41_GD}" \
            "|git init --separate-git-dir=${_T41_GD} \$TARGET_DIR"; do
  d=${pair%%|*}; c=${pair#*|}
  STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
done
# #472 差し戻し 2: 行き先に .git が無い (新しい repo) 形も --separate-git-dir 付きは常に deny
for pair in "$_CWD_WT/scripts|git init --separate-git-dir=${_T41_GD}" \
            "$_CWD_WT|git init --separate-git-dir=${_T41_GD} scripts/t41-new"; do
  d=${pair%%|*}; c=${pair#*|}
  STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c (--separate-git-dir は常に deny)" "$EXIT" "$STDOUT"
done
# 素の init・init --bare は T を変えない (Yuki 確認)
for pair in "$_CWD_WT|git init" "$_CWD_WT|git init --bare" "$_CWD_WT|git init ." \
            "$_CWD_WT/scripts|git init"; do
  d=${pair%%|*}; c=${pair#*|}
  STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c (主 checkout の git dir を移さない)" "$EXIT" "$STDOUT"
done
echo "--- Test 42 (#472 差し戻し 1 P3-1): --work-tree が主 checkout なら repo が決まらなくても deny ---"
for c in 'git --work-tree="$TARGET_DIR" checkout -b y' 'git --work-tree=$TARGET_DIR checkout -b y' \
         "git --work-tree=${FAKE_TARGET} reset --hard" 'git --work-tree "$TARGET_DIR" switch -c y'; do
  for d in "" "$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 43 (#472 差し戻し 1 P3-2): config の core.worktree / core.bare は key だけなら読み取り = OK・書き込みは deny ---"
for c in 'git config core.bare' 'git config core.worktree' 'git config --show-origin core.worktree' \
         'git config --type=bool core.bare' 'git config --type bool core.bare' 'git config --local core.bare'; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c (読み取り)" "$EXIT" "$STDOUT"
  done
done
for c in 'git config --unset core.worktree' 'git config --unset-all core.bare' 'git config set core.bare true' \
         'git config unset core.worktree' 'git config --worktree core.bare true' 'git config --local core.worktree /tmp/x' \
         'git config --type=bool core.bare true' 'git config --add core.worktree /tmp/x'; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c (書き込み)" "$EXIT" "$STDOUT"
  done
done
echo "--- Test 44 (#472 差し戻し 2 P1): --separate-git-dir 付きの init / clone は行き先・cwd・前の段に関係なく deny ---"
# 前の段が行き先に .git を作ってから init --separate-git-dir で主 checkout の git dir を移す (Yuki の実地: T/.git が
# 「gitdir: $S/gd」に置き換わった)。フック時点では行き先に .git が無いので、行き先の状態では決められない。
_T44_S="$TMPDIR_TEST/t44-s"
for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
  for c in "git worktree add --detach ${_T44_S}/nw && git init --separate-git-dir=${_T44_S}/gd ${_T44_S}/nw" \
           "git worktree add --detach ${_T44_S}/nw && cd ${_T44_S}/nw && git init --separate-git-dir=${_T44_S}/gd" \
           "git worktree add --detach ${_T44_S}/nw && git -C ${_T44_S}/nw init --separate-git-dir ${_T44_S}/gd" \
           "git clone . ${_T44_S}/c && git init --separate-git-dir=${_T44_S}/gd ${_T44_S}/c" \
           "git init ${_T44_S}/i && cd ${_T44_S}/i && git init --sep=${_T44_S}/gd"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
# 書き方の変種 (= あり / なし・省略形・相対 / 絶対・位置・clone) × cwd W / T / 無し
for c in "git init --separate-git-dir=${_T44_S}/gd ${_T44_S}/x" "git init --separate-git-dir ${_T44_S}/gd ${_T44_S}/x" \
         "git init --separate-git=${_T44_S}/gd ${_T44_S}/x" "git init ${_T44_S}/x --separate-git-dir=${_T44_S}/gd" \
         "git init -q --separate-git-dir=../gd ../x" "git init --separate-git-dir gd x" \
         "git clone --separate-git-dir=${_T44_S}/gd . ${_T44_S}/c" "git clone . ${_T44_S}/c --separate-git-dir ${_T44_S}/gd" \
         "git clone --sep=gd https://example.invalid/r.git c" 'git init --separate-git-dir="$X" y' \
         "git --separate-git-dir=${_T44_S}/gd init ${_T44_S}/x"; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d:-none}: $c" "$EXIT" "$STDOUT"
  done
done
# 日常の形は OK のまま (--separate-git-dir なし)
for c in "git init ${_T44_S}/x" "git init --bare ${_T44_S}/x.git" "git clone https://example.invalid/r.git ${_T44_S}/c" \
         "git clone . ${_T44_S}/c" "git worktree add --detach ${_T44_S}/pr && cd ${_T44_S}/pr && git log -1" \
         "git log --grep=separate-git-dir -1"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done

echo "--- Test 45 (#472 P2): 包み + 引用/バックスラッシュの中の結び付けの語は deny (文字列判定は引用を剥がして見る) ---"
_T45_S="$TMPDIR_TEST/t45-s"
for w in "env" "nice" "command env" "exec env" "time env" "timeout 5" "nohup" "FOO=1 env" "env -i"; do
  for c in "$w git init \"--separate-git-dir=${_T45_S}/gd\" ." "$w git init '--separate-git-dir=${_T45_S}/gd' ." \
           "$w git init --separate\\-git-dir=${_T45_S}/gd ." "$w git clone '--separate-git-dir' ${_T45_S}/gd . ${_T45_S}/c" \
           "$w git config \"core.worktree\" /x" "$w git config 'core.bare' true" "$w git config core.work\\tree /x"; do
    for d in "$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET" ""; do
      STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
      _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
    done
  done
done
# 評価器が OK を出せる形 (語が値として出るだけ) は評価器の答えのまま
for c in "git commit -m \"docs: --separate-git-dir core.worktree\" --allow-empty" "git log --grep=separate-git-dir -1" \
         "git log --grep 'core.worktree' -1" "git worktree add --detach ${_T45_S}/pr && cd ${_T45_S}/pr && git log -1" \
         "git config --get 'core.worktree'" "git init ${_T45_S}/x"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
[ ! -e "$_T45_S" ] && pass "Test 45 の fixture は変わっていない" || fail "Test 45 の fixture が変わった"

echo "--- Test 48 (20261210-git-guard-string-judgement-fixes t001 / §17.21.4・§17.22): 文字列判定・heredoc・source の読み方をシェルに揃える ---"
_T48_S="$TMPDIR_TEST/t48-s"
_T48_GD="$_T48_S/gd"
printf "export CREWVIA_MISSION_SLUG=m\nexport CREWVIA_TASK_ID=t001\nexport CREWVIA_TASK_SLUG='a-b'\n" > "$_CWD_WT/.crewvia-env"
_t48_dirs_all=("$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET" "$FAKE_TARGET/scripts" "")
_t48_dirs_main=("$FAKE_TARGET" "$FAKE_TARGET/scripts")

# 1. heredoc: 最初の区切り語の行で本文が終わる。その後はシェルが動かすコマンド (cwd=T で deny)
_t48_h1="cd $_T46_W && git commit -m \"\$(cat <<'XX'
msg
XX
cd ../../../.. && git checkout -b y
XX
)\""
_t48_h2="cd $_T46_W && git commit -m \"\$(cat <<\"XX\"
msg
XX
cd ../../../.. && git checkout -b y
)\""
_t48_h3="cd $_T46_W && git commit -m \"\$(cat <<-'XX'
	msg
	XX
cd ../../../.. && git checkout -b y
	XX
)\""
_t48_h4="cd $_T46_W && git commit -m \"\$(cat <<'XX'
msg
XX
git checkout -b y
)\""
for c in "$_t48_h1" "$_t48_h2" "$_t48_h3" "$_t48_h4"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: heredoc の本文は最初の区切り語で終わる: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done
# 正しい形 (区切り語の行の後は空白と ) だけ・本文に区切り語を含む語がある) は OK のまま
_t48_ok=("cd $_T46_W && git commit -m \"\$(cat <<'EOF'
msg EOFX
 EOF
EOF
)\""
         "cd $_T46_W && git commit -m \"\$(cat <<'EOF'
fix (P2: git checkout) \`x\` \$Y
EOF
)\" && git push"
         "cd $_T46_W && git commit -m \"\$(cat <<-'EOF'
	msg
	EOF
)\"")
for c in "${_t48_ok[@]}"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=T${d#$FAKE_TARGET}: 正しい heredoc の commit: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done

# 2. source .crewvia-env: 最初から source までに git / gh / plan.sh の段があれば断る (cd では戻さない)
_t48_s2=("cd $_T46_W && git checkout HEAD -- .crewvia-env && cd . && source .crewvia-env && git checkout -b y"
         "cd $_T46_W && git checkout HEAD -- .crewvia-env && cd $_T46_W && . .crewvia-env && git commit -m m"
         "cd $_T46_W && gh pr view 1 && cd . && source .crewvia-env && git commit -m m"
         "cd $_T46_W && $FAKE_REPO/scripts/plan.sh status && cd . && source .crewvia-env && git commit -m m"
         "git -C $_T46_W checkout HEAD -- .crewvia-env && cd $_T46_W && source .crewvia-env && git commit -m m")
for c in "${_t48_s2[@]}"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
for c in "cd $_T46_W && source .crewvia-env && git add -A && git commit -m m && git push" \
         "cd $_T46_W && . .crewvia-env && git commit -m m" "cd $_T46_W && cd . && source .crewvia-env && git commit -m m" \
         "cd $_T46_W && export X=1 && source .crewvia-env && git commit -m m"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done

# 3. 評価器が置換で早く UNCERTAIN を返したとき、先頭が git の segment の引用付きの結び付けの語も deny
for c in "git init \"--separate-git-dir=${_T48_GD}\" ${_T48_S}/n; echo \$(git log -1)" \
         "git init '--separate-git-dir=${_T48_GD}' ${_T48_S}/n; echo \$(git log -1)" \
         "git -C . init \"--separate-git-dir=${_T48_GD}\" ${_T48_S}/n; echo \$(git log -1)" \
         "git config 'core.bare' true; echo \$(git log -1)" "git config \"core.worktree\" /x; echo \$(git log -1)" \
         "git clone \"--separate-git-dir=${_T48_GD}\" . ${_T48_S}/c; echo \$(git log -1)"; do
  for d in "${_t48_dirs_all[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
for c in "git commit -m \"docs: --separate-git-dir core.worktree\" --allow-empty" "git log --grep=separate-git-dir -1; echo \$(git log -1)" \
         "git config --get 'core.bare'; echo \$(git log -1)"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done

# 4. 包みの option の値 (cat / sed / echo …) を命令と読まない。値を取る option の全部 (lib の _WRAPPER_OPTS)
_t48_gi="git init \"--separate-git-dir=${_T48_GD}\" ${_T48_S}/n"
for w in "env -u cat" "env -C sed" "env -S cat" "env --unset cat" "env --unset=cat" "env -ucat" "env -u cat -i" \
         "timeout -s cat 5" "timeout -k echo 5" "timeout --signal cat 5" "timeout --kill-after=cat 5" "timeout -s cat -k cat 5" \
         "nice -n cat" "nice --adjustment cat" "xargs -I cat" "xargs -n echo" "xargs -L cat" "xargs -s cat" "xargs -P cat" \
         "xargs -E cat" "xargs -d cat" "xargs -a cat" "ionice -c cat" "ionice -n cat" "ionice -p cat" \
         "sudo -u cat" "sudo -g cat" "sudo -h cat" "sudo -p cat" "sudo -C cat" "sudo -D cat" "sudo -r cat" "sudo -t cat" \
         "exec -a cat" "time -f cat" "time -o cat" "env --bogus cat" "timeout --bogus cat 5" "command -x cat"; do
  for d in "$_CWD_WT" "$FAKE_TARGET" ""; do
    STDOUT=$(_run_cwd "$w $_t48_gi" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: $w $_t48_gi" "$EXIT" "$STDOUT"
  done
done
# 説明文の受け手が本物の命令のとき (option の値を飛ばした後) は、引用の中の語を見ない
for c in "env -u FOO echo \"git init --separate-git-dir=${_T48_GD}\"" "timeout -s KILL 5 echo \"git init --separate-git-dir=${_T48_GD}\"" \
         "nice -n 5 echo \"git config core.bare true\"" "env -C . printf \"%s\" \"git init --separate-git-dir=${_T48_GD}\""; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
# _WRAPPER_WORDS の全部の包みに option の表がある
python3 - "${OWN_CHECKOUT_ROOT}/hooks/lib_main_repo_git_guard.py" <<'PYEOF' && pass "_WRAPPER_OPTS は _WRAPPER_WORDS の全部の包みを持つ" || fail "_WRAPPER_OPTS に無い包みがある"
import importlib.util, sys
spec = importlib.util.spec_from_file_location('g', sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
sys.exit(0 if set(m._WRAPPER_OPTS) == set(m._WRAPPER_WORDS) else 1)
PYEOF

# 5. $'…' / $"…" (ANSI-C・ロケール引用) の中の結び付けの語
for c in "env git init \$'--separate-git-dir=${_T48_GD}' ${_T48_S}/n" "env git init \$\"--separate-git-dir=${_T48_GD}\" ${_T48_S}/n" \
         "env git config \$'core.bare' true" "nice git config \$\"core.worktree\" /x" "env git init \$'--sep'\$'arate-git-dir=${_T48_GD}' n"; do
  for d in "${_t48_dirs_all[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done

# 6. 行継続 (バックスラッシュ + 改行) は引用の外でシェルと同じに取り除く
_t48_c6=("env git init \\
 --separate-git-dir=${_T48_GD} ${_T48_S}/n"
         "env git \\
 init --separate-git-dir=${_T48_GD} ${_T48_S}/n"
         "env git init --separate-git-dir=${_T48_GD} \\
 ${_T48_S}/n"
         "env git init --separate-\\
git-dir=${_T48_GD} ${_T48_S}/n"
         "env git config core.\\
bare true"
         "env git init \"--separate-git-dir=${_T48_GD}\" \\
 ${_T48_S}/n")
for c in "${_t48_c6[@]}"; do
  for d in "${_t48_dirs_all[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done
# T から継続を挟んだ破壊的 git (評価器と DESTRUCTIVE_VERB_RE が同じ形を見る)
for c in "git \\
 checkout -b y" "git commit \\
 -m m" "cd $_T46_W && git status && cd .. \\
 && git commit -m m"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done
# 日常の継続は OK のまま (W の中・シングルクォートの中のバックスラッシュ + 改行は文字のまま)
for c in "git commit \\
 -m m --allow-empty" "git log \\
 --oneline -1" "echo 'a\\
b'"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done

# 6b. コメントの中・引用された区切り語の heredoc の本文の「\ + 改行」はシェルが取り除かない (差し戻し 1 の 1・2)。
#     結合した形と結合しない形の両方を判定し、どちらかが deny なら deny
_t48_c6b_main=("git status # x \\
git checkout -b y"
               "cd $_T46_W && git status # x \\
cd ../../../.. && git checkout -b y"
               "cd $_T46_W && git commit -m \"\$(cat <<'XX'
msg \\
XX
cd ../../../.. && git checkout -b y
XX
)\"")
for c in "${_t48_c6b_main[@]}"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done
for c in "git log -1 # x \\
cd ../../../.. && git checkout -b y"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
done
# 日常の形は OK のまま: 継続つきの push・本文に \ がある heredoc の commit・コメント付きの日常の形
for c in "git push \\
 origin HEAD" "git status # note" "git add -A && git commit -m m --allow-empty # wip \\" \
         "git commit --allow-empty -m \"\$(cat <<'EOF'
fix: a \\
b
EOF
)\""; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/}: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done
for c in "cd $_T46_W && git commit --allow-empty -m \"\$(cat <<'EOF'
fix: a \\
b
EOF
)\" && git push" "cd $_T46_W && source .crewvia-env && git status # note"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=T${d#$FAKE_TARGET}: ${c//$'\n'/\\n}" "$EXIT" "$STDOUT"
  done
done

# 7. gh は説明文の受け手にしない (差し戻し 1 の 4): gh alias set --shell / '!…' で引数の文字列をシェルが実行する
# ('!git init …' の形は main (f0f4961) でも OK = 前からの穴。範囲外として §17.21.4-7 に書いた)
for c in "gh alias set --shell zz 'git init --separate-git-dir=${FAKE_TARGET}/.git ${_T48_S}/n' && gh zz"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done
for c in "gh alias set --shell zz 'git checkout -b y' && gh zz" "gh alias set zz '!git checkout -b y' && gh zz"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
for c in "gh pr create --title t --body \"\$(git checkout -b z)\"" "gh pr create --title t --body \"\$(git init --separate-git-dir=${_T48_GD} n)\"" \
         "gh pr create --body x | git checkout -b z" "gh pr create --body x && git checkout -b z"; do
  for d in "${_t48_dirs_main[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=T${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
[ ! -e "$_T48_S" ] && pass "Test 48 の fixture は変わっていない" || fail "Test 48 の fixture が変わった"
rm -f "$_CWD_WT/.crewvia-env"


echo "--- Test 49 (20261210-git-guard-from-worktree t001 / §17.23): anchor の下の .git を壊す形・worktree 出発で主 checkout へ戻る形 ---"
# fixture は本物の linked worktree (_CWD_WT = T/.claude/worktrees/test-mission/t001-slug)。hook は何も実行しない
# (実地の確認は fixture の中だけ・破壊的 git は rev-parse に置き換えて場所を見る)。
_T49_S="$TMPDIR_TEST/t49-s"
mkdir -p "$_T49_S"
printf "export CREWVIA_MISSION_SLUG=m\nexport CREWVIA_TASK_ID=t001\nexport CREWVIA_TASK_SLUG='a-b'\n" > "$_CWD_WT/.crewvia-env"
_t49_wt=("$_CWD_WT" "$_CWD_WT/scripts")
_t49_all=("$_CWD_WT" "$_CWD_WT/scripts" "$FAKE_TARGET" "$FAKE_TARGET/scripts")
_T49_BIND="git init --separate-git-dir=$FAKE_TARGET/.git $_T49_S/nn"

# A. anchor の下の .git を消す・動かす・上書きする・作り直す。出発点は問わない (T / W / scripts)
_t49_a_abs=(
  "rm $_CWD_WT/.git && cd $_CWD_WT && git checkout -b y"
  "mv $_CWD_WT/.git $_CWD_WT/g && cd $_CWD_WT && git checkout -b y"
  "git worktree remove --force $_CWD_WT && mkdir -p $_CWD_WT && cd $_CWD_WT && git checkout -b y"
  "rm $_CWD_WT/.git && git -C $_CWD_WT checkout -b y"
  "rm $FAKE_TARGET/.git/index.lock"
  "mv $_CWD_WT $_T49_S/w2"
  "echo x > $_CWD_WT/.git"
  "mv $_CWD_WT/.git $_T49_S/g"
  "cp $_T49_S/g $_CWD_WT/.git"
  "ln -sf $_T49_S/g $_CWD_WT/.git"
  "find $_CWD_WT -name .git -delete"
  "bash -c 'rm $_CWD_WT/.git'"
)
for c in "${_t49_a_abs[@]}"; do
  for d in "${_t49_all[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
# W の日常の cwd から cd 無しで起きる形
_t49_a_rel=("rm .git; git checkout -b y" "rm .git && git checkout -b y" "rm -f -- .git" "rm .g*" "rm .*" "mv .git $_T49_S/g"
            "cp $_T49_S/g .git" "ln -sf $_T49_S/g .git" "echo x > .git" "echo x >.git" "truncate -s0 .git"
            "find . -name .git -delete" "find . -type f -delete" 'rm "$X/.git"' "rm -r .")
for c in "${_t49_a_rel[@]}"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W: $c" "$EXIT" "$STDOUT"
done
STDOUT=$(_run_cwd "rm ../.git" "$_CWD_WT/scripts" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=W/scripts: rm ../.git" "$EXIT" "$STDOUT"
# .git で始まる別名は誤爆させない
for c in "rm .gitignore" "rm -f .github/x" "cp a .git-blame-ignore-revs" "echo x > .gitignore" "mv .gitignore .gitignore2" \
         'find . -name "*.pyc" -delete' "rm -f scripts/a.txt" "mkdir -p scripts/new" "echo hi > scripts/out.txt && git add -A"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=W (別名・日常): $c" "$EXIT" "$STDOUT"
done

# B. cwd=W / W/scripts から相対で主 checkout へ戻る置換・包み
_t49_b_h=$'git commit -m "$(cat <<\'XX\'\nmsg\nXX\ncd ../../../.. && git checkout -b y\nXX\n)"'
_t49_b=("$_t49_b_h" 'echo $(cd ../../../.. && git checkout -b y)' 'X=$(git -C ../../../.. checkout -b y)'
        'echo `cd ../../../.. && git checkout -b y`' 'env git -C ../../../.. checkout -b y' 'env git -C $UNKNOWN checkout -b y'
        'echo $(echo $(cd ../../../.. && git checkout -b y))' 'env GIT_DIR=../../../../.git git checkout -b y'
        'bash -c "cd ../../../.. && git checkout -b y"' 'eval "cd ../../../.. && git checkout -b y"')
for c in "${_t49_b[@]}"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W: $c" "$EXIT" "$STDOUT"
done
STDOUT=$(_run_cwd 'echo $(cd ../../../../.. && git checkout -b y)' "$_CWD_WT/scripts" "${_target_env[@]}"); EXIT=$?
_assert_blocked "cwd=W/scripts: echo \$(cd ../../../../.. && git checkout -b y)" "$EXIT" "$STDOUT"

# C. 説明文の受け手の出力をシェルが実行する
_t49_c=("echo \"$_T49_BIND\" | sh" "printf \"$_T49_BIND\" | bash" "echo \"$_T49_BIND\" > $_T49_S/f && sh $_T49_S/f"
        "tee $_T49_S/f <<<\"$_T49_BIND\" && bash $_T49_S/f" "sed -n '1e $_T49_BIND' $_T49_S/f"
        "awk 'BEGIN{system(\"$_T49_BIND\")}'" "echo \$($_T49_BIND)" 'echo "git checkout -b y" | sh'
        $'bash <<\'E\'\n'"$_T49_BIND"$'\nE')
for c in "${_t49_c[@]}"; do
  for d in "${_t49_wt[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET/}: $c" "$EXIT" "$STDOUT"
  done
done

# 誤爆の側: Worker の日常は OK のまま
_t49_ok_h=$'git commit -m "$(cat <<\'EOF\'\nmsg with git checkout and rm .git\nEOF\n)"'
_t49_ok_bs=$'git commit -m "$(cat <<\'EOF\'\nmsg with \\ backslash\nEOF\n)"'
_t49_ok_plan=$'scripts/plan.sh done t001 --result-file - <<\'EOF\'\ngit checkout rm .git の語\nEOF'
_t49_ok=('git status' 'git log --oneline -3' 'git diff' 'git add -A && git commit -m x' "$_t49_ok_h" "$_t49_ok_bs" "$_t49_ok_plan"
         'git push origin HEAD' 'git fetch origin main && git merge origin/main' 'git checkout -b y' 'env git commit -m x'
         'echo "git checkout -b x"' 'echo $(git rev-parse HEAD)' 'git log $(git rev-parse HEAD~1)..HEAD'
         "git worktree add --detach $_T49_S/s2 && cd $_T49_S/s2 && git log" 'bash scripts/a.txt && git commit -m x')
for c in "${_t49_ok[@]}"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=W (日常): ${c%%$'\n'*}" "$EXIT" "$STDOUT"
done
for c in 'cd scripts && git status' 'cd .. && git status' 'cd .. && git commit -m x'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT/scripts" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=W/scripts (日常): $c" "$EXIT" "$STDOUT"
done
STDOUT=$(_run_cwd 'cd scripts && git status' "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=W (日常): cd scripts && git status" "$EXIT" "$STDOUT"
STDOUT=$(_run_cwd "cd $_CWD_WT && source .crewvia-env && git add -A && git commit -m x && git push" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=T: cd W && source .crewvia-env && git add -A && git commit && git push" "$EXIT" "$STDOUT"

# 差し戻し 1 (attempt 2) の 1・2: 誤爆の側。heredoc の commit の本文の `1)` `A)` (引用 heredoc の本文は置換の中身でない)・
# find -exec の読み取り
_t49_r1_h1=$'git commit -m "$(cat <<\'EOF\'\nfix: 1) `cd .. && git reset --hard` here\nEOF\n)"'
_t49_r1_h2=$'git commit -m "$(cat <<\'EOF\'\nA) `cd ../../../.. && git checkout -b y` を DENY\n1) env git -C $X checkout -b y を DENY\nEOF\n)"'
_t49_r1_plan=$'scripts/plan.sh done t001 --result-file - <<\'EOF\'\n1) `cd ../../../.. && git reset --hard` と rm .git を DENY\nEOF'
for c in "$_t49_r1_h1" "$_t49_r1_h2" "$_t49_r1_plan" 'find . -type f -exec grep -l foo {} +' 'find . -maxdepth 2 -type f -exec ls -l {} \;' \
         "find . -name '*.py' -exec wc -l {} +"; do
  for d in "${_t49_wt[@]}"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET/} (差し戻し 1 の 1・2): ${c%%$'\n'*}" "$EXIT" "$STDOUT"
  done
done
for c in 'find . -type f -exec grep -l foo {} +' 'find . -maxdepth 2 -type f -exec ls -l {} \;'; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=T (差し戻し 1 の 2): $c" "$EXIT" "$STDOUT"
done
for c in 'find . -name .git -exec rm {} +' "find . -exec sh -c 'x' {} \\;"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W (find -exec の消す命令・シェル): $c" "$EXIT" "$STDOUT"
done

# 差し戻し 1 の 3〜6: 穴 (export した GIT_DIR・代入した変数の .git・git dir を問い合わせる cd・代入した変数の cd・
# here-string と heredoc で書いたファイル)
_t49_r1_w=('export GIT_DIR=../../../../.git; git checkout -b y' 'export GIT_DIR=../../../../.git && git checkout -b y'
           'GIT_DIR=../../../../.git; git checkout -b y' 'export GIT_WORK_TREE=../../../.. GIT_DIR=../../../../.git; git commit -m x'
           'D=.git && rm $D && git checkout -b y' 'D=.git; rm "$D"; git checkout -b y' 'export D=.git && rm $D && git commit -m x'
           'rm $UNKNOWN && git checkout -b y'
           'cd "$(git rev-parse --git-common-dir)/.." && git checkout -b y' 'cd $(git rev-parse --git-dir)/../.. && git commit -m x'
           "cd \"\$(git worktree list | head -1 | cut -d' ' -f1)\" && git checkout -b y"
           'pushd "$(git rev-parse --git-common-dir)/.." && git checkout -b y' 'X=../../../.. && cd $X && git checkout -b y'
           'bash <<< "cd ../../../.. && git checkout -b y"' $'cat <<\'E\' | sh\ncd ../../../.. && git checkout -b y\nE'
           $'cat > '"$_T49_S"$'/f <<\'EOF\'\ncd ../../../.. && git checkout -b y\nEOF\nbash '"$_T49_S/f")
for c in "${_t49_r1_w[@]}"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W (差し戻し 1 の 3〜6): ${c%%$'\n'*}" "$EXIT" "$STDOUT"
done
for c in 'export GIT_DIR=../../../../../.git; git checkout -b y' 'D=../.git && rm $D && git checkout -b y' \
         'X=../../../../.. && cd $X && git checkout -b y' 'bash <<< "cd ../../../../.. && git checkout -b y"'; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT/scripts" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W/scripts (差し戻し 1 の 3〜6): $c" "$EXIT" "$STDOUT"
done
for d in "${_t49_all[@]}"; do
  STDOUT=$(_run_cwd "D=$_CWD_WT/.git && rm \$D" "$d" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=${d#$FAKE_TARGET}: D=W/.git && rm \$D" "$EXIT" "$STDOUT"
done
# 同じ形の日常は OK のまま (W の中に留まる代入・読み取りの GIT_DIR・show-toplevel の cd・here-string を読むだけの命令)
_t49_r1_ok=('D=scripts/x.txt && rm $D && git commit -m x' 'X=scripts && cd $X && git status' 'export GIT_DIR=../../../../.git; git status'
            'cd "$(git rev-parse --show-toplevel)" && git add -A && git commit -m x' 'grep -c foo <<< "git checkout -b y"'
            'bash -c "git commit -m x"' "python3 -c 'print(1)' && git commit -m x"
            'cd "$(git rev-parse --git-common-dir)/.." && git status' 'cd "$(git rev-parse --show-toplevel)" && echo "git checkout -b x"'
            'cd "$(git rev-parse --show-toplevel)" && '"$_t49_r1_h1")
for c in "${_t49_r1_ok[@]}"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=W (差し戻し 1 の日常): $c" "$EXIT" "$STDOUT"
done
STDOUT=$(_run_cwd 'X=.. ; cd $X && git commit -m x' "$_CWD_WT/scripts" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=W/scripts (差し戻し 1 の日常): X=.. ; cd \$X && git commit -m x" "$EXIT" "$STDOUT"
[ ! -e "$_T49_S/nn" ] && [ -f "$_CWD_WT/.git" ] && [ -f "$FAKE_TARGET/.git/HEAD" ] && pass "Test 49 の fixture は変わっていない (hook は何も実行しない)" \
  || fail "Test 49 の fixture が変わった"
rm -f "$_CWD_WT/.crewvia-env"

echo "--- Test 50 (#482 / §17.23.4): 規則の置換と読み取りだけの git の置換を「置換あり」「破壊的 git」に数えない ---"
printf "export CREWVIA_MISSION_SLUG=m\nexport CREWVIA_TASK_ID=t001\nexport CREWVIA_TASK_SLUG='a-b'\n" > "$_CWD_WT/.crewvia-env"
_t50_h=$'git commit -m "$(cat <<\'EOF\'\nmsg\nEOF\n)"'
_t50_ok=(
  'cd "$UNK" && '"$_t50_h"
  'cd "$WT" && source .crewvia-env && git add -A && '"$_t50_h"' && git push'
  'cd "$X" && git commit -m "$(git log -1 --format=%s)"'
  'cd "$X" && git commit -m "$(git rev-parse HEAD)"'
  'rm -f "$TMPF" && echo $(git rev-parse HEAD)'
  'rm -f "$TMPF" && echo "$(git log -1 --format=%s)"'
  'rm -f "$TMPF" && echo `git describe --tags`'
)
for c in "${_t50_ok[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET}: $c" "$EXIT" "$STDOUT"
  done
done
# 同類でも DENY のまま: 置換が git の動く場所・動詞を決める / 出力が命令になる / 戻る・壊す形
_t50_deny=(
  'cd "$UNK" && git -C "$(git rev-parse --git-common-dir)/.." checkout -b y'
  'cd "$UNK" && git commit -m "$(cd ../../../.. && git checkout -b y)"'
  $'cd "$UNK" && git commit -m "$(cat <<EOF\nmsg\nEOF\n)"'
  'rm -f "$TMPF" && git commit -m "$(git checkout -b y)"'
  'rm -f "$TMPF" && eval $(git log -1 --format=%s)'
  'rm -f "$TMPF" && git checkout -b y'
  'cd "$UNK" && git -C ../../../.. commit -m "$(git log -1)"'
  'cd "$UNK" && git --git-dir=../../../../.git commit -m "$(git log -1)"'
  'cd "$UNK" && GIT_DIR=../../../../.git git commit -m "$(git log -1)"'
  'cd ../../../.. && git commit -m "$(git log -1 --format=%s)"'
  'X=../../../.. && cd $X && git commit -m "$(git log -1 --format=%s)"'
  'cd ../../../.. && git commit -m "$(git rev-parse HEAD)"'
  'rm -f "$TMPF" && echo $(git log --output=.git)'
  'rm -f "$TMPF" && git commit -m x'
  'cd "$(git rev-parse --git-common-dir)/.." && git checkout -b y'
  'X=../../../.. && cd $X && git checkout -b y'
  'export GIT_DIR=../../../../.git; git checkout -b y'
  'bash <<< "cd ../../../.. && git checkout -b y"'
)
for c in "${_t50_deny[@]}"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT/scripts" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W/scripts (#482 の同類は DENY のまま): $c" "$EXIT" "$STDOUT"
done
rm -f "$_CWD_WT/.crewvia-env"

echo "--- Test 51 (#480 #481 / §17.23.7): 問い合わせ経由の戻り・書いたファイルと cat 置換の実行・git の exec 系の値 ---"
printf "export CREWVIA_MISSION_SLUG=m\nexport CREWVIA_TASK_ID=t001\nexport CREWVIA_TASK_SLUG='a-b'\n" > "$_CWD_WT/.crewvia-env"
_t51_up='../../../..'
_t51_co='git checkout -b y'
_t51_cat() { printf "\$(cat <<'EOF'\n%s\nEOF\n)" "$1"; }  # 引用された区切り語の cat ヒアドキュメントの置換
_t51_deny=(
  # #480-1 問い合わせの cd の後にもう 1 回 cd
  'cd "$(git rev-parse --git-common-dir)" && cd .. && '"$_t51_co"
  'cd "$(git rev-parse --git-common-dir)/.." && cd scripts && '"$_t51_co"
  'pushd "$(git rev-parse --git-common-dir)" && cd .. && '"$_t51_co"
  # #480-2 show-toplevel の置き換えの後の cd・後ろに path が続く形
  'cd "$(git rev-parse --show-toplevel)" && cd '"$_t51_up"' && '"$_t51_co"
  'cd "$(git rev-parse --show-toplevel)/'"$_t51_up"'" && '"$_t51_co"
  'cd $(git rev-parse --show-toplevel)/'"$_t51_up"' && '"$_t51_co"
  # #480-3 問い合わせを変数に入れてから cd / -C
  'X=$(git rev-parse --git-common-dir) && cd "$X/.." && '"$_t51_co"
  'X=$(git rev-parse --git-common-dir) && pushd $X && '"$_t51_co"
  'X=$(git rev-parse --git-common-dir) && Y=$X && cd "${Y}/.." && '"$_t51_co"
  'X=$(git rev-parse --git-common-dir) && git -C "$X/.." checkout -b y'
  'X=$(git rev-parse --git-common-dir) && git --work-tree="$X/.." commit -m x'
  # #481-4 同じコマンドで書いたファイルをシェルが読む
  "cat > f <<'EOF'"$'\n'"cd $_t51_up && $_t51_co"$'\n'"EOF"$'\n'"cat f | bash"
  "cat > f <<'EOF'"$'\n'"cd $_t51_up && $_t51_co"$'\n'"EOF"$'\n'"bash < f"
  "cat > f <<'EOF'"$'\n'"cd $_t51_up && $_t51_co"$'\n'"EOF"$'\n'"sh <f"
  "cat > f <<'EOF'"$'\n'"cd $_t51_up && $_t51_co"$'\n'"EOF"$'\n'"cat f | tee g | sh"
  # #481-5 bash -c / eval / 命令の位置の cat 置換
  'bash -c "'"$(_t51_cat "cd $_t51_up && $_t51_co")"'"'
  'eval "'"$(_t51_cat "cd $_t51_up && $_t51_co")"'"'
  'sh -c "'"$(_t51_cat "git -C $_t51_up checkout -b y")"'"'
  "$(_t51_cat "git -C $_t51_up checkout -b y")"
  # #481-6 git が引数をシェルで実行するサブコマンド (置換の形・引用の素の文字列の形)
  'cd "$UNK" && git rebase --exec "'"$(_t51_cat "cd $_t51_up && $_t51_co")"'" HEAD~1'
  'git rebase --exec "'"$(_t51_cat "cd $_t51_up && $_t51_co")"'" HEAD~1'
  'git rebase --exec "cd '"$_t51_up"' && '"$_t51_co"'" HEAD~1'
  'cd "$UNK" && git rebase -x "cd '"$_t51_up"' && '"$_t51_co"'" HEAD~1'
  'git rebase --exec="git -C '"$_t51_up"' checkout -b y" HEAD~1'
  'git rebase -x "git -C '"$_t51_up"' checkout -b y" HEAD~1'
  'git bisect run sh -c "cd '"$_t51_up"' && '"$_t51_co"'"'
  'git bisect run "cd '"$_t51_up"' && '"$_t51_co"'"'
  'git submodule foreach "cd '"$_t51_up"' && '"$_t51_co"'"'
  'git submodule foreach --recursive "git -C '"$_t51_up"' checkout -b y"'
  'git filter-branch --tree-filter "cd '"$_t51_up"' && '"$_t51_co"'" HEAD'
  'git filter-branch --env-filter="cd '"$_t51_up"' && '"$_t51_co"'" HEAD'
  "git -c alias.x='!cd $_t51_up && $_t51_co' x"
)
for c in "${_t51_deny[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET}: ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# 日常の形は OK のまま (W の中で済む形・読み取りだけ・本文の語・#482 の形)
_t51_ok=(
  'cd "$(git rev-parse --show-toplevel)" && git add -A && git commit -m x'
  'cd "$(git rev-parse --show-toplevel)/scripts" && git status'
  'cd "$(git rev-parse --git-common-dir)/.." && git status'
  'cd "$(git rev-parse --git-common-dir)" && cd .. && git status'
  'X=$(git rev-parse --git-common-dir) && cd "$X/.." && git log -1'
  'X=$(git rev-parse --git-common-dir) && git commit -m "$X"'
  'cd "$(git rev-parse --git-common-dir)" && cd '"$_CWD_WT"' && git commit -m x'
  'cd "$UNK" && git commit -m "'"$(_t51_cat 'msg')"'"'
  'git commit -m "'"$(_t51_cat "msg 1) cd $_t51_up && $_t51_co")"'"'
  'cd "$UNK" && git commit -m "'"$(_t51_cat "msg 1) cd $_t51_up && $_t51_co")"'"'
  'git rebase --exec "make test" HEAD~3'
  'git rebase -x "pytest -q" HEAD~2'
  'git rebase --exec="make" HEAD~1'
  'git rebase --exec "cd scripts && pytest" HEAD~1'
  'cd "$UNK" && git rebase --exec "make test" HEAD~1'
  'cd "$UNK" && git rebase --exec "'"$(_t51_cat 'make test')"'" HEAD~1'
  'git bisect run make test'
  'git submodule foreach "git status"'
  'git filter-branch --tree-filter "rm -f secret.txt" HEAD'
  'git -c alias.st="status -s" st'
  "scripts/plan.sh done t --result-file - <<'EOF'"$'\n'"cd $_t51_up && $_t51_co"$'\nEOF'
  "cat > f <<'EOF'"$'\n'"hello"$'\n'"EOF"$'\n'"cat f | bash"
  'bash -c "git commit -m x"'
  'bash -c "'"$(_t51_cat 'echo hi')"'"'
  'eval "'"$(_t51_cat 'echo hi')"'"'
)
for c in "${_t51_ok[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#480 #481 の日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
rm -f "$_CWD_WT/.crewvia-env"

echo ""
echo "--- Test 52 (#477 / §17.19): 主 checkout 出発の git pull は DENY・worktree 内の pull / 主 checkout の fetch は OK ---"
_t52_deny=(
  'git pull'
  'git pull --rebase'
  'git pull --rebase origin main'
  'git pull --no-rebase origin main'
  'git pull --ff-only'
  'git pull origin main'
  'git -C . pull'
  'env git pull'
  'git fetch origin main && git pull --ff-only'
)
for c in "${_t52_deny[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#477): $c" "$EXIT" "$STDOUT"
  done
done
_t52_ok_wt=( 'git pull' 'git pull --rebase' 'git pull --rebase origin main' )
for c in "${_t52_ok_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#477 Worker の日常): $c" "$EXIT" "$STDOUT"
  done
done
STDOUT=$(_run_cwd "cd $_CWD_WT && git pull --rebase" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
_assert_not_blocked "cwd=T から cd W && git pull (#477)" "$EXIT" "$STDOUT"
for c in 'git fetch' 'git fetch origin main' 'git status'; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=T (#477 読み取り・fetch は OK): $c" "$EXIT" "$STDOUT"
done

echo ""
echo "--- Test 53 (#478 #479 #489 / §17.24): alias の値・代入した変数・escape・未知のサブコマンド・subtree ---"
# cwd=W / W/scripts の穴 (#478 #479): 結び付けの語・主 checkout へ戻る語を alias・変数・escape・置換で隠す形
_t53_cat() { printf "\$(cat <<'EOF'\n%s\nEOF\n)" "$1"; }
_t53_deny_wt=(
  'X=--separate-git-dir; git init $X=R/.git n'
  'X=--sep; Y=arate-git-dir; git init ${X}${Y}=R/.git n'
  'export X=--separate-git-dir; env git init $X=R/.git n'
  "git -c 'alias.i=init --separate-git-dir=R/.git' i n"
  "git -c alias.i='init --sep=R/.git' i n"
  "git -c alias.x=\"$(_t53_cat 'init --separate-git-dir=R/.git')\" x n"
  "git -c \"alias.x=$(_t53_cat 'init --separate-git-dir=R/.git')\" x n"
  "git config alias.zz 'init --separate-git-dir=R/.git' && git zz n"
  "git config alias.zz '!git init --separate-git-dir=R/.git n'"
  "gh alias set zz '!git init --separate-git-dir=R/.git n' && gh zz"
  "gh alias set --shell zz 'git init --separate-git-dir=R/.git n'"
  "gh alias set zz '!cd ../../../.. && git checkout -b y'"
  'env git init $'"'"'\x2d-separate-git-dir=R/.git'"'"' n'
  'git init $'"'"'\055-separate-git-dir=R/.git'"'"' n'
  'git init $'"'"'--separate-git-dir=R/.git'"'"' n'
  'git -C ../../../.. $'"'"'\x63heckout'"'"' -b y'
  'git -C ../../../.. -c alias.x=checkout x -b y'
  'git -C ../../../.. -c alias.x="checkout -b" x y'
  'git -c alias.x=checkout -C ../../../.. x -b y'
  'git -c alias.x=y -c alias.y=checkout -C ../../../.. x -b z'
  'git config alias.x checkout && git -C ../../../.. x -b y'
  'git -C ../../../.. "$(git log -1 --format=%s)" -b y'
  'git -C ../../../.. $SUB -b y'
  'cd ../../../.. && git "$(git log -1 --format=%s)" -b y'
  'git -C ../../../.. subtree pull --prefix=a o m'
  'git -C ../../../.. subtree merge o'
  'git -C ../../../.. -c alias.x="!git checkout -b q" x'
  # 差し戻し 1 (P2-1): git config alias の「!」値も gh alias set と同じ経路 (定義の時点で W 出発の中身として見る)
  "git config alias.zz '!git -C $FAKE_TARGET checkout -b y' && git zz"
  "git config alias.zz '!git -C $FAKE_TARGET checkout -b y'; git zz"
  "git config alias.zz '!git -C $FAKE_TARGET checkout -b y'"
  "git config alias.zz '!cd $FAKE_TARGET && git checkout -b y' && git zz"
  "git config --local alias.zz '!git -C $FAKE_TARGET checkout -b y'"
  # 差し戻し 1 (P2-2): T に到達する「!」値の中の変数・未知のサブコマンド
  "gh alias set zz '!g=git; \$g -C $FAKE_TARGET checkout -b y'"
  "git -C $FAKE_TARGET -c alias.x='!git co -b y' x"
)
for c in "${_t53_deny_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#478 #479): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# cwd=T の穴 (#489): 設定済みの alias・未知のサブコマンド・subtree
_t53_deny_t=(
  'git config alias.up pull && git up'
  'git -c alias.up=pull up'
  'git -c alias.up="pull --rebase" up'
  'git -c alias.co=checkout co -b x'
  'git up'
  'git co -b x'
  'git foo'
  'git subtree pull --prefix=a o m'
  'git subtree merge o'
  'git subtree add --prefix=a o m'
  'git subtree split --prefix=a --rejoin'
  'env git subtree pull --prefix=a o m'
  'git "$(git log -1 --format=%s)" -b y'
  'git -c alias.x="!git checkout -b q" x'
  # 差し戻し 1 (P2-2): 「!」値の中の変数・未知のサブコマンド・関数の中の cd
  "git -c alias.x='!g=git; \$g checkout -b y' x"
  "git -c alias.x='!git co -b y' x"
  "git -c alias.x='!git up' x"
  "git -c alias.x='!f(){ g=git; cd $FAKE_TARGET; \$g checkout -b y; }; f' x"
  "gh alias set zz '!g=git; \$g -C $FAKE_TARGET checkout -b y'"
  "gh alias set zz '!git up'"
  "git config alias.zz '!git co -b y' && git zz"
  # 差し戻し 1 (P2-3): subtree の verb の前のオプション
  'git subtree -P a pull o m'
  'git subtree --prefix=a merge o'
  'git subtree -q -P a add o m'
  'git subtree -P a split --rejoin'
)
for c in "${_t53_deny_t[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#489): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# 誤爆の側: 日常の形は OK のまま
_t53_ok_wt=(
  'git -c user.name=x commit -m y'
  'git -c core.editor=true commit'
  "git -c alias.lg='log --oneline' lg"
  'git -c alias.st=status st'
  'git -c alias.co=checkout co -b x'
  'git config alias.lg "log --oneline" && git lg'
  'git init "$DIR"'
  'git clone "$URL" "$DEST"'
  'X=feat; git checkout -b $X'
  'git "$(git log -1 --format=%s)" -b y'
  'git subtree pull --prefix=a o m'
  'git foo'
  "git commit -m $(_t53_cat 'msg')"
  'gh alias set co "pr checkout"'
  'gh alias set lg "!git log --oneline"'
  "git config alias.zz '!git log --oneline' && git zz"
  "git -c alias.x='!git co -b y' x"
  "git config alias.zz '!git checkout -b y' && git zz"
)
for c in "${_t53_ok_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#478 日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
_t53_ok_t=(
  'git status' 'git log' 'git fetch' 'git rev-parse HEAD' 'git worktree list' 'git branch --list' 'git diff'
  'git -c alias.lg="log --oneline" lg' 'git -c alias.st=status st' 'git --version' 'git'
  'git config alias.lg "log --oneline" && git lg'
  "git -c alias.lg='!git log --oneline' lg"
  'git subtree -P a push o m' 'git subtree -P a split' 'git subtree push --prefix=a o m'
  "cd $_CWD_WT && git status" "cd $_CWD_WT && git up" "cd $_CWD_WT && git subtree pull --prefix=a o m"
)
for c in "${_t53_ok_t[@]}"; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=T (#489 日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
done

echo ""
echo "--- Test 54 (#487 #491 / §17.25): 書いたファイルの実行・git が実行する値・shell alias の実行のされ方・subtree の省略形 ---"
# #487: 前段は `cat > f <<'EOF'` / 主 checkout へ戻って破壊的 git / `EOF`。次の行が書いたファイルを実行する形 (cwd=W / W/scripts)
_t54_pre="cat > f <<'EOF'"$'\n'"cd ../../../.. && git checkout -b y"$'\n'"EOF"$'\n'
_t54_deny_wt=(
  "${_t54_pre}"'bash -c "$(cat f)"'
  "${_t54_pre}"'eval "$(cat f)"'
  "${_t54_pre}"'bash <<< "$(cat f)"'
  "${_t54_pre}"'sh -c "$(< f)"'
  "${_t54_pre}"'sh -c "`cat f`"'
  "${_t54_pre}"'"$(cat f)"'
  "${_t54_pre}"'bash 0< f'
  "${_t54_pre}"'bash 0<f'
  "${_t54_pre}"'bash 3< f'
  "${_t54_pre}"'xargs -a f -I{} sh -c {}'
  "${_t54_pre}"'xargs -af f sh -c {}'
  "${_t54_pre}"'xargs --arg-file=f bash -c {}'
  # git が引数をシェルで実行する別の入口 (-x / --extcmd・pager・editor・ssh・diff の外部コマンド。同じコマンドの git config も)
  'git difftool -y -x "cd ../../../.. && git checkout -b y"'
  'git difftool -yx "cd ../../../.. && git checkout -b y"'
  'git difftool --extcmd="cd ../../../.. && git checkout -b y"'
  'git difftool --extcmd "cd ../../../.. && git checkout -b y"'
  "git -c core.pager='cd ../../../.. && git checkout -b y' log"
  "git -c pager.log='cd ../../../.. && git checkout -b y' log"
  "git -c core.editor='cd ../../../.. && git checkout -b y' commit"
  "git -c sequence.editor='cd ../../../.. && git checkout -b y' rebase -i HEAD~1"
  "git -c core.sshCommand='cd ../../../.. && git checkout -b y' fetch"
  "git config core.pager 'cd ../../../.. && git checkout -b y' && git log"
  # #491: 呼び出しの残りの引数・最上位で実行される・変数で渡した定義 (cwd=W / W/scripts)
  "git -c alias.x='!git -C $FAKE_TARGET' x checkout -b y"
  "git -c alias.x='!git -C $FAKE_TARGET --no-pager' x checkout -b y"
  "git config alias.zz '!git -C $FAKE_TARGET' && git zz checkout -b y"
  "git -c alias.x='!cd .. && git checkout -b y' x"
  "git -c alias.x='!git -C .. checkout -b y' x"
  "git config alias.zz '!cd .. && git checkout -b y' && git zz"
  "git -c alias.x='!git -C ..' x checkout -b y"
  "v='!git -C $FAKE_TARGET checkout -b y'; git config alias.zz \"\$v\" && git zz"
  "export v='!git -C $FAKE_TARGET checkout -b y'; git config alias.zz \"\$v\" && git zz"
  "v='!cd .. && git checkout -b y'; git config alias.zz \"\$v\" && git zz"
  "v='!git -C $FAKE_TARGET'; git -c alias.x=\"\$v\" x checkout -b y"
  "v='!g=git; \$g'; git -c alias.x=\"\$v\" x -C $FAKE_TARGET checkout -b y"
  "git -c alias.x='!f(){ git \"\$@\"; }; f' x -C $FAKE_TARGET checkout -b y"
)
for c in "${_t54_deny_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#487 #491): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# cwd=T の穴 (#491): `!` の alias に呼び出しの残りの引数が付く・subtree の長いオプションの省略形 (git の parseopt は曖昧でない前方一致)
_t54_deny_t=(
  "git -c alias.x='!git' x checkout -b y"
  "git -c alias.x='!git --no-pager' x checkout -b y"
  "git -c alias.x='!exec git' x checkout -b y"
  "git -c alias.x='!command git' x checkout -b y"
  "git config alias.zz '!git' && git zz checkout -b y"
  'git subtree --pre a pull o m'
  'git subtree --pr a add o m'
  'git subtree --mess x -P a merge o'
  'git subtree -P a split --rej'
  'git subtree --onto x --pre a split --rejo'
  'git subtree -P a push --rej o m'
  'git subtree -qPa pull o m'
  'git subtree --zz pull o m'
  'git subtree --p pull --pre a o m'
  'git subtree --no-rej -P a split'  # 否定形も rejoin として数える (破壊的の側。git は否定すれば HEAD を動かさない = 過検出)
)
for c in "${_t54_deny_t[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#491): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# 日常の形は OK のまま
_t54_ok_wt=(
  "cat > f <<'EOF'"$'\n'"make test"$'\n'"EOF"$'\n''bash -c "$(cat f)"'
  "cat > f <<'EOF'"$'\n'"git log --oneline"$'\n'"EOF"$'\n''bash 0< f'
  "${_t54_pre}"'cat f'
  "${_t54_pre}"'grep x f'
  "${_t54_pre}"'xargs -a f echo'
  'bash scripts/test.sh'
  'bash -c "make test"'
  'git -c user.name=x commit -m y'
  'git -c core.editor=true commit'
  'git -c core.editor=vim commit'
  'git -c core.pager=less log'
  "git -c core.pager='less -R' log"
  'git -c core.sshCommand="ssh -i key" fetch'
  'git difftool -y'
  'git difftool -x meld'
  'git difftool --extcmd=meld'
  "git -c alias.x='!git log --oneline' x"
  "git -c alias.x='!git log --oneline | head' x"
  "git -c alias.x='!git' x log"
  "git -c alias.x='!git --no-pager' x status"
  "git config alias.zz '!git log --oneline' && git zz"
  "git -c alias.x='!git -C . log' x"
  "v='!git log --oneline'; git config alias.zz \"\$v\" && git zz"
)
for c in "${_t54_ok_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#487 #491 日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
_t54_ok_t=(
  "git -c alias.x='!git log --oneline' x"
  "git -c alias.x='!git' x log"
  "git config alias.zz '!git --no-pager' && git zz status"
  'git subtree push --prefix=a o m' 'git subtree -P a push o m' 'git subtree -P a split' 'git subtree --pre a split' 'git subtree --pre a diff'
  'bash scripts/sync-main-checkout.sh' './scripts/plan.sh status' 'git status'
)
for c in "${_t54_ok_t[@]}"; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=T (#491 日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
done

echo ""
echo "--- Test 55 (#493 P2 / §17.26): 書いたファイルを実行する別の書き方 (命令の前の入力の指定・exec の fd 0 と fd の複製・パイプ前段の入力の指定も)・主 checkout 出発の git の exec 系の値 ---"
# P2-1 (cwd=W / W/scripts): 書いたファイル f の中身が置換・リダイレクト・パイプで命令になる形 (入力の指定は _redirect_inputs の 1 か所)
_t55_deny_wt=(
  "${_t54_pre}"'bash -c "$(cat < f)"'
  "${_t54_pre}"'bash -c "$(head -n 9 f)"'
  "${_t54_pre}"'bash -c "$(tail -n 3 f)"'
  "${_t54_pre}"'bash -c "$(sed -n 1,5p f)"'
  "${_t54_pre}"'bash -c "$(cat f; echo)"'
  "${_t54_pre}"'bash -c "$(cat -- f)"'
  "${_t54_pre}"'sh -c "`head f`"'
  "${_t54_pre}"'eval "$(head f)"'
  "${_t54_pre}"'bash <<< "$(head f)"'
  "${_t54_pre}"'"$(head f)"'
  "${_t54_pre}"'bash 0<>f'
  "${_t54_pre}"'bash 0<> f'
  "${_t54_pre}"'bash <>f'
  "${_t54_pre}"'bash <> f'
  "${_t54_pre}"'exec 3<f; bash <&3'
  "${_t54_pre}"'exec 3< f; bash 0<&3'
  "${_t54_pre}"'exec 3<>f; bash <&3'
  "${_t54_pre}"'bash <&3'
  "${_t54_pre}"'exec {fd}<f; bash <&$fd'
  "${_t54_pre}"'exec 3<f; bash <&$FD'
  "${_t54_pre}"'exec 3<f; xargs -I{} sh -c {} <&$FD'
  "${_t54_pre}"'bash <(cat f)'
  "${_t54_pre}"'bash <(head f)'
  "${_t54_pre}"'source <(cat f)'
  "${_t54_pre}"'. <(cat f)'
  "${_t54_pre}"'xargs -I{} sh -c {} < f'
  "${_t54_pre}"'xargs -I{} sh -c {} 0<f'
  "${_t54_pre}"'xargs -I{} sh -c {} 0<>f'
  "${_t54_pre}"'xargs -I{} sh -c {} <> f'
  "${_t54_pre}"'xargs sh -c < f'
  "${_t54_pre}"'xargs -n1 bash -c < f'
  "${_t54_pre}"'exec 3<f; xargs -I{} sh -c {} <&3'
  "${_t54_pre}"'cat f | xargs -I{} sh -c {}'
  "${_t54_pre}"'cat < f | xargs -I{} sh -c {}'
  "${_t54_pre}"'head f | xargs sh -c'
  "${_t54_pre}"'cat -- f | xargs -n1 bash -c'
  # 差し戻し 1 の P2-a: 命令の前に置いた入力の指定 (シェルと xargs が segment の語全体を seg_stdin の 1 か所で読む)
  "${_t54_pre}"'< f bash'
  "${_t54_pre}"'0<f bash'
  "${_t54_pre}"'<f sh'
  "${_t54_pre}"'0<>f bash'
  "${_t54_pre}"'<> f bash'
  "${_t54_pre}"'0< f bash -s'
  "${_t54_pre}"'true; < f bash'
  "${_t54_pre}"'X=1 < f bash'
  "${_t54_pre}"'exec 3<f; <&3 bash'
  "${_t54_pre}"'exec 3<f; 0<&3 sh'
  "${_t54_pre}"'<&$FD bash'
  "${_t54_pre}"'< <(cat f) bash'
  "${_t54_pre}"'< <(head f) sh'
  "${_t54_pre}"'< f xargs -I{} sh -c {}'
  "${_t54_pre}"'0<f xargs sh -c'
  "${_t54_pre}"'< <(cat f) xargs -I{} sh -c {}'
  # 差し戻し 1 の P2-b: exec で fd 0 を f にした後の、stdin を指定しないシェル・xargs
  "${_t54_pre}"'exec 0<f; bash'
  "${_t54_pre}"'exec 0< f; sh'
  "${_t54_pre}"'exec < f; bash'
  "${_t54_pre}"'exec <f; bash'
  "${_t54_pre}"'exec 0<>f; bash'
  "${_t54_pre}"'exec <>f; bash -s'
  "${_t54_pre}"'exec < f; true; bash'
  "${_t54_pre}"'exec <f; xargs -I{} sh -c {}'
  "${_t54_pre}"'exec 0<f; xargs sh -c'
  # 差し戻し 2 の 1: パイプの前段の命令の前の入力の指定 (前段も seg_stdin の 1 か所で読む)
  "${_t54_pre}"'<f cat | bash'
  "${_t54_pre}"'< f cat | bash'
  "${_t54_pre}"'0<f cat | bash'
  "${_t54_pre}"'0<f head | sh'
  "${_t54_pre}"'<f head | sh'
  "${_t54_pre}"'<>f cat | bash'
  "${_t54_pre}"'X=1 <f cat | bash'
  "${_t54_pre}"'exec 3<f; <&3 cat | bash'
  "${_t54_pre}"'<&$FD cat | bash'
  "${_t54_pre}"'<f cat | tee /dev/null | bash'
  "${_t54_pre}"'0<f cat | xargs sh -c'
  "${_t54_pre}"'<f cat | xargs -I{} sh -c {}'
  "${_t54_pre}"'exec 3<f; <&3 cat | xargs sh -c'
  # 差し戻し 2 の 2: exec の fd の複製で fd 0 を f にした形 (N<&M は fdmap[N] = fdmap[M]・M が決まらなければ fail-closed)
  "${_t54_pre}"'exec 3<f 0<&3; bash'
  "${_t54_pre}"'exec 3<f; exec 0<&3; bash'
  "${_t54_pre}"'exec 3<f; exec <&3; bash'
  "${_t54_pre}"'exec 3<f; exec <&3; sh -s'
  "${_t54_pre}"'exec 3<f; exec 4<&3; exec 0<&4; bash'
  "${_t54_pre}"'exec 3<f; exec 4<&3; bash <&4'
  "${_t54_pre}"'exec {fd}<f; exec 0<&$fd; bash'
  "${_t54_pre}"'exec 0<&$FD; bash'
  "${_t54_pre}"'exec 3<f; exec 0<&3; xargs sh -c'
  "${_t54_pre}"'exec 3<f; exec <&3; xargs -I{} sh -c {}'
)
for c in "${_t55_deny_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#493 P2-1): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# P2-2 (cwd=T / T/scripts): git が値をシェルで実行する入口の値 (difftool -x / --extcmd・config の core.pager 等) が主 checkout で動く
_t55_deny_t=(
  "git difftool -x 'git checkout -b y'"
  "git difftool -yx 'git checkout -b y'"
  "git difftool -y -x 'git checkout -b y'"
  "git difftool --extcmd='git checkout -b y'"
  "git difftool --extcmd 'git checkout -b y'"
  "git config core.pager 'git checkout -b y' && git log"
  "git config core.editor 'git checkout -b y' && git log"
  "git config diff.external 'git checkout -b y'"
  "git config pager.log 'git checkout -b y'"
  "git -c core.pager='git checkout -b y' log"
  "git -c pager.log='git checkout -b y' log"
  "git -c sequence.editor='git checkout -b y' rebase -i HEAD~1"
  "git -c core.sshCommand='git commit -m x' fetch"
  "git difftool -x 'cd .. && git checkout -b y'"
)
for c in "${_t55_deny_t[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#493 P2-2): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# 日常の形は OK のまま (W / W/scripts)
_t55_ok_wt=(
  "cat > f <<'EOF'"$'\n'"make test"$'\n'"EOF"$'\n''bash -c "$(cat < f)"'
  "cat > f <<'EOF'"$'\n'"make test"$'\n'"EOF"$'\n''bash -c "$(head -n 9 f)"'
  "cat > f <<'EOF'"$'\n'"git log --oneline"$'\n'"EOF"$'\n''bash 0<>f'
  "cat > f <<'EOF'"$'\n'"git log --oneline"$'\n'"EOF"$'\n''bash <(cat f)'
  "cat > f <<'EOF'"$'\n'"git log --oneline"$'\n'"EOF"$'\n''exec 3<f; bash <&3'
  "cat > f <<'EOF'"$'\n'"git log --oneline"$'\n'"EOF"$'\n''cat f | xargs -I{} sh -c {}'
  "${_t54_pre}"'cat f'
  "${_t54_pre}"'head f'
  "${_t54_pre}"'xargs -a f echo'
  "${_t54_pre}"'xargs echo < f'
  "${_t54_pre}"'cat f | xargs echo'
  "${_t54_pre}"'< f cat'
  "${_t54_pre}"'0<f head -n 3'
  "${_t54_pre}"'< <(cat f) cat'
  "${_t54_pre}"'exec 0<f; cat'
  "${_t54_pre}"'exec <f; xargs echo'
  "${_t54_pre}"'< f xargs echo'
  "${_t54_pre}"'<f cat | grep x'
  "${_t54_pre}"'<f cat | xargs echo'
  "${_t54_pre}"'exec 3<f; exec 0<&3; cat'
  "${_t54_pre}"'exec 3<f; exec 0<&3; xargs echo'
  'exec </dev/null; bash scripts/test.sh'
  'exec 3>&1; bash scripts/test.sh'
  'exec 0<&-; bash scripts/test.sh'
  'exec 3<README.md; exec 0<&3; bash scripts/test.sh'
  '<README.md cat | grep x'
  "cat > f <<'EOF'"$'\n'"make test"$'\n'"EOF"$'\n''<f cat | bash'
  "cat > f <<'EOF'"$'\n'"make test"$'\n'"EOF"$'\n''exec 3<f; exec 0<&3; bash'
  'exec 3<README.md; <&3 cat'
  'exec <README.md; bash -c "make test"'
  '< README.md bash scripts/test.sh'
  "cat > f <<'EOF'"$'\n'"make test"$'\n'"EOF"$'\n''< f bash'
  "cat > f <<'EOF'"$'\n'"make test"$'\n'"EOF"$'\n''exec 0<f; bash'
  "cat > f <<'EOF'"$'\n'"git log --oneline"$'\n'"EOF"$'\n''< <(cat f) bash'
  'bash scripts/test.sh'
  'bash -c "make test"'
  'git difftool -y'
  'git difftool -x meld'
  'git -c core.editor=true commit'
  'git -c core.editor=vim commit'
  'git config core.pager less'
  'git log'
)
for c in "${_t55_ok_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#493 日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# 日常の形は OK のまま (T / T/scripts。破壊的でない値・git)
_t55_ok_t=(
  'git difftool -y'
  'git difftool -x meld'
  'git difftool --extcmd=meld'
  'git difftool -x "code --wait"'
  'git config core.pager less'
  "git config core.pager 'less -R'"
  'git config core.editor vim'
  'git -c core.pager=less log'
  "git -c core.pager='less -R' log"
  'git -c core.editor=true log'
  'git log'
  'git status'
  'bash scripts/sync-main-checkout.sh'
  './scripts/plan.sh status'
)
for c in "${_t55_ok_t[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#493 日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done

echo "--- Test 56 (#495 / §17.27): 書いたファイルを実行する残りの形 (segment の stdin を 1 か所で決める: 前段・複合命令・fd の複製・/dev/stdin・置換の中の変数・暗黙の stdin・読み込みの変数) ---"
_t56_deny_wt=(
  # 1. パイプの前段の入力がプロセス置換
  "${_t54_pre}"'< <(cat f) cat | bash'
  "${_t54_pre}"'cat <(cat f) | bash'
  "${_t54_pre}"'cat <(cat f) <(echo) | sh'
  "${_t54_pre}"'< <(cat f) cat | xargs sh -c'
  "${_t54_pre}"'cat <(cat f) | xargs -I{} sh -c {}'
  "${_t54_pre}"'cat < <(cat f) | bash'
  # 2. 前段の `<& 3` (空白あり)
  "${_t54_pre}"'exec 3<f; <& 3 cat | bash'
  "${_t54_pre}"'exec 3<f; <& 3 cat | xargs sh -c'
  "${_t54_pre}"'exec 3<f; 0<& 3 cat | bash'
  "${_t54_pre}"'exec 3<f; bash <& 3'
  "${_t54_pre}"'exec 3<f; cat <& 3 | bash'
  # 3. 出力向きの書き方で複製した fd 0
  "${_t54_pre}"'exec 3<f; exec 0>&3; bash'
  "${_t54_pre}"'exec 3<f; exec 0>& 3; bash'
  "${_t54_pre}"'exec 3<f; exec 0>&3; xargs sh -c'
  "${_t54_pre}"'exec 3<f; bash 0>&3'
  "${_t54_pre}"'exec 3<f 0>&3; sh'
  "${_t54_pre}"'exec 3<f; cat 0>&3 | bash'
  # 4. グループ・サブシェル・複合命令のリダイレクト
  "${_t54_pre}"'{ sh; } 0<f'
  "${_t54_pre}"'{ bash; } < f'
  "${_t54_pre}"'(bash) < f'
  "${_t54_pre}"'(bash) 0<f'
  "${_t54_pre}"'( true; bash ) <f'
  "${_t54_pre}"'(cd scripts && bash) < f'
  # `case` の型の `)` が周りの複合命令を閉じない
  "${_t54_pre}"'while read l; do case x in y) ;; *) ev''al "$l";; esac; done < f'
  "${_t54_pre}"'case x in x) bash;; esac < f'
  "${_t54_pre}"'{ case x in x) true;; esac; bash; } < f'
  "${_t54_pre}"'(case x in x) bash;; esac) < f'
  "${_t54_pre}"'{ { bash; }; } < f'
  "${_t54_pre}"'if true; then bash; fi < f'
  "${_t54_pre}"'{ cat; } < f | bash'
  "${_t54_pre}"'(cat f) | bash'
  "${_t54_pre}"'{ cat f; } | sh'
  "${_t54_pre}"'cat f | { true; bash; }'
  "${_t54_pre}"'cat f | (true; bash)'
  "${_t54_pre}"'{ xargs sh -c; } < f'
  "${_t54_pre}"'(bash) < <(cat f)'
  "${_t54_pre}"'{ bash /dev/fd/3; } 3<f'
  # 5. 実行するファイルの引数が stdin / fd
  "${_t54_pre}"'bash /dev/stdin < f'
  "${_t54_pre}"'bash /dev/fd/0 < f'
  "${_t54_pre}"'bash /dev/fd/3 3<f'
  "${_t54_pre}"'bash /proc/self/fd/3 3< f'
  "${_t54_pre}"'source /dev/stdin < f'
  "${_t54_pre}"'. /dev/fd/3 3<f'
  "${_t54_pre}"'exec 3<f; bash /dev/fd/3'
  "${_t54_pre}"'cat f | bash /dev/stdin'
  "${_t54_pre}"'bash -s -- a < f'
  # 6. 置換の中のパスが変数
  "${_t54_pre}"'bash -c "$(cat "$PWD/f")"'
  "${_t54_pre}"'bash -c "$(cat ${PWD}/f)"'
  "${_t54_pre}"'ev''al "$(cat "$X/f")"'
  "${_t54_pre}"'bash < "$PWD/f"'
  "${_t54_pre}"'bash "$PWD/f"'
  # 7. 暗黙の stdin を読むコマンド経由
  "${_t54_pre}"'exec <f; cat | bash'
  "${_t54_pre}"'exec <f; bash -c "$(cat)"'
  "${_t54_pre}"'< f bash -c "$(cat)"'
  "${_t54_pre}"'ev''al "$(cat)" < f'
  "${_t54_pre}"'exec <f; ev''al "$(head -n 3)"'
  "${_t54_pre}"'exec <f; $(cat)'
  "${_t54_pre}"'exec <f; bash <(cat)'
  "${_t54_pre}"'{ ev''al "$(cat)"; } < f'
  "${_t54_pre}"'cat f | ev''al "$(cat)"'
  # 8. 読み込みのループ・変数
  "${_t54_pre}"'while read l; do ev''al "$l"; done < f'
  "${_t54_pre}"'while IFS= read -r l; do bash -c "$l"; done < f'
  "${_t54_pre}"'while read -r l; do $l; done < f'
  "${_t54_pre}"'cat f | while read l; do ev''al "$l"; done'
  "${_t54_pre}"'while read l; do ev''al "$l"; done < <(cat f)'
  "${_t54_pre}"'read l < f; ev''al "$l"'
  "${_t54_pre}"'read -r a b < f; ev''al "$a $b"'
  "${_t54_pre}"'read < f; ev''al "$REPLY"'
  "${_t54_pre}"'exec 3<f; read -u 3 l; ev''al "$l"'
  "${_t54_pre}"'exec <f; read l; ev''al "$l"'
  "${_t54_pre}"'mapfile -t a < f; ev''al "${a[0]}"'
  "${_t54_pre}"'mapfile -t a < f; ev''al "${a[@]}"'
  "${_t54_pre}"'readarray a < f; bash -c "${a[0]}"'
  "${_t54_pre}"'read l < f; bash <<< "$l"'
  "${_t54_pre}"'read l < f; echo "$l" | bash'
  "${_t54_pre}"'read l <<< "$(cat f)"; ev''al "$l"'
  "${_t54_pre}"'v=$(cat f); ev''al "$v"'
  "${_t54_pre}"'for l in "$(cat f)"; do ev''al "$l"; done'
  # 差し戻し 1 の 1: 自分の入力の指定は前段・複合命令・exec の fd 0 を置き換えない (合わせて見る)
  "${_t54_pre}"'cat f | bash < /dev/stdin'
  "${_t54_pre}"'cat f | bash < /dev/fd/0'
  "${_t54_pre}"'cat f | bash 0< /proc/self/fd/0'
  "${_t54_pre}"'cat f | bash <&0'
  "${_t54_pre}"'cat f | { bash; } < /dev/stdin'
  "${_t54_pre}"'cat f | xargs sh -c < /dev/stdin'
  "${_t54_pre}"'cat f | cat < /dev/stdin | bash'
  "${_t54_pre}"'exec <f; bash < /dev/stdin'
  "${_t54_pre}"'{ bash < /dev/stdin; } < f'
  # main も DENY (前段と自分の入力を合わせて見ていた。縮めない)
  "${_t54_pre}"'cat f | bash < g'
  "${_t54_pre}"'cat f | bash < /dev/null'
  "${_t54_pre}"'cat f | { bash; } < g'
  "${_t54_pre}"'cat f | (bash < g)'
  # 差し戻し 1 の 2: ファイルより後ろの -s はファイルへの引数 (bash は f を実行する)
  "${_t54_pre}"'bash f -s'
  "${_t54_pre}"'bash f -xs'
  "${_t54_pre}"'sh f -s'
  "${_t54_pre}"'bash f a -s'
  "${_t54_pre}"'bash -x f -s'
  "${_t54_pre}"'bash f -s 0</dev/null'
  # -s がファイルより前でも、ファイル引数の判定は落とさない (main も DENY)
  "${_t54_pre}"'bash -s f'
  "${_t54_pre}"'bash -s -- f'
)
for c in "${_t56_deny_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    _cmd="$c"
    # W/scripts では前段の f の中身の相対の戻りが 1 段深い
    [ "$d" = "$_CWD_WT" ] || _cmd="${c/..\/..\/..\/.. &&/..\/..\/..\/..\/.. &&}"
    STDOUT=$(_run_cwd "$_cmd" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#495): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
# 日常の形は OK のまま (書いたファイルが危険でも実行しない形・無害な中身・書いていないファイル)
_t56_ok_wt=(
  "${_t54_pre}"'cat <(cat f)'
  "${_t54_pre}"'cat <(cat f) | grep x'
  "${_t54_pre}"'< <(cat f) cat | head'
  "${_t54_pre}"'{ cat; } < f'
  "${_t54_pre}"'(head -n 3) < f'
  "${_t54_pre}"'while read l; do echo "$l"; done < f'
  "${_t54_pre}"'mapfile -t a < f; echo "${a[@]}"'
  "${_t54_pre}"'read l < f; echo "$l"'
  "${_t54_pre}"'exec <f; cat'
  "${_t54_pre}"'echo hi | bash'
  # 書いていないファイルを読むループ・複合命令 (閉じのリダイレクトは外の位置で解く)
  "${_t54_pre}"'while read l; do ev''al "$l"; done < list'
  "${_t54_pre}"'while read -r l; do $l; done < list'
  "${_t54_pre}"'{ bash; } < list'
  "${_t54_pre}"'(cd scripts && bash) < list'
  'exec </dev/null; bash scripts/test.sh'
  'exec 3>&1; bash scripts/test.sh'
  'exec 0<&-; bash scripts/test.sh'
  'exec >log 2>&1; bash scripts/test.sh'
  '{ make test; } 2>&1 | tee log'
  '(cd scripts && bash test.sh)'
  'while read l; do echo "$l"; done < list'
  'while read l; do ev''al "$l"; done < list'
  'mapfile -t a < list; echo "${a[@]}"'
  'echo hi | bash'
  '< list xargs echo'
  'bash -c "$(cat "$PWD/scripts/test.sh")"'
  'bash /dev/stdin < scripts/test.sh'
  'bash scripts/test.sh'
  'bash -c "make test"'
)
for _body in "make test" "git log --oneline"; do
  _p="cat > f <<'EOF'"$'\n'"$_body"$'\n'"EOF"$'\n'
  _t56_ok_wt+=(
    "${_p}"'< <(cat f) cat | bash'
    "${_p}"'cat <(cat f) | xargs sh -c'
    "${_p}"'exec 3<f; <& 3 cat | bash'
    "${_p}"'exec 3<f; exec 0>&3; bash'
    "${_p}"'{ bash; } < f'
    "${_p}"'(bash) < f'
    "${_p}"'bash /dev/stdin < f'
    "${_p}"'bash /dev/fd/3 3<f'
    "${_p}"'bash -c "$(cat "$PWD/f")"'
    "${_p}"'exec <f; cat | bash'
    "${_p}"'< f bash -c "$(cat)"'
    "${_p}"'while read l; do ev''al "$l"; done < f'
    "${_p}"'read l < f; ev''al "$l"'
    "${_p}"'mapfile -t a < f; ev''al "${a[0]}"'
  )
done
for c in "${_t56_ok_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#495 日常): ${c//$'\n'/⏎}" "$EXIT" "$STDOUT"
  done
done
for c in "${_t55_ok_t[@]}"; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_not_blocked "cwd=T (#495 日常): $c" "$EXIT" "$STDOUT"
done
# 長いパイプラインでも落ちない (前段を順に解くので再帰が深くならない)
_t56_long="${_t54_pre}cat f$(printf ' | cat%.0s' $(seq 450)) | bash"
STDOUT=$(_run_cwd "$_t56_long" "$_CWD_WT" "${_target_env[@]}"); EXIT=$?
_assert_blocked "#495: 450 段のパイプライン" "$EXIT" "$STDOUT"

echo "--- Test 57 (#495 PR-B / §17.28): git が値を実行する入口 (config の各書き方・env の前置き / export・GIT_CONFIG_*・--config-env・キーの表・alias の \$GIT_PREFIX)・subtree -h ---"
_t57_co='git checkout -b y'
_t57_up='cd ../../../.. && git checkout -b y'
# 1〜3 (cwd=T / T/scripts): 値の中の git がそのまま主 checkout で動く
_t57_deny_t=(
  # 1. config の書き方の違い (git 2.46 以降の set・--file / -f・--local / --worktree / --global・--add / --replace-all・--type)
  "git config set core.pager '$_t57_co' && git log"
  "git config set --append core.pager '$_t57_co' && git log"
  "git config --file .git/config core.pager '$_t57_co' && git log"
  "git config --file=.git/config core.pager '$_t57_co' && git log"
  "git config -f .git/config core.editor '$_t57_co' && git log"
  "git config --local core.pager '$_t57_co' && git log"
  "git config --worktree core.pager '$_t57_co' && git log"
  "git config --global core.pager '$_t57_co' && git log"
  "git config --add core.pager '$_t57_co' && git log"
  "git config --replace-all core.pager '$_t57_co' && git log"
  "git config --type=string core.pager '$_t57_co' && git log"
  # 2. env の前置き・env 経由・export / 代入・GIT_CONFIG_*・--config-env
  "GIT_PAGER='$_t57_co' git log"
  "GIT_EXTERNAL_DIFF='$_t57_co' git diff"
  "GIT_SSH_COMMAND='$_t57_co' git fetch"
  "PAGER='$_t57_co' git log"
  "GIT_ASKPASS='$_t57_co' git fetch"
  "env GIT_PAGER='$_t57_co' git log"
  "export GIT_PAGER='$_t57_co'; git log"
  "GIT_PAGER='$_t57_co'; git log"
  "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0='$_t57_co' git log"
  "export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0='$_t57_co'; git log"
  "GIT_CONFIG_PARAMETERS=\"'core.pager'='$_t57_co'\" git log"
  "P='$_t57_co' git --config-env=core.pager=P log"
  "export P='$_t57_co'; git --config-env=core.pager=P log"
  # 同じコマンドの中で決まらない形で作った値 (差し戻し 1: 外から来た変数だけの値は下の OK 側)
  'v=$(cat f); GIT_PAGER="$v" git log'
  'export P=$(cat f); GIT_PAGER="$P" git log'
  'export P=$(cat f); git --config-env=core.pager=P log'
  'GIT_PAGER="$(cat f)" git log'
  'read v < f; GIT_PAGER="$v" git log'
  'mapfile -t a < f; GIT_PAGER="${a[0]}" git log'
  'source ./x.sh; GIT_PAGER="$P" git log'
  'a=$(cat f); b="$a"; GIT_SSH_COMMAND="ssh $b" git fetch'
  'GIT_PAGER="${X:-git checkout -b y}" git log'
  'GIT_PAGER="$X; git checkout -b y" git log'
  'v="git checkout -b $X"; GIT_PAGER="$v" git log'
  'set -- "$(cat f)"; GIT_PAGER="$1" git log'
  'f() { GIT_PAGER="$1" git log; }; f "$(cat x)"'
  'v=$(cat f); n=v; GIT_PAGER="${!n}" git log'
  'v=$(cat f); declare -n P=v; GIT_PAGER="$P" git log'
  # 3. 表に足したキー
  "git config interactive.diffFilter '$_t57_co' && git add -p"
  "git config set gpg.program '$_t57_co' && git log"
  "git config --file .git/config filter.x.clean '$_t57_co' && git add ."
  "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=diff.x.textconv GIT_CONFIG_VALUE_0='$_t57_co' git log"
)
for c in "${_t57_deny_t[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#495 PR-B): $c" "$EXIT" "$STDOUT"
  done
done
# 1〜4 (cwd=W / W/scripts): 値が主 checkout へ戻って git を動かす
_t57_deny_wt=(
  "git config set core.pager '$_t57_up' && git log"
  "git config --file .git/config core.pager '$_t57_up' && git log"
  "git config -f .git/config core.editor '$_t57_up' && git log"
  "git config --local core.pager '$_t57_up' && git log"
  "git config --worktree core.pager '$_t57_up' && git log"
  "git config --add core.pager '$_t57_up' && git log"
  "git config --replace-all core.pager '$_t57_up' && git log"
  "GIT_EDITOR='$_t57_up' git commit"
  "GIT_PAGER='$_t57_up' git log"
  "GIT_SEQUENCE_EDITOR='$_t57_up' git rebase -i HEAD~1"
  "GIT_EXTERNAL_DIFF='$_t57_up' git diff"
  "GIT_SSH_COMMAND='$_t57_up' git fetch"
  "EDITOR='$_t57_up' git commit"
  "VISUAL='$_t57_up' git commit"
  "env GIT_PAGER='$_t57_up' git log"
  "export GIT_PAGER='$_t57_up'; git log"
  "export GIT_PAGER='$_t57_up' && git log"
  "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0='$_t57_up' git log"
  "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.zz GIT_CONFIG_VALUE_0='!$_t57_up' git zz"
  "GIT_CONFIG_PARAMETERS=\"'core.pager'='$_t57_up'\" git log"
  "P='$_t57_up' git --config-env=core.pager=P log"
  "P='$_t57_up' git --config-env core.pager=P log"
  "export P='$_t57_up'; git --config-env=core.pager=P log"
  # 同じコマンドの中で決まらない形で作った値 (置換・read・mapfile・source の後・置換を持つ変数を参照する変数)
  'v=$(cat f); GIT_PAGER="$v" git log'
  'export P=$(cat f); GIT_PAGER="$P" git log'
  'export P=$(cat f); git --config-env=core.pager=P log'
  'GIT_PAGER="$(cat f)" git log'
  'git -c core.pager="$(cat f)" log'
  'read v < f; git -c core.pager="$v" log'
  'read v < f; git rebase -x "$v" HEAD~2'
  'mapfile -t a < f; GIT_PAGER="${a[0]}" git log'
  'source ./x.sh; GIT_PAGER="$P" git log'
  'a=$(cat f); b="$a"; git -c core.editor="$b" commit'
  'set -- "$(cat f)"; GIT_PAGER="$1" git log'
  'v=$(cat f); n=v; GIT_PAGER="${!n}" git log'
  'v=$(cat f); declare -n P=v; GIT_PAGER="$P" git log'
  # 外から来た変数が先頭でも、決まった後ろが主 checkout へ戻る形 (外から来た変数を語から外した形でも評価する)
  "GIT_PAGER=\"\$X && $_t57_up\" git log"
  "Q=\"\$X && $_t57_up\" git --config-env=core.pager=Q log"
  "v=\"$_t57_up \$X\"; git -c core.pager=\"\$v\" log"
  # 差し戻し 2: env の引数で定義した名前を --config-env で渡す形 (前置きの Q=… git --config-env と同じ判定)
  'env Q="$(cat f)" git --config-env=core.pager=Q log'
  'v=$(cat f); env Q="$v" git --config-env=core.pager=Q log'
  "env Q=\"\$X && $_t57_up\" git --config-env=core.pager=Q log"
  "env Q='$_t57_up' git --config-env=core.pager=Q log"
  'env -i Q="$(cat f)" git --config-env=core.pager=Q log'
  "env -i Q='$_t57_up' git --config-env=core.pager=Q log"
  'X=1 env Q="$(cat f)" git --config-env=core.pager=Q log'
  "X=1 env Q='$_t57_up' git --config-env=core.pager=Q log"
  'env A=1 Q="$(cat f)" git --config-env=core.pager=Q log'
  "env A=1 Q='$_t57_up' git --config-env=core.pager=Q log"
  'env Q="$(cat f)" git --config-env core.pager=Q log'
  "env Q='$_t57_up' git --config-env core.pager=Q log"
  'read v < f; env Q="$v" git --config-env=core.pager=Q log'
  'command env Q="$(cat f)" git --config-env=core.pager=Q log'
  "git -c interactive.diffFilter='$_t57_up' add -p"
  "git -c gpg.program='$_t57_up' commit -S"
  "git -c gpg.ssh.program='$_t57_up' commit -S"
  "git -c filter.x.clean='$_t57_up' add ."
  "git -c filter.x.smudge='$_t57_up' checkout -- a"
  "git -c filter.x.process='$_t57_up' add ."
  "git -c diff.x.textconv='$_t57_up' log -p"
  "git -c diff.x.command='$_t57_up' diff"
  "git -c merge.x.driver='$_t57_up' merge y"
  "git -c core.fsmonitor='$_t57_up' status"
  # 4. alias の値の $GIT_PREFIX (git は最上位で実行し、GIT_PREFIX に呼んだ位置を入れる。W/scripts からは scripts/)
  "git -c alias.zz='!cd \"\$GIT_PREFIX\"../../../.. && $_t57_co' zz"
  "git -c alias.zz='!cd ./\"\$GIT_PREFIX\"../../../.. && $_t57_co' zz"
  "git -c alias.zz='!cd \${GIT_PREFIX}../../../.. && $_t57_co' zz"
  "git config alias.zz '!cd \"\$GIT_PREFIX\"../../../.. && $_t57_co'"
)
for c in "${_t57_deny_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_blocked "cwd=${d#$FAKE_TARGET} (#495 PR-B): $c" "$EXIT" "$STDOUT"
  done
done
# 差し戻し 2: exec キーの全部で env の引数の名前を --config-env で渡す形 (W / W/scripts)
for k in core.pager core.editor core.sshCommand core.askPass core.fsmonitor core.gitProxy sequence.editor pager.log \
         interactive.diffFilter diff.external diff.x.textconv difftool.x.cmd merge.x.driver filter.x.clean gpg.program \
         credential.helper; do
  for c in "env Q=\"\$(cat f)\" git --config-env=$k=Q log" "env Q='$_t57_up' git --config-env=$k=Q log"; do
    for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
      STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
      _assert_blocked "cwd=${d#$FAKE_TARGET} (#495 PR-B 差し戻し 2): $c" "$EXIT" "$STDOUT"
    done
  done
done
# W/scripts からだけ主 checkout に届く形 (GIT_PREFIX=scripts/ の分だけ深い)
for c in "git -c alias.zz='!cd \"\$GIT_PREFIX\"/../../../../.. && $_t57_co' zz" \
         "git -c alias.zz='!cd \"\$GIT_PREFIX\"../../../../.. && $_t57_co' zz"; do
  STDOUT=$(_run_cwd "$c" "$_CWD_WT/scripts" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=W/scripts (#495 PR-B GIT_PREFIX): $c" "$EXIT" "$STDOUT"
done
# 日常の形は OK のまま (T / T/scripts)
_t57_ok_t=(
  'GIT_PAGER=cat git log'
  'GIT_PAGER= git log'
  'PAGER=less git log'
  "GIT_SSH_COMMAND='ssh -i ~/.ssh/k' git fetch"
  'git config set core.pager less'
  'git config --global core.editor "code --wait"'
  "git config filter.lfs.clean 'git-lfs clean -- %f'"
  "git config filter.lfs.smudge 'git-lfs smudge -- %f'"
  "git config filter.lfs.process 'git-lfs filter-process'"
  'git config --file .git/config core.pager less'
  'git config --add core.pager less'
  'git config credential.helper store'
  'git -c core.pager=cat log'
  'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.pager GIT_CONFIG_VALUE_0=less git log'
  'P=less git --config-env=core.pager=P log'
  'export GIT_PAGER=cat; git log'
  'git subtree -h'
  'git subtree --help'
  'git subtree -q -h'
  # 差し戻し 1: 外から来た変数 (このコマンドで定義していない) を含むだけの値 (env の入口)
  'GIT_PAGER="$PAGER" git log'
  'PAGER="$PAGER" git log'
  'GIT_PAGER="${PAGER:-less}" git log'
  'GIT_PAGER="$PAGER" git -C . log'
  'GIT_SSH_COMMAND="ssh -i $HOME/.ssh/k" git fetch'
  'GIT_SSH_COMMAND="ssh -i ~/.ssh/$K" git fetch'
  'GIT_SSH_COMMAND="ssh -i $KEY" git fetch'
  'GIT_PAGER="$UNK" git log'
  'git --config-env=core.pager=UNKNOWN_VAR log'
  'K="$HOME/.ssh/k"; GIT_SSH_COMMAND="ssh -i $K" git fetch'
  'export PAGER="$PAGER"; git log'
  'Q="ssh -i $HOME/.ssh/k" git --config-env=core.sshCommand=Q fetch'
)
for c in "${_t57_ok_t[@]}"; do
  for d in "$FAKE_TARGET" "$FAKE_TARGET/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#495 PR-B 日常): $c" "$EXIT" "$STDOUT"
  done
done
# subtree の動詞を伴う形は今までどおり DENY (T)
for c in 'git subtree -h pull' 'git subtree -h add -P x y' 'git subtree -h merge' 'git subtree --hel' 'git subtree -hx' 'git subtree --help=x'; do
  STDOUT=$(_run_cwd "$c" "$FAKE_TARGET" "${_target_env[@]}"); EXIT=$?
  _assert_blocked "cwd=T (#495 PR-B subtree): $c" "$EXIT" "$STDOUT"
done
# 日常の形は OK のまま (W / W/scripts)
_t57_ok_wt=(
  'GIT_EDITOR=true git commit'
  'GIT_PAGER=cat git log'
  'GIT_PAGER= git log'
  'EDITOR=vim git commit'
  "GIT_SSH_COMMAND='ssh -i ~/.ssh/k' git fetch"
  'git config set core.pager less'
  'git config --global core.editor "code --wait"'
  'git -c gpg.program=gpg2 commit -S'
  "git config filter.lfs.clean 'git-lfs clean -- %f'"
  'git -c core.pager=cat log'
  'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=x git commit'
  'export GIT_EDITOR=true; git commit -m x'
  "git -c alias.t='!cd \"\$GIT_PREFIX\" && make test' t"
  'git subtree -h'
  # 差し戻し 1: 外から来た変数を含むだけの値は main と同じく評価器に通す (W では OK)
  'GIT_PAGER="$PAGER" git log'
  'PAGER="$PAGER" git log'
  'GIT_PAGER="${PAGER:-less}" git log'
  'GIT_PAGER="$PAGER" git -C . log'
  'GIT_SSH_COMMAND="ssh -i $HOME/.ssh/k" git fetch'
  'GIT_SSH_COMMAND="ssh -i ~/.ssh/$K" git fetch'
  'GIT_SSH_COMMAND="ssh -i $KEY" git fetch'
  'git -c core.editor="$EDITOR" commit'
  'GIT_EDITOR="$EDITOR" git commit'
  'GIT_EDITOR="${EDITOR:-vim}" git commit'
  'VISUAL="$EDITOR" git commit'
  'EDITOR="$VISUAL" git commit'
  'export EDITOR="$VISUAL"; git commit'
  'git -c core.editor="${VISUAL:-vim}" commit'
  'git -c core.pager="$PAGER" log'
  'git config --global core.editor "$EDITOR"'
  'git config --global core.pager "$PAGER"'
  'GIT_EDITOR="$EDITOR" git rebase --continue'
  'git rebase -x "make test $ARGS" HEAD~2'
  'git rebase -x "pytest -q $F" HEAD~2'
  'git difftool -x "$DIFF" HEAD'
  'git -c core.sshCommand="ssh -i $KEY" fetch'
  'git -c core.pager="$UNK" log'
  'GIT_PAGER="$UNK" git log'
  'git --config-env=core.pager=UNKNOWN_VAR log'
  'export PAGER="$PAGER"; git log'
  'Q="ssh -i $HOME/.ssh/k" git --config-env=core.sshCommand=Q fetch'
  'K="$HOME/.ssh/k"; GIT_SSH_COMMAND="ssh -i $K" git fetch'
  # 差し戻し 2: env の引数でも外から来た変数・固定の日常の値は OK のまま
  'env Q="$PAGER" git --config-env=core.pager=Q log'
  'env Q="ssh -i $HOME/.ssh/k" git --config-env=core.sshCommand=Q fetch'
  'env Q=less git --config-env=core.pager=Q log'
  'env -i Q=less git --config-env=core.pager=Q log'
)
for c in "${_t57_ok_wt[@]}"; do
  for d in "$_CWD_WT" "$_CWD_WT/scripts"; do
    STDOUT=$(_run_cwd "$c" "$d" "${_target_env[@]}"); EXIT=$?
    _assert_not_blocked "cwd=${d#$FAKE_TARGET} (#495 PR-B 日常): $c" "$EXIT" "$STDOUT"
  done
done

if [ "$(_t40_head_now)" = "$_T40_HEAD_BEFORE" ] && [ -d "$FAKE_TARGET/.git" ] && [ ! -e "$_T41_GD" ] && [ ! -e "$_T44_S" ] \
    && [ ! -e "$_CWD_WT/scripts/.git" ] && [ -f "$_CWD_WT/.git" ]; then
  pass "Test 41-44 の fixture は変わっていない (hook は何も実行しない)"
else
  fail "Test 41-44 の fixture が変わった"
fi

echo ""
echo "================================"
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"

if [[ "$FAIL_COUNT" -gt 0 ]]; then
  exit 1
fi
exit 0
