"""scripts/watch_mission.sh / wait_pid.sh / wait_ci_gate.sh (定型の待ちの共通スクリプト)。

実行ビットは付けない方針なので、全部 `bash scripts/…` の形で呼ぶ。
"""
from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import sys
import time

import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fixture_tree  # noqa: E402

REPO = fixture_tree.REPO_ROOT
SCRIPTS = REPO / "scripts"


def _env(**extra):
    env = {k: v for k, v in os.environ.items() if not k.startswith("CREWVIA_")}
    env.update(extra)
    return env


def _run(args, env=None, timeout=60, cwd=None):
    return subprocess.run(["bash", *map(str, args)], capture_output=True, text=True,
                          env=env or _env(), timeout=timeout, cwd=cwd)


# ---------------------------------------------------------------- watch_mission

def _card(queue, slug, tid, status, extra=""):
    d = queue / "missions" / slug / "tasks"
    d.mkdir(parents=True, exist_ok=True)
    (d / f"{tid}.md").write_text(
        f"---\nid: {tid}\ntitle: x\nskills: [code]\npriority: medium\nstatus: {status}\n"
        f"blocked_by: []\n{extra}---\n\n## Description\nx\n")


@pytest.fixture
def tree(tmp_path):
    root = tmp_path / "repo"
    (root / "queue").mkdir(parents=True)
    return root


def _watch(tree, slug, *extra, timeout=60):
    return _run([SCRIPTS / "watch_mission.sh", slug, "--interval", "1", *extra],
                env=_env(CREWVIA_QUEUE=str(tree / "queue")), timeout=timeout)


def test_watch_all_terminal_exits_0(tree):
    _card(tree / "queue", "m1", "t001", "done")
    _card(tree / "queue", "m1", "t002", "skipped")
    r = _watch(tree, "m1")
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip().splitlines()[-1].split(" ", 1)[1].startswith("DONE t001=done t002=skipped")


def test_watch_missing_and_archived_mission_exit_nonzero(tree):
    r = _watch(tree, "nope")
    assert r.returncode == 1 and "見つからない" in r.stdout
    (tree / "queue" / "archive" / "old").mkdir(parents=True)
    r = _watch(tree, "old")
    assert r.returncode == 1 and "archive 済み" in r.stdout


def test_watch_prints_only_on_change_and_resumes(tree):
    q = tree / "queue"
    _card(q, "m1", "t001", "in_progress")
    env = _env(CREWVIA_QUEUE=str(q))
    p = subprocess.Popen(["bash", str(SCRIPTS / "watch_mission.sh"), "m1", "--interval", "1"],
                         stdout=subprocess.PIPE, text=True, env=env)
    try:
        first = p.stdout.readline()
        assert "t001=in_progress" in first            # 起動時に現状を 1 行
        time.sleep(2.5)                                # 変化なし → 出力なし
        _card(q, "m1", "t001", "done")
        out, _ = p.communicate(timeout=20)
    finally:
        if p.poll() is None:
            p.terminate()
    assert p.returncode == 0
    assert out.strip().count("\n") == 0 and "DONE t001=done" in out   # 途中の無変化の行が無い


def test_watch_unreadable_card_is_not_pending_nor_terminal(tree):
    q = tree / "queue"
    _card(q, "m1", "t001", "done")
    (q / "missions" / "m1" / "tasks" / "t002.md").write_text("---\n: : [broken\n---\n")
    with pytest.raises(subprocess.TimeoutExpired):
        # 読めない card があるので終端にならず待ち続ける
        subprocess.run(["bash", str(SCRIPTS / "watch_mission.sh"), "m1", "--interval", "1"],
                       capture_output=True, text=True, env=_env(CREWVIA_QUEUE=str(q)), timeout=4)
    p = subprocess.Popen(["bash", str(SCRIPTS / "watch_mission.sh"), "m1", "--interval", "1"],
                         stdout=subprocess.PIPE, text=True, env=_env(CREWVIA_QUEUE=str(q)))
    try:
        line = p.stdout.readline()
    finally:
        p.terminate()
        p.wait()
    assert "t002=UNREADABLE" in line and "t002=pending" not in line


def test_watch_ignores_its_own_name_in_command_line(tree):
    """待つ対象の名前を含むコマンド行の下でも、自己一致で誤判定しない (card だけを見る)。"""
    q = tree / "queue"
    _card(q, "tools-collect-run", "t001", "in_progress")
    with pytest.raises(subprocess.TimeoutExpired):
        subprocess.run(["bash", str(SCRIPTS / "watch_mission.sh"), "tools-collect-run", "--interval", "1"],
                       capture_output=True, text=True, env=_env(CREWVIA_QUEUE=str(q)), timeout=3)
    _card(q, "tools-collect-run", "t001", "done")
    r = _watch(tree, "tools-collect-run")
    assert r.returncode == 0


def test_watch_reads_cards_through_the_entry_only():
    """card を sed / grep / open で読む版に差し替えると赤になる = 入口経由であることの確認用の静的検査。"""
    text = (SCRIPTS / "watch_mission.sh").read_text()
    assert "list_task_cards" in text
    assert "sed " not in text.split("exec python3")[1] and "open(" not in text


# -------------------------------------------------------------------- wait_pid

def test_wait_pid_returns_when_process_ends():
    p = subprocess.Popen(["sleep", "1"])
    t0 = time.time()
    # 親が wait しないと zombie になる。zombie も終了として扱う。
    r = _run([SCRIPTS / "wait_pid.sh", p.pid, "--timeout", "20"])
    p.wait()
    assert r.returncode == 0 and time.time() - t0 < 15


def test_wait_pid_timeout():
    p = subprocess.Popen(["sleep", "30"])
    try:
        r = _run([SCRIPTS / "wait_pid.sh", p.pid, "--timeout", "2"])
    finally:
        p.terminate()
        p.wait()
    assert r.returncode == 1 and "timeout" in r.stdout


def test_wait_pid_missing_pid_and_usage():
    assert _run([SCRIPTS / "wait_pid.sh", 4194999]).returncode == 0
    assert _run([SCRIPTS / "wait_pid.sh", "abc"]).returncode == 2
    assert _run([SCRIPTS / "wait_pid.sh"]).returncode == 2


def test_wait_pid_does_not_match_by_command_line(tmp_path):
    """名前を含むコマンド行 (自分自身) の下でも、待つのは pid だけ: 別 pid が居ても影響されない。"""
    name = "unique-collect-run-name"
    p = subprocess.Popen(["bash", "-c", f"sleep 1 # {name}"])
    other = subprocess.Popen(["bash", "-c", f"sleep 30 # {name}"])
    try:
        r = _run([SCRIPTS / "wait_pid.sh", p.pid, "--timeout", "20"])
        p.wait()
    finally:
        other.terminate()
        other.wait()
    assert r.returncode == 0


# ---------------------------------------------------------------- wait_ci_gate

def _gate_tree(tmp_path, outputs):
    """plan.sh の stub: 呼ばれるたびに outputs の次の (rc, 行) を返す。最後は繰り返す。"""
    d = tmp_path / "scripts"
    d.mkdir()
    shutil.copy2(SCRIPTS / "wait_ci_gate.sh", d)
    for lib in SCRIPTS.glob("lib_*.py"):      # lib_ci_status.py が読む lib ごと (実物を見る)
        (d / lib.name).symlink_to(lib)
    cnt = tmp_path / "count"
    cnt.write_text("0")
    cases = "\n".join(f"    {i}) echo '{line}'; exit {rc} ;;" for i, (rc, line) in enumerate(outputs))
    last = len(outputs) - 1
    (d / "plan.sh").write_text(
        f'#!/usr/bin/env bash\nn=$(cat "{cnt}"); echo $((n+1)) > "{cnt}"\n'
        f'[ "$n" -gt {last} ] && n={last}\n'
        f'echo "args: $*" >> "{tmp_path}/args"\ncase $n in\n{cases}\nesac\n')
    os.chmod(d / "plan.sh", 0o755)   # 本物の plan.sh は実行可能 (wait_ci_gate.sh は直接呼ぶ)
    return d / "wait_ci_gate.sh", cnt


def test_ci_gate_waits_through_inconclusive_then_pass(tmp_path):
    sh, cnt = _gate_tree(tmp_path, [
        (1, "ci-gate: DENY PR #7 running"),
        (1, "ci-gate: DENY PR #7 head_mismatch"),
        (1, "ci-gate: DENY PR #7 no_required_check"),
        (0, "ci-gate: PASS PR #7 head=" + "a" * 40),
    ])
    r = _run([sh, 7, "--repo", "o/n", "--interval", "1", "--timeout", "30"])
    assert r.returncode == 0 and "PASS PR #7 head=" + "a" * 40 in r.stdout
    assert cnt.read_text().strip() == "4"
    assert "ci-gate 7 --repo o/n" in (tmp_path / "args").read_text()


@pytest.mark.parametrize("reason", ["failed", "unknown:gh_pr_not_found", "no_required_check_config", "unknown:no_pr_head", "unknown:state_unreadable"])
def test_ci_gate_conclusive_deny_exits_1_at_once(tmp_path, reason):
    sh, cnt = _gate_tree(tmp_path, [(1, f"ci-gate: DENY PR #7 {reason}")])
    r = _run([sh, 7, "--interval", "1", "--timeout", "5"])
    assert r.returncode == 1 and r.stdout.strip() == f"ci-gate: DENY PR #7 {reason}"
    assert cnt.read_text().strip() == "1"


def test_ci_gate_timeout_and_usage(tmp_path):
    sh, _ = _gate_tree(tmp_path, [(1, "ci-gate: DENY PR #7 running")])
    r = _run([sh, 7, "--interval", "1", "--timeout", "2"])
    assert r.returncode == 3 and "running" in r.stdout
    assert _run([sh]).returncode == 2
    assert _run([sh, "x"]).returncode == 2


@pytest.mark.parametrize("reason", ["unknown:gh_timeout", "unknown:gh_exit_1", "unknown:gh_unavailable", "unknown:no_record"])
def test_ci_gate_waits_through_transient_failures(tmp_path, reason):
    sh, cnt = _gate_tree(tmp_path, [(1, f"ci-gate: DENY PR #7 {reason}"), (0, "ci-gate: PASS PR #7 head=" + "b" * 40)])
    r = _run([sh, 7, "--interval", "1", "--timeout", "30"])
    assert r.returncode == 0 and cnt.read_text().strip() == "2"
    if reason == "unknown:no_record":
        assert "記録がまだ無い" in r.stdout


def test_ci_gate_passes_plan_sh_stderr_on_conclusion(tmp_path):
    sh, _ = _gate_tree(tmp_path, [(1, "")])
    p = tmp_path / "scripts" / "plan.sh"
    p.write_text('#!/usr/bin/env bash\necho "usage: bad --repo" >&2\nexit 1\n')
    r = _run([sh, 7, "--interval", "1"])
    assert r.returncode == 1 and "unknown:no_output" in r.stdout and "usage: bad --repo" in r.stderr


def test_wait_set_is_defined_only_in_lib():
    import re
    text = (SCRIPTS / "wait_ci_gate.sh").read_text()
    assert not re.search(r"head_mismatch|no_required_check|gh_timeout", "\n".join(
        ln for ln in text.splitlines() if not ln.lstrip().startswith("#")))


def test_wait_pid_detects_pid_reuse_by_starttime(tmp_path):
    """starttime が変わったら元のプロセスは終わっている (pid の再利用)。判定を消すと timeout になり赤。"""
    proc = tmp_path / "proc" / "4242"
    proc.mkdir(parents=True)
    fields = lambda st: "4242 (a b) S " + " ".join(["0"] * 18 + [str(st)] + ["0"] * 5)
    (proc / "stat").write_text(fields(1000))
    p = subprocess.Popen(["bash", "-c", f"sleep 2; echo '{fields(2000)}' > {proc}/stat"])
    try:
        r = _run([SCRIPTS / "wait_pid.sh", 4242, "--timeout", "15"],
                 env=_env(WAIT_PID_PROC_ROOT=str(tmp_path / "proc"), CREWVIA_MUX_TEST_ISOLATION="1"))
    finally:
        p.wait()
    assert r.returncode == 0 and "再利用" in r.stdout


def test_wait_pid_stderr_is_empty_for_missing_and_finished_pid():
    """居ない pid・正常終了で stderr に何も出ない (|| return 1 がコメントに入ると unbound variable が出る)。"""
    r = _run([SCRIPTS / "wait_pid.sh", 2147483646])
    assert r.returncode == 0 and r.stderr == ""
    p = subprocess.Popen(["sleep", "1"])
    r = _run([SCRIPTS / "wait_pid.sh", p.pid, "--timeout", "15"])
    p.wait()
    assert r.returncode == 0 and r.stderr == ""


def test_wait_pid_ignores_proc_root_outside_test_isolation(tmp_path):
    """CREWVIA_MUX_TEST_ISOLATION が無ければ WAIT_PID_PROC_ROOT は読まない (本物の /proc を見る)。"""
    p = subprocess.Popen(["sleep", "30"])
    try:
        r = _run([SCRIPTS / "wait_pid.sh", p.pid, "--timeout", "1"],
                 env=_env(WAIT_PID_PROC_ROOT=str(tmp_path / "nope")))
    finally:
        p.kill(); p.wait()
    assert r.returncode == 1 and "timeout" in r.stdout


def test_ci_gate_passes_since_to_plan_sh(tmp_path):
    import re
    sh, _ = _gate_tree(tmp_path, [(1, "ci-gate: DENY PR #7 failed_before_wait"), (1, "ci-gate: DENY PR #7 failed")])
    r = _run([sh, 7, "--interval", "1", "--timeout", "30"])
    assert r.returncode == 1 and r.stdout.strip() == "ci-gate: DENY PR #7 failed"
    lines = (tmp_path / "args").read_text().splitlines()
    assert len(lines) == 2 and all(re.search(r"--since [0-9]+$", ln) for ln in lines)
