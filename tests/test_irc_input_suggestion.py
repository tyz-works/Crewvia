"""入力欄の候補 (Claude Code の prompt suggestion・薄字) を下書きと見分ける (§6-1)。

`tests/fixtures/irc/input-*.{vt,txt}` は Claude Code 2.1.346 の実物の画面 (隔離した Rex server で
`rex capture --trim` の text / vt を取り、下部だけを切り出したもの)。
"""
import sys
from pathlib import Path

import pytest

THIS = Path(__file__).resolve().parent
sys.path.insert(0, str(THIS.parent / "scripts"))
sys.path.insert(0, str(THIS))
import lib_irc_relay as L  # noqa: E402
import lib_mux  # noqa: E402
from test_irc_relay_poll_deliver import FakeMux, RULE, ent, st, deliver  # noqa: E402

FIX = THIS / "fixtures" / "irc"
SUGGESTIONS = ["suggestion", "placeholder"]
DRAFTS = ["typed-draft", "suggestion-partial-typed", "slash-argument-hint", "multiline-draft", "pasted-draft"]


def vt(name):
    return (FIX / f"input-{name}.vt").read_text(encoding="utf-8")


def txt(name):
    return (FIX / f"input-{name}.txt").read_text(encoding="utf-8")


def box(*lines, after=""):
    """入力欄だけの合成画面 (vt)。"""
    return "output\n" + RULE + "\n" + "\n".join(lines) + "\n" + RULE + "\n" + after


@pytest.mark.parametrize("name", SUGGESTIONS)
def test_fixture_text_alone_reads_as_draft(name):
    assert L.classify_pane(txt(name)) == "draft"       # 不具合の形: 文字だけでは区別できない


@pytest.mark.parametrize("name", SUGGESTIONS)
def test_dim_only_box_is_a_suggestion(name):
    assert L.suggestion_only(vt(name)) is True


@pytest.mark.parametrize("name", DRAFTS)
def test_typed_text_is_never_a_suggestion(name):
    assert L.classify_pane(txt(name)) == "draft"
    assert L.suggestion_only(vt(name)) is False


def test_empty_box_is_not_a_suggestion():
    assert L.classify_pane(txt("empty")) == "ready"
    assert L.suggestion_only(vt("empty")) is False


D, R = "\x1b[2m", "\x1b[0m"


@pytest.mark.parametrize("line", [
    f"❯\xa0hello{D} rest of suggestion{R}",            # 本物 + 薄字の残り
    f"❯\xa0{D}ghost{R} x",
    f"❯\xa0\x1b[7ms{R}{D}how me{R}",                   # 反転カーソルは薄字でない
    "❯\xa0\x1b[38;2;2;2;2mtyped\x1b[0m",                # 色の引数の 2 は dim ではない
    "❯\xa0\x1b[38;5;2mtyped\x1b[0m",
    "❯\xa0\x1b[48;5;2mtyped\x1b[0m",
    "❯\xa0\x1b[38:2::2:2:2mtyped\x1b[0m",
    f"❯\xa0{D}\x1b[22mtyped{R}",                        # 22 = dim 解除
    f"❯\xa0{D}\x1b[mtyped",                             # 引数なし = 全解除
    f"❯\xa0{D}\x1b[3Ayped{R}",                          # 知らないエスケープ = 判定しない
])
def test_anything_not_dim_is_draft(line):
    assert L.suggestion_only(box(line)) is False


def test_second_line_typed_is_draft():
    assert L.suggestion_only(box(f"❯\xa0{D}ghost{R}", "\x1b[2Ctyped")) is False


def test_only_the_tail_is_parsed():
    assert L.suggestion_only("old line\n" * 5000 + box(f"❯\xa0{D}ghost{R}")) is True


def test_dim_state_carries_over_lines_and_cursor_forward():
    assert L.suggestion_only(box(f"❯\xa0{D}a long", f"\x1b[2Csuggestion{R}")) is True
    assert L.suggestion_only(box(f"❯\xa0{D}a\x1b[1Cb{R}\r")) is True


@pytest.mark.parametrize("screen", [None, "", "no box", f"❯\xa0{D}no rules{R}\n",
                                    "output\n" + RULE + f"\n❯\xa0{D}no lower rule{R}\n"])
def test_no_box_is_not_a_suggestion(screen):
    assert L.suggestion_only(screen) is False


# ---------------------------------------------------------------------------
# 配達
# ---------------------------------------------------------------------------

class StyledMux(FakeMux):
    def __init__(self, styled, status=None, **kw):
        super().__init__(**kw)
        self.styled = styled
        self.status = status

    def capture_styled(self, name):
        if isinstance(self.styled, Exception):
            raise self.styled
        return self.styled

    def agent_status(self, name):
        return self.status


def run(styled, screen, **kw):
    mux = StyledMux(styled, screens={"Sora-director": screen}, **kw)
    new, stats = deliver(st(ent(41)), mux)
    return mux, new, stats


def test_delivers_over_a_suggestion():
    mux, new, stats = run(vt("suggestion"), txt("suggestion"))
    assert len(mux.sent) == 1 and new["pending"] == [] and stats["delivered"] == 1


@pytest.mark.parametrize("name", DRAFTS)
def test_typed_draft_still_defers(name):
    mux, new, stats = run(vt(name), txt(name))
    assert mux.sent == [] and stats["deferred"] == {"draft": 1} and new["pending"][0]["attempts"] == 0


@pytest.mark.parametrize("styled", [None, "", RuntimeError("boom")])
def test_without_attributes_the_old_answer_stands(styled):
    mux, new, stats = run(styled, txt("suggestion"))
    assert mux.sent == [] and stats["deferred"] == {"draft": 1}


def test_mux_without_the_entry_keeps_the_old_answer():
    mux = FakeMux(screens={"Sora-director": txt("suggestion")})
    new, stats = deliver(st(ent(41)), mux)
    assert mux.sent == [] and stats["deferred"] == {"draft": 1}


@pytest.mark.parametrize("status,reason", [("working", "busy"), ("blocked", "dialog")])
def test_program_status_still_defers(status, reason):
    mux, new, stats = run(vt("suggestion"), txt("suggestion"), status=status)
    assert mux.sent == [] and stats["deferred"] == {reason: 1}


@pytest.mark.parametrize("extra,reason", [("✻ Baking…\n", "busy"), ("Esc to cancel\n", "dialog")])
def test_screen_reasons_still_defer(extra, reason):
    screen = extra + RULE + "\n❯ ghost\n" + RULE + "\n"
    mux, new, stats = run(box(f"❯\xa0{D}ghost{R}"), screen)
    assert mux.sent == [] and stats["deferred"] == {reason: 1}


class SuggestsAgain(StyledMux):
    """送った直後に、入力欄へまた候補が出る。"""

    def capture(self, name):
        return txt("suggestion")


def test_suggestion_reappearing_after_send_is_verified_not_resent():
    mux = SuggestsAgain(vt("suggestion"))
    new, stats = deliver(st(ent(41)), mux)
    assert len(mux.sent) == 1 and new["pending"] == [] and stats["failed"] == 0


# ---------------------------------------------------------------------------
# lib_mux: 属性つきの画面を返せるのは Rex だけ
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("cls", [lib_mux.TmuxBackend, lib_mux.HerdrBackend, lib_mux.HcBackend])
def test_other_backends_have_no_styled_capture(cls):
    assert cls.capture_styled is lib_mux._Backend.capture_styled
    assert lib_mux.Mux(backend=object.__new__(cls)).capture_styled("x") is None


@pytest.mark.parametrize("res,expected", [
    (lib_mux.RexResult(0, "screen", "", False), "screen"),
    (lib_mux.RexResult(1, "screen", "", False), None),
    (lib_mux.RexResult(0, "", "", False), None),
    (lib_mux.RexResult(None, "", "", True), None),
    (None, None),
])
def test_rex_styled_capture(monkeypatch, res, expected):
    calls = []
    monkeypatch.setattr(lib_mux, "_rex_run", lambda args, **kw: calls.append(args) or res)
    backend = lib_mux.RexBackend()
    monkeypatch.setattr(backend, "_guard", lambda verb, name: None)
    monkeypatch.setattr(backend, "_resolve", lambda name: {"block_id": "block:x"})
    assert lib_mux.Mux(backend=backend).capture_styled("w") == expected
    assert calls == [["capture", "-b", "block:x", "--trim", "--format=vt"]]


def test_rex_styled_capture_is_guarded_and_needs_a_pane(monkeypatch):
    backend = lib_mux.RexBackend()
    with pytest.raises(lib_mux.MuxTestIsolationError):
        backend.capture_styled("Sora-director")
    monkeypatch.setattr(backend, "_guard", lambda verb, name: None)
    monkeypatch.setattr(backend, "_resolve", lambda name: None)
    assert backend.capture_styled("w") is None
