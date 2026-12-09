"""PR の CI の門 (`lib_ci_status.gate_verdict` と `plan.sh ci-gate`)。設計: knowledge/ci-wait-operations.md §2.2。

固定すること: 通る条件は全部 AND (記録の head == PR の現 head・全体 passed・必須 check `ci-ok` が passed・記録が新しい)。
それ以外 (running / failed / unknown / none / 古い / head 違い / 読めない / 取り直せない) は全部「通さない」(fail-closed)。
誰もまだ呼ばない (挙動は変わらない) ので、呼び出し元が増えたらこのテストが赤になる。
gh は stub (本物の GitHub に飛ばさない)。赤の実証は `tests/red_proof_ci_gate.py`。
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import stat
import sys

import pytest

from fixture_tree import REPO_ROOT
from test_git_policy_pull_and_pr_base_cutover import AGENT, MISSION, Repo  # noqa: E402

sys.path.insert(0, str(REPO_ROOT / "scripts"))

import lib_ci_status as ci  # noqa: E402

HEAD = "086c9f5e50a133f7cbdd789d5b9c36c4be6bd520"
OTHER = "1111111111111111111111111111111111111111"
NOW = 1_800_000_000.0


def chk(name, state="passed"):
    return {"name": name, "state": state, "conclusion": None, "started_at": None, "completed_at": None}


def rec(checks=None, *, state=None, head=HEAD, observed=NOW - 30, scope="", **extra):
    """既定の `scope=""` は card に pr_repo の無い (crewvia 本体の) scope。別 repo の PR を模すときは
    呼び出し元が `scope="repo:..."` を渡す (`record_matches_card` が scope 欄の無さを不一致にする側に
    なった後も、通常の fixture は「観測済み」の記録として扱われること)。"""
    checks = [chk("pytest"), chk("ci-ok")] if checks is None else checks
    state = ci.overall_state(checks) if state is None else state
    return {"pr": 313, "head": head, "state": state, "checks": checks, "observed_at": observed,
            "summary": "s", "scope": scope, **extra}


def verdict(record, pr_head=HEAD, now=NOW, scope="", **kw):
    return ci.gate_verdict(record, pr_head=pr_head, now=now, scope=scope, **kw)


# ---------------------------------------------------------------------------
# 純粋関数
# ---------------------------------------------------------------------------

def test_green_record_with_required_check_passes():
    assert verdict(rec()) == (True, "ok")


@pytest.mark.parametrize("record,reason", [
    (rec([chk("pytest"), chk("ci-ok", "running")]), "running"),
    (rec([chk("pytest", "failed"), chk("ci-ok")]), "failed"),
    (rec([chk("pytest"), chk("ci-ok", "unknown")]), "unknown:check"),
    (rec([]), "none"),
    (rec([chk("pytest")]), "no_required_check"),
    (rec([chk("pytest"), chk("ci-ok", "neutral")]), "no_required_check"),   # skipped は緑と数えない
    (rec([chk("ci-ok"), chk("ci-ok", "failed")], state="passed"), "no_required_check"),
    (rec([chk("ci-OK")]), "no_required_check"),
    (rec(head=OTHER), "head_mismatch"),
    (rec(head=None), "head_mismatch"),
    (rec(observed=NOW - 601), "stale"),
    (rec(observed=NOW + 5), "stale"),                                          # 未来の時刻
    ({"pr": 313, "head": None, "state": "unknown", "checks": [], "observed_at": NOW, "summary": "s",
      "reason": "gh_timeout"}, "unknown:gh_timeout"),
    ({"pr": None, "head": None, "state": "no_pr", "checks": [], "observed_at": NOW, "summary": "s"}, "unknown:no_pr"),
])
def test_everything_but_a_fresh_green_head_match_is_refused(record, reason):
    assert verdict(record) == (False, reason)


def test_boundary_of_freshness():
    assert verdict(rec(observed=NOW - 600))[0] is True
    assert verdict(rec(observed=NOW - 600.5)) == (False, "stale")


@pytest.mark.parametrize("record", [None, {}, [], "x", rec(state="bogus"), {**rec(), "checks": "x"},
                                    {k: v for k, v in rec().items() if k != "summary"},
                                    {**rec(), "observed_at": float("nan")}, {**rec(), "head": "abc"}])
def test_unreadable_record_is_refused(record):
    assert verdict(record) == (False, "unknown:unreadable")


@pytest.mark.parametrize("pr_head", [None, "", "abc", HEAD.upper(), 5])
def test_pr_head_that_could_not_be_fetched_is_refused(pr_head):
    assert verdict(rec(), pr_head=pr_head) == (False, "unknown:no_pr_head")


@pytest.mark.parametrize("now", [None, float("nan"), True, "x"])
def test_bad_clock_is_refused(now):
    assert verdict(rec(), now=now) == (False, "unknown:bad_clock")


def test_reason_from_a_record_is_sanitized():
    r = rec(state="unknown", checks=[], reason="bad\nreason\x1b[31m")
    ok, reason = verdict(r)
    assert not ok and "\n" not in reason and "\x1b" not in reason


def test_fetch_pr_head_failures_are_reasons_not_exceptions(monkeypatch, tmp_path):
    monkeypatch.setenv("CREWVIA_MUX_TEST_ISOLATION", "1")
    monkeypatch.setenv("CREWVIA_CI_ALLOW_GH_IN_TESTS", "1")

    class P:
        def __init__(self, rc, out):
            self.returncode, self.stdout = rc, out

    def runner(out, rc=0):
        return lambda *a, **k: P(rc, out)

    f = lambda r: ci.fetch_pr_head(1, cwd=str(tmp_path), runner=r)  # noqa: E731
    assert f(runner(json.dumps({"headRefOid": HEAD}))) == (HEAD, None)
    assert f(runner("", 1)) == (None, "gh_exit_1")
    assert f(runner("not json")) == (None, "bad_json")
    assert f(runner("[]")) == (None, "bad_head")
    assert f(runner(json.dumps({"headRefOid": "zz"}))) == (None, "bad_head")


@pytest.mark.structural
def test_nobody_calls_the_gate_yet():
    """B は『誰も呼ばない』PR。呼び出し元を足すのは C (dispatcher の通知)。足すなら許可表を意図して広げる。"""
    # scripts/wait_ci_gate.sh は `plan.sh ci-gate` を引き直すだけの待ちラッパー (Director の merge 前の定型の待ち。
    # 判定は plan.sh の 1 か所・待ちを解く / done にする / Rule 5 を黙らせる用途ではない。knowledge/common-wait-scripts.md)。
    allowed = {"scripts/lib_ci_status.py", "scripts/plan.sh", "scripts/wait_ci_gate.sh"}
    hits = set()
    for p in list((REPO_ROOT / "scripts").rglob("*")) + list((REPO_ROOT / "hooks").rglob("*")):
        if p.is_file() and p.suffix in {".py", ".sh"} or p.name == "plan.sh":
            try:
                text = p.read_text()
            except (OSError, UnicodeDecodeError):
                continue
            if re.search(r"gate_verdict|ci-gate", text):
                hits.add(str(p.relative_to(REPO_ROOT)))
    assert hits <= allowed, hits - allowed


# ---------------------------------------------------------------------------
# plan.sh ci-gate (gh は PATH の stub)
# ---------------------------------------------------------------------------

@pytest.fixture
def repo(tmp_path):
    r = Repo(tmp_path)
    shutil.copytree(REPO_ROOT / "config", r.root / "config")
    shutil.copytree(REPO_ROOT / "hooks", r.root / "hooks")
    return r


def put_gh(repo, head=HEAD, rc=0):
    d = repo.base / "bin"
    d.mkdir(exist_ok=True)
    g = d / "gh"
    g.write_text(f'#!/bin/sh\nif [ {rc} -ne 0 ]; then exit {rc}; fi\n'
                 f'echo \'{json.dumps({"headRefOid": head})}\'\n')
    g.chmod(g.stat().st_mode | stat.S_IXUSR)
    repo.env["PATH"] = f"{d}:{os.environ['PATH']}"


def done_with_pr(repo, pr=313):
    p = repo.plan("pull", "--agent", AGENT, "--skills", "code", "--task", "t001", "--mission", MISSION)
    assert p.returncode == 0, p.stderr
    ex = json.loads(p.stdout)["execution_id"]
    d = repo.plan("done", "t001", "ok", "--mission", MISSION, "--pr", str(pr), "--execution", ex)
    assert d.returncode == 0, d.stderr


def write_rec(repo, record):
    assert ci.write_record(repo.root / "registry", MISSION, "t001", record)


def snapshot(root: pathlib.Path):
    return {str(p): p.read_bytes() for p in sorted(root.rglob("*")) if p.is_file() and ".git" not in p.parts}


def gate(repo, *a):
    return repo.plan("ci-gate", *a, agent=None)


def test_cli_passes_with_the_current_head_in_the_line(repo):
    done_with_pr(repo)
    put_gh(repo)
    import time
    write_rec(repo, rec(observed=time.time() - 5))
    before = snapshot(repo.root / "queue"), snapshot(repo.root / "registry")
    p = gate(repo, "313")
    assert (p.returncode, p.stdout) == (
        0, f"ci-gate: PASS PR #313 head={HEAD}\nci-gate: approved_head no_approval\n"), p.stderr
    assert (snapshot(repo.root / "queue"), snapshot(repo.root / "registry")) == before    # 読み取り専用


@pytest.mark.parametrize("gh_head,reason", [(OTHER, "head_mismatch")])
def test_cli_refuses_when_the_pr_moved_on(repo, gh_head, reason):
    import time
    done_with_pr(repo)
    put_gh(repo, head=gh_head)
    write_rec(repo, rec(observed=time.time() - 5))
    p = gate(repo, "313")
    assert (p.returncode, p.stdout) == (1, f"ci-gate: DENY PR #313 {reason}\n")


def test_cli_refuses_when_gh_cannot_answer(repo):
    import time
    done_with_pr(repo)
    put_gh(repo, rc=1)
    write_rec(repo, rec(observed=time.time() - 5))
    p = gate(repo, "313")
    assert (p.returncode, p.stdout) == (1, "ci-gate: DENY PR #313 unknown:no_pr_head\n") or \
        p.stdout == "ci-gate: DENY PR #313 unknown:gh_exit_1\n"
    assert p.returncode == 1


def test_cli_refuses_without_a_record_or_with_a_broken_one(repo):
    done_with_pr(repo)
    put_gh(repo)
    p = gate(repo, "313")
    assert (p.returncode, p.stdout) == (1, "ci-gate: DENY PR #313 unknown:no_record\n")
    d = repo.root / "registry" / "ci"
    d.mkdir(parents=True, exist_ok=True)
    (d / f"{MISSION}__t001.json").write_text("{broken")
    p = gate(repo, "313")
    assert (p.returncode, p.stdout) == (1, "ci-gate: DENY PR #313 unknown:no_record\n")


def test_cli_ignores_a_record_of_another_pr_and_another_repo(repo):
    import time
    done_with_pr(repo, pr=313)
    put_gh(repo)
    write_rec(repo, rec(observed=time.time() - 5))
    assert gate(repo, "314").stdout == "ci-gate: DENY PR #314 unknown:no_record\n"
    other = repo.base / "other"
    other.mkdir()
    assert gate(repo, "313", "--target-dir", str(other)).stdout == "ci-gate: DENY PR #313 unknown:no_record\n"


@pytest.mark.parametrize("args", [[], ["x"], ["0"], ["-3"], ["313", "314"], ["313", "--target-dir", " "],
                                  ["313", "--bogus"]])
def test_cli_usage_errors_are_exit_1_and_stdout_empty(repo, args):
    p = gate(repo, *args)
    assert p.returncode == 1 and not p.stdout.startswith("ci-gate: PASS")


# --- t001: card の pr_repo で (repo, PR) を束ねる ---

def test_cli_gate_binds_records_by_pr_repo(repo):
    import time
    done_with_pr(repo)
    u = repo.plan("update", "t001", "--pr-repo", "Tyz-Works/Irc-Relay", "--mission", MISSION)
    assert u.returncode == 0, u.stderr
    put_gh(repo)
    cfg = repo.root / "config" / "crewvia.yaml"       # 他 repo の門は config に載った repo だけ (t001 / 20261114)
    cfg.write_text(cfg.read_text().replace("required_checks: {}", 'required_checks: {"tyz-works/irc-relay": [pytest, ci-ok]}'))
    write_rec(repo, rec(observed=time.time() - 5, scope="repo:tyz-works/irc-relay"))
    # crewvia の repo の #313 としては記録が無い (別 repo の PR の記録を使わない)
    assert gate(repo, "313").stdout == "ci-gate: DENY PR #313 unknown:no_record\n"
    assert gate(repo, "313", "--repo", "other/repo").stdout == "ci-gate: DENY PR #313 unknown:no_record\n"
    p = gate(repo, "313", "--repo", "tyz-works/irc-relay")
    assert p.returncode == 0 and f"PASS PR #313 head={HEAD}" in p.stdout, p.stderr


def test_cli_gate_excludes_a_card_whose_current_scope_no_longer_resolves(repo):
    """card の **今の** pr_repo が決められない (手編集などで不正な形になった) ときは、記録の `scope` 欄が
    たまたま要求 scope と同じ値でも、その card の候補ごと外す (`_CI_STATUS.pr_scope(meta) != gate_scope`)。
    lib 側の記録単体の scope 照合だけに頼ると、「card は今 scope を決められない」という事実そのものは
    記録に現れないので穴になる (plan.sh の cmd_ci_gate の pre-filter の役目。read_record の scope 照合とは
    独立の不変条件 — どちらか片方を抜いても他方が discriminate できるよう、この 1 本で両方を固定する)。"""
    import time
    done_with_pr(repo)
    put_gh(repo)
    write_rec(repo, rec(observed=time.time() - 5, scope=""))      # pr_repo が無かった頃の正しい観測
    card = repo.card_path()
    text = card.read_text()
    assert "pr_repo" not in text
    card.write_text(text.replace("pr_number: 313\n", "pr_number: 313\npr_repo: nope\n"))   # 手編集: 形が不正
    p = gate(repo, "313")
    assert p.returncode == 1 and p.stdout == "ci-gate: DENY PR #313 unknown:no_record\n", p.stdout


@pytest.mark.parametrize("bad", ["nope", "a/b/c", ""])
def test_cli_gate_rejects_a_bad_repo_and_update_rejects_a_bad_pr_repo(repo, bad):
    done_with_pr(repo)
    assert gate(repo, "313", "--repo", bad).returncode == 1
    assert repo.plan("update", "t001", "--pr-repo", bad if bad else "x", "--mission", MISSION).returncode != 0 or bad == ""


def test_update_pr_repo_can_be_cleared(repo):
    done_with_pr(repo)
    assert repo.plan("update", "t001", "--pr-repo", "a/b", "--mission", MISSION).returncode == 0
    assert repo.plan("update", "t001", "--pr-repo", "null", "--mission", MISSION).returncode == 0
    card = next((repo.root / "queue" / "missions" / MISSION / "tasks").glob("t001.md")).read_text()
    assert "pr_repo" not in card


# ---------------------------------------------------------------------------
# 待ち始めより古い failed (wait_ci_gate.sh の --since)
# ---------------------------------------------------------------------------

def test_failed_recorded_before_wait_is_not_a_conclusion():
    r = rec([chk("pytest", "failed"), chk("ci-ok", "failed")], observed=NOW - 100)
    assert verdict(r) == (False, "failed")
    assert ci.reason_for_wait("failed", r, NOW - 50) == "failed_before_wait"
    assert ci.gate_reason_is_waitable("failed_before_wait")


def test_failed_recorded_after_wait_start_is_a_conclusion():
    r = rec([chk("pytest", "failed"), chk("ci-ok", "failed")], observed=NOW - 10)
    assert ci.reason_for_wait("failed", r, NOW - 50) == "failed"


@pytest.mark.parametrize("since", [None, True, float("nan"), "x"])
def test_reason_for_wait_ignores_bad_since(since):
    assert ci.reason_for_wait("failed", rec(observed=NOW - 100), since) == "failed"


def test_reason_for_wait_only_rewrites_failed():
    assert ci.reason_for_wait("running", rec(observed=NOW - 100), NOW) == "running"


def test_cli_since_turns_an_older_failed_into_a_waitable_reason(repo):
    import time
    done_with_pr(repo)
    put_gh(repo)
    now = time.time()
    write_rec(repo, rec([chk("pytest", "failed"), chk("ci-ok", "failed")], observed=now - 100))
    p = gate(repo, "313", "--since", str(now - 20))
    assert (p.returncode, p.stdout) == (1, "ci-gate: DENY PR #313 failed_before_wait\n")
    p = gate(repo, "313", "--since", str(now - 200))       # 待ち始めの後に取り直された failed は結論
    assert (p.returncode, p.stdout) == (1, "ci-gate: DENY PR #313 failed\n")
    assert gate(repo, "313").stdout == "ci-gate: DENY PR #313 failed\n"
    assert gate(repo, "313", "--since", "x").returncode != 0
