#!/usr/bin/env python3
"""
tests/test_dispatcher_no_worker_after_retirement.py

t003 (mission 20261130-test-lock-and-no-worker)

## 直している欠陥

Worker が退役して窓も mux の記録 (registry/mux/<name>-worker.json) も消えた後、heartbeat が
AGENT_PRESENCE_TTL (600 秒) のあいだ新しいまま残る。`lib_worker_target.alive_workers` は
「窓 ∪ 新しい heartbeat」なので、その退役済み Worker が no_worker の `can_handle` に入り、
reopen した task の「Worker を起動してください」が最大 10 分出ない (11-29 に 3 回中 2 回)。

直し方: no_worker の判定だけ、窓が無く **mux の記録も無い** Worker を数えない。
記録は dispatcher が「pane が確かに無い」と見たときにだけ消す (lib_mux.reap_stale_records)
ので、窓が一時的に落ちただけ (記録は残る) の Worker はこれまでどおり数える (PR #154)。

本物の dispatcher.sh の python を exec() して dispatch() を呼ぶ (実 mux には触れない)。
"""

import os
import re
import sys
import time
import types
from pathlib import Path

import pytest

REPO_ROOT_DIR = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT_DIR / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))

import lib_mux  # noqa: E402

DISPATCHER_SH = SCRIPTS_DIR / "dispatcher.sh"

AGENT = "Hanako"
WINDOW = f"{AGENT}-worker"
DIRECTOR = "Sora-director"
SLUG = "20261130-no-worker-retired"


def _put_roster(root: Path) -> None:
    """名簿は lib_registry の書き込み口で作る (生の write_text は scripts/test_registry_lock.sh が検出する)。"""
    import lib_registry
    lib_registry.write(
        str(root / "registry" / "workers.yaml"), "", [AGENT],
        {AGENT: {"name": AGENT, "skills": ["code"], "task_count": 0, "last_active": ""}})


class FakeMux:
    def __init__(self, windows=None):
        self.windows = list(windows or [])
        self.sent = []

    def available(self):
        return True

    def list(self, suffix=None):
        if suffix:
            return [n for n in self.windows if n.endswith(suffix)]
        return list(self.windows)

    def send(self, target, message):
        self.sent.append((target, message))
        return True

    def kill(self, target):
        return True

    def state(self, target):
        return "unknown"

    def capture(self, target):
        return ""

    def pid(self, target):
        return 4242 if target in self.windows else None

    def reap_stale_records(self):
        return []


def _build_repo(tmp_path: Path) -> Path:
    root = tmp_path / "repo"
    (root / ".git").mkdir(parents=True)
    (root / "registry" / "mux").mkdir(parents=True)
    (root / "registry" / "heartbeats").mkdir(parents=True)
    queue = root / "queue"
    (queue / "missions" / SLUG / "tasks").mkdir(parents=True)
    (queue / "assignments").mkdir(parents=True)
    (queue / "state.yaml").write_text(
        f"active_missions:\n  - {SLUG}\ndefault_mission: {SLUG}\n")
    (queue / "missions" / SLUG / "mission.yaml").write_text(
        f'title: no worker test\nslug: {SLUG}\nstatus: in_progress\n'
        f'created_at: "2026-11-30T00:00:00Z"\ncompleted_at: null\nnext_task_id: 2\n')
    (queue / "missions" / SLUG / "tasks" / "t001.md").write_text(
        "---\nid: t001\ntitle: reopened work\nskills: [code]\npriority: high\n"
        "status: pending\nblocked_by: []\ntarget_dir: null\nworker: null\n"
        "started_at: null\ncompleted_at: null\n---\n\n## Description\nwork\n\n## Result\n")
    _put_roster(root)
    # 退役直後を模す: heartbeat は新しい (退役の数十秒前に tool を叩いた)
    (root / "registry" / "heartbeats" / AGENT).write_text("alive")
    os.utime(root / "registry" / "heartbeats" / AGENT, (time.time() - 60,) * 2)
    return root


def _load_dispatcher(root: Path, mux: FakeMux) -> dict:
    text = DISPATCHER_SH.read_text()
    m = re.search(r"<<'PYEOF'\n(.*)\nPYEOF", text, re.S)
    assert m, "dispatcher.sh の python heredoc が見つからない"
    src, n = re.subn(r"\n# --- CYCLE ENTRY POINT ---\n.*$", "", m.group(1), flags=re.S)
    assert n == 1

    fake = types.ModuleType("lib_mux")
    fake.Mux = lambda: mux
    fake.repo_identity_ok = lib_mux.repo_identity_ok
    fake.pane_record_path = lib_mux.pane_record_path
    previous = sys.modules.get("lib_mux")
    sys.modules["lib_mux"] = fake
    old_argv = sys.argv
    sys.argv = ["dispatcher-embedded", str(root / "queue"), str(root / "registry"),
                str(root / "notify-cache.json"), "300", "60", str(root / "dispatcher.log")]
    try:
        ns = {"__name__": "dispatcher_under_test"}
        exec(compile(src, str(DISPATCHER_SH) + " (embedded, test)", "exec"), ns)
        return ns
    finally:
        sys.argv = old_argv
        if previous is None:
            sys.modules.pop("lib_mux", None)
        else:
            sys.modules["lib_mux"] = previous


def _no_worker_notices(mux: FakeMux) -> list:
    return [msg for target, msg in mux.sent
            if target == DIRECTOR and "Worker を起動してください" in msg]


def _run(root: Path, windows) -> FakeMux:
    mux = FakeMux(windows)
    _load_dispatcher(root, mux)["dispatch"]()
    return mux


def _write_record(root: Path) -> None:
    lib_mux.pane_record_path(WINDOW, repo_root=root).write_text("{}")


def test_red_retired_worker_with_fresh_heartbeat_does_not_hide_no_worker(tmp_path):
    """窓も記録も無い (退役済み) Worker は、heartbeat が新しくても「担当できる」に入れない。"""
    root = _build_repo(tmp_path)
    mux = _run(root, [DIRECTOR])
    assert _no_worker_notices(mux), f"no_worker の通知が出ていない: {mux.sent}"


def test_window_missing_but_record_kept_still_counts_as_alive(tmp_path):
    """窓が一時的に落ちただけ (記録は残る) の Worker は従来どおり数える (PR #154 を壊さない)。"""
    root = _build_repo(tmp_path)
    _write_record(root)
    mux = _run(root, [DIRECTOR])
    assert not _no_worker_notices(mux), f"生きている Worker に通知した: {mux.sent}"


def test_live_window_counts_as_alive(tmp_path):
    root = _build_repo(tmp_path)
    mux = _run(root, [DIRECTOR, WINDOW])
    assert not _no_worker_notices(mux), f"窓のある Worker に通知した: {mux.sent}"


def test_notice_is_not_repeated_while_state_is_unchanged(tmp_path):
    """同じ状況で通知を重ねない (should_notify の dedupe は今のまま)。"""
    root = _build_repo(tmp_path)
    mux = FakeMux([DIRECTOR])
    ns = _load_dispatcher(root, mux)
    ns["dispatch"]()
    ns["dispatch"]()
    assert len(_no_worker_notices(mux)) == 1, mux.sent


if __name__ == "__main__":  # pragma: no cover
    sys.exit(pytest.main([__file__, "-v"]))
