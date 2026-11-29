"""herdr: 応答が読めなかった tab create の残りの再利用と、shell_pid の型検査。"""
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import lib_mux  # noqa: E402

NAME = "Omar-worker"
LABEL = lib_mux._pane_name(NAME)


class _Fake:
    def __init__(self, create_resp):
        self.create_resp = create_resp
        self.calls = []
        self.panes = []
        self.tabs = []

    def run(self, verb, args=None, timeout=None):
        self.calls.append((verb, list(args or [])))
        if verb == "pane_list":
            return {"result": {"panes": [dict(p) for p in self.panes]}}
        if verb == "tab_list":
            return {"result": {"tabs": list(self.tabs)}}
        if verb == "tab_create":
            # 作られはするが応答は読めない
            self.tabs.append({"tab_id": "t9", "label": LABEL})
            self.panes.append({"tab_id": "t9", "pane_id": "p9"})   # pane の label は空
            return self.create_resp
        if verb == "pane_rename":
            for p in self.panes:
                if p["pane_id"] == args[0]:
                    p["label"] = args[1]
        return {"result": {"type": "ok"}}

    def n(self, verb):
        return sum(1 for v, _ in self.calls if v == verb)


def _backend(monkeypatch, fake):
    monkeypatch.setattr(lib_mux, "_herdr_run", fake.run)
    b = lib_mux.HerdrBackend()
    monkeypatch.setattr(b, "_workspace_id", lambda: "ws1")
    monkeypatch.setattr(b, "_guard", lambda *a, **k: None, raising=False)
    monkeypatch.setattr(b, "_write_cache", lambda *a, **k: None)
    monkeypatch.setattr(b, "_pre_launch_ok", lambda name: True)
    monkeypatch.setattr(b, "_pane_process_state", lambda pid: lib_mux.PANE_IDLE)
    monkeypatch.setattr(lib_mux, "_wait_until_launched", lambda *a, **k: True)
    return b


def test_unreadable_tab_create_leftover_is_reused_not_duplicated(monkeypatch):
    fake = _Fake({"result": {"tab": "oops", "root_pane": {"pane_id": 5}}})
    b = _backend(monkeypatch, fake)
    assert b.spawn(NAME, "true") is False          # 1 回目: 応答が読めない
    assert fake.n("tab_create") == 1
    assert b.spawn(NAME, "true") is True           # 2 回目: 残った tab を再利用
    assert fake.n("tab_create") == 1               # tab は増えない
    assert len(fake.tabs) == 1
    assert ("pane_run", ["p9", "true"]) in fake.calls
    assert not any(v in ("tab_close", "pane_close", "kill") for v, _ in fake.calls)


def test_leftover_with_live_occupant_is_refused(monkeypatch):
    fake = _Fake({})
    b = _backend(monkeypatch, fake)
    b.spawn(NAME, "true")
    monkeypatch.setattr(b, "_pane_process_state", lambda pid: lib_mux.PANE_LIVE)
    assert b.spawn(NAME, "true") is False
    assert b.last_spawn_refusal == lib_mux.SPAWN_OCCUPIED
    assert fake.n("tab_create") == 1


@pytest.mark.parametrize("bad", [True, False, 0, -1, "12a", "", None, 1.5])
def test_shell_pid_must_be_positive_int(monkeypatch, bad):
    b = lib_mux.HerdrBackend()
    monkeypatch.setattr(b, "_guard", lambda *a, **k: None, raising=False)
    monkeypatch.setattr(b, "_resolve_ids", lambda n: {"tab_id": "t1", "pane_id": "p1"})
    monkeypatch.setattr(lib_mux, "_herdr_run",
                        lambda *a, **k: {"result": {"process_info": {"shell_pid": bad}}})
    assert b._inspect_pane(NAME) == ("t1", None)


@pytest.mark.parametrize("good,want", [(123, 123), ("456", 456)])
def test_shell_pid_valid(monkeypatch, good, want):
    b = lib_mux.HerdrBackend()
    monkeypatch.setattr(b, "_guard", lambda *a, **k: None, raising=False)
    monkeypatch.setattr(b, "_resolve_ids", lambda n: {"tab_id": "t1", "pane_id": "p1"})
    monkeypatch.setattr(lib_mux, "_herdr_run",
                        lambda *a, **k: {"result": {"process_info": {"shell_pid": good}}})
    assert b._inspect_pane(NAME) == ("t1", want)
