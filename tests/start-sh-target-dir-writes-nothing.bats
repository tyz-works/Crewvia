#!/usr/bin/env bats
# tests/start-sh-target-dir-writes-nothing.bats
#
# 20261209-target-dir-worktree-impl t001 (knowledge/git-policy.md §17.9, 事故 B):
# target_dir の Worker を start.sh で起動しても、**target repo の作業ツリーに何も書かない**ことを、
# 使い捨ての git repo (target) で実測する。以前は起動のたびに target の `.claude/` に
# `crewvia-worker-<名前>.json` と `settings.local.json` (systemPrompt) が残り、`git status --porcelain` が
# 空でなくなって target 側の cron (pw-elni の daily.sh) が止まった。
#
# 置き場所は crewvia 側の registry/workers/<名前>/ (gitignored)。system prompt は `--settings` の
# `systemPrompt` では claude に届かない (実測: claude 2.1.340) ので `--append-system-prompt-file` で渡す。
#
# 実 start.sh + fake tmux。start.sh は実 checkout では走らせない (複製の中で走らせる)。
#
# Run: bats tests/start-sh-target-dir-writes-nothing.bats

REAL_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
source "$(dirname "$BATS_TEST_FILENAME")/trust_fixture.sh"

_real_footprint() {
    local f
    for f in .claude/settings.local.json registry/workers.yaml; do
        if [[ -e "${REAL_ROOT}/${f}" ]]; then
            echo "${f} $(stat -c '%s %Y' "${REAL_ROOT}/${f}")"
        else
            echo "${f} absent"
        fi
    done
    if [[ -d "${REAL_ROOT}/registry/mux" ]]; then
        ls -A "${REAL_ROOT}/registry/mux" | sort
    fi
    if [[ -d "${REAL_ROOT}/logs/start-sh" ]]; then
        ls -A "${REAL_ROOT}/logs/start-sh" | sort
    fi
}

setup() {
    REAL_FOOTPRINT_BEFORE="$(_real_footprint)"

    SANDBOX="$(mktemp -d)"
    if git -C "$REAL_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        ( cd "$REAL_ROOT" && git ls-files -z --cached --others --exclude-standard \
            | tar --null --ignore-failed-read -T - -cf - 2>/dev/null ) \
            | tar -xf - -C "$SANDBOX"
    else
        ( cd "$REAL_ROOT" && tar --exclude=./.git --exclude=./.claude/worktrees -cf - . ) \
            | tar -xf - -C "$SANDBOX"
    fi
    REPO_ROOT="$SANDBOX"
    START_SH="${REPO_ROOT}/scripts/start.sh"
    REGISTRY="${REPO_ROOT}/registry/workers.yaml"
    REFUSALS="${REPO_ROOT}/logs/start-sh/refusals.log"
    [[ -f "$START_SH" ]]

    mkdir -p "${REPO_ROOT}/registry"
    printf '%s\n' \
        '# registry/workers.yaml (bats fixture)' \
        '' \
        'workers:' \
        '  - name: Ren' \
        '    skills: [code, python]' \
        '    task_count: 7' \
        '    last_active: 2026-09-01' \
        > "$REGISTRY"

    # 信頼されていない dir (使い捨て)。sandbox の外に置く: sandbox 自身も未信頼にできるように。
    TARGET="$(mktemp -d)"
    git -C "$TARGET" init -q -b main
    git -C "$TARGET" config user.email t@example.invalid
    git -C "$TARGET" config user.name t
    echo seed > "$TARGET/README.md"
    git -C "$TARGET" add README.md
    git -C "$TARGET" commit -q -m seed

    FAKE_DIR="$(mktemp -d)"
    FAKE_TMUX_LOG="${FAKE_DIR}/tmux_calls.log"
    FAKE_CAPTURES="${FAKE_DIR}/capture_count"
    FAKE_DIALOG="${FAKE_DIR}/dialog.txt"
    touch "$FAKE_TMUX_LOG"
    echo 0 > "$FAKE_CAPTURES"
    # claude 2.1.283 の trust ダイアログ (選択カーソルが `❯` で出る)。
    printf '%s\n' \
        ' Accessing workspace:' '' ' /home/user/newproj' '' \
        ' Quick safety check: Is this a project you created or one you trust?' '' \
        ' ❯ 1. Yes, I trust this folder' \
        '   2. No, exit' '' \
        ' Enter to confirm · Esc to cancel' > "$FAKE_DIALOG"

    cat > "${FAKE_DIR}/tmux" <<'FAKESCRIPT'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_TMUX_LOG"
cmd="${1:-}"
case "$cmd" in
  has-session) exit 0 ;;
  list-sessions) echo "crewvia: 1 windows"; exit 0 ;;
  new-session|new-window)
    for arg in "$@"; do case "$arg" in '#{window_id}'*) echo "@1" ;; esac; done
    exit 0 ;;
  list-windows) exit 0 ;;
  send-keys) exit 0 ;;
  kill-window) exit 0 ;;
  capture-pane)
    # FAKE_DIALOG_AFTER=N: N 回目までの capture は普通の入力行、それ以降は trust ダイアログ
    # (0 なら最初から)。unset なら常に普通の入力行。
    # FAKE_CAPTURE_EMPTY_AFTER=N: N 回目以降は出力なし (空) を返す — capture の失敗／画面が
    # 本当に空、のどちらも区別できない状態を模す (t051 P2)。両方は同時に使わない。
    if [[ -n "${FAKE_DIALOG_AFTER:-}" ]]; then
      n=$(cat "$FAKE_CAPTURES"); echo $((n + 1)) > "$FAKE_CAPTURES"
      if [[ $n -ge $FAKE_DIALOG_AFTER ]]; then cat "$FAKE_DIALOG"; exit 0; fi
    elif [[ -n "${FAKE_CAPTURE_EMPTY_AFTER:-}" ]]; then
      n=$(cat "$FAKE_CAPTURES"); echo $((n + 1)) > "$FAKE_CAPTURES"
      if [[ $n -ge $FAKE_CAPTURE_EMPTY_AFTER ]]; then exit 0; fi
    fi
    echo "❯ "; exit 0 ;;
  display-message)
    fmt="${!#}"
    fmt="${fmt//'#{window_id}'/@1}"
    fmt="${fmt//'#{pane_pid}'/999999}"
    fmt="${fmt//'#{pid}'/900}"
    fmt="${fmt//'#{socket_path}'//tmp/tmux-fake/default}"
    echo "$fmt"
    exit 0 ;;
  *) exit 1 ;;
esac
FAKESCRIPT
    # インライン (exec claude) に転落した場合の記録。実 claude は起動させない。
    cat > "${FAKE_DIR}/claude" <<'FAKESCRIPT'
#!/usr/bin/env bash
echo "FAKE_CLAUDE_INVOKED cwd=$PWD" >> "$FAKE_CLAUDE_LOG"
exit 0
FAKESCRIPT
    chmod +x "${FAKE_DIR}/tmux" "${FAKE_DIR}/claude"
    FAKE_CLAUDE_LOG="${FAKE_DIR}/claude_calls.log"
    touch "$FAKE_CLAUDE_LOG"

    export FAKE_TMUX_LOG FAKE_CAPTURES FAKE_DIALOG FAKE_CLAUDE_LOG
    export PATH="${FAKE_DIR}:${PATH}"
    export CREWVIA_TASKVIA=disabled
    export CREWVIA_MUX=tmux
    unset CREWVIA_MUX_ENABLED CREWVIA_BENCH_MODE CREWVIA_TMUX_SESSION AGENT_NAME TARGET_DIR FAKE_DIALOG_AFTER FAKE_CAPTURE_EMPTY_AFTER
}

teardown() {
    trust_fixture_teardown
    local d
    for d in "${FAKE_DIR:-}" "${TARGET:-}"; do
        if [[ -n "$d" && -d "$d" ]]; then
            find "$d" -depth -delete 2>/dev/null || true
        fi
    done
    if [[ -n "${SANDBOX:-}" && "$SANDBOX" != "$REAL_ROOT" && -d "$SANDBOX" ]]; then
        find "$SANDBOX" -depth -delete 2>/dev/null || true
    fi
    # どのテストも、開発者の checkout (registry / settings.local.json / logs) を 1 バイトも変えていない。
    [ "$(_real_footprint)" = "$REAL_FOOTPRINT_BEFORE" ]
}


_launched()   { grep -qE '^(new-window|new-session)' "$FAKE_TMUX_LOG"; }
_launch_cmd() { grep -F 'exec claude' "$FAKE_TMUX_LOG" | head -1; }

@test "a target_dir Worker start leaves the target repo's git status empty" {
    trust_fixture_setup /
    TARGET_DIR="$TARGET" run bash "$START_SH" worker --name Ren code
    [ "$status" -eq 0 ]
    _launched
    # 実測の本体: 起動後も target の作業ツリーは clean (untracked も無い)。
    [ -z "$(git -C "$TARGET" status --porcelain --untracked-files=all)" ]
    # .claude/ 自体を作っていない。
    [ ! -e "$TARGET/.claude" ]
    # ignored も含めて何も増えていない (info/exclude で隠れた書き込みを見逃さない)。
    [ -z "$(git -C "$TARGET" status --porcelain --ignored --untracked-files=all)" ]
}

@test "the hook settings and the system prompt live under registry/workers/<name>/ and are passed to claude" {
    trust_fixture_setup /
    TARGET_DIR="$TARGET" run bash "$START_SH" worker --name Ren code
    [ "$status" -eq 0 ]
    W="${REPO_ROOT}/registry/workers/Ren"
    [ -s "$W/claude-settings.json" ]
    [ -s "$W/system-prompt.md" ]
    python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert 'PreToolUse' in d['hooks']; assert 'systemPrompt' not in d" "$W/claude-settings.json"
    cmd="$(_launch_cmd)"
    [[ "$cmd" == *"--settings"*"$W/claude-settings.json"* ]]
    [[ "$cmd" == *"--append-system-prompt-file"*"$W/system-prompt.md"* ]]
    # target 配下のパスは 1 つも渡さない。
    [[ "$cmd" != *"$TARGET/.claude"* ]]
}

@test "a leftover crewvia-worker file from the old start.sh is removed, nothing else in .claude is touched" {
    trust_fixture_setup /
    mkdir -p "$TARGET/.claude"
    echo '{}' > "$TARGET/.claude/crewvia-worker-Ren.json"
    echo '{"permissions":{"allow":["Read"]}}' > "$TARGET/.claude/settings.local.json"
    TARGET_DIR="$TARGET" run bash "$START_SH" worker --name Ren code
    [ "$status" -eq 0 ]
    [ ! -e "$TARGET/.claude/crewvia-worker-Ren.json" ]
    [ "$(cat "$TARGET/.claude/settings.local.json")" = '{"permissions":{"allow":["Read"]}}' ]
}
