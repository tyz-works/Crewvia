"""herdr: 応答が読めなかった tab create の残りの再利用と、shell_pid の型検査。"""
import os
import sys
import threading
import time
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
        if verb == "pane_run":
            return {}      # 実物 (herdr 0.9.5): 成功は rc0・stdout 空 → _herdr_run は {} を返す (result 無し)
        return {"result": {"type": "ok"}}

    def n(self, verb):
        return sum(1 for v, _ in self.calls if v == verb)


@pytest.fixture(autouse=True)
def _tmp_repo(monkeypatch, tmp_path):
    """マーク・lock は registry/mux の下に書かれる。本物の checkout に書かない。"""
    monkeypatch.setattr(lib_mux, "_own_repo_root", lambda: tmp_path)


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


def test_same_label_tab_without_our_mark_is_not_touched(monkeypatch):
    """人が手で開いて同じ label を付けた素のシェルの tab (印なし) にはコマンドを打たない。"""
    fake = _Fake({"result": {"tab": {"tab_id": "t1"}, "root_pane": {"pane_id": "p1"}}})
    fake.tabs.append({"tab_id": "tX", "label": LABEL})
    fake.panes.append({"tab_id": "tX", "pane_id": "pX"})
    b = _backend(monkeypatch, fake)
    assert b.spawn(NAME, "true") is True
    assert fake.n("tab_create") == 1                      # 拾わず新しく作る
    assert ("pane_run", ["pX", "true"]) not in fake.calls
    assert ("pane_run", ["p1", "true"]) in fake.calls


def test_mark_is_cleared_after_readable_create_and_after_reuse(monkeypatch, tmp_path):
    ok = _Fake({"result": {"tab": {"tab_id": "t1"}, "root_pane": {"pane_id": "p1"}}})
    b = _backend(monkeypatch, ok)
    assert b.spawn(NAME, "true") is True
    assert not lib_mux._tabcreate_mark_path(NAME).exists()
    bad = _Fake({"result": {"tab": "oops"}})
    b2 = _backend(monkeypatch, bad)
    assert b2.spawn(NAME, "true") is False
    assert lib_mux._tabcreate_mark_path(NAME).exists()    # 残りの証拠
    assert b2.spawn(NAME, "true") is True
    assert not lib_mux._tabcreate_mark_path(NAME).exists()


def test_expired_mark_is_ignored_and_removed(monkeypatch):
    fake = _Fake({"result": {"tab": "oops"}})
    b = _backend(monkeypatch, fake)
    b.spawn(NAME, "true")
    path = lib_mux._tabcreate_mark_path(NAME)
    old = time.time() - lib_mux._TABCREATE_MARK_MAX_AGE_SECONDS - 5
    os.utime(path, (old, old))
    assert lib_mux._tabcreate_mark_fresh(NAME) is False
    assert not path.exists()


def test_concurrent_same_name_spawns_run_the_command_once(monkeypatch):
    """同名 spawn 2 つを同時に走らせても pane_run は 1 回 (tab create の途中で他方が割り込めない)。"""
    fake = _Fake({"result": {"tab": {"tab_id": "t9"}, "root_pane": {"pane_id": "p9"}}})
    in_create = threading.Event()
    release = threading.Event()
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "tab_create":
            in_create.set()
            assert release.wait(10)
        return orig(verb, args, timeout)

    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    b1 = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    b2 = lib_mux.HerdrBackend()
    for attr, val in (("_workspace_id", lambda: "ws1"), ("_write_cache", lambda *a, **k: None),
                      ("_pre_launch_ok", lambda n: True),
                      ("_pane_process_state", lambda pid: lib_mux.PANE_LIVE if
                       any(v == "pane_run" and a[0] == pid for v, a in fake.calls)
                       else lib_mux.PANE_IDLE)):
        monkeypatch.setattr(b2, attr, val)
        monkeypatch.setattr(b1, attr, val)
    monkeypatch.setattr(b2, "_guard", lambda *a, **k: None, raising=False)
    results = {}
    t1 = threading.Thread(target=lambda: results.__setitem__(1, b1.spawn(NAME, "true")))
    t1.start()
    assert in_create.wait(10)
    t2 = threading.Thread(target=lambda: results.__setitem__(2, b2.spawn(NAME, "true")))
    t2.start()
    time.sleep(0.3)          # t2 が lock で待っている (待ちの確認は下の assert。順序は lock が決める)
    assert fake.n("pane_run") == 0
    release.set()
    t1.join(15)
    t2.join(15)
    assert fake.n("pane_run") == 1
    assert fake.n("tab_create") == 1
    assert sorted(results.values()) == [False, True]


def test_spawn_lock_timeout_fails_closed(monkeypatch):
    fake = _Fake({})
    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_HERDR_SPAWN_LOCK_TIMEOUT_SECONDS", 0.2)
    with lib_mux._rex_spawn_lock(
            timeout=1, lock_name=f".herdr-spawn-{lib_mux._pane_name(NAME)}.lock") as held:
        assert held
        assert b.spawn(NAME, "true") is False
    assert b.last_spawn_refusal == lib_mux.SPAWN_UNREADABLE
    assert fake.n("tab_create") == 0 and fake.n("pane_run") == 0


@pytest.mark.parametrize("bad", [True, False])
def test_pane_pid_bool_is_not_used_for_recognition(bad):
    verdicts, others, problem, state = lib_mux._pane_recognition(
        bad, [("x", "/tmp")], proc_root="/proc")
    assert verdicts == {} and others == set()
    assert problem and state == lib_mux.PANE_UNKNOWN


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


def test_rename_failure_after_readable_create_keeps_mark_and_refuses_second_spawn(monkeypatch):
    """読めた create の後に pane rename が失敗 → 印は残り、次の spawn は占有 LIVE を見て断る (二重起動しない)。"""
    fake = _Fake({"result": {"tab": {"tab_id": "t9"}, "root_pane": {"pane_id": "p9"}}})
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "pane_rename":
            fake.calls.append((verb, list(args or [])))
            return None                                  # rename が読めない
        return orig(verb, args, timeout)

    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    assert b.spawn(NAME, "true") is True
    assert lib_mux._tabcreate_mark_path(NAME).exists()
    monkeypatch.setattr(b, "_pane_process_state", lambda pid: lib_mux.PANE_LIVE)
    assert b.spawn(NAME, "true") is False
    assert b.last_spawn_refusal == lib_mux.SPAWN_OCCUPIED
    assert fake.n("tab_create") == 1
    assert fake.n("pane_run") == 1


def test_explicit_tab_create_error_clears_the_mark(monkeypatch):
    fake = _Fake(None)
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "tab_create":
            fake.calls.append((verb, list(args or [])))
            return {"error": {"code": "workspace_not_found", "message": "x"}}
        return orig(verb, args, timeout)

    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    assert b.spawn(NAME, "true") is False
    assert not lib_mux._tabcreate_mark_path(NAME).exists()


def test_tab_create_without_response_keeps_the_mark(monkeypatch):
    """応答が無い (timeout 等で None) は tab が作られたかもしれない = 印は残す。"""
    fake = _Fake(None)
    b = _backend(monkeypatch, fake)
    assert b.spawn(NAME, "true") is False
    assert lib_mux._tabcreate_mark_path(NAME).exists()


def test_pre_launch_failure_with_no_leftover_clears_a_stale_mark(monkeypatch):
    fake = _Fake({"result": {"tab": {"tab_id": "t1"}, "root_pane": {"pane_id": "p1"}}})
    b = _backend(monkeypatch, fake)
    assert lib_mux._tabcreate_mark_write(NAME)            # 残りの無い古い印
    monkeypatch.setattr(b, "_pre_launch_ok", lambda name: False)
    assert b.spawn(NAME, "true") is False
    assert fake.n("tab_create") == 0
    assert not lib_mux._tabcreate_mark_path(NAME).exists()


def test_rename_failure_on_leftover_reuse_keeps_the_mark(monkeypatch):
    fake = _Fake({"result": {"tab": "oops"}})
    b = _backend(monkeypatch, fake)
    assert b.spawn(NAME, "true") is False                  # 残りができる
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "pane_rename":
            fake.calls.append((verb, list(args or [])))
            return None
        return orig(verb, args, timeout)

    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    assert b.spawn(NAME, "true") is True                   # 再利用
    assert lib_mux._tabcreate_mark_path(NAME).exists()     # label が付いていないので残す
    monkeypatch.setattr(b, "_pane_process_state", lambda pid: lib_mux.PANE_LIVE)
    assert b.spawn(NAME, "true") is False
    assert b.last_spawn_refusal == lib_mux.SPAWN_OCCUPIED
    assert fake.n("tab_create") == 1


def _rename_returns(fake, resp):
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "pane_rename":
            fake.calls.append((verb, list(args or [])))
            return resp                                  # herdr が答えたが成功ではない
        return orig(verb, args, timeout)
    return run


RENAME_ERROR = {"error": {"code": "internal", "message": "x"}}


def test_rename_error_response_after_readable_create_keeps_mark_and_refuses_second_spawn(monkeypatch):
    """rename がエラー応答 (None ではない) を返した = 成功ではない。印を残し、2 回目は占有 LIVE で断る。"""
    fake = _Fake({"result": {"tab": {"tab_id": "t9"}, "root_pane": {"pane_id": "p9"}}})
    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", _rename_returns(fake, RENAME_ERROR))
    assert b.spawn(NAME, "true") is True
    assert lib_mux._tabcreate_mark_path(NAME).exists()
    monkeypatch.setattr(b, "_pane_process_state", lambda pid: lib_mux.PANE_LIVE)
    assert b.spawn(NAME, "true") is False
    assert b.last_spawn_refusal == lib_mux.SPAWN_OCCUPIED
    assert fake.n("tab_create") == 1
    assert fake.n("pane_run") == 1


def test_rename_error_response_on_leftover_reuse_keeps_the_mark(monkeypatch):
    fake = _Fake({"result": {"tab": "oops"}})
    b = _backend(monkeypatch, fake)
    assert b.spawn(NAME, "true") is False                  # 残りができる
    monkeypatch.setattr(lib_mux, "_herdr_run", _rename_returns(fake, RENAME_ERROR))
    assert b.spawn(NAME, "true") is True                   # 再利用
    assert lib_mux._tabcreate_mark_path(NAME).exists()
    monkeypatch.setattr(b, "_pane_process_state", lambda pid: lib_mux.PANE_LIVE)
    assert b.spawn(NAME, "true") is False
    assert b.last_spawn_refusal == lib_mux.SPAWN_OCCUPIED
    assert fake.n("tab_create") == 1


@pytest.mark.parametrize("tab_list_resp", [None, {"error": {"code": "internal"}}, {"result": {"tabs": "x"}}])
def test_pre_launch_failure_keeps_the_mark_when_tab_list_is_unreadable(monkeypatch, tab_list_resp):
    """tab list が読めない = 残りが無いとは言えない。pre-launch が失敗しても印は消さない。"""
    fake = _Fake(None)
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "tab_list":
            fake.calls.append((verb, list(args or [])))
            return tab_list_resp
        return orig(verb, args, timeout)

    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    assert lib_mux._tabcreate_mark_write(NAME)
    monkeypatch.setattr(b, "_pre_launch_ok", lambda name: False)
    assert b.spawn(NAME, "true") is False
    assert fake.n("tab_create") == 0
    assert lib_mux._tabcreate_mark_path(NAME).exists()


# --- t001 (#457 P3): 印があって tab list が読めない回は断る / pane run の成功は _herdr_ok ---

@pytest.mark.parametrize("tab_list_resp", [None, {"error": {"code": "internal"}}, {"result": {"tabs": "x"}}])
def test_mark_with_unreadable_tab_list_refuses_without_creating_a_tab(monkeypatch, tab_list_resp):
    fake = _Fake({"result": {"tab": {"tab_id": "t1"}, "root_pane": {"pane_id": "p1"}}})
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "tab_list":
            fake.calls.append((verb, list(args or [])))
            return tab_list_resp
        return orig(verb, args, timeout)

    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    assert lib_mux._tabcreate_mark_write(NAME)
    assert b.spawn(NAME, "true") is False
    assert b.last_spawn_refusal == lib_mux.SPAWN_UNREADABLE
    assert fake.n("tab_create") == 0 and fake.n("pane_run") == 0
    assert lib_mux._tabcreate_mark_path(NAME).exists()      # 印は残す
    # 次に tab list が読めた spawn は通常どおり進む (印が永久に止めない)
    monkeypatch.setattr(lib_mux, "_herdr_run", orig)
    assert b.spawn(NAME, "true") is True


def test_no_mark_still_goes_to_tab_create_when_tab_list_is_unreadable(monkeypatch):
    fake = _Fake({"result": {"tab": {"tab_id": "t1"}, "root_pane": {"pane_id": "p1"}}})
    orig = fake.run

    def run(verb, args=None, timeout=None):
        if verb == "tab_list":
            return None
        return orig(verb, args, timeout)

    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", run)
    assert b.spawn(NAME, "true") is True
    assert fake.n("tab_create") == 1


PANE_RUN_ERROR = {"error": {"code": "pane_not_found"}}


def _run_returns(fake, resp):
    def run(verb, args=None, timeout=None):
        if verb == "pane_run":
            fake.calls.append((verb, list(args or [])))
            return resp
        return fake.run(verb, args, timeout)
    return run


def test_spawn_new_tab_pane_run_error_json_is_a_failure(monkeypatch):
    fake = _Fake({"result": {"tab": {"tab_id": "t1"}, "root_pane": {"pane_id": "p1"}}})
    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", _run_returns(fake, PANE_RUN_ERROR))
    assert b.spawn(NAME, "true") is False


def test_spawn_husk_pane_run_error_json_is_a_failure(monkeypatch):
    fake = _Fake(None)
    fake.panes = [{"tab_id": "t1", "pane_id": "p1", "label": LABEL}]
    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", _run_returns(fake, PANE_RUN_ERROR))
    assert b.spawn(NAME, "true") is False


def test_spawn_leftover_pane_run_error_json_is_a_failure(monkeypatch):
    fake = _Fake({"result": {"tab": "oops"}})
    b = _backend(monkeypatch, fake)
    assert b.spawn(NAME, "true") is False                  # 残りができる
    monkeypatch.setattr(lib_mux, "_herdr_run", _run_returns(fake, PANE_RUN_ERROR))
    assert b.spawn(NAME, "true") is False
    assert lib_mux._tabcreate_mark_path(NAME).exists()


def test_send_pane_run_error_json_is_a_failure(monkeypatch):
    fake = _Fake(None)
    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", _run_returns(fake, PANE_RUN_ERROR))
    monkeypatch.setattr(b, "_resolve_ids", lambda name: {"tab_id": "t1", "pane_id": "p1"})
    monkeypatch.setattr(b, "_capture_by_pane_id", lambda pid: "❯ ")
    assert b.send(NAME, "hello") is False


def test_pane_run_ok_judge():
    assert lib_mux._herdr_pane_run_ok({}) is True
    assert lib_mux._herdr_pane_run_ok({"result": {"type": "ok"}}) is True
    assert lib_mux._herdr_pane_run_ok(PANE_RUN_ERROR) is False
    assert lib_mux._herdr_pane_run_ok(None) is False
    assert lib_mux._herdr_pane_run_ok("x") is False


def test_send_pane_run_empty_dict_is_success(monkeypatch):
    fake = _Fake(None)
    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(b, "_resolve_ids", lambda name: {"tab_id": "t1", "pane_id": "p1"})
    monkeypatch.setattr(b, "_capture_by_pane_id", lambda pid: "❯ ")
    assert b.send(NAME, "hello") is True


@pytest.mark.parametrize("resp", [None])
def test_spawn_new_tab_pane_run_none_is_a_failure(monkeypatch, resp):
    fake = _Fake({"result": {"tab": {"tab_id": "t1"}, "root_pane": {"pane_id": "p1"}}})
    b = _backend(monkeypatch, fake)
    monkeypatch.setattr(lib_mux, "_herdr_run", _run_returns(fake, resp))
    assert b.spawn(NAME, "true") is False
