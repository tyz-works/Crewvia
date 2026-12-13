#!/usr/bin/env python3
"""Mux backend abstraction — spawn / send / capture / list / kill / pid / attach / attach_cmd / state / verify_sent.

Backends:
  TmuxBackend  — wraps current tmux CLI calls verbatim (Phase 1)
  HerdrBackend — herdr terminal workspace manager (Phase 2)
  RexBackend   — Rex (knowledge/rex-mux-backend.md; opt-in with CREWVIA_MUX=rex)
  HcBackend    — herdr-core (knowledge/herdr-core-mux-backend.md; opt-in with CREWVIA_MUX=hc)

Backend selection (highest priority first):
  1. CREWVIA_MUX env  ("tmux" | "herdr" | "rex" | "hc")
  2. config/crewvia.yaml  `mode: tmux|herdr|rex|hc|inline`
  3. Auto: use tmux if `tmux` is in PATH

Usage as module:
  from lib_mux import Mux, repo_identity_ok
  m = Mux()
  m.spawn("Omar-worker", "claude ...", cwd="/path/to/repo")
  m.send("Omar-worker", "タスクなし、shutdown")
  screen = m.capture("Omar-worker")
  workers = m.list(suffix="-worker")
  m.kill("Omar-worker")
  pid = m.pid("Omar-worker")
  m.attach("Sora-director")
  cmd = m.attach_cmd("Sora-director")  # list[str] | None
  ok = m.available()
  st = m.state("Omar-worker")  # "blocked"|"working"|"idle"|"done"|"unknown"
  landed = m.verify_sent("Omar-worker", kickoff_text)  # False = still stuck in input line, retry send()
  safe = repo_identity_ok("/path/to/repo")  # False = refuse to act (deleted worktree etc.)

CLI usage (for bash callers):
  python3 lib_mux.py available            # exit 0 = available (starts herdr server if needed)
  python3 lib_mux.py server-running       # exit 0 = mux server already up (never starts it)
  python3 lib_mux.py spawn <name> <cmd> [<cwd>]
                                          # exit 0 = launched, 1 = did not launch,
                                          # 10 = pane occupied by a live process, 11 = occupant unreadable
  python3 lib_mux.py send  <name> <text>
  python3 lib_mux.py capture <name>       # prints raw screen text
  python3 lib_mux.py list [<suffix>]      # one name per line
  python3 lib_mux.py kill <name>
  python3 lib_mux.py pid  <name>          # prints integer PID
  python3 lib_mux.py attach <name>
  python3 lib_mux.py attach-cmd <name>    # prints argv one arg per line, empty = use attach()
  python3 lib_mux.py state <name>         # prints agent state string
  python3 lib_mux.py verify-sent <name> <text>  # exit 0 = text left the input line (landed)
  python3 lib_mux.py identity-ok <repo_root>    # exit 0 = repo_root still a valid git checkout
  python3 lib_mux.py reap-records         # drop spawn records whose pane is gone; prints the names dropped
"""

import calendar
import contextlib
import ctypes
import errno
import fcntl
import json
import os
import platform
import re
import select
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
from collections import namedtuple
from pathlib import Path
from typing import Callable, List, Optional

_SCRIPTS_DIR = Path(__file__).resolve().parent
if str(_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_DIR))

# queue / registry / config を読むガードは crewvia に 1 つしかない (t017/t018)。
from lib_task_cards import (  # noqa: E402
    is_unreadable, is_missing, read_regular_text_or_unreadable,
)
# JSON の状態ストアを読む入口も 1 つ (t026)。
import lib_config  # noqa: E402
from lib_daemon_state import load_json_store  # noqa: E402

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

_DEFAULT_SESSION = "crewvia"


def _session() -> str:
    """Return the tmux session name (CREWVIA_TMUX_SESSION overrides default)."""
    return os.environ.get("CREWVIA_TMUX_SESSION", _DEFAULT_SESSION)


# ---------------------------------------------------------------------------
# Test isolation — production is not reachable from a test run
# ---------------------------------------------------------------------------
#
# On 2026-09-23 a test took production's dispatcher pane away for four and a
# half hours.  The test ran the real CLI in a real subprocess to check that it
# refused something; the CLI builds its `Mux()` **from the ambient
# environment**, so while `--repo-root` pointed at a pytest tmpdir, the kill
# and the spawn went to the default workspace `crewvia` and the default pane
# name `dispatcher` — production.  The pane was replaced with a command
# rooted in the tmpdir, and died when pytest deleted it.
#
# The lesson is not "fix that test".  A red test proves a defect by *running
# the defective destructive path*; that is its job.  So isolation cannot be
# left to the test author's memory.  Two environment variables are required
# of every test run, and without them the destructive verbs refuse:
#
#   CREWVIA_MUX_TEST_ISOLATION   the marker; set by tests/conftest.py into
#                                os.environ, so subprocesses inherit it (the
#                                one thing the incident was missing)
#   CREWVIA_MUX_PANE_PREFIX      a namespace for pane names.  Production
#                                leaves it empty and this whole layer is then
#                                the identity function; a test run sets it, so
#                                `spawn("dispatcher")` lands on
#                                `<prefix>dispatcher` and the production pane
#                                name is not something a test can even say.
#
# plus a destination (tmux session / herdr workspace) that is not the default.
#
# Deliberately *not* the only defence: lib_daemon_watch also refuses to kill a
# pane whose process belongs to another checkout, which holds in production
# too, where no marker is set.  A single guard keyed on "are we testing" would
# be exactly the fail-closed-in-one-place shape that reproduced this repo's
# defects three times over.

#: Raised instead of returning False: a test that aims at production must fail
#: loudly, not degrade into a no-op it could mistake for a passing assertion.
#: The `_Backend` "never raise" contract holds everywhere else — this is only
#: reachable when CREWVIA_MUX_TEST_ISOLATION is set, i.e. never in production.
class MuxTestIsolationError(RuntimeError):
    pass


#: Exit code the CLIs use for this refusal — distinct from the verbs' own
#: 0/1/2 so a harness can tell "aimed at production" from "did not start".
MUX_TEST_ISOLATION_EXIT = 3


def _test_isolation_active() -> bool:
    """True while a test run owns this process (or its parent's environment).

    `PYTEST_CURRENT_TEST` is pytest's own per-test variable and is a backstop;
    `CREWVIA_MUX_TEST_ISOLATION` is what conftest sets for the whole session,
    which is what actually reaches a subprocess started between two tests.
    """
    return bool(os.environ.get("CREWVIA_MUX_TEST_ISOLATION")
                or os.environ.get("PYTEST_CURRENT_TEST"))


def _pane_prefix() -> str:
    """The pane-name namespace.  Empty in production — this layer is a no-op."""
    return os.environ.get("CREWVIA_MUX_PANE_PREFIX", "")


def _pane_name(name: str) -> str:
    """The backend-level name for the caller's `name`."""
    return f"{_pane_prefix()}{name}"


def _caller_name(pane_name: str) -> str:
    """Inverse of `_pane_name()` — what `list()` hands back to callers.

    The namespace is mux-internal.  Leaking it outwards would silently break
    every caller that matches on a name it did not create: dispatcher's
    `-worker` suffix scan, watchdog's per-agent heartbeat lookup.
    """
    prefix = _pane_prefix()
    if prefix and pane_name.startswith(prefix):
        return pane_name[len(prefix):]
    return pane_name


def _guard_test_isolation(backend: str, verb: str, name: str,
                          destination: str) -> None:
    """Refuse a verb that a test run aimed at a production pane.

    Checked *before* anything is executed, so a refusal also means nothing
    happened — which is the assertion the regression test actually makes.

    Reads (`pid`, `capture`) are guarded as well as writes.  They are the step
    that *authorises* the write — `restart()` asks for the pane's pid to decide
    whether it may kill it — so leaving them open would mean a test could still
    take production's measurements and then act on them.  The rule is simply
    that a test cannot **name** a production pane.  `list()` names none and
    stays open; its results are namespaced by `_caller_name()` instead.
    """
    if not _test_isolation_active():
        return
    problems = []
    if destination == _DEFAULT_SESSION:
        problems.append(
            f"the destination is the production default {_DEFAULT_SESSION!r} "
            f"(set CREWVIA_TMUX_SESSION / CREWVIA_HERDR_WORKSPACE to a name of "
            f"this test's own)")
    if not _pane_prefix():
        problems.append(
            "CREWVIA_MUX_PANE_PREFIX is empty, so this would claim the bare "
            "pane name production uses")
    if not problems:
        return
    raise MuxTestIsolationError(
        f"[mux:{backend}] refusing {verb}({name!r}) under test isolation: "
        + "; ".join(problems)
        + ". Nothing was executed. See tests/conftest.py — a test run must not "
          "be able to reach the production mux (2026-09-23 incident)."
    )


# ---------------------------------------------------------------------------
# keys — named key presses for selection dialogs (t028 / backlog #16)
# ---------------------------------------------------------------------------
#
# `send` types *text*.  A selection dialog (a trust prompt, a permission menu)
# is answered by moving the cursor, not by typing: sending "2" leaves the cursor
# where it was and the Enter that follows picks the *first* entry.  `keys` is the
# verb for that, and it accepts **named keys only** — never text — so the digit
# cannot come back as a key the caller believes it pressed.
#
# The vocabulary is the caller's (case-insensitive) and is translated per
# backend.  A name that is not here is refused as a whole, before anything is
# sent: tmux would type an unknown word literally, and a half-delivered key
# sequence in front of a dialog is worse than none.

#: caller's key name (lower-case) -> (tmux name, herdr name, rex name)
#: hc reuses the herdr column (`hc keys <t> enter --json` — measured,
#: knowledge/herdr-core-mux-backend.md §2 — is the same lower-case spelling).
_KEY_NAMES = {
    "up":     ("Up",     "up",    "up"),
    "down":   ("Down",   "down",  "down"),
    "left":   ("Left",   "left",  "left"),
    "right":  ("Right",  "right", "right"),
    "enter":  ("Enter",  "enter", "enter"),
    "escape": ("Escape", "esc",   "escape"),
    "esc":    ("Escape", "esc",   "escape"),
    "tab":    ("Tab",    "tab",   "tab"),
}

_KEY_COLUMNS = {"tmux": 0, "herdr": 1, "rex": 2, "hc": 1}


def translate_keys(keys, backend: str):
    """`(translated, unknown)` for the caller's key names.

    `translated` is the backend's own spelling of every key, in order, or an
    empty list when anything is wrong: `unknown` names each key that is not in
    the vocabulary (an empty `keys` is reported as `["<none>"]`).  Callers act
    only when `unknown` is empty — there is no partial result to misuse.
    """
    keys = list(keys)
    if not keys:
        return [], ["<none>"]
    column = _KEY_COLUMNS.get(backend, 1)
    unknown = [k for k in keys if str(k).lower() not in _KEY_NAMES]
    if unknown:
        return [], unknown
    return [_KEY_NAMES[str(k).lower()][column] for k in keys], []


def repo_identity_ok(repo_root) -> bool:
    """Self-identity guard for long-running daemons (watchdog.py, dispatcher.sh).

    Both daemons resolve their own repo_root once (from their own script
    path, or from an explicit --repo-root / CREWVIA_QUEUE override) and then
    trust it for the rest of their life — including when deciding whether
    it's safe to kill a Worker pane. herdr additionally snapshots the
    environment of whichever shell first started its server and replays it
    onto every pane spawned afterwards (see herdr-server-stale-env-inheritance
    knowledge doc), so a daemon launched from a throwaway git worktree (e.g.
    for isolated dispatcher/watchdog testing) can end up operating against
    the *production* mux workspace while its own repo_root still points at
    that worktree. If the worktree is later removed (`git worktree remove`,
    mission cleanup, ...), the daemon process itself does not die — it just
    has no valid checkout left to claim ownership from, and must refuse to
    act rather than keep killing panes in whatever workspace it inherited.

    Returns True only if repo_root still exists on disk and is still a git
    working tree (has a `.git` entry — file for a linked worktree, directory
    for a normal checkout). Anything else (deleted, recreated as an empty
    directory, a permission error) returns False so callers can fail closed:
    skip the action (do not kill) rather than proceed with a repo_root they
    can no longer prove is real. Deliberately conservative — a false "not
    ok" only costs a skipped cycle; a false "ok" can kill a live Worker.
    """
    try:
        root = Path(repo_root)
        return root.is_dir() and (root / ".git").exists()
    except OSError:
        return False


class MuxConfigUnreadable(RuntimeError):
    """共通 / local の config が読めない (壊れた local を共通の値に黙って戻さない = lib_config)。
    `code` は固定コード + 位置だけ。`_config_mode()` が投げる (`None` = tmux に落ちる、にはしない)。"""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def _config_mode(config_path: Optional[Path] = None) -> Optional[str]:
    """`mode:` of the effective config (config/crewvia.yaml + the machine-local override).

    `config_path` overrides the file read — only ever passed by tests (that
    file alone, no local overlay); every real caller uses the default.

    Returns "tmux", "herdr", "rex", "hc", "inline", or None if `mode:` is
    absent / not an allowed value.  An unreadable config (including a broken
    local override) raises `MuxConfigUnreadable` — never None, which would
    silently fall to TmuxBackend (t016's accident shape).  The parsing (inline
    comments, quotes) is PyYAML's, via lib_config.
    """
    cfg = lib_config.load_for_path(config_path)
    if is_unreadable(cfg):
        raise MuxConfigUnreadable(cfg.reason)
    value = cfg.get("mode")
    if isinstance(value, str) and value.strip() in ("tmux", "herdr", "rex", "hc", "inline"):
        return value.strip()
    return None


def _select_backend() -> "type":
    """Choose backend class based on env > config > auto."""
    env_mux = os.environ.get("CREWVIA_MUX", "").lower()
    if env_mux == "herdr":
        return HerdrBackend
    if env_mux == "tmux":
        return TmuxBackend
    if env_mux == "rex":
        return RexBackend
    if env_mux == "hc":
        return HcBackend

    config = _config_mode()
    if config == "herdr":
        return HerdrBackend
    if config == "rex":
        return RexBackend
    if config == "hc":
        return HcBackend
    if config == "tmux":
        return TmuxBackend
    # config == "inline" or unknown → auto
    if shutil.which("tmux"):
        return TmuxBackend
    return TmuxBackend  # fallback; available() will return False


# ---------------------------------------------------------------------------
# Backend base (interface contract)
# ---------------------------------------------------------------------------

class _Backend:
    """Abstract mux backend.

    All verbs must:
      - Never raise exceptions to the caller.
      - Return False / None / "" on failure.
      - Print "[mux:<backend>] WARNING: ..." to stderr on failure.
    """

    BACKEND_NAME = "base"

    def _inspect_pane(self, name: str):
        """`(handle, pane_pid)` for `name`, both from **one** query.

        `handle` is the backend's own immutable identity for the thing a kill
        would destroy (a tmux `@window_id`, a herdr `tab_id`) — not the caller
        name, which is mutable and which another checkout can make point
        somewhere else between the two calls.  `(None, None)` when the pane
        could not be resolved; the allowlist turns that into a refusal.
        """
        raise NotImplementedError

    def server_identity(self):
        """`(endpoint, generation)` for the mux server, or None.

        `endpoint` distinguishes two servers running side by side (a tmux
        socket path, herdr's API socket); `generation` distinguishes one
        server's lifetime from the next one's at the same endpoint.  A pane
        id is only meaningful inside one `(endpoint, generation)`, so a spawn
        record that does not carry this is a claim about an id that the next
        server is free to hand to somebody else (Codex 6巡目 P1-3).

        None means "could not be established", which `pane_record_status()`
        reads as a refusal rather than as a match — with `--force` as the way
        past it.
        """
        return None

    def _inspect_pane_full(self, name: str):
        """`(handle, pane_pid, server)` — `_inspect_pane()` plus the server.

        Overridden where the backend can answer all three from one query, so
        that the pane judged and the pane destroyed are the same pane on the
        same server.  The default asks separately, which is still correct:
        a server that changed between the two answers cannot match the record
        either way.
        """
        handle, pane_pid = self._inspect_pane(name)
        return handle, pane_pid, self.server_identity()

    def _refuses_foreign_daemon(self, name: str, handle, pane_pid,
                                server=None) -> bool:
        """True unless `name`'s pane is provably this checkout's to destroy.

        Delegates the whole judgment to `may_destroy_pane()` — one decision
        unit, so that there is no second table to drift out of step with it.

        `handle` and `pane_pid` are both passed in rather than fetched, and
        both come out of the *same* backend query, so the pane this judges is
        the pane the caller goes on to destroy.

        Shared by both backends so the two cannot diverge — the shape in which
        "the peer is dead but its tab is still listed" became un-actionable on
        tmux only (t006 QA FAIL-1) started as exactly that kind of
        per-backend divergence.
        """
        allowed, reason = may_destroy_pane(
            name, self.BACKEND_NAME, handle, pane_pid, server=server)
        if allowed:
            return False
        self._warn(
            f"kill {name!r}: refused — {reason}. Nothing was killed. This "
            f"guard reads what this checkout recorded when it created the "
            f"pane, not the environment, so a clean env does not lift it; use "
            f"`lib_daemon_watch.py restart {name} --force` when you mean to "
            f"take the pane over."
        )
        return True

    def _forget_record(self, name: str, judged: Optional[dict]) -> None:
        """End `name`'s record **if it is still the one that was judged**.

        Every path that ends a record because of something it observed — the
        pane it names was destroyed (`kill()`), or was answered "gone"
        (`_resolve_ids()`) — comes through here, and so does the sweep through
        the same `drop_pane_record(expect=)`.  The observation was made about
        `judged`; a `spawn()` that has written a replacement since made a
        record about a different, live pane, and an unconditional drop would
        erase the authorisation for it.  The writers' lock serialises the
        unlink, but it cannot make a stale decision fresh (Kai 3巡目 P2-1 —
        the second place the 1巡目 P1 was found).

        `judged is None` means there was no record to end: whatever is on disk
        now was written after the judgement and is not ours to drop.
        """
        if judged is not None:
            drop_pane_record(name, expect=judged)

    def _warn_forced_bypass(self, name: str) -> None:
        """Say out loud that the guard was skipped.

        An exit nobody can see is how a safety decision becomes a ceremony:
        the refusal gets worked around once, the workaround becomes the
        recipe, and the next incident looks exactly like the last one.
        """
        if name in DAEMON_PANE_NAMES:
            self._warn(
                f"kill {name!r}: --force — the identity guard was NOT "
                f"consulted and this checkout's spawn record was not checked. "
                f"Destroying the pane under that name whatever is in it.")

    def may_destroy(self, name: str):
        """`(allowed, reason)` for `name`'s pane, as `kill()` would judge it.

        For callers that want to stop *before* doing anything destructive —
        `lib_daemon_watch.restart()` writes a pause marker first and a refusal
        afterwards would leave it behind.  Advisory only: it inspects the pane
        a second time, so the answer that governs is still the one `kill()`
        takes from its own inspection.
        """
        handle, pane_pid, server = self._inspect_pane_full(name)
        return may_destroy_pane(name, self.BACKEND_NAME, handle, pane_pid,
                                server=server)

    def _warn(self, msg: str) -> None:
        print(f"[mux:{self.BACKEND_NAME}] WARNING: {msg}", file=sys.stderr)

    #: Why the last `spawn()` that returned False declined to launch, when the
    #: reason is "something is already in that pane" — `SPAWN_OCCUPIED` (a live
    #: process was seen) or `SPAWN_UNREADABLE` (the pane could not be read, so
    #: it is treated as busy).  None for every other failure (no server, tab
    #: create failed, a relaunch that did not take), which is the point: the
    #: caller must not say "already running" about those (t001).
    last_spawn_refusal: Optional[str] = None

    #: Optional caller step run by `spawn()` **after** it has decided the name
    #: is free (no live occupant; a husk counts as free) and **immediately
    #: before** it launches anything.  False → nothing is launched and
    #: `last_spawn_refusal` is `SPAWN_PRELAUNCH_FAILED`.  It exists so a record
    #: that must be on disk before the window is visible (start.sh's
    #: `model.json`) is written only for a spawn that is really going to
    #: happen — never for a call that ends in 10/11, whose live Worker owns
    #: the existing record.  Reusing spawn's own occupancy decision keeps one
    #: definition of "already running" across all four backends.
    pre_launch: Optional[Callable[[], bool]] = None

    def _pre_launch_ok(self, name: str) -> bool:
        hook = self.pre_launch
        if hook is None:
            return True
        try:
            ok = bool(hook())
        except Exception:
            ok = False
        if not ok:
            self._warn(f"spawn {name!r}: the pre-launch step failed; nothing was launched")
            self.last_spawn_refusal = SPAWN_PRELAUNCH_FAILED
        return ok

    def record_existence(self, name: str, record: dict,
                         timeout: Optional[float] = None) -> str:
        """`PANE_EXISTS` / `PANE_GONE` / `PANE_UNOBSERVED` for the pane
        `record` names — asked by the *id in the record*, not by `name`.

        Only a definite "no such pane" may be `PANE_GONE`.  `timeout` is the
        most this one question may take (the sweep passes what is left of its
        budget); a mux that used all of it without answering is
        `PANE_UNANSWERED`.  See `reap_stale_pane_records()`.
        """
        return PANE_UNOBSERVED

    def spawn(self, name: str, cmd: str, cwd: Optional[str] = None) -> bool:
        # No `env` parameter, on purpose (t017 / backlog #14).  It used to be
        # accepted and then dropped by both backends, so a caller that passed
        # one got a pane WITHOUT it and no error.  Anything the new pane needs
        # has to travel inside `cmd` (`export FOO=...; cmd`) — see
        # lib_daemon_watch.spawn_command() and start.sh's ENV_EXPORTS.  Passing
        # `env=` now raises TypeError.
        raise NotImplementedError

    def send(self, name: str, text: str) -> bool:
        raise NotImplementedError

    def keys(self, name: str, keys: List[str]) -> bool:
        """Press named keys (`Up`, `Down`, `Enter`, ...) in the named pane.

        For selection dialogs, where `send()`'s text + Enter picks the wrong
        entry.  Named keys only (`translate_keys()`): an unknown name sends
        nothing and returns False.  Does not clear the input line and does not
        add an Enter — pressing a key nobody asked for in front of a dialog is
        the failure this verb exists to avoid.
        """
        raise NotImplementedError

    def capture(self, name: str) -> str:
        raise NotImplementedError

    def capture_styled(self, name: str) -> Optional[str]:
        """The screen **with its display attributes** (VT sequences), or None.

        None = "not available" (backend without it, pane not found, read
        failed).  `capture()` drops colour / faint, so a caller that has to
        tell Claude Code's faint input suggestion from typed text asks here
        (IRC's `lib_irc_relay.suggestion_only`).  Default: None — only a
        backend whose styled output was measured implements it.
        """
        return None

    def list(self, suffix: Optional[str] = None) -> List[str]:
        raise NotImplementedError

    def kill(self, name: str, *, allow_foreign: bool = False) -> bool:
        raise NotImplementedError

    def pid(self, name: str) -> Optional[int]:
        raise NotImplementedError

    def attach(self, name: str) -> bool:
        raise NotImplementedError

    def attach_cmd(self, name: str) -> Optional[List[str]]:
        raise NotImplementedError

    def available(self) -> bool:
        raise NotImplementedError

    def server_running(self) -> bool:
        raise NotImplementedError

    def state(self, name: str) -> str:
        raise NotImplementedError

    def agent_status(self, name: str) -> Optional[str]:
        """Claude Code's self-reported state (`working` / `blocked` / `idle`) or None.

        None = "not known" for any reason (backend has no such report, error,
        unknown value, unreadable, owner mismatch, timeout, window not found).
        **Never falls back to the screen** — that is the caller's job (IRC's
        `classify_pane`).  Default: None (tmux / herdr / hc do not report).
        """
        return None


# ---------------------------------------------------------------------------
# Pane liveness — is anything actually running in there?
# ---------------------------------------------------------------------------
#
# Both backends put a *shell* in the pane and type the command into it, so the
# daemon (or the agent) is the shell's child.  When it dies the shell survives
# and the pane keeps its label: a husk.  A pane's name therefore says nothing
# about whether anything is running in it, and code that reads the name as
# life will hold forever on the ordinary shape of a crash (t006 QA FAIL-1).
#
# herdr answers this with `pane process-info`.  tmux has no equivalent, so the
# answer is read from /proc starting at the pane's shell pid — which is the
# stronger source anyway, since the kernel answers without the backend.

# Process names that can be a pane's *idle* shell.  A leading '-' (login shell,
# e.g. "-bash") is stripped before the lookup.  The name alone is never enough:
# `bash scripts/dispatcher.sh` also reports name "bash", so something else has
# to separate an idle shell from a shell running a script — argv length for
# herdr (_is_idle_shell_process), the absence of children for tmux
# (_pane_shell_is_idle).
_SHELL_PROCESS_NAMES = frozenset({
    "bash", "sh", "zsh", "fish", "dash", "ksh", "tcsh", "csh",
})


#: Reading `/proc/<pid>/<file>`: the answer, and whether it is one at all.
_PROC_OK, _PROC_GONE, _PROC_UNREADABLE = "ok", "gone", "unreadable"

#: The only errnos that mean the process is not there.  Anything else — EACCES
#: under `hidepid`, EIO, a path that is not what we expected — means we could
#: not look, and "could not look" is not "nothing there".  lib_daemon_watch
#: keeps its own copy of this constant: it imports this module, so this module
#: cannot import it back.
_PROC_GONE_ERRNOS = frozenset({errno.ENOENT, errno.ESRCH})


def _read_proc(pid, filename: str, proc_root: str = "/proc"):
    """`(status, text)` for `/proc/<pid>/<filename>`.

    Callers branch on the status: `_PROC_GONE` is a real answer (the process
    ended), `_PROC_UNREADABLE` is the absence of one.
    """
    try:
        path = Path(proc_root, str(int(pid)), filename)
    except (TypeError, ValueError):
        return _PROC_UNREADABLE, ""
    try:
        return _PROC_OK, path.read_text(encoding="utf-8", errors="replace")
    except OSError as exc:
        if exc.errno in _PROC_GONE_ERRNOS:
            return _PROC_GONE, ""
        return _PROC_UNREADABLE, ""


def _proc_stat_fields(pid, proc_root: str = "/proc"):
    """`(status, fields)` where fields are `/proc/<pid>/stat` from field 3 on.

    comm (field 2) is parenthesised and may itself contain spaces and ')', so
    the split is after the LAST ')'.  Same parse as
    lib_daemon_watch.process_generation() — kept here rather than imported to
    avoid a cycle (lib_daemon_watch imports this module).

    Indices into `fields`: 0 state, 1 ppid, 2 pgrp, 3 session, 4 tty_nr,
    5 tpgid, … 19 starttime.
    """
    status, stat = _read_proc(pid, "stat", proc_root)
    if status != _PROC_OK:
        return status, []
    try:
        return _PROC_OK, stat[stat.rindex(")") + 2:].split()
    except ValueError:
        return _PROC_UNREADABLE, []      # not a stat line we understand


def _proc_stat_tail(pid, proc_root: str = "/proc") -> Optional[List[str]]:
    """`_proc_stat_fields()` collapsed to the old Optional shape."""
    status, fields = _proc_stat_fields(pid, proc_root)
    return fields if status == _PROC_OK else None


def _process_comm(pid, proc_root: str = "/proc") -> Optional[str]:
    """The process name between the parentheses of `/proc/<pid>/stat`."""
    status, stat = _read_proc(pid, "stat", proc_root)
    if status != _PROC_OK:
        return None
    try:
        return stat[stat.index("(") + 1:stat.rindex(")")]
    except ValueError:
        return None


def _process_argv(pid, proc_root: str = "/proc") -> Optional[List[str]]:
    """`/proc/<pid>/cmdline` as a list, or None when it cannot be read."""
    status, raw = _read_proc(pid, "cmdline", proc_root)
    if status != _PROC_OK:
        return None
    return [arg for arg in raw.split("\0") if arg]


def _live_children(pid, proc_root: str = "/proc") -> Optional[List[int]]:
    """Live, non-zombie children of `pid`; None when the walk was incomplete.

    `None` and `[]` are different answers and callers must keep them apart:
    "could not look" is not "nothing there" — the distinction this repo has
    now had to make at three separate layers.

    The distinction is per entry.  An entry that vanished mid-walk was never a
    live child, but one we could not *read* might be, and a list that quietly
    omitted it would be read as "this pane is empty" by the one caller that
    then launches something into it.
    """
    try:
        pid = int(pid)
    except (TypeError, ValueError):
        return None
    try:
        entries = list(Path(proc_root).iterdir())
    except OSError:
        return None
    found: List[int] = []
    for entry in entries:
        if not entry.name.isdigit():
            continue
        status, tail = _proc_stat_fields(entry.name, proc_root)
        if status == _PROC_GONE:
            continue          # exited between listing and read — not a child
        if status != _PROC_OK or len(tail) < 2:
            return None       # could not read it — this walk proves nothing
        if tail[0] == "Z":
            continue          # a zombie has already stopped running
        try:
            if int(tail[1]) == pid:
                found.append(int(entry.name))
        except ValueError:
            return None
    return sorted(found)


#: How long spawn() waits for a reused pane to actually be running something.
#: Only the husk path pays it, and only when the launch fails — a daemon that
#: starts is seen on the first or second poll.  Overridable for slow machines
#: (and for tests that deliberately let it expire) via
#: CREWVIA_MUX_LAUNCH_VERIFY_SECONDS.
_LAUNCH_VERIFY_SECONDS = 10.0
_LAUNCH_VERIFY_POLL = 0.25


def _launch_verify_seconds() -> float:
    try:
        value = float(os.environ.get("CREWVIA_MUX_LAUNCH_VERIFY_SECONDS", ""))
    except ValueError:
        return _LAUNCH_VERIFY_SECONDS
    return value if value > 0 else _LAUNCH_VERIFY_SECONDS


def _wait_until_launched(pane_state, *, warn, name: str) -> bool:
    """True once `pane_state()` **observes** something running; False otherwise.

    Relaunching into an existing pane means *typing into a shell*, and a shell
    accepts anything.  If it was in fact still busy — the one case /proc cannot
    rule out, an interactive `read` — the launch command is swallowed as input
    and nothing starts, while every caller above is told the daemon is back.
    The peer would record a respawn, spend its grace period and a flap slot,
    and watch the same corpse.  So the pane is asked afterwards, and the answer
    to "did it start" is the pane's, not the send's.

    `pane_state()` must return the three-valued `PANE_*`, not a bool.  The
    boolean version of this question was answered by `_pane_has_live_process()`,
    which returns True for *anything it cannot read* — correct for "may I
    launch in here", and exactly backwards for "did my launch work".  Fed that
    predicate, this loop reported success the moment the backend stopped
    answering: the command is swallowed, the pane query then fails, and the
    spawn declares a recovery it never saw.  One predicate cannot fail safe in
    two directions, so `PANE_UNKNOWN` is neither — it keeps the loop waiting
    and, at the deadline, fails.
    """
    limit = _launch_verify_seconds()
    deadline = time.time() + limit
    last = PANE_UNKNOWN
    while True:
        last = pane_state()
        if last == PANE_LIVE:
            return True
        if time.time() >= deadline:
            if last == PANE_UNKNOWN:
                warn(f"spawn {name!r}: the pane could not be read in the "
                     f"{limit:.0f}s after the launch command — 'could not look' "
                     "is not 'it started', so the spawn is treated as failed")
            else:
                warn(f"spawn {name!r}: nothing is running in the pane "
                     f"{limit:.0f}s after the launch command — treating the spawn as "
                     "failed (the pane may have taken it as input)")
            return False
        time.sleep(_LAUNCH_VERIFY_POLL)


#: What is in a pane.  `UNKNOWN` is a third answer, not a shade of the other
#: two: "may I launch here" must read it as busy, "did my launch work" must
#: read it as no.  Collapsing it into either makes one of those wrong.
PANE_IDLE, PANE_LIVE, PANE_UNKNOWN = "idle", "live", "unknown"

#: `_Backend.last_spawn_refusal` values, and the `lib_mux.py spawn` exit codes
#: that carry them to shell callers (0 = launched, 1 = anything else).
SPAWN_OCCUPIED, SPAWN_UNREADABLE = "occupied", "unreadable"
SPAWN_EXIT_OCCUPIED, SPAWN_EXIT_UNREADABLE = 10, 11
# The caller's pre-launch step (start.sh's model.json write) failed *after* the
# occupancy check passed and *before* anything was launched: nothing was started.
SPAWN_PRELAUNCH_FAILED, SPAWN_EXIT_PRELAUNCH_FAILED = "prelaunch_failed", 12


def _pane_shell_state(pane_pid, proc_root: str = "/proc") -> str:
    """`PANE_IDLE` / `PANE_LIVE` / `PANE_UNKNOWN` for a pane's shell pid.

    The three-valued form of `_pane_shell_is_idle()` below, which is now a
    wrapper over it and answers exactly what it always did (`is idle` ⇔
    `state is PANE_IDLE`).  Every check that used to return "not idle" is split
    here into the two reasons it could have: something is demonstrably running
    (`LIVE`), or the check could not be made (`UNKNOWN`).
    """
    status, fields = _proc_stat_fields(pane_pid, proc_root)
    if status != _PROC_OK or len(fields) < 6:
        return PANE_UNKNOWN

    comm = _process_comm(pane_pid, proc_root)
    if comm is None:
        return PANE_UNKNOWN
    if comm.lstrip("-") not in _SHELL_PROCESS_NAMES:
        return PANE_LIVE          # the pane is rooted at something that is not
                                  # a shell — that something is running

    argv = _process_argv(pane_pid, proc_root)
    if argv is None:
        return PANE_UNKNOWN
    if len(argv) != 1:
        return PANE_LIVE          # `bash script.sh`, `bash -c …`

    if fields[0] != "S":
        return PANE_LIVE          # R burns CPU; T/D is not sitting at a prompt

    try:
        pgrp, tty_nr, tpgid = int(fields[2]), int(fields[4]), int(fields[5])
    except ValueError:
        return PANE_UNKNOWN
    if tty_nr == 0 or tpgid <= 0:
        return PANE_UNKNOWN       # not a pane shell as we understand one
    if tpgid != pgrp:
        return PANE_LIVE          # the terminal's foreground is a child

    children = _live_children(pane_pid, proc_root)
    if children is None:
        return PANE_UNKNOWN
    return PANE_LIVE if children else PANE_IDLE


def _pane_shell_is_idle(pane_pid, proc_root: str = "/proc") -> bool:
    """True only when `pane_pid` is provably an interactive shell at a prompt.

    Being a shell with no children is **not** that.  All of these are shells,
    all of them have no children, and all of them are working:

        bash script.sh          a script whose work is builtins only
        bash -c 'while :; …'    same, one level shorter
        bash < pipe             reading its input from somewhere that is not
                                a terminal

    Sending a launch command into any of them does not start a daemon: at best
    it is ignored, at worst it is read as *data* by whatever is running.  So
    idleness has to be shown, not assumed, and every check below is one of the
    ways these differ from a pane sitting at its prompt:

      1. the process is a **shell** (a pane rooted at something else was not
         left behind by a dead child);
      2. it was invoked as a **bare** shell — argv is just the shell itself,
         which no `bash script.sh` and no `bash -c` can be;
      3. it has a **controlling terminal**, and
      4. **its own process group is that terminal's foreground** — together,
         "this shell is the thing the pane is talking to";
      5. it is **sleeping**, not running — a builtin loop burns CPU in R;
      6. it has **no live children**, counted completely (backgrounded jobs
         included).

    Every unreadable answer returns False (= busy).  The direction to fail in
    is "do not start a second one" (knowledge/daemon-authority.md §7-1).

    What this still cannot see: a shell blocked in an interactive `read` looks
    identical to one blocked at its prompt — same state, same argv, same
    foreground group — because at that level it *is* the same thing.  That gap
    is closed one layer up, by spawn() verifying that something actually
    started rather than trusting that the command was accepted.
    """
    return _pane_shell_state(pane_pid, proc_root) == PANE_IDLE


# ---------------------------------------------------------------------------
# Pane identity — whose checkout is running in there?
# ---------------------------------------------------------------------------
#
# `_guard_test_isolation()` above is a guard on **the caller**: it asks whether
# the process making the call is a test run.  That is a property of the
# environment, and an environment is something a caller can simply not have —
# start a subprocess with a clean `env` and the guard is gone, back to the
# production defaults (Codex 3 巡目 P1-1, demonstrated against this very
# module: `TmuxBackend().kill("dispatcher")` issued
# `tmux kill-window -t crewvia:dispatcher`).
#
# So the real wall cannot be there.  It has to be a property of **the target**:
# whose daemon is in the pane we are about to destroy?  That question is
# answered from /proc, needs nobody to have declared anything, and holds
# between two production checkouts exactly as it holds for a test run — which
# is what the 2026-09-23 incident actually needed.
#
# Two layers, deliberately shaped differently and standing on separate
# evidence (memory: fail-closed-guard-can-recreate-the-defect):
#
#   * here, at the mux layer: a **backstop** that refuses only what it can
#     positively prove is another checkout's daemon.  It must stay a narrow
#     denial, because every Worker pane also comes through `kill()` and a
#     Worker runs arbitrary commands — an allowlist here would mean watchdog
#     could never end a Worker again.
#   * at the daemon layer (`lib_daemon_watch.pane_daemon_owner`): an
#     **allowlist** — only `mine` and `none` may be killed, and everything it
#     cannot judge is refused.  There the set of legitimate occupants is known,
#     so the allowlist is the right shape (memory:
#     approve-judgment-needs-allowlist-and-scope).
#
# Neither layer replaces the env-based isolation; it stays as the convenience
# layer that keeps a test from *naming* a production pane in the first place.

#: "the caller did not supply this", kept apart from `None`, which is a real
#: answer meaning "the pane has no readable pid".
_UNSET = object()

#: `/proc`, as a module-level name so tests can point the identity layer at a
#: fixture without threading a parameter through every backend verb.  Never
#: read from the environment: this guard exists precisely because the
#: environment is what a caller can drop.
_PROC_ROOT = "/proc"


def _own_repo_root() -> Path:
    """The checkout this module is running out of.

    From `__file__`, not from `CREWVIA_REPO_ROOT` — the whole point is an
    identity the caller cannot restate.  A worktree gets its own answer, which
    is correct: a daemon started from a worktree owns that worktree's panes.
    """
    return Path(__file__).resolve().parent.parent


#: The scripts whose presence in a pane binds it to a checkout.  Kept as a
#: literal because `lib_daemon_watch` imports *this* module and so cannot be
#: imported back; `tests/test_pane_identity_guard.py` asserts the two stay in
#: step, because a daemon added to one and not the other would fall silently
#: outside the guard.
DAEMON_SCRIPTS = ("dispatcher.sh", "watchdog.py")

#: The pane names this backstop applies to, and **only** these.
#:
#: Scope is the safety property here, not an optimisation.  Widening it to
#: every pane would mean a Worker that happens to run `bash scripts/…` in its
#: own pane — a QA Worker exercising the dispatcher, which this repo does —
#: could never be retired again, because what it is running belongs to the
#: worktree it was given rather than to watchdog's checkout.  The incident
#: this guards is a *daemon pane* being taken over; keeping the judgment to
#: one unit is what stopped the earlier versions of it from turning into a
#: refusal nobody can clear (memory: approve-judgment-needs-allowlist-and-scope).
DAEMON_PANE_NAMES = ("dispatcher", "watchdog")

#: Whose daemon is in the pane.  `UNKNOWN` is not `NONE`: "there is nothing
#: recognisable in there" authorises a relaunch, "we could not tell" must not.
OWNER_MINE, OWNER_FOREIGN = "mine", "foreign"
OWNER_NONE, OWNER_UNKNOWN = "none", "unknown"

#: Most serious answer first.  A pane holding both somebody else's daemon and
#: ours is not ours to end, so `FOREIGN` outranks `MINE` rather than the
#: reverse — the first reading of the pane that forbids the kill wins.
_OWNER_PRECEDENCE = (OWNER_FOREIGN, OWNER_UNKNOWN, OWNER_MINE, OWNER_NONE)

#: argv[0] values after which the *script* is a later argument rather than
#: argv[0] itself.  Anything not in here is taken to be the executable, so an
#: unrecognised wrapper (`env FOO=1 bash …`) does not resolve to a script and
#: falls into the ambiguous branch below rather than the empty one.
_INTERPRETER_NAMES = frozenset({
    "bash", "sh", "zsh", "fish", "dash", "ksh", "tcsh", "csh",
    "python", "python3", "python2", "perl", "ruby",
})

#: The same list with the version suffix taken off.  Interpreters are installed
#: under their version at least as often as under their bare name — `python3.12`
#: is what a venv's shebang and a distro's `update-alternatives` both hand you —
#: and `python3.12` is not in the set above.  Missing it meant `argv[0]` was
#: taken to be the program, so the *actual* script argument was never resolved:
#: `python3.12 /theirs/monitor` answered "no daemon here", which is the verdict
#: that authorises destroying the pane (Codex 5巡目 P1-2).
_INTERPRETER_BASE_NAMES = frozenset({
    "bash", "sh", "zsh", "fish", "dash", "ksh", "tcsh", "csh",
    "python", "perl", "ruby", "php", "node",
})

#: `python3.12` → `python`, `perl5.36` → `perl`, `bash` → `bash`.  Deliberately
#: refuses to match anything with a non-numeric suffix, so `watchdog.py` and
#: `dispatcher.sh` — the two names this module must never mistake for a
#: wrapper — come back unchanged.
_VERSIONED_NAME_RE = re.compile(r"^([A-Za-z_][A-Za-z_-]*?)[0-9]*(?:\.[0-9]+)*$")


def _is_interpreter(head: str) -> bool:
    """Whether `head` (a basename) runs a *later* argument as its program."""
    if head in _INTERPRETER_NAMES:
        return True
    match = _VERSIONED_NAME_RE.match(head)
    return bool(match) and match.group(1) in _INTERPRETER_BASE_NAMES

#: Interpreter flags after which no script path follows — the next word is a
#: program text (`-c`) or a module name (`-m`).  Treated as "there is no
#: script here" rather than "the next word is one".
_INTERPRETER_NO_SCRIPT_FLAGS = frozenset({"-c", "--command", "-m"})

#: readlink() on a working directory that has been removed answers with this
#: suffix appended.  The path still identifies the checkout it came from,
#: which is the only thing asked of it here.
_PROC_DELETED_SUFFIX = " (deleted)"

#: How many argv entries the mention scan resolves.  A bound, not a judgment:
#: the scan touches the filesystem per entry, and a command line long enough to
#: matter (`grep -r … <10k paths>`) is not a daemon launch.
_MAX_ARGV_SCAN = 64


def _executed_script_arg(argv) -> Optional[str]:
    """The script `argv` is *running*, or None when we cannot point at one.

    The distinction this function exists to make: `bash scripts/dispatcher.sh`
    runs a script, `tail -f …/scripts/dispatcher.sh` mentions one.  Scanning
    argv for anything that looks like the path answers `mine` to the second —
    which, at the caller, reads as "ours to kill".
    """
    if not argv:
        return None
    head = os.path.basename(argv[0]).lstrip("-")
    if not _is_interpreter(head):
        return argv[0]
    index = 1
    while index < len(argv):
        arg = argv[index]
        if arg in _INTERPRETER_NO_SCRIPT_FLAGS:
            return None
        if arg.startswith("-") and arg != "-":
            index += 1          # a flag; its value (if any) is handled below
            continue
        return arg
    return None


def _proc_cwd(pid, proc_root: str):
    """`(status, path)` for `/proc/<pid>/cwd`.

    Three-valued like `_read_proc()`: a process that has exited is a real
    answer, a directory we may not read is the absence of one.
    """
    try:
        link = Path(proc_root, str(int(pid)), "cwd")
    except (TypeError, ValueError):
        return _PROC_UNREADABLE, ""
    try:
        target = os.readlink(link)
    except OSError as exc:
        if exc.errno in _PROC_GONE_ERRNOS and not link.parent.exists():
            # The whole `/proc/<pid>` is gone: the process exited between the
            # table walk and this read, so it is not in the pane.  ENOENT on
            # `cwd` while `/proc/<pid>` is still there is a different thing
            # entirely — the process is alive and we could not look — and
            # reading the two as one answer is how "could not look" becomes
            # "nothing there" for the fourth time in this repo.
            return _PROC_GONE, ""
        return _PROC_UNREADABLE, ""
    if target.endswith(_PROC_DELETED_SUFFIX):
        target = target[:-len(_PROC_DELETED_SUFFIX)]
    return _PROC_OK, target


#: Outcomes of `_resolve_for_ownership()`.  `UNDECIDED` is not an error — it is
#: the answer "this path cannot be turned into a file name without guessing",
#: and guessing is what turned another checkout's daemon into ours.
_RESOLVE_OK, _RESOLVE_UNDECIDED = "ok", "undecided"

#: Symlink hops before we call it a loop.  Same order as the kernel's ELOOP.
_MAX_SYMLINK_HOPS = 40


def _resolve_for_ownership(path: str, _hops: int = 0):
    """`(status, resolved)` — `path` with its symlinks followed, or UNDECIDED.

    `os.path.realpath()` is *non-strict*: when a component on the way is
    missing it stops asking the filesystem and finishes the job lexically,
    which is fine for a path made only of names and catastrophic for one that
    contains `..`.  The shape Codex 5巡目 P1-3 demonstrated:

        at launch   /ours/link         → /theirs/subdir
        so          /ours/link/../scripts/watchdog.py   *runs*
                    /theirs/scripts/watchdog.py
        later       /ours/link is removed
        realpath()  folds `..` on the spelling and answers
                    /ours/scripts/watchdog.py

    — i.e. after the link is gone, a *foreign* daemon's command line resolves
    to our own script, and `MINE` is the verdict that authorises killing it.

    So `..` is only followed when the directory we would be climbing out of
    really exists.  When it does not, there is no fact of the matter about
    where the path pointed, and the answer is UNDECIDED rather than a guess.

    Everything else stays non-strict on purpose: `/gone/worktree/scripts/
    watchdog.py`, with no `..` in it, still names the checkout it came from
    after that checkout is deleted, and the retirement paths need that.

    `ValueError` as well as `OSError`: a path out of `/proc` can carry bytes
    the filesystem calls will not take, and this runs underneath `kill()`,
    which owes its callers a return value rather than an exception.
    """
    if not path or _hops > _MAX_SYMLINK_HOPS:
        return _RESOLVE_UNDECIDED, ""
    if not os.path.isabs(path):
        # Callers resolve against the process's own cwd before getting here;
        # a relative path this far in is one nobody could anchor.
        return _RESOLVE_UNDECIDED, ""
    try:
        current = os.sep
        for component in path.split(os.sep):
            if component in ("", "."):
                continue
            if component == "..":
                if not os.path.isdir(current):
                    return _RESOLVE_UNDECIDED, ""
                current = os.path.dirname(current) or os.sep
                continue
            current = os.path.join(current, component)
            if os.path.islink(current):
                target = os.readlink(current)
                if not os.path.isabs(target):
                    target = os.path.join(os.path.dirname(current), target)
                # Through the same walk, not `normpath()`: a target of its own
                # can carry `..`, and folding *that* lexically is the same
                # defect one level down.
                status, current = _resolve_for_ownership(target, _hops + 1)
                if status != _RESOLVE_OK:
                    return _RESOLVE_UNDECIDED, ""
        return _RESOLVE_OK, current
    except (OSError, ValueError):
        return _RESOLVE_UNDECIDED, ""


#: Outcomes of `_script_file_match()`.
_MATCH_SAME, _MATCH_OTHER, _MATCH_UNDECIDED = "same", "other", "undecided"


def _script_file_match(a: str, b: str):
    """`(verdict, resolved_a)` — do two paths name the same script file?

    Three-valued, because the two-valued version had to answer "no" to a path
    it could not resolve, and "no" reads at the caller as "somebody else's" or
    — worse, once it falls past the basename check — as "nothing here".
    `samefile()` after resolution, for what resolution alone cannot settle
    (bind mounts, hard links).
    """
    status_a, resolved_a = _resolve_for_ownership(a)
    status_b, resolved_b = _resolve_for_ownership(b)
    if status_a != _RESOLVE_OK or status_b != _RESOLVE_OK:
        return _MATCH_UNDECIDED, resolved_a
    if resolved_a == resolved_b:
        return _MATCH_SAME, resolved_a
    try:
        if os.path.samefile(resolved_a, resolved_b):
            return _MATCH_SAME, resolved_a
    except OSError:
        pass
    return _MATCH_OTHER, resolved_a


def proc_table(proc_root: str = "/proc"):
    """`{pid: (ppid, [argv…])}` for every process, or None if incomplete.

    Per entry: a process that vanished mid-walk was never in our pane, but one
    we could not *read* might be, and a table that quietly dropped it would
    answer "nothing of ours in there" to the one caller that then kills the
    pane.

    t101 (Codex review 7巡目 P1 の族): a process name can hold any byte the
    kernel allows (no UTF-8 constraint), so an unrelated process elsewhere on
    the machine can make `stat`'s decode raise `UnicodeDecodeError` — a
    `ValueError`, not an `OSError`, so the walk's own error handling below
    would not have caught it and the whole table build (every pane's
    recognition for that cycle) would crash. Read with `errors="replace"`
    (matching `_read_proc()` above) so a bad name degrades to a garbled comm
    instead of raising; nothing here parses `stat`'s comm field, only the
    tail after it (ppid), which stays plain ASCII digits regardless.
    """
    try:
        entries = list(Path(proc_root).iterdir())
    except OSError:
        return None
    table = {}
    for entry in entries:
        if not entry.name.isdigit():
            continue
        pid = int(entry.name)
        try:
            argv = [a.decode("utf-8", "replace")
                    for a in (entry / "cmdline").read_bytes().split(b"\0") if a]
            stat = (entry / "stat").read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            if exc.errno in _PROC_GONE_ERRNOS:
                continue
            return None
        try:
            tail = stat[stat.rindex(")") + 2:].split()
            ppid = int(tail[1])
        except (ValueError, IndexError):
            return None
        table[pid] = (ppid, argv)
    return table


def descendants(table: dict, root_pid: int) -> set:
    """`root_pid` and everything below it, per the ppid edges in `table`."""
    children: dict = {}
    for pid, (ppid, _) in table.items():
        children.setdefault(ppid, []).append(pid)
    seen = {root_pid}
    stack = [root_pid]
    while stack:
        for child in children.get(stack.pop(), ()):
            if child not in seen:
                seen.add(child)
                stack.append(child)
    return seen


def script_owner(pid, argv, script: str, mine: str, *, proc_root: str):
    """`(owner, detail)` — does `pid` run `script`, and out of whose checkout?

    `mine` is the absolute path this checkout would run.  A **relative** launch
    (`bash scripts/dispatcher.sh`, which is what people actually type) is
    resolved against the process's own working directory; before this, such a
    process matched nothing and the pane it was in was classified as empty —
    i.e. the ordinary way of starting a daemon put it outside the guard.

    The path is resolved through its symlinks *before* it is recognised, so
    that what a process runs is decided by the file it reaches and not by how
    the path was spelled.  The two ways spelling used to win: a differently
    named alias (`python3 /theirs/monitor`) answered "not this script", and a
    `..` folded lexically across a symlink answered "ours".  Both land on the
    destructive side, so neither is a judgment this may make on a name.
    """
    cwd_cache: list = []            # [(status, path)] — read at most once

    def absolute(arg: str):
        """`(status, absolute_path)` for an argv entry, against the pid's cwd."""
        if os.path.isabs(arg):
            return _PROC_OK, arg
        if not cwd_cache:
            cwd_cache.append(_proc_cwd(pid, proc_root))
        status, cwd = cwd_cache[0]
        return (status, os.path.join(cwd, arg)) if status == _PROC_OK else (status, "")

    exec_arg = _executed_script_arg(argv)
    if exec_arg is not None:
        status, path = absolute(exec_arg)
        if status == _PROC_GONE:
            return OWNER_NONE, ""          # exited; it is not in the pane
        if status != _PROC_OK:
            # A relative program name with no working directory to anchor it.
            # This used to answer UNKNOWN only when the *spelling* already
            # looked like our script, so a renamed alias (`./monitor`) fell
            # straight through to "nothing here" — an empty pane, which is the
            # verdict that authorises destroying it (Codex 5巡目 P1-1).  What
            # a relative path names cannot be known without the cwd, whatever
            # it is spelled, so the answer is the same either way.
            return OWNER_UNKNOWN, (
                f"pid {pid} runs {exec_arg!r} but its working directory could "
                f"not be read, so which checkout it belongs to is undecided")

        # Recognition happens on the *resolved* path, never on the spelling in
        # argv.  `python3 /theirs/monitor`, where `monitor` is a symlink to
        # `/theirs/scripts/watchdog.py`, is a running daemon; matching the
        # basename of argv first answered "not this script" and so classified
        # its pane as genuinely empty.
        verdict, resolved = _script_file_match(path, mine)
        if verdict == _MATCH_SAME:
            return OWNER_MINE, f"pid {pid} runs {resolved}"
        if verdict == _MATCH_UNDECIDED:
            if script in (os.path.basename(path), os.path.basename(exec_arg)):
                return OWNER_UNKNOWN, (
                    f"pid {pid} runs {path!r}, which could not be resolved to a "
                    f"file (a symlink on the way is gone), so whether it is "
                    f"{mine} is undecided")
        elif script in (os.path.basename(resolved), os.path.basename(path)):
            return OWNER_FOREIGN, f"pid {pid} runs {resolved}, not {mine}"

    # Not provably *executing* the script — but the name may still be in there.
    # Answering NONE to an unrecognised launch shape is what let "a daemon
    # started some way we did not think of" be read as an empty pane.
    #
    # Both spellings are looked for: the basename as written, and — because a
    # daemon reached through a renamed symlink carries neither its own name nor
    # its own directory in argv — the file each path-like argument resolves to.
    for arg in argv[:_MAX_ARGV_SCAN]:
        if os.path.basename(arg) == script:
            return OWNER_UNKNOWN, (
                f"pid {pid} mentions {arg!r} in a launch shape this cannot "
                f"identify ({' '.join(argv)!r})")
        if os.sep not in arg:
            continue
        status, path = absolute(arg)
        if status != _PROC_OK:
            continue
        verdict, resolved = _script_file_match(path, mine)
        if verdict == _MATCH_SAME or (
                verdict == _MATCH_OTHER and os.path.basename(resolved) == script):
            return OWNER_UNKNOWN, (
                f"pid {pid} has {arg!r} in its argv, which reaches {resolved}, "
                f"in a launch shape this cannot identify ({' '.join(argv)!r})")
    return OWNER_NONE, ""


def _pane_recognition(pane_pid, targets, *, proc_root: str):
    """`(verdicts, others, problem, root_state)` from **one** walk of `pane_pid`.

    `targets` is `[(script, mine), …]`; `verdicts` maps each owner this walk
    recognised to the detail that justified it; `others` is the set of live
    pids under the pane apart from its own shell; `problem` is a detail string
    when the walk could not be completed at all, and None otherwise;
    `root_state` is what the pane's own root process turned out to be
    (`PANE_IDLE` / `PANE_LIVE` / `PANE_UNKNOWN`).

    One walk rather than one per script, because the two questions a caller
    asks — "is *this* script in there?" and "is the pane empty?" — have to be
    answered about the same instant, and because folding a second script's
    "I did not recognise anything" into the first script's answer turns a pane
    running our own dispatcher into an undecided one.

    `root_state` exists because `others` deliberately drops `pane_pid`, and
    that subtraction used to be unconditional.  Dropping the root is only
    right when the root really is the pane's idle shell; when the shell has
    `exec`'d a daemon — through an alias `script_owner()` cannot resolve, say
    — the root *is* the occupant, and subtracting it left `others` empty and
    the pane classified as provably empty (Codex 6巡目 P1-1).  Whether the
    root is a shell is a separate fact from whether argv is recognisable, and
    it has to be established positively rather than assumed.
    """
    try:
        if isinstance(pane_pid, bool):
            raise TypeError("bool is not a pid")   # int(True) == 1
        pane_pid = int(pane_pid)
    except (TypeError, ValueError):
        return {}, set(), f"unusable pane pid {pane_pid!r}", PANE_UNKNOWN
    table = proc_table(proc_root)
    if table is None:
        return {}, set(), f"{proc_root} could not be walked completely", PANE_UNKNOWN
    if pane_pid not in table:
        return {}, set(), f"pane pid {pane_pid} is not in {proc_root}", PANE_UNKNOWN

    under = descendants(table, pane_pid)
    verdicts: dict = {}
    for pid in under:
        for script, mine in targets:
            owner, detail = script_owner(
                pid, table[pid][1], script, os.path.normpath(str(mine)),
                proc_root=proc_root)
            if owner != OWNER_NONE:
                verdicts.setdefault(owner, detail)
    root_state = _pane_shell_state(pane_pid, proc_root)
    return verdicts, under - {pane_pid}, None, root_state


def _settle_pane(verdicts: dict, others: set, pane_pid, what: str,
                 root_state: str = PANE_UNKNOWN):
    """The pane's verdict once the walk is done.

    `NONE` is a claim about the pane, not about how the scan went.  "Nothing
    in there was recognisable" and "there is nothing in there" are different
    answers, and only the second is a reason to destroy it — every P1 in this
    area has been the classifier failing to recognise something and the pane
    being read as empty because of it.  So `NONE` requires two positive facts
    together:

      * nothing but the pane's root process is running, **and**
      * that root process is demonstrably an **idle shell** — the same test
        `spawn()` already applies before it relaunches into a pane, so the two
        cannot disagree about what a reusable husk is.

    A husk satisfies both, which is what keeps ordinary crash recovery working
    (t035).  A pane whose root has `exec`'d something unrecognisable satisfies
    only the first, and that gap is what authorised destroying it.
    """
    for owner in _OWNER_PRECEDENCE:
        if owner in verdicts:
            return owner, verdicts[owner]
    if others:
        shown = ", ".join(str(p) for p in sorted(others)[:5])
        return OWNER_UNKNOWN, (
            f"pane pid {pane_pid} holds {len(others)} live process(es) besides "
            f"its shell ({shown}{'…' if len(others) > 5 else ''}) and none of "
            f"them could be identified as {what}; not recognised is not "
            f"not there")
    if root_state != PANE_IDLE:
        return OWNER_UNKNOWN, (
            f"nothing under pane pid {pane_pid} could be identified as {what}, "
            f"and its root process is not a shell sitting at a prompt "
            f"({root_state}) — so the root is itself running something, and "
            f"what that is could not be established")
    return OWNER_NONE, (
        f"nothing but the pane's idle shell is running under pane pid "
        f"{pane_pid}")


def pane_script_owner(pane_pid, script: str, mine: str, *,
                      proc_root: Optional[str] = None):
    """`(owner, detail)` — is `script`, out of `mine`'s checkout, under the pane?

    `UNKNOWN` for anything that could not be read — the pane's pid, /proc, a
    working directory — and for a pane holding live processes none of which
    could be identified.  Production breaks precisely when things cannot be
    read, and a guard that only holds while everything is readable is not one.
    """
    proc_root = _PROC_ROOT if proc_root is None else proc_root
    verdicts, others, problem, root_state = _pane_recognition(
        pane_pid, [(script, mine)], proc_root=proc_root)
    if problem is not None:
        return OWNER_UNKNOWN, problem
    return _settle_pane(verdicts, others, pane_pid, script, root_state)


#: Classifier answers that forbid destruction outright, whatever else is known.
#: `FOREIGN` is the one answer that is a *positive* identification of somebody
#: else's daemon, so it outranks even our own spawn record: the record proves
#: we created the pane, not that what is in it now is ours to end.
_OWNERS_THAT_VETO = frozenset({OWNER_FOREIGN})

#: Classifier answers that are themselves a positive proof that destroying the
#: pane takes nothing with it.  `NONE` now means "nothing but the pane shell is
#: running" (see `pane_script_owner`), which is a fact about the pane rather
#: than about how well the scan went.
_OWNERS_THAT_PROVE_EMPTY = frozenset({OWNER_NONE})

#: Classifier answers that let a *matching record* go on to authorise
#: destruction.  The record answers "did I make this pane?"; these answer "and
#: is what is in it now still mine, or nothing at all?".
#:
#: `UNKNOWN` is deliberately not here, and that is the whole of the 7th round.
#: Its five findings are five ways for a record to match when it should not —
#: a generation captured a moment after the id it belongs to, a pane id reused
#: by a server that restarted between validation and destruction, a tmux
#: "generation" that is a pid and so can come round again.  Every one of them
#: needs the pane's occupant to be unidentifiable to do any harm: if the
#: occupant is positively foreign the veto stops it, and if it is ours or
#: provably empty then destroying it is not the harm.  Making the record
#: *and* the occupant both carry the decision is therefore worth more than
#: making the record unforgeable, and costs no boot ids or process start
#: times to say.
_OWNERS_THAT_CONFIRM_A_RECORD = frozenset({OWNER_MINE, OWNER_NONE})


def daemon_pane_owner(pane_pid, *, repo_root=None,
                      proc_root: Optional[str] = None):
    """`(owner, detail)` — whose crewvia daemon, if any, `pane_pid` holds.

    Three-valued across *every* daemon script, worst answer first: a pane with
    another checkout's dispatcher and our watchdog is not ours to end, and a
    pane we could not read is not a pane we know to be empty.

    `UNKNOWN` is the answer that changed: it used to be folded into "no reason
    to refuse" here, which is how a guard that reads the pane rather than the
    environment still let a clean-env `kill("watchdog")` reach production.
    """
    root = Path(repo_root) if repo_root is not None else _own_repo_root()
    proc_root = _PROC_ROOT if proc_root is None else proc_root
    verdicts, others, problem, root_state = _pane_recognition(
        pane_pid,
        [(script, str(root / "scripts" / script)) for script in DAEMON_SCRIPTS],
        proc_root=proc_root)
    if problem is not None:
        return OWNER_UNKNOWN, problem
    return _settle_pane(verdicts, others, pane_pid, "a crewvia daemon",
                        root_state)


# ---------------------------------------------------------------------------
# Spawn records — what this checkout wrote down when it created a pane
# ---------------------------------------------------------------------------
#
# Everything above this line is *observation*: read /proc, resolve a path,
# decide whose daemon is in the pane.  Five rounds of review have now found
# five different ways for that observation to come back wrong, and each one
# came back wrong on the destructive side — a pane misread as empty, a foreign
# script misread as ours.  That is not a run of bad luck; it is what happens
# when a destructive decision rests on inference about the outside world.
#
# So the basis is moved.  `registry/mux/<name>.json` is written by `spawn()`
# at the moment this process creates a pane, and it holds the backend's own
# immutable identifier for it (tmux `@window_id`, herdr `tab_id`).  It is not
# an observation to be re-derived; it is a note this checkout wrote to itself.
# No symlink, interpreter name or unreadable `cwd` can change what it says.
#
# The record answers "did I make this?", which is the question destruction
# actually turns on.  The classifier stays, demoted to two narrow jobs: a veto
# when it can positively identify a foreign daemon, and a second positive proof
# (a provably empty pane) for the case where the record is gone but there is
# nothing in there to lose.

#: Where the records live, relative to the checkout that wrote them.  Reading
#: another checkout's directory would defeat the point, so this is anchored to
#: `_own_repo_root()` — the location of *this file*, the same identity the
#: classifier uses and the one thing the environment cannot lie about.
_PANE_RECORD_DIR_NAME = Path("registry") / "mux"

#: The three answers of `pane_record_status()`.  ABSENT and MISMATCH are kept
#: apart because they mean different things to an operator — "this pane was
#: never mine" versus "the pane under that name is not the one I made" — and
#: the refusal message has to be able to say which.
PANE_RECORD_MATCH = "match"
PANE_RECORD_ABSENT = "absent"
PANE_RECORD_MISMATCH = "mismatch"


def pane_record_dir(repo_root=None) -> Path:
    root = Path(repo_root) if repo_root is not None else _own_repo_root()
    return root / _PANE_RECORD_DIR_NAME


def pane_record_path(name: str, *, repo_root=None) -> Path:
    # `_pane_name()` so a test run's records cannot be read back as
    # production's out of the same directory.
    return pane_record_dir(repo_root) / f"{_pane_name(name)}.json"


def _record_checkout_identity(repo_root=None) -> str:
    """The checkout a record belongs to, as it is written into the record.

    The *content* of the record, not merely its location.  Anchoring the file
    under `_own_repo_root()` isolates records only while every checkout has a
    directory of its own; two worktrees sharing `registry/mux` through a
    symlink — or a record simply copied from one tree to another — both read
    the same file and, before this, both recognised it as their own (Codex
    6巡目 P1-2).  A path written *into* the file survives both.
    """
    root = Path(repo_root) if repo_root is not None else _own_repo_root()
    try:
        return str(root.resolve())
    except OSError:
        return str(root)


def _record_storage_is_shared(repo_root=None) -> bool:
    """Whether this checkout's record directory can be reached by another one.

    True when any component of `registry/mux` leaves the checkout — i.e. the
    directory resolves somewhere other than directly beneath our own root.
    That is exactly the condition under which "the file is under my root"
    stops being evidence of who wrote it, and therefore the condition under
    which a record with no recorded provenance has to be refused.

    Unreadable answers count as shared: this is the input to a *migration*
    allowance, so the direction to fail in is "do not extend the allowance".
    """
    root = Path(repo_root) if repo_root is not None else _own_repo_root()
    directory = pane_record_dir(repo_root)
    try:
        return directory.resolve() != (root.resolve() / _PANE_RECORD_DIR_NAME)
    except OSError:
        return True


#: The lock every writer of a record — and the sweep's compare-and-drop —
#: takes.  A dot-file, so the `<name>.json` scan of the sweep never sees it;
#: it lives *in* the record directory, so two checkouts sharing `registry/mux`
#: through a symlink share the lock as well.
_PANE_RECORD_LOCK_NAME = ".records.lock"

#: How long a writer waits for the record lock.  What it is held for is a
#: local file read plus one write/unlink — never a mux call (see
#: `_pane_record_lock()`) — so waiting this long means something is wrong.
PANE_RECORD_LOCK_TIMEOUT_SECONDS = 5.0

_record_lock_held = threading.local()


@contextlib.contextmanager
def _pane_record_lock(repo_root=None, *, create: bool = False,
                      timeout: Optional[float] = None):
    """Serialise changes to `registry/mux/*.json`; yields whether it was taken.

    Why it exists (Kai P1, PR #215): the sweep judged a record, re-read it to
    be sure it was still the one it judged, and *then* unlinked it — three
    steps a `spawn()` could land in the middle of, deleting the record of the
    pane it had just made.  The record is the only authorisation
    `may_destroy_pane()` has, so a sweep that can erase a live pane's record
    is the very failure the record exists to prevent.  The comparison and the
    unlink now happen in one stretch that `write_pane_record()` cannot
    interleave with, because it takes the same lock.

    **Nothing inside may call the mux or a subprocess.**  A writer waits on
    this lock while it is held; ask the mux *before* taking it.

    Re-entrant within a thread (`write_pane_record()` drops the previous
    record while it holds the lock).  Not being able to take it is reported as
    `False`, never raised: every caller has a safe direction to fall back to —
    the sweep keeps the record, a writer reports "could not record".
    `create` makes the directory (writers); without it a missing directory
    means there is no record to race with, and the lock is not needed.
    """
    path = pane_record_dir(repo_root) / _PANE_RECORD_LOCK_NAME
    held = getattr(_record_lock_held, "paths", None)
    if held is None:
        held = _record_lock_held.paths = set()
    key = str(path)
    if key in held:
        yield True
        return
    try:
        if create:
            path.parent.mkdir(parents=True, exist_ok=True)
        fh = open(path, "a+")
    except FileNotFoundError:
        yield True     # no directory: no record exists for anyone to rewrite
        return
    except OSError as exc:
        print(f"[mux] WARNING: cannot open the record lock {path}: {exc}",
              file=sys.stderr)
        yield False
        return
    try:
        deadline = time.monotonic() + (PANE_RECORD_LOCK_TIMEOUT_SECONDS
                                       if timeout is None else timeout)
        while True:
            try:
                fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                if time.monotonic() >= deadline:
                    print(f"[mux] WARNING: the record lock {path} is still "
                          f"held by another process; leaving the pane "
                          f"records as they are", file=sys.stderr)
                    yield False
                    return
                time.sleep(0.01)
        held.add(key)
        try:
            yield True
        finally:
            held.discard(key)
            fcntl.flock(fh, fcntl.LOCK_UN)
    finally:
        fh.close()


def write_pane_record(name: str, backend: str, handle: str, *,
                      pane_id: str = "", server=None, repo_root=None,
                      extra: Optional[dict] = None) -> bool:
    """Note that *this* checkout created `name`'s pane, as `handle`.

    `server` is `(endpoint, generation)` for the mux server the pane was
    created on.  A pane id is unique only within one server's lifetime, so
    without it the record is a claim about an id that a later server can hand
    to somebody else — and `pane_record_status()` refuses such a record.

    So when the backend could not establish a server, nothing is written and
    False comes back.  Writing anyway was reachable through an ordinary spawn
    and produced a record that matched on any endpoint and any generation
    (Codex 7巡目 P1-2).  Any *previous* record for this name goes too: it was
    written about a pane this spawn has just replaced, and leaving it behind
    is the one way a stale record can go on naming a live pane.
    """
    path = pane_record_path(name, repo_root=repo_root)
    endpoint, generation = ("", "")
    if server is not None:
        # Anything that is not a usable `(endpoint, generation)` is "could not
        # be established", not a crash: this runs just after a pane was
        # created, and raising here would lose the pane's launch as well as
        # its record.
        try:
            endpoint, generation = str(server[0] or ""), str(server[1] or "")
        except (TypeError, IndexError, KeyError):
            endpoint, generation = ("", "")
    if not endpoint or not generation:
        print(f"[mux] WARNING: not recording the spawn of {name!r}: the mux "
              f"server it was created on could not be identified, and a "
              f"record that is not bound to one would match the same pane id "
              f"on any other server or generation. Killing this pane later "
              f"will refuse unless the pane is provably empty — use --force, "
              f"or respawn it once the server can be identified.",
              file=sys.stderr)
        drop_pane_record(name, repo_root=repo_root)
        return False
    record = {
        "handle": str(handle or ""),
        # `tab_id` / `pane_id` are what HerdrBackend already resolved
        # sends/captures through; `handle` is the one the guard reads, and
        # for herdr they are the same string.
        "tab_id": str(handle or ""),
        "pane_id": str(pane_id or ""),
        "backend": backend,
        "checkout": _record_checkout_identity(repo_root),
        "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "server": {"endpoint": endpoint, "generation": generation},
    }
    if extra:
        # Backend-specific facts (Rex: block / window / session ids and the
        # child process with its start time).  Never overrides the fields the
        # guard reads.
        for key, value in extra.items():
            record.setdefault(key, value)
    try:
        # The lock covers the write so the sweep's compare-and-drop cannot
        # land between "judged the old record" and "unlinked": either it sees
        # this record (and keeps it), or it has already finished.
        with _pane_record_lock(repo_root, create=True) as locked:
            if not locked:
                print(f"[mux] WARNING: could not record the spawn of "
                      f"{name!r}: the record lock could not be taken",
                      file=sys.stderr)
                return False
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(record, indent=2), encoding="utf-8")
            return True
    except Exception as exc:
        print(f"[mux] WARNING: could not record the spawn of {name!r} at "
              f"{path}: {exc}", file=sys.stderr)
        return False


def read_pane_record(name: str, *, repo_root=None) -> Optional[dict]:
    # registry/ の固定パス。素の `read_text()` は上限を持たないので、置き違えた
    # FIFO 1 枚で spawn / kill の判定が返らなくなる (t018)。
    # 読み取り・JSON・「object であること」は入口の 1 つ (t026)。None に潰す契約は従来のまま。
    data = load_json_store(pane_record_path(name, repo_root=repo_root))
    return None if is_unreadable(data) else data


def recorded_herdr_pane_id(name: str, *, repo_root=None) -> Optional[str]:
    """The herdr pane id `name`'s spawn record holds — only while it can be trusted.

    **Reads the record and `/proc`; never talks to herdr.**  The task-graph
    generator (plan.sh) runs on every queue mutation, including the
    `retire --no-wait` the watchdog calls synchronously, so it may neither
    open the herdr socket nor take `.records.lock`.  The writer
    (`write_pane_record()`) truncates and rewrites in place, so a lock-free
    read can see an empty or half-written file — `load_json_store()` turns
    that into "unreadable", which is `None` here (no id is better than a
    guessed one).

    A pane id is meaningful only inside the server generation that issued it,
    and herdr's generation is `<pid>:<starttime>` of the server process
    (`_herdr_connect_identified()`).  That can be checked without herdr: the
    record is used only if that very process is still alive.  A restarted
    server has a different pid or starttime, and it restores tabs with fresh
    ids, so the recorded one now points at nothing or at somebody else.

    None for every case that is not a positive yes: no / unreadable record,
    another backend, no pane id, a generation of another shape, a server
    process that is gone (or a zombie, or cannot be read).
    """
    record = read_pane_record(name, repo_root=repo_root)
    if not isinstance(record, dict) or record.get("backend") != "herdr":
        return None
    pane_id = record.get("pane_id")
    if not isinstance(pane_id, str) or not pane_id.strip() or pane_id != pane_id.strip():
        return None
    server = record.get("server")
    generation = server.get("generation") if isinstance(server, dict) else None
    if not isinstance(generation, str):
        return None
    m = re.fullmatch(r"(\d+):(\d+)", generation)
    if m is None:
        return None
    status, fields = _proc_stat_fields(int(m.group(1)))
    if status != _PROC_OK or len(fields) < 20:
        return None
    if fields[0] in ("Z", "X") or fields[19] != m.group(2):
        return None
    return pane_id


def drop_pane_record(name: str, *, repo_root=None,
                     expect: Optional[dict] = None) -> bool:
    """Delete `name`'s record; True when it is gone by this call (or already).

    **The only place a record file is unlinked** — `kill()`, the resolution
    paths and the sweep all come here.

    `expect` makes it conditional: the record is dropped only if the file on
    disk *still equals* `expect`, judged inside the same lock a writer takes.
    That is what lets the sweep decide on one record and end that record, not
    whatever `spawn()` wrote since.  A record that is different, already gone,
    or unreadable under a condition is kept and False comes back.
    """
    path = pane_record_path(name, repo_root=repo_root)
    try:
        with _pane_record_lock(repo_root) as locked:
            if not locked:
                return False       # could not exclude a writer: keep it
            if expect is not None and \
                    read_pane_record(name, repo_root=repo_root) != expect:
                return False
            path.unlink()
            return True
    except FileNotFoundError:
        return expect is None
    except Exception as exc:
        print(f"[mux] WARNING: could not drop the spawn record for {name!r}: "
              f"{exc}", file=sys.stderr)
        return False


# ---------------------------------------------------------------------------
# Stale-record sweep (t001)
#
# A record says "this checkout made a pane, and here is its id".  Nothing else
# ends that claim when the pane goes away *without* `kill()`: the watchdog's
# retirement signals the pane's shell pid and the mux closes the pane by
# itself, so the record outlives the pane it names (reproduced on an isolated
# herdr: SIGKILL the shell, the pane is gone in <0.2s, the record stays).
#
# This is a *separate path from the kill authorisation* on purpose.  Whether
# the record may be dropped is answered by asking the mux about the **id the
# record names**, never by the name and never by a listing.  A record is only
# dropped on an answer that says "that id does not exist" — a mux that cannot
# be asked (server down, timeout, unparseable) leaves it alone, because the
# record is the only proof `may_destroy_pane()` has, and dropping it turns the
# next kill into a permanent refusal (knowledge/empty-vs-unobservable.md).
# ---------------------------------------------------------------------------

#: What the mux says about the id a record names.  `UNOBSERVED` is not a shade
#: of `GONE`: only `GONE` may end a record.
#:
#: `RENAMED` is `EXISTS` with a caveat: the server the record names answered
#: that the id is alive **and in the tab the record names**, under a label that
#: is not the one we gave it (`herdr pane rename`).  It is identified — by
#: (server generation, tab id, pane id), not by name — so a caller that cannot
#: find the pane by label may reach it through the record (QA F1 / Kai 2巡目
#: P2-1).  For the sweep it is a reason to keep, like every non-`GONE` answer.
PANE_EXISTS, PANE_GONE, PANE_UNOBSERVED = "exists", "gone", "unobserved"
PANE_RENAMED = "renamed"

#: `UNOBSERVED` in the particular way that costs time: the mux was asked and
#: **did not answer within the allowance** (a server that accepts a connection
#: and then says nothing).  Every caller reads it as `UNOBSERVED` — the record
#: stays — but the sweep also stops on it, because the next record would wait
#: just as long for the same reason (Kai 3巡目 P2-2).
PANE_UNANSWERED = "unanswered"

#: A record younger than this is never swept.  `spawn()` creates the pane
#: first and writes the record after, so a sweep that listed the mux in
#: between would see a pane the record does not yet describe.
STALE_RECORD_GRACE_SECONDS = 120

#: The whole sweep gets this long, and no longer.  The sweep is housekeeping
#: that runs **inside the dispatcher's cycle** (which the mutual watch times
#: against a 60 s heartbeat) and **in front of every `start.sh` launch**, and it
#: asks the mux about each eligible record in turn.  Without a bound, a server
#: that accepts connections but stops answering costs (per-query timeout x
#: number of records) per cycle — 13 records at 5 s is 65 s, past the
#: heartbeat, so the *sweep* would get the dispatcher respawned and delay every
#: launch (Kai 3巡目 P2-2).  What is dropped when the budget runs out is
#: nothing: the records stay and the next cycle picks the rest up.  The failure
#: direction is "a stale record lives a few seconds longer", not "dispatch
#: waits" — the same call `registry/task-graph`'s publish makes.
#:
#: The bound is the budget plus at most one `server_identity()` call (its own
#: connect timeout is 3 s for herdr, 5 s for tmux), which is a filter in front
#: of each query and has no allowance parameter; the queries themselves are
#: clamped to what is left.
STALE_SWEEP_BUDGET_SECONDS = 5.0

#: One question to the mux.  A local socket answers in milliseconds, so this is
#: generous; it is also the most a hung server can cost before the sweep stops.
STALE_SWEEP_QUERY_TIMEOUT_SECONDS = 2.0

#: The sweep's clock.  A module attribute (not a bare `time.monotonic()`) so a
#: test can advance time deterministically instead of sleeping.
_sweep_clock = time.monotonic


def _record_belongs_here(record: dict, repo_root=None) -> bool:
    """Whether this checkout wrote `record` — the same notion of "ours" as
    `pane_record_status()`, asked as a yes/no.

    A record from another checkout (or with no provenance in a directory other
    checkouts can reach) is not ours to end, whatever the mux says about it.
    """
    written_by = record.get("checkout")
    if written_by:
        return str(written_by) == _record_checkout_identity(repo_root)
    return not _record_storage_is_shared(repo_root)


def _record_age_seconds(record: dict, now: float) -> Optional[float]:
    # `write_pane_record()` writes `created_at` from `gmtime()`, so this reads
    # it back as UTC (`timegm`), not as local time.
    try:
        created = calendar.timegm(time.strptime(str(record.get("created_at")),
                                                "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError, OverflowError):
        return None
    return now - created


def reap_stale_pane_records(backend: "_Backend", *, repo_root=None,
                            now: Optional[float] = None,
                            budget: Optional[float] = None) -> List[str]:
    """Drop the records whose pane no longer exists; return the names dropped.

    The single place that ends a record because its pane is gone (`kill()` ends
    one because the pane was just destroyed; that is a different reason and a
    different path).  Every doubt keeps the record:

      * the record is not ours, has no server binding, or was written against
        another server / generation — the id it names says nothing about the
        server being asked now;
      * the record is younger than `STALE_RECORD_GRACE_SECONDS`, or its age
        cannot be read;
      * the mux does not answer with a definite "no such pane" — and for
        herdr that answer only counts when it came from **the server the
        record names, on a connection verified to be that generation**
        (`record_existence()`).  A herdr that restarted mid-sweep answers
        `pane_not_found` for every old id; that is not an absence.

    `CREWVIA_MUX_RECORD_SWEEP=0` stops it (returns [] without touching the
    mux or the directory) — the switch to reach for if a sweep ever drops a
    record it should not have; a record dropped by mistake is recovered by
    respawning the pane, or by `--force` on a kill.

    Never raises.  Deliberately **not** called from `list()`: `list()` is also
    the watchdog's, and `registry/mux/` has exactly one writer besides `spawn()`
    (knowledge/daemon-authority.md §3, F1).
    """
    if os.environ.get("CREWVIA_MUX_RECORD_SWEEP") == "0":
        return []
    directory = pane_record_dir(repo_root)
    try:
        entries = sorted(os.listdir(directory))
    except FileNotFoundError:
        return []
    except OSError as exc:
        print(f"[mux] WARNING: could not list {directory} to sweep stale pane "
              f"records: {exc}", file=sys.stderr)
        return []
    now = time.time() if now is None else now
    prefix = _pane_prefix()
    dropped: List[str] = []
    deadline = _sweep_clock() + (STALE_SWEEP_BUDGET_SECONDS
                                 if budget is None else budget)
    for fname in entries:
        # `<name>.json` only: `.state.json` / `.firstseen` are the
        # dispatcher's own markers with their own sweeps.
        if not fname.endswith(".json") or fname.endswith(".state.json"):
            continue
        stem = fname[:-len(".json")]
        if not stem.startswith(prefix):
            continue
        name = _caller_name(stem)
        record = read_pane_record(name, repo_root=repo_root)
        if record is None or record.get("backend") != backend.BACKEND_NAME:
            continue
        if not _record_belongs_here(record, repo_root):
            continue
        age = _record_age_seconds(record, now)
        if age is None or age < STALE_RECORD_GRACE_SECONDS:
            continue
        recorded = record.get("server")
        if not isinstance(recorded, dict):
            continue
        # Per record, **not cached across the sweep**: an identity taken once
        # and reused for every record widens the window in which the server
        # can be replaced between "it is the recorded generation" and the
        # question about the id (Kai 2巡目 P2-2).  This is only a pre-filter —
        # `record_existence()` verifies the generation again on the very
        # connection that carries its question, which is what makes a "gone"
        # trustworthy; a filter that passed and a server that then changed
        # ends up as `PANE_UNOBSERVED`, i.e. the record stays.
        #
        # **Time budget** (Kai 3巡目 P2-2): nothing below the cheap local
        # filters starts once the budget is spent, and each question to the mux
        # gets at most what is left.  A mux that accepts a connection and then
        # does not answer (`PANE_UNANSWERED`) also ends the sweep, since every
        # remaining record would wait for the same reason.  Records are kept in
        # both cases; the next cycle continues.
        if deadline - _sweep_clock() <= 0:
            print(f"[mux] WARNING: the stale-record sweep ran out of its "
                  f"{STALE_SWEEP_BUDGET_SECONDS if budget is None else budget:g}s "
                  f"budget at {name!r}; the remaining records are left for the "
                  f"next cycle", file=sys.stderr)
            break
        server = backend.server_identity()
        if not server or (
                str(recorded.get("endpoint") or "") != str(server[0])
                or str(recorded.get("generation") or "") != str(server[1])):
            continue
        remaining = deadline - _sweep_clock()
        if remaining <= 0:
            break        # the filter used the last of it; nothing is asked
        seen = backend.record_existence(
            name, record,
            timeout=min(STALE_SWEEP_QUERY_TIMEOUT_SECONDS, remaining))
        if seen == PANE_UNANSWERED:
            print(f"[mux] WARNING: the mux did not answer about {name!r} "
                  f"within {min(STALE_SWEEP_QUERY_TIMEOUT_SECONDS, remaining):g}s"
                  f"; stopping the stale-record sweep for this cycle (records "
                  f"are kept)", file=sys.stderr)
            break
        if seen != PANE_GONE:
            continue
        # Judge and unlink the same record: a spawn that rewrote it while the
        # mux was being asked — or after, before the unlink — has made a
        # record about a different pane.  The comparison and the unlink are
        # one step under the writers' lock (`drop_pane_record(expect=)`), so
        # no rewrite can land between them (Kai P1, PR #215).
        if drop_pane_record(name, repo_root=repo_root, expect=record):
            dropped.append(name)
    return dropped


def _server_binding_problem(recorded_server, server, path):
    """Why the record's mux server does not vouch for `server`, or None.

    Split out because "the record names no server" and "the record names a
    different server" used to be answered in two different ways: the second
    refused, and the first *skipped the whole check* and fell through to a
    match.  A record with no binding is not a record that binds to everything
    (Codex 7巡目 P1-2); both answers are a refusal, and they are next to each
    other here so a later reader cannot re-introduce the asymmetry.
    """
    if not isinstance(recorded_server, dict):
        return (f"the spawn record at {path} names no mux server, so it does "
                f"not say which server's pane id it is about — the same id on "
                f"another server is another pane. Respawn the pane, or use "
                f"--force if you mean to take it over")
    recorded_endpoint = str(recorded_server.get("endpoint") or "")
    recorded_generation = str(recorded_server.get("generation") or "")
    if not recorded_endpoint or not recorded_generation:
        return (f"the spawn record at {path} binds to an incomplete mux "
                f"server (endpoint {recorded_endpoint!r}, generation "
                f"{recorded_generation!r}), which is not enough to tell one "
                f"server's pane id from another's")
    if server is None:
        return (f"the spawn record names the mux server {recorded_endpoint!r} "
                f"(generation {recorded_generation!r}), but the current "
                f"server could not be identified, so the record cannot be "
                f"shown to be about this pane")
    endpoint, generation = str(server[0]), str(server[1])
    if recorded_endpoint != endpoint:
        return (f"the spawn record was written against the mux server at "
                f"{recorded_endpoint!r}, and this is {endpoint!r} — the same "
                f"pane id on a different server is a different pane")
    if recorded_generation != generation:
        return (f"the spawn record was written against generation "
                f"{recorded_generation!r} of the mux server, and this is "
                f"{generation!r} — the server has restarted since, so the "
                f"recorded id is free to have been given to somebody else")
    return None


def pane_record_status(name: str, backend: str, handle, *, server=None,
                       repo_root=None):
    """`(status, detail)` — does our own record name the pane we are holding?

    `handle` is the identifier the backend handed back from the *same* query
    that produced the pane pid, so this compares the thing that was inspected
    with the thing that was created.  Names are not compared at all: a name is
    what another checkout can move onto a different pane between two calls,
    and doing exactly that is how the 4th round's P1-4 was demonstrated.

    `server` is the mux server the caller is holding the pane on, as
    `(endpoint, generation)`.  A pane id means nothing without it: a tmux
    `@window_id` is unique only inside one server's lifetime, records outlive
    both external window destruction and server shutdown, and a second socket
    can hand out the very same id at the same moment (Codex 6巡目 P1-3).

    Three things therefore have to line up, not one: the checkout that wrote
    the record, the server it was written against, and the id itself.
    """
    record = read_pane_record(name, repo_root=repo_root)
    path = pane_record_path(name, repo_root=repo_root)
    if record is None:
        return PANE_RECORD_ABSENT, (
            f"this checkout has no spawn record at {path}")
    recorded = str(record.get("handle") or record.get("tab_id") or "")
    if not recorded:
        return PANE_RECORD_MISMATCH, "the spawn record names no pane id"
    if record.get("backend") != backend:
        return PANE_RECORD_MISMATCH, (
            f"the spawn record was written by the {record.get('backend')!r} "
            f"backend, and this is {backend!r}")

    # --- whose record is it? ------------------------------------------------
    mine = _record_checkout_identity(repo_root)
    written_by = record.get("checkout")
    legacy = False
    if written_by:
        if str(written_by) != mine:
            return PANE_RECORD_MISMATCH, (
                f"the spawn record at {path} was written by the checkout at "
                f"{written_by!r}, and this is {mine!r} — it is not ours")
    elif _record_storage_is_shared(repo_root):
        return PANE_RECORD_MISMATCH, (
            f"the spawn record at {path} records no checkout, and the record "
            f"directory is shared with other checkouts, so there is nothing "
            f"to show it was written here — re-spawn the pane, or use "
            f"--force if you mean to take it over")
    else:
        # Migration, and the only place a record without provenance is taken
        # at its word.  Every daemon running across this change has one, and
        # refusing them all would mean the panes they name could never be
        # ended again — a permanent refusal is not a safe default, it is a
        # different outage (memory: fail-closed-discard-vs-hold).  Its
        # location is still weak evidence here, because nothing else can
        # reach this directory.  It is never silent.
        #
        # What it does *not* do any more is return.  It used to answer MATCH
        # from here, before the pane the caller is holding had been compared
        # with the one the record names — so a legacy record for `@7`
        # authorised destroying `@99` (Codex 7巡目 P1-1).  The allowance is
        # for how well the record's *provenance* is evidenced; it was never
        # meant to be an allowance about *which pane* the record is for.
        legacy = True
        print(f"[mux] WARNING: the spawn record at {path} is in the legacy "
              f"format (no checkout, no mux server recorded). It is being "
              f"accepted because this record directory is not shared, but "
              f"that is weaker than a record written by this checkout. It "
              f"will be replaced the next time this pane is spawned.",
              file=sys.stderr)

    # --- on which server, and which generation of it? -----------------------
    # Only of the new format: a legacy record has no server by definition, and
    # requiring one of it would refuse every daemon now running (the very
    # outage the migration allowance exists to avoid).
    if not legacy:
        problem = _server_binding_problem(record.get("server"), server, path)
        if problem is not None:
            return PANE_RECORD_MISMATCH, problem

    # --- and is it this pane? ----------------------------------------------
    if not handle:
        return PANE_RECORD_MISMATCH, (
            "the backend would not say which pane it inspected, so there is "
            "nothing to compare the record against")
    if str(handle) != recorded:
        return PANE_RECORD_MISMATCH, (
            f"the spawn record names {recorded!r}, but the pane under that "
            f"name is {str(handle)!r} — somebody else made this one")
    if legacy:
        return PANE_RECORD_MATCH, (
            f"spawned by this checkout as {recorded} (legacy record, "
            f"provenance taken from its unshared location)")
    return PANE_RECORD_MATCH, f"spawned by this checkout as {recorded}"


def may_destroy_pane(name: str, backend: str, handle, pane_pid, *,
                     server=None, repo_root=None,
                     proc_root: Optional[str] = None):
    """`(allowed, reason)` — the one place that decides a pane may be destroyed.

    Two positive proofs and one veto:

      * **provenance AND occupancy** — our own spawn record names this exact
        pane, *and* what is in the pane right now is either our own daemon or
        nothing.  Both halves, not either: the record is a fact we wrote, but
        five rounds of review have now found as many ways for a record to be
        stale, shared or reused, and each one of them needs an occupant we
        cannot identify in order to reach anything destructive.  Requiring the
        occupant as well costs one classifier answer we already compute and
        closes all of them at once (Codex 7巡目 — see
        `_OWNERS_THAT_CONFIRM_A_RECORD`).
      * **emptiness** — the pane provably holds no live process at all.  This
        one stands on its own, without a record, and has to: a herdr restart
        restores tabs with fresh ids and leaves every record stale, and
        without it the husks could never be cleared again (memory:
        fail-closed-discard-vs-hold).  It is not a weakening — a pane with
        nothing in it is a pane whose destruction takes nothing with it.
      * **veto** — a positively identified foreign daemon stops both. The
        record says we made the pane, not that what is in it now is ours.

    Being *recognised as ours* is still not a proof on its own. That was the
    old basis, and `MINE` is precisely what the 5th round produced out of a
    `..` folded across a deleted symlink; here it can only confirm a record,
    never stand in for one.

    Panes outside `DAEMON_PANE_NAMES` never reach any of this — see that
    constant for why the scope is the safety property here.
    """
    if name not in DAEMON_PANE_NAMES:
        return True, "not a daemon pane — outside this guard's scope"

    owner, owner_detail = daemon_pane_owner(
        pane_pid, repo_root=repo_root, proc_root=proc_root)
    if owner in _OWNERS_THAT_VETO:
        return False, (f"another checkout's daemon is running in it "
                       f"({owner}: {owner_detail})")

    status, record_detail = pane_record_status(
        name, backend, handle, server=server, repo_root=repo_root)
    if status == PANE_RECORD_MATCH and owner in _OWNERS_THAT_CONFIRM_A_RECORD:
        return True, (f"{record_detail}; what is in it: {owner} "
                      f"({owner_detail})")
    if owner in _OWNERS_THAT_PROVE_EMPTY:
        return True, (f"{record_detail}, but the pane provably holds nothing: "
                      f"{owner_detail}")
    if status == PANE_RECORD_MATCH:
        return False, (
            f"the spawn record matches ({record_detail}), but what is in the "
            f"pane could not be identified: {owner} ({owner_detail}) — a "
            f"record on its own no longer ends a pane, because a record can "
            f"be stale or reused and this is the reading that would notice. "
            f"Use --force if you mean to end it anyway")
    return False, (f"nothing proves this pane is ours to end — {record_detail}; "
                   f"what is in it: {owner} ({owner_detail})")


# ---------------------------------------------------------------------------
# Binding a destructive command to the server that was inspected
# ---------------------------------------------------------------------------
#
# Everything `may_destroy_pane()` establishes — the occupant is ours, our own
# record names this very id — is established about *the server that answered
# the inspection*.  The destruction used to be a second call, i.e. a second
# client connection, i.e. possibly a second server: if the inspected server
# exits and another starts on the same endpoint in between (`./crewvia`
# restarting the mux does exactly that), the id is resolved again by the new
# server, which hands out ids from scratch — and lands the command on a pane
# whose occupant was never classified at all.  Both positive proofs are about
# the old server, so the new server's occupant need not even be unreadable for
# this to destroy it (Codex 8巡目).
#
# A further check on this side would not close that: it would only move the
# window between the last check and the command.  So the check travels *with*
# the command, in one exchange with one server:
#
#   tmux   — one invocation is one client connection, and one connection is
#            served by one server process, so `if-shell -F` comparing `#{pid}`
#            is evaluated by the same process that would run `kill-window`.
#   herdr  — the request goes out on the very connection whose peer the kernel
#            named over SO_PEERCRED.  The CLI would open its own.
#
# Neither needs a boot id or a process start time beyond the generation the
# spawn record already carries.

#: Printed by the else-branch of the bound tmux kill.  tmux exits 0 whichever
#: branch `if-shell` takes, so the refusal has to be visible in the output of
#: the same invocation rather than inferred from its status.
_KILL_REFUSED_MARK = "crewvia-mux-kill-refused-server-changed"


# ---------------------------------------------------------------------------
# TmuxBackend
# ---------------------------------------------------------------------------

class TmuxBackend(_Backend):
    """tmux backend — wraps current crewvia tmux CLI calls verbatim.

    Session name: "crewvia" (overridden by CREWVIA_TMUX_SESSION env).
    Window target format: "<session>:<window_name>".

    Verb signatures and return values
    ----------------------------------
    spawn(name, cmd, cwd=None) -> bool
        Create a new window named `name` in the session and run `cmd`.
        Returns True on success, False on error or when a window of that name
        already holds a live process.  A window holding only an idle shell (a
        husk) is reused: `cmd` is typed into it and True is returned.

    send(name, text) -> bool
        Send `text` to the window as a 2-step: send-keys text, 0.1s sleep, send-keys Enter.
        This matches dispatcher.sh L421-440 to work around Claude TUI bracketed paste.
        Returns True on success, False on error.

    capture(name) -> str
        Return the current screen contents (capture-pane -p).
        Returns "" on error.

    list(suffix=None) -> [str]
        Return names of live windows. When suffix is given, only windows whose
        name ends with suffix are returned.

    kill(name) -> bool
        Kill the window named `name`. Returns True on success, False on error.

    pid(name) -> int | None
        Return the shell PID of the window's pane (#{pane_pid}). None on error.

    attach(name) -> bool
        If $TMUX is set, switch-client to session. Otherwise attach-session.
        Returns True on success, False on error.

    available() -> bool
        True if `tmux` binary is found in PATH.

    server_running() -> bool
        True if a tmux server is up (`tmux list-sessions` exits 0). Never
        starts one.
    """

    BACKEND_NAME = "tmux"

    def _guard(self, verb: str, name: str) -> None:
        _guard_test_isolation(self.BACKEND_NAME, verb, name, _session())

    def _target(self, name: str) -> str:
        """`<session>:<window>` for the caller's `name`.

        The single place a caller-level name becomes a tmux window name, which
        is why the test namespace is applied here rather than in each verb.
        """
        return f"{_session()}:{_pane_name(name)}"

    def _pane_process_state(self, name: str, pane_pid=_UNSET) -> str:
        """`PANE_IDLE` / `PANE_LIVE` / `PANE_UNKNOWN` for the window `name`.

        The tmux counterpart of HerdrBackend._pane_process_state, and the
        reason spawn() can tell a husk from an occupied window on both
        backends.  tmux offers no `process-info`, so the pane's shell pid
        (`#{pane_pid}`) is the entry point and /proc answers the rest.

        `pane_pid` may be supplied by a caller that has already inspected the
        pane, and spawn() does supply it: looking the name up again here would
        be a second resolution, and the window under a name can change between
        two of them (Codex 6巡目 P1-4).  Omitting it keeps the old behaviour
        of resolving the name, which is right for a one-shot question.
        """
        if pane_pid is _UNSET:
            pane_pid = self.pid(name)
        if pane_pid is None:
            self._warn(f"could not read pane pid for {name!r} — pane state unknown")
            return PANE_UNKNOWN
        return _pane_shell_state(pane_pid, _PROC_ROOT)

    def _pane_has_live_process(self, name: str, pane_pid=_UNSET) -> bool:
        """True unless the window is *demonstrably* an idle shell.

        The occupancy question, where unknown must read as busy: never
        relaunch on top of a pane we cannot see into.  The launch-verification
        question needs the opposite default and therefore uses
        `_pane_process_state()` directly.
        """
        return self._pane_process_state(name, pane_pid) != PANE_IDLE

    def available(self) -> bool:
        return shutil.which("tmux") is not None

    def server_running(self) -> bool:
        """True if a tmux server is up right now (never starts one).

        `tmux list-sessions` exits non-zero when no server is running, so it
        answers the same question _herdr_ping() does for herdr.  Deliberately
        not available(), which would report "up" for a mere binary in PATH.
        """
        if shutil.which("tmux") is None:
            return False
        try:
            r = subprocess.run(
                ["tmux", "list-sessions"], capture_output=True, timeout=5
            )
            return r.returncode == 0
        except Exception:
            return False

    def spawn(self, name: str, cmd: str, cwd: Optional[str] = None) -> bool:
        """Create a tmux window named `name` and run `cmd`.

        Mirrors start.sh L468-481:
          - has-session → new-session (if session missing) → new-window
          - send-keys <cmd> + Enter

        Returns False (without error) when a window of this name already holds
        a live process.  When the window exists but holds nothing but an idle
        shell — the husk every ordinary crash leaves behind, since the daemon
        is the pane shell's child — the command is typed into that window and
        True is returned, which is what HerdrBackend.spawn already did.  The
        two backends answering differently here is how "the peer is dead but
        its tab is still listed" became un-actionable on tmux (t006 QA
        FAIL-1).
        """
        self._guard("spawn", name)
        self.last_spawn_refusal = None
        session = _session()
        window = _pane_name(name)
        try:
            # Check / create session
            has = subprocess.run(
                ["tmux", "has-session", "-t", session],
                capture_output=True, timeout=5,
            )
            if has.returncode != 0:
                # `-P -F` so the id comes from the creation itself.  Resolving
                # it afterwards by name is what let another checkout's window
                # be recorded as ours (Codex 6巡目 P1-4).
                if not self._pre_launch_ok(name):
                    return False
                r = subprocess.run(
                    ["tmux", "new-session", "-d", "-s", session, "-n", window,
                     "-P", "-F", "#{window_id}"],
                    capture_output=True, text=True, timeout=5,
                )
                if r.returncode != 0:
                    self._warn(f"new-session failed for {session!r}: {r.stderr}")
                    return False
                window_id = r.stdout.strip()
            else:
                # Session exists — check if window already exists
                existing = subprocess.run(
                    ["tmux", "list-windows", "-t", session, "-F", "#{window_name}"],
                    capture_output=True, text=True, timeout=5,
                )
                if existing.returncode == 0 and window in existing.stdout.splitlines():
                    # One inspection, and everything below uses *its* answer.
                    # Asking again by name would re-open the very window this
                    # is deciding about to replacement in between.
                    inspected_id, pane_pid, _ = self._inspect_pane_full(name)
                    occupant = self._pane_process_state(name, pane_pid)
                    if occupant != PANE_IDLE:
                        # live one (or unreadable) → no-op, per spec.  Which of
                        # the two is what the caller gets to say about it.
                        self.last_spawn_refusal = (
                            SPAWN_OCCUPIED if occupant == PANE_LIVE
                            else SPAWN_UNREADABLE)
                        return False
                    if not inspected_id:
                        self._warn(
                            f"spawn {name!r}: the window under that name could "
                            f"not be identified, so nothing was relaunched "
                            f"into it.")
                        return False
                    # Husk: the shell outlived whatever it was running.
                    # Relaunching in place keeps the window (and its position)
                    # and is what lets a peer — or ./crewvia — actually revive
                    # a daemon that merely crashed.
                    self._warn(
                        f"spawn {name!r}: window {inspected_id} holds only an "
                        "idle shell (crashed?) — relaunching in place"
                    )
                    if not self._pre_launch_ok(name):
                        return False
                    if not self._send_to_target(inspected_id, cmd, what=name):
                        return False
                    # Before the wait, not after: the window is ours from the
                    # moment we relaunch into it, and a daemon that takes a
                    # while to come up must not be a daemon we cannot later
                    # restart.
                    self._record_spawn(name, inspected_id)
                    return _wait_until_launched(
                        lambda: self._pane_process_state(name, pane_pid),
                        warn=self._warn, name=name)
                if not self._pre_launch_ok(name):
                    return False
                r = subprocess.run(
                    ["tmux", "new-window", "-t", session, "-n", window,
                     "-P", "-F", "#{window_id}"],
                    capture_output=True, text=True, timeout=5,
                )
                if r.returncode != 0:
                    self._warn(f"new-window failed for {name!r}: {r.stderr}")
                    return False
                window_id = r.stdout.strip()

            if not window_id.startswith("@"):
                # Falling back to the name here would put back exactly the
                # hole this closed, so there is no fallback: the window exists
                # but this checkout cannot prove which one it is, and nothing
                # is typed into a window we cannot name.
                self._warn(
                    f"spawn {name!r}: tmux did not report the id of the window "
                    f"it created ({window_id!r}), so nothing was launched into "
                    f"it and no spawn record was written.")
                return False

            subprocess.run(
                ["tmux", "send-keys", "-t", window_id, cmd],
                capture_output=True, timeout=5,
            )
            subprocess.run(
                ["tmux", "send-keys", "-t", window_id, "Enter"],
                capture_output=True, timeout=5,
            )
            self._record_spawn(name, window_id)
            return True
        except Exception as e:
            self._warn(f"spawn {name!r} failed: {e}")
            return False

    def send(self, name: str, text: str) -> bool:
        """Send `text` + Enter to the named window.

        Uses 2-step send-keys with 0.1 s sleep between text and Enter to work
        around Claude TUI's bracketed paste handling (same as dispatcher.sh).

        Clears the input line (``C-u``) immediately before typing (t007,
        PR#189 レビュー指摘 F3): a caller that retries after `verify_sent()`
        reports the previous attempt as not-landed would otherwise type on
        top of the still-present text, concatenating messages
        ("ミッション開始…ミッション開始…"). Clearing first is a no-op when the
        line is already empty, so this is safe on a first attempt too.
        """
        self._guard("send", name)
        return self._send_to_target(self._target(name), text, what=name)

    def _send_to_target(self, target: str, text: str, *, what: str) -> bool:
        """The send itself, against whatever `target` names.

        Split out so `spawn()`'s husk path can type into the `@window_id` it
        just inspected instead of going back to the name.  `send()` keeps
        using the name, which is right for it: a caller that says "send to
        dispatcher" means whatever is called that now.  `spawn()` means the
        window it just looked at, and those are different questions whenever
        another checkout is moving names around.
        """
        try:
            ok = True
            for step, argv in enumerate((["C-u"], [text], ["Enter"])):
                r = subprocess.run(
                    ["tmux", "send-keys", "-t", target, *argv],
                    capture_output=True, timeout=5,
                )
                if r.returncode != 0:
                    ok = False        # 終了コードを見る: 失敗したのに True を返すと、呼び出し側が配達済みと誤認する
                if step == 1:
                    time.sleep(0.1)
            if not ok:
                self._warn(f"send to {what!r} failed: tmux send-keys returned non-zero")
            return ok
        except Exception as e:
            self._warn(f"send to {what!r} failed: {e}")
            return False

    def keys(self, name: str, keys: List[str]) -> bool:
        """Press named keys in the named window — one `send-keys` call.

        One call, not one per key: the keys arrive as a sequence, and a failure
        part-way cannot leave a dialog half-navigated by this verb's own doing.
        """
        self._guard("keys", name)
        translated, unknown = translate_keys(keys, self.BACKEND_NAME)
        if unknown:
            self._warn(f"keys {name!r}: refusing unknown key name(s) {unknown!r}")
            return False
        try:
            r = subprocess.run(
                ["tmux", "send-keys", "-t", self._target(name), *translated],
                capture_output=True, text=True, timeout=5,
            )
            if r.returncode != 0:
                self._warn(f"keys {name!r} failed: {r.stderr.strip()}")
                return False
            return True
        except Exception as e:
            self._warn(f"keys {name!r} failed: {e}")
            return False

    def capture(self, name: str) -> str:
        """Return the current pane contents via capture-pane -p."""
        self._guard("capture", name)
        target = self._target(name)
        try:
            r = subprocess.run(
                ["tmux", "capture-pane", "-t", target, "-p"],
                capture_output=True, text=True, timeout=5,
            )
            if r.returncode != 0:
                self._warn(f"capture-pane failed for {name!r}: {r.stderr}")
                return ""
            return r.stdout
        except Exception as e:
            self._warn(f"capture {name!r} failed: {e}")
            return ""

    def list(self, suffix: Optional[str] = None) -> List[str]:
        """Return names of live windows, optionally filtered by suffix."""
        session = _session()
        try:
            r = subprocess.run(
                ["tmux", "list-windows", "-t", session, "-F", "#{window_name}"],
                capture_output=True, text=True, timeout=5,
            )
            if r.returncode != 0:
                return []
            prefix = _pane_prefix()
            names = [_caller_name(line.strip())
                     for line in r.stdout.splitlines()
                     if line.strip() and line.strip().startswith(prefix)]
            if suffix:
                names = [n for n in names if n.endswith(suffix)]
            return names
        except Exception as e:
            self._warn(f"list failed: {e}")
            return []

    def kill(self, name: str, *, allow_foreign: bool = False) -> bool:
        """Kill the named window.

        `allow_foreign=True` is the operator's way past the identity backstop
        (`restart --force`).  Without an exit, "cannot judge" turns into
        "nothing ever works again" (memory: fail-closed-discard-vs-hold).
        """
        self._guard("kill", name)
        target = self._target(name)
        # The record as it was when this kill was decided; the drop after the
        # destruction is conditional on it (see `_forget_record()`).
        judged = read_pane_record(name)
        if allow_foreign:
            self._warn_forced_bypass(name)
        if not allow_foreign and name in DAEMON_PANE_NAMES:
            window_id, pane_pid, server = self._inspect_pane_full(name)
            if self._refuses_foreign_daemon(name, window_id, pane_pid, server):
                return False
            if window_id is None:
                # Unreachable while the allowlist holds (no pid means UNKNOWN
                # means refused), and kept anyway: the invariant that matters
                # is that nothing is destroyed except through the identity the
                # inspection returned.
                self._warn(
                    f"kill {name!r}: refused — the window that was inspected "
                    f"could not be identified. Nothing was killed.")
                return False
            if not server:
                # The id is only meaningful inside one server's lifetime, so
                # without a generation there is nothing to bind the kill to and
                # no way to tell "the window we judged" from "whatever holds
                # that id now".  Reachable only through the migration
                # allowance for a legacy record, or through a tmux too old to
                # expand `#{pid}`; `--force` is the exit either way, so this is
                # not a pane that can never be ended.
                self._warn(
                    f"kill {name!r}: refused — tmux would not say which server "
                    f"the inspected window is on, so the kill cannot be bound "
                    f"to it, and an unbound kill would land on whatever holds "
                    f"{window_id} on whichever server answers next. Nothing "
                    f"was killed. Use `lib_daemon_watch.py restart {name} "
                    f"--force` when you mean to take the pane over.")
                return False
            # The window *id*, not the name: window names are mutable, and the
            # /proc walk between the two takes real time.  If the inspected
            # window is gone and another checkout has recreated one under the
            # same name, `@id` no longer resolves and the kill fails — which
            # is the answer we want, rather than closing a stranger.
            if not self._destroy_window_on(name, window_id, server):
                return False
            # The pane this checkout made is gone, so the note saying it made
            # one has to go too.  Left behind, it would still be there the next
            # time a window appears under this name — and that window is as
            # likely to be another checkout's as ours.
            self._forget_record(name, judged)
            return True
        try:
            r = subprocess.run(
                ["tmux", "kill-window", "-t", target],
                capture_output=True, timeout=5,
            )
            if r.returncode != 0:
                return False
            self._forget_record(name, judged)
            return True
        except Exception as e:
            self._warn(f"kill {name!r} failed: {e}")
            return False

    def _destroy_window_on(self, name: str, window_id: str, server) -> bool:
        """Kill `window_id`, and only on the server `server` names.

        The comparison and the kill are one tmux invocation, so one client
        connection, so one server process: whichever server evaluates
        `#{pid}` is the one that goes on to run `kill-window`.  A server that
        was replaced between the inspection and here fails the comparison and
        the kill is never executed — see the note above this class for why a
        second check on this side would not do.

        `-S` pins the endpoint as well, so the invocation cannot be answered by
        a server on a different socket that happens to share the generation.

        The id and the generation go inside strings tmux parses as commands, so
        both are required to be the shapes tmux actually produces (`@12`, a
        server pid).  Anything else is a refusal rather than something spliced
        into a command line: a stray `}` would merely make the comparison fail,
        but a crafted one could make it hold.
        """
        try:
            endpoint, generation = str(server[0] or ""), str(server[1] or "")
        except (TypeError, IndexError, KeyError):
            endpoint, generation = "", ""
        if not endpoint or not re.fullmatch(r"\d+", generation):
            self._warn(
                f"kill {name!r}: refused — the inspected server was reported "
                f"as {server!r}, which is not an (endpoint, generation) the "
                f"kill can be bound to. Nothing was killed.")
            return False
        if not re.fullmatch(r"@\d+", str(window_id)):
            self._warn(
                f"kill {name!r}: refused — {window_id!r} is not a tmux window "
                f"id, so it cannot be named in a bound kill. Nothing was "
                f"killed.")
            return False
        try:
            r = subprocess.run(
                ["tmux", "-S", endpoint, "if-shell", "-F",
                 "#{==:#{pid}," + generation + "}",
                 f"kill-window -t {window_id}",
                 f"display-message -p -- {_KILL_REFUSED_MARK}"],
                capture_output=True, text=True, timeout=5,
            )
        except Exception as e:
            self._warn(f"kill {name!r} failed: {e}")
            return False
        if r.returncode != 0:
            self._warn(
                f"kill {name!r}: tmux refused the bound kill of {window_id} "
                f"on {endpoint} (generation {generation}): "
                f"{(r.stderr or '').strip()}")
            return False
        if _KILL_REFUSED_MARK in (r.stdout or ""):
            self._warn(
                f"kill {name!r}: refused — the tmux server at {endpoint} is no "
                f"longer generation {generation}, the one whose {window_id} "
                f"was inspected. It has restarted since, so that id now names "
                f"a window nobody has looked into. Nothing was killed; respawn "
                f"the pane so its record names this server.")
            return False
        return True

    def _record_spawn(self, name: str, window_id: str) -> None:
        """Write down which window this checkout just created.

        `window_id` is passed in rather than looked up, and that is the whole
        point.  It used to be re-resolved *by name* after the window had been
        created and the command sent — and in that interval another checkout
        can create or rename a window of the same name, so what came back was
        as likely to be theirs as ours.  Recording it forged exactly the
        provenance this guard rests on, and a forged record authorises
        destroying somebody else's window later (Codex 6巡目 P1-4).

        The id therefore comes from the command that *created* the window
        (`new-window -P -F '#{window_id}'`), or, on the husk path, from the
        inspection that decided the window was reusable.  Both are answers
        about the window we acted on; a name is not.
        """
        server = self.server_identity()
        if not server:
            self._warn(
                f"spawn {name!r}: tmux would not say which server this is, so "
                f"this spawn goes unrecorded — see the warning below.")
        write_pane_record(name, self.BACKEND_NAME, window_id, server=server)

    def record_existence(self, name: str, record: dict,
                         timeout: Optional[float] = None) -> str:
        """Does the window id the record names exist on *the server it names*?

        One `list-windows -a` answers both halves: each line carries the
        server's pid next to the window id, so "this id is absent" is only
        ever concluded from a listing produced by the generation that issued
        the id.  A different generation (or a listing that could not be read)
        is `PANE_UNOBSERVED` — the recorded id means nothing there.
        """
        recorded = record.get("server")
        generation = str((recorded or {}).get("generation") or "") \
            if isinstance(recorded, dict) else ""
        handle = str(record.get("handle") or record.get("tab_id") or "")
        if not re.fullmatch(r"@\d+", handle) or not generation:
            return PANE_UNOBSERVED
        try:
            r = subprocess.run(
                ["tmux", "list-windows", "-a", "-F", "#{pid} #{window_id}"],
                capture_output=True, text=True,
                timeout=5 if timeout is None else timeout,
            )
        except subprocess.TimeoutExpired:
            return PANE_UNANSWERED       # a tmux that hangs: the sweep stops
        except Exception:
            return PANE_UNOBSERVED
        if r.returncode != 0:
            return PANE_UNOBSERVED
        seen = set()
        for line in r.stdout.splitlines():
            parts = line.split()
            if len(parts) != 2 or "#{" in line:
                return PANE_UNOBSERVED
            if parts[0] != generation:
                return PANE_UNOBSERVED
            seen.add(parts[1])
        if not seen:
            return PANE_UNOBSERVED
        return PANE_EXISTS if handle in seen else PANE_GONE

    def _inspect_pane(self, name: str):
        """`(window_id, pane_pid)` in one `display-message` — see _Backend."""
        handle, pane_pid, _ = self._inspect_pane_full(name)
        return handle, pane_pid

    def _inspect_pane_full(self, name: str):
        """`(window_id, pane_pid, server)` from **one** `display-message`.

        All four values come out of the same query, so the window, the pid
        and the server they belong to cannot drift apart between reads.
        `#{pid}` is the tmux *server*'s pid — a fresh one per server lifetime,
        which is exactly the generation a `@window_id` is unique within —
        and `#{socket_path}` separates two servers running at once.
        """
        self._guard("pid", name)
        target = self._target(name)
        try:
            r = subprocess.run(
                ["tmux", "display-message", "-p", "-t", target,
                 "#{window_id} #{pane_pid} #{pid} #{socket_path}"],
                capture_output=True, text=True, timeout=5,
            )
            if r.returncode != 0:
                self._warn(f"display-message failed for {name!r}: {r.stderr}")
                return None, None, None
            parts = r.stdout.strip().split()
            if len(parts) < 2 or not parts[0].startswith("@"):
                return None, None, None
            try:
                pane_pid = int(parts[1])
            except ValueError:
                return None, None, None
            # A tmux too old to know these formats prints them back verbatim
            # rather than failing, so an unexpanded token is "no answer".
            server = None
            if len(parts) >= 4 and "#{" not in parts[2] + parts[3]:
                server = (parts[3], parts[2])
            return parts[0], pane_pid, server
        except Exception as e:
            self._warn(f"pid {name!r} failed: {e}")
            return None, None, None

    def server_identity(self):
        """`(socket_path, server_pid)` straight from the running server."""
        try:
            r = subprocess.run(
                ["tmux", "display-message", "-p", "#{socket_path} #{pid}"],
                capture_output=True, text=True, timeout=5,
            )
            if r.returncode != 0:
                return None
            parts = r.stdout.strip().split()
            if len(parts) != 2 or "#{" in parts[0] + parts[1]:
                return None
            return parts[0], parts[1]
        except Exception:
            return None

    def pid(self, name: str) -> Optional[int]:
        """Return the shell PID of the pane (display-message #{pane_pid})."""
        return self._inspect_pane(name)[1]

    def attach(self, name: str) -> bool:
        """Attach to the session (called when already inside tmux).

        If $TMUX is set (already inside tmux), use switch-client to bring the
        session into view.  When $TMUX is not set, the caller should have used
        attach_cmd() + exec instead — this path returns False.

        Returns True on success, False on error.
        """
        session = _session()
        try:
            if os.environ.get("TMUX"):
                r = subprocess.run(
                    ["tmux", "switch-client", "-t", session],
                    capture_output=True, timeout=5,
                )
                return r.returncode == 0
            # Not inside tmux — attach_cmd() + exec should have been used.
            return False
        except Exception as e:
            self._warn(f"attach {name!r} failed: {e}")
            return False

    def attach_cmd(self, name: str) -> Optional[List[str]]:
        """Return the argv to exec in order to attach from outside the session.

        - Inside tmux ($TMUX set): return None → caller uses attach() (switch-client).
        - Outside tmux: return ['tmux', 'attach-session', '-t', '<session>:<name>']
          so the bash caller can exec it, giving the TTY to tmux.
        """
        if os.environ.get("TMUX"):
            return None
        return ["tmux", "attach-session", "-t", self._target(name)]

    def state(self, name: str) -> str:
        """Return agent state — always 'unknown' for tmux (state not available)."""
        return "unknown"


# ---------------------------------------------------------------------------
# HerdrBackend (Phase 2)
# ---------------------------------------------------------------------------

# Cache directory relative to repo root (script's parent's parent).
_HERDR_CACHE_DIR_NAME = Path("registry") / "mux"

# Verified herdr version.
_HERDR_VERIFIED_VERSION = "0.9.0"


def _idle_shell_entry_state(proc) -> str:
    """`PANE_IDLE` / `PANE_LIVE` / `PANE_UNKNOWN` for one process-info entry.

    Verified against herdr 0.9.0 `pane process-info`:
      idle prompt      → {"name": "bash", "argv": ["/bin/bash"]}
      running a script → {"name": "bash", "argv": ["bash", "…/dispatcher.sh"]}

    So the name must be a shell *and* it must have been invoked with no
    arguments.  Matching on the name alone would read a live `bash
    scripts/dispatcher.sh` pane as idle and start a second dispatcher on top
    of it.

    Three-valued rather than boolean, for the same reason `_pane_shell_state()`
    is: an entry we cannot classify (`{}`, a name with no argv) is not evidence
    of anything, and the two callers need it to fall in opposite directions.
    The boolean version collapsed it into "not idle", which the pane-level
    `all(...)` then turned into **PANE_LIVE** — so `_wait_until_launched()` read
    an unreadable entry as a successful launch and reported a daemon back from
    the dead (Codex 3 巡目 P2-4).
    """
    if not isinstance(proc, dict):
        return PANE_UNKNOWN
    name = proc.get("name")
    if not isinstance(name, str) or not name:
        return PANE_UNKNOWN
    if name.lstrip("-") not in _SHELL_PROCESS_NAMES:
        return PANE_LIVE          # rooted at something that is not a shell
    argv = proc.get("argv")
    if not isinstance(argv, list) or not argv:
        return PANE_UNKNOWN       # argv unavailable → cannot prove either way
    return PANE_IDLE if len(argv) == 1 else PANE_LIVE


def _is_idle_shell_process(proc: dict) -> bool:
    """True only when `proc` is *demonstrably* a shell at its prompt."""
    return _idle_shell_entry_state(proc) == PANE_IDLE


# Herdr CLI subcommand table — single place to update on CLI rename.
# Format: {key: (subcommand_parts...)} where subcommand_parts is joined with
# actual arguments at call time.
_HERDR_CLI = {
    "version":            ["herdr", "--version"],
    "server_start":       ["herdr", "server"],
    "workspace_list":     ["herdr", "workspace", "list"],
    "workspace_create":   ["herdr", "workspace", "create"],
    "tab_create":         ["herdr", "tab", "create"],
    "tab_list":           ["herdr", "tab", "list"],
    "tab_close":          ["herdr", "tab", "close"],
    "tab_focus":          ["herdr", "tab", "focus"],
    "pane_list":          ["herdr", "pane", "list"],
    "pane_get":           ["herdr", "pane", "get"],
    "pane_rename":        ["herdr", "pane", "rename"],
    "pane_run":           ["herdr", "pane", "run"],
    "pane_read":          ["herdr", "pane", "read", "--source", "visible"],
    "pane_send_keys":     ["herdr", "pane", "send-keys"],
    "pane_process_info":  ["herdr", "pane", "process-info", "--pane"],
}

# CREWVIA_HERDR_SOCK is a test-only override (see tests/lib-mux.bats).  `or` —
# not a .get() default — so that an exported-but-empty value falls back instead
# of resolving to Path("") == ".", which would make every ping fail.
_HERDR_SOCK_PATH = Path(
    os.environ.get("CREWVIA_HERDR_SOCK")
    or str(Path.home() / ".config" / "herdr" / "herdr.sock")
)

# Env vars that must never be baked into the herdr server process.
# herdr server keeps its startup env for its whole lifetime and hands it to
# every pane it spawns, so a session-scoped variable picked up here leaks
# into every future Director / Worker (see knowledge: herdr server stale env
# inheritance).  ./crewvia may now start the server itself, possibly from
# inside an agent pane, so the env is scrubbed at spawn time.
_HERDR_SERVER_ENV_DENY_PREFIXES = (
    "CLAUDE_",      # CLAUDE_CODE_*, CLAUDE_EFFORT, CLAUDE_PID, ...
    "CODEX_",
    "CREWVIA_",
    "TASK_",        # TASK_ID / TASK_TITLE (not TASKVIA_URL)
)
_HERDR_SERVER_ENV_DENY_EXACT = frozenset({
    # Secrets.  ./crewvia exports TASKVIA_TOKEN before it may start the server,
    # and start.sh re-exports all of these per pane in LAUNCH_CMD, so nothing
    # needs them in the server env — where they would sit in
    # /proc/<pid>/environ and reach every pane the server ever spawns.
    "TASKVIA_TOKEN",
    "NTFY_USER",
    "NTFY_PASS",
    "CLAUDECODE",
    "AI_AGENT",
    "AGENT_NAME",
    "ROLE",
    "SKILLS",
    "TARGET_DIR",
    "TMUX",
    "TMUX_PANE",
    "HERDR_ENV",
})


def _herdr_run(cmd_key: str, extra_args: List[str], timeout: int = 10) -> Optional[dict]:
    """Run a herdr CLI command and return parsed JSON result.

    On exit 2 (usage error), logs 'herdr CLI の引数が変わった可能性' and returns None.
    On other non-zero exit, returns None.
    Parses both stdout JSON and stderr JSON (herdr may put errors in stderr).
    Never raises.
    """
    cmd = _HERDR_CLI[cmd_key] + extra_args
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except Exception as e:
        print(f"[mux:herdr] WARNING: {cmd_key} subprocess failed: {e}", file=sys.stderr)
        return None

    if r.returncode == 2:
        print(
            f"[mux:herdr] WARNING: herdr CLI の引数が変わった可能性 (exit 2): {' '.join(cmd)}",
            file=sys.stderr,
        )
        return None

    # Parse stdout as JSON first.
    if r.stdout.strip():
        try:
            return json.loads(r.stdout)
        except json.JSONDecodeError:
            pass

    # Fall back to stderr JSON (herdr error responses).
    if r.stderr.strip():
        try:
            return json.loads(r.stderr)
        except json.JSONDecodeError:
            pass

    if r.returncode != 0:
        return None

    return {}


def _herdr_run_raw(cmd_key: str, extra_args: List[str], timeout: int = 10) -> Optional[str]:
    """Run a herdr CLI command and return raw stdout as a string.

    Use for commands whose stdout is plain text, not JSON (e.g. ``pane read``).
    ``herdr pane read <pane> --source visible`` outputs the pane content directly
    to stdout as plain text; trying to JSON-parse it would always fail.

    Returns the raw stdout string on success (exit 0), or None on error.
    Never raises.
    """
    cmd = _HERDR_CLI[cmd_key] + extra_args
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except Exception as e:
        print(f"[mux:herdr] WARNING: {cmd_key} subprocess failed: {e}", file=sys.stderr)
        return None

    if r.returncode == 2:
        print(
            f"[mux:herdr] WARNING: herdr CLI の引数が変わった可能性 (exit 2): {' '.join(cmd)}",
            file=sys.stderr,
        )
        return None

    if r.returncode != 0:
        return None

    return r.stdout



# t007 (PR#189 レビュー指摘 F1, Seo 実測): verify_sent() が使う既定の 5 行では、
# 実ペイン (入力欄の下に下罫線/status/auto-mode の 3 行が常にあり、かつ
# kickoff 本文が日本語主体で表示幅 358 桁あるため狭い端末幅では折り返す) で
# ❯ 行が末尾 5 行の窓から押し出されてしまう (worker kickoff は端末幅 182 桁
# 以下、TARGET_DIR worker は 111 桁以下で壊れ始めることを実測)。send() の
# Enter insurance (既存の default 5) はそのままにし、verify_sent() 側だけ
# より広い窓 (_VERIFY_SENT_TAIL_LINES) を渡せるよう tail_lines を引数化する。
_DEFAULT_TAIL_LINES = 5
_VERIFY_SENT_TAIL_LINES = 30


def _text_in_input_line(screen: str, text: str, tail_lines: int = _DEFAULT_TAIL_LINES) -> bool:
    """Check if ``text`` appears in the active input line of the pane.

    Examines only the **last ``tail_lines`` lines** of the screen to avoid
    matching text that already appears in the scrollback (i.e. a previously
    executed command whose output is still visible).

    Detection order (TUI-first, falls back to plain bash):

    1. **Claude TUI mode**: scan the last ``tail_lines`` lines for any line
       that starts with ``❯``.  If found, return ``True`` only if the first
       30 characters of ``text`` appear in one of those lines.  (Claude TUI
       renders a status/hint line *below* the ``❯`` prompt, so the
       absolute-last line is unreliable.)

    2. **Plain bash / other**: if no ``❯`` line is found, check the last
       non-empty line.  Return ``True`` if the first 30 characters of
       ``text`` appear in it.

    **Why ``tail_lines`` is configurable (t007, F1)**: ``send()``'s own Enter
    insurance only needs to look a few lines back (the pane was just written
    to, so the ``❯`` line is near the bottom) and keeps the original default
    of 5 to preserve existing behavior. ``verify_sent()``, however, is called
    well after send() and against a pane that may show a TUI footer (status /
    auto-mode lines) below the input line plus multiple wrapped lines of a
    long kickoff message above it — both of which can push the ``❯`` line
    past a 5-line window on narrower terminals. Callers that need to see
    further back (currently only ``verify_sent()``) pass a larger value.

    **Why 30 characters instead of the full text**: notification messages
    sent to the director (e.g. "要求スキル ['review'] の Worker を起動して…")
    often exceed terminal column width and wrap across multiple display lines.
    Matching the entire string against a single line always fails for wrapped
    text, causing the Enter insurance to miss the case where Enter was dropped.
    Using a 30-character prefix is long enough to distinguish from unrelated
    scrollback entries while being short enough to fit on any prompt line.

    Returns ``False`` when ``text`` or ``screen`` is empty, or when the text
    prefix is not found in the detected input line(s).  This prevents the
    scrollback false-positive where an already-executed ``text`` command
    appears in the history and would cause ``text in screen`` to be always
    ``True``.
    """
    if not screen or not text:
        return False
    # Use only the first 30 chars so long text that wraps across columns still
    # matches the prompt line that carries the beginning of the input.
    prefix = text[:30]
    # Examine only the tail to avoid scrollback matches.
    tail = screen.splitlines()[-tail_lines:]
    # Claude TUI: prompt lines start with ❯.
    prompt_lines = [line for line in tail if line.startswith("❯")]
    if prompt_lines:
        return any(prefix in line for line in prompt_lines)
    # Plain bash / other: check last non-empty line.
    non_empty = [line for line in tail if line.strip()]
    if non_empty:
        return prefix in non_empty[-1]
    return False


def _herdr_server_env() -> dict:
    """Return a copy of os.environ with session-scoped variables removed.

    See _HERDR_SERVER_ENV_DENY_* for why.  A denylist (not a whitelist) is used
    so that things the panes legitimately need — SSH_AUTH_SOCK, XDG_*, WSL and
    proxy vars — survive.
    """
    return {
        k: v
        for k, v in os.environ.items()
        if k not in _HERDR_SERVER_ENV_DENY_EXACT
        and not k.startswith(_HERDR_SERVER_ENV_DENY_PREFIXES)
    }


def _herdr_start_server() -> None:
    """Start `herdr server` detached, without waiting for it.

    `herdr server` only self-daemonizes when its stdout/stderr are a TTY.  With
    a pipe or a file it holds the fd open and never returns, so running it via
    ``subprocess.run(capture_output=True, timeout=N)`` blocks for the full
    timeout and then *kills the server it just started* — auto-start could
    never succeed.  Spawn it in its own session with the streams on /dev/null
    and return immediately; herdr keeps its own log at
    ~/.config/herdr/herdr-server.log.  Never raises.
    """
    try:
        subprocess.Popen(
            _HERDR_CLI["server_start"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            env=_herdr_server_env(),
        )
    except Exception:
        pass


def _herdr_ping() -> bool:
    """Send a NDJSON ping to herdr socket and return True on pong."""
    sock_path = str(_HERDR_SOCK_PATH)
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(3)
            s.connect(sock_path)
            s.sendall(b'{"id":"1","method":"ping","params":{}}\n')
            data = b""
            while True:
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
                if b"\n" in data:
                    break
        response = json.loads(data.decode().strip())
        return response.get("result", {}).get("type") == "pong"
    except Exception:
        return False


def _herdr_connect_identified():
    """`(sock, endpoint, generation)` — an open connection and who answers *it*.

    The socket comes back **still open**, and that is the point.  The identity
    is a fact about this connection's peer, attested by the kernel over
    `SO_PEERCRED`; a caller that closes it and reconnects — which is what
    running the CLI amounts to — is talking to whatever is listening now, not
    to the process it verified.  `_herdr_close_tab_bound()` therefore sends its
    request on this very socket.

    None when no identified peer could be reached; the socket is closed in that
    case.
    """
    sock_path = str(_HERDR_SOCK_PATH)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(3)
        s.connect(sock_path)
        cred = s.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED,
                            struct.calcsize("3i"))
        pid, _uid, _gid = struct.unpack("3i", cred)
    except Exception:
        s.close()
        return None
    if pid <= 0:
        s.close()
        return None
    status, fields = _proc_stat_fields(pid)
    if status != _PROC_OK or len(fields) < 20:
        s.close()
        return None
    return s, sock_path, f"{pid}:{fields[19]}"


def _herdr_server_identity():
    """`(socket_path, "<pid>:<starttime>")` for the herdr server, or None.

    The generation is taken from the server process itself, over
    `SO_PEERCRED` on the connection we are about to use: the kernel names the
    process on the other end, so a restarted server — which restores tabs with
    fresh ids while every record still holds the old ones — is a different
    generation whatever the socket file did.  `starttime` is in there because
    a pid on its own can come round again.
    """
    identified = _herdr_connect_identified()
    if identified is None:
        return None
    sock, endpoint, generation = identified
    sock.close()
    return endpoint, generation


def _herdr_close_tab_bound(tab_id: str, server) -> bool:
    """Close `tab_id`, and only on the server `server` names.

    `herdr tab close` opens a connection of its own, so the verification and
    the destruction would be two connections and could be answered by two
    different servers — the tmux hole in herdr's clothing.  Here the peer of
    one connection is named by the kernel, checked against the generation the
    inspection produced, and the `tab.close` request goes out on **that**
    connection: a server that has been replaced since is a different peer and
    nothing is sent at all.

    Deliberately the socket API rather than the CLI *only* on the guarded path.
    If herdr ever changes the request, the blast radius is the daemon panes and
    `--force` still closes them through the CLI, instead of every verb at once.
    """
    try:
        endpoint, generation = str(server[0] or ""), str(server[1] or "")
    except (TypeError, IndexError, KeyError):
        endpoint, generation = "", ""
    if not endpoint or not generation:
        print(f"[mux:herdr] WARNING: refusing to close {tab_id!r}: the "
              f"inspected server was reported as {server!r}, which is not an "
              f"(endpoint, generation) the close can be bound to.",
              file=sys.stderr)
        return False
    identified = _herdr_connect_identified()
    if identified is None:
        print(f"[mux:herdr] WARNING: refusing to close {tab_id!r}: no herdr "
              f"server on the other end of {endpoint} would identify itself, "
              f"so the close cannot be bound to the one that was inspected.",
              file=sys.stderr)
        return False
    sock, live_endpoint, live_generation = identified
    try:
        if live_endpoint != endpoint or live_generation != generation:
            print(f"[mux:herdr] WARNING: refusing to close {tab_id!r}: the "
                  f"inspected server was {endpoint} (generation {generation}) "
                  f"and this connection is answered by {live_endpoint} "
                  f"(generation {live_generation}) — the server has restarted "
                  f"since, so that tab id now names a tab nobody has looked "
                  f"into. Nothing was closed; respawn the pane so its record "
                  f"names this server.", file=sys.stderr)
            return False
        request = json.dumps({
            "id": f"crewvia:tab.close:{tab_id}",
            "method": "tab.close",
            "params": {"tab_id": tab_id},
        }).encode() + b"\n"
        try:
            # The connect timeout is 3s, which is right for "is anybody there";
            # closing a tab tears down a claude process and its children, and
            # `_herdr_run("tab_close", ...)` allowed 10s for that.  Leaving the
            # connect timeout in place here would turn a slow-but-fine close
            # into a refusal, i.e. a daemon pane that cannot be replaced while
            # the machine is busy.
            sock.settimeout(10)
            sock.sendall(request)
            data = b""
            while b"\n" not in data:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                data += chunk
            response = json.loads(data.split(b"\n")[0].decode())
        except Exception as exc:
            print(f"[mux:herdr] WARNING: tab.close {tab_id!r} on the "
                  f"inspected server failed: {exc}", file=sys.stderr)
            return False
        if not isinstance(response, dict) or "result" not in response:
            print(f"[mux:herdr] WARNING: tab.close {tab_id!r} was refused by "
                  f"the herdr server: {response!r}", file=sys.stderr)
            return False
        return True
    finally:
        sock.close()


def _herdr_pane_get_bound(pane_id: str, server,
                          timeout: Optional[float] = None) -> Optional[dict]:
    """`pane get <pane_id>`, answered by the server `server` names — or None.

    The sweep used to ask `server_identity()` once, close that connection, and
    then let `herdr pane get` open one of its own per record.  Those are
    different servers if herdr restarts in between, and a *replacement* server
    answers `pane_not_found` for every id of the old one — which read as "the
    pane is gone" and ended records the contract says to keep (Kai 2巡目 P2-2).
    Verifying first and asking second is the same hole the destruction path
    closed (`_herdr_close_tab_bound`): a check that travels in a different
    call from the thing it justifies can be answered by a different server.

    So the peer is named by the kernel (`SO_PEERCRED`) on the connection that
    carries the request, compared with the (endpoint, generation) the *record*
    was written against, and the `pane.get` goes out on **that** connection.
    A server that has been replaced is a different peer and nothing is asked:
    the answer is None, which every caller reads as "could not observe".

    None also for: no server answering, a server that will not identify
    itself, a request that fails or an answer that is not a JSON object.  An
    `{"error": ...}` body is returned as-is — deciding what it means is
    `HerdrBackend._pane_existence()`'s job, in one place.

    `timeout` (default 5 s) is the most the answer may take.  A server that
    took the request and then said nothing — the connection was verified, the
    peer is right, it just does not reply — is reported as the synthetic
    `{"error": {"code": "no_answer"}}`, which `_pane_existence()` reads as
    `PANE_UNANSWERED`: not an absence, and a reason for the sweep to stop
    rather than wait the same time for every other record.
    """
    try:
        endpoint, generation = str(server[0] or ""), str(server[1] or "")
    except (TypeError, IndexError, KeyError):
        return None
    if not pane_id or not endpoint or not generation:
        return None
    identified = _herdr_connect_identified()
    if identified is None:
        return None
    sock, live_endpoint, live_generation = identified
    try:
        if live_endpoint != endpoint or live_generation != generation:
            print(f"[mux:herdr] WARNING: not asking whether pane {pane_id!r} "
                  f"exists: the record names {endpoint} (generation "
                  f"{generation}) and this connection is answered by "
                  f"{live_endpoint} (generation {live_generation}) — the "
                  f"server has restarted since, so its answer would be about "
                  f"a different server's ids and cannot end this record.",
                  file=sys.stderr)
            return None
        request = json.dumps({
            "id": f"crewvia:pane.get:{pane_id}",
            "method": "pane.get",
            "params": {"pane_id": pane_id},
        }).encode() + b"\n"
        try:
            sock.settimeout(5 if timeout is None else max(timeout, 0.001))
            sock.sendall(request)
            data = b""
            while b"\n" not in data:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                data += chunk
            response = json.loads(data.split(b"\n")[0].decode())
        except socket.timeout:
            return {"error": {"code": "no_answer",
                              "message": "the server did not answer in time"}}
        except Exception:
            return None
        return response if isinstance(response, dict) else None
    finally:
        sock.close()


def _herdr_panes(data) -> Optional[list]:
    """`pane list` の応答から panes を読む。形が読めなければ None (= 占有が観測できない)。

    読める形 = result.panes が list で、要素が全部 dict。1 つでも dict でない要素 (文字列・None・list) が
    あれば一覧全体を「読めない」とする (その要素が目的の label の pane かもしれない = 空きとは言えない)。
    """
    res = data.get("result") if isinstance(data, dict) else None
    panes = res.get("panes") if isinstance(res, dict) else None
    if not isinstance(panes, list) or not all(isinstance(p, dict) for p in panes):
        return None
    # 要素の中の値: label / pane_id / tab_id は「無い (欄なし・None)」か str だけ。型の違う値
    # (数値・list・dict・bool) が 1 つでもあれば一覧全体を読めない扱い (呼び側に型検査を散らさない)。
    # 空文字は「無い」の側 (spawn が pane_id の無い / 空を SPAWN_UNREADABLE にする)。
    for p in panes:
        for key in ("label", "pane_id", "tab_id"):
            v = p.get(key)
            if v is not None and not isinstance(v, str):
                return None
    return panes


def _herdr_workspaces(data) -> Optional[list]:
    """`workspace list` の応答から workspaces を読む。形が読めなければ None。

    読める形 = result.workspaces が list で、要素が全部 dict で、label が None (欄なしを含む) か str。
    dict でない要素・型の違う label が 1 つでもあれば一覧全体を読めない扱い (その要素が目的の
    workspace かもしれない = 「無い」とは言えない)。呼び側 (`_workspace_id`) は None なら
    workspace_create に進まない (空の新 workspace で同名の Worker を二重起動しない)。
    """
    res = data.get("result") if isinstance(data, dict) else None
    workspaces = res.get("workspaces") if isinstance(res, dict) else None
    if not isinstance(workspaces, list):
        return None
    for ws in workspaces:
        if not isinstance(ws, dict):
            return None
        v = ws.get("label")
        if v is not None and not isinstance(v, str):
            return None
    return workspaces


def _herdr_ok(data) -> bool:
    """herdr の成功応答か: dict で `error` が無く (None)、`result` がある。

    `_herdr_run` は失敗 (exit 非 0) でも JSON のエラー応答を返すので、「None でない」は成功ではない。
    """
    return (isinstance(data, dict) and data.get("error") is None
            and data.get("result") is not None)


def _herdr_pane_run_ok(data) -> bool:
    """`pane run` の成功か。実測 (herdr 0.9.5): 成功は rc 0・stdout 空 = `_herdr_run` は `{}` を返し、`result` は無い。

    なので `_herdr_ok` (result 必須) は使えない。成功 = dict で `error` が無い (`{}` は成功)。
    エラー応答 JSON と None (起動失敗・exit 非 0 で JSON 無し・exit 2) は失敗。
    """
    return isinstance(data, dict) and data.get("error") is None


#: `_leftover_tab_pane` の答え: 印はあるが tab list が読めず、残りがあるかどうか観測できなかった。
_LEFTOVER_UNOBSERVED = object()


def _herdr_result_dict(data, key: str) -> Optional[dict]:
    """応答の `result[key]` が dict ならそれ、それ以外 (欄なし・型違い) は None。"""
    res = data.get("result") if isinstance(data, dict) else None
    sub = res.get(key) if isinstance(res, dict) else None
    return sub if isinstance(sub, dict) else None


#: herdr: `tab create` を始めた印 (`<pane 名>.tabcreate`)。応答が読めず完了を記録できなかった回の
#: 残り tab を、次の spawn が「私たちが作ったもの」と言える唯一の証拠。`.json` でないので記録の
#: sweep は見ない。消え方: 読めた create の後の pane rename が成功したとき (`_herdr_ok`。None・エラー応答なら残す =
#: label 空の pane は印が無いと label 照合にも残りの検査にも掛からず、生きた Worker の隣に 2 つ目を作る)・
#: 残りの再利用で rename が成功したとき・tab create が明確に失敗したとき (exit 非 0 の JSON エラー)・
#: tab list が読めて残りが無いと分かったまま pre-launch が失敗したとき (読めなければ残す)・期限切れ (下)。次の tab create は印を書き直す。
_TABCREATE_MARK_SUFFIX = ".tabcreate"
_TABCREATE_MARK_MAX_AGE_SECONDS = 3600.0
#: herdr の同名 spawn を直列にする lock (名前ごと。dot-file = 記録の sweep は見ない)。
_HERDR_SPAWN_LOCK_TIMEOUT_SECONDS = 120.0


def _tabcreate_mark_path(name: str, repo_root=None) -> Path:
    return pane_record_dir(repo_root) / f"{_pane_name(name)}{_TABCREATE_MARK_SUFFIX}"


def _tabcreate_mark_write(name: str, repo_root=None) -> bool:
    path = _tabcreate_mark_path(name, repo_root)
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.touch()   # 既存でも mtime は今になる
        return True
    except OSError:
        return False


def _tabcreate_mark_clear(name: str, repo_root=None) -> None:
    try:
        _tabcreate_mark_path(name, repo_root).unlink()
    except OSError:
        pass


def _tabcreate_mark_fresh(name: str, repo_root=None) -> bool:
    """True only when a readable, not-expired mark exists.  Expired ones are removed."""
    path = _tabcreate_mark_path(name, repo_root)
    try:
        started = path.stat().st_mtime      # 内容は読まない (印の時刻 = mtime)
    except OSError:
        return False
    age = time.time() - started
    if age < 0 or age > _TABCREATE_MARK_MAX_AGE_SECONDS:
        _tabcreate_mark_clear(name, repo_root)
        return False
    return True


class HerdrBackend(_Backend):
    """herdr terminal workspace manager backend (Phase 2).

    Workspace label: "crewvia" (overridden by CREWVIA_HERDR_WORKSPACE env).
    Tab ≡ tmux window; pane ≡ tmux pane.  Names are the same <Agent>-<role> labels.

    Cache: registry/mux/<name>.json → {tab_id, pane_id, backend, created_at}
    Cache is used for send/capture/pid.  list() always queries herdr live.
    kill() deletes the cache on success.

    tab create の応答が読めなかった回の tab (label = ペイン名・素のシェル 1 枚) は、次の spawn が
    `_leftover_tab_pane` で husk として再利用する (tab は増えず、kill / close の経路は足さない)。

    Call order for spawn():
      1. Ensure server is available (available() = True).
      2. Resolve / create workspace.
      3. tab create → get root_pane.pane_id.
      4. pane rename <pane_id> <name>   (tab label does NOT propagate to pane, Phase 0).
      5. pane run <pane_id> <cmd>.
      6. Cache tab_id + pane_id.

    Call order for send():
      send() internally waits up to 5 s for '❯' to appear before calling
      pane run.  pane run with '❯' present submits reliably; without it,
      Enter is dropped (Phase 0 finding).  send() adds an Enter insurance:
      if capture() after pane run still shows the text prefix in the input
      line, one pane send-keys enter is appended.

    Herdr CLI subcommands are collected in _HERDR_CLI table (module level) so
    a CLI rename requires editing only that table.
    """

    BACKEND_NAME = "herdr"

    def server_identity(self):
        """`(endpoint, generation)` for the herdr server — see _Backend."""
        return _herdr_server_identity()

    def _cache_path(self, name: str) -> Path:
        return pane_record_path(name)

    def _guard(self, verb: str, name: str) -> None:
        _guard_test_isolation(self.BACKEND_NAME, verb, name,
                              self._workspace_label())

    def _write_cache(self, name: str, tab_id: str, pane_id: str) -> None:
        # The resolution cache and the spawn record are the same file: both
        # say "this checkout put a pane here, and here is its id".  Writing
        # them separately would mean two answers to one question.
        #
        # The server identity goes in with it: herdr restores a workspace's
        # tabs across a restart with *fresh* ids, so a record that did not say
        # which server it was written against would keep vouching for an id
        # the new server is free to give to another tab.
        write_pane_record(name, self.BACKEND_NAME, tab_id, pane_id=pane_id,
                          server=self.server_identity())

    def _read_cache(self, name: str) -> Optional[dict]:
        return read_pane_record(name)

    def _pane_existence(self, record: dict, expected_label: str,
                        timeout: Optional[float] = None) -> str:
        """`PANE_EXISTS` / `PANE_RENAMED` / `PANE_GONE` / `PANE_UNOBSERVED`
        for the pane `record` names.

        **The one place a `pane get` answer is read as "this pane is gone".**
        Everything that ends a record because its pane vanished — the
        resolution paths and the sweep — goes through here.

        **The question is asked of the server the record names, on a
        connection that server was verified to be answering** (see
        `_herdr_pane_get_bound()`).  A record without a usable server binding,
        or a server that is not that generation any more, is
        `PANE_UNOBSERVED`: the id means nothing to any other server, so its
        "not found" cannot end the record.  This is what makes an absence
        answer safe to act on (Kai 2巡目 P2-2).

        herdr puts *every* failure in an `{"error": ...}` body, so "there is an
        error" is not "the pane is gone": a server that is down answers
        `server_not_running` in exactly that shape.  Reading any error as gone
        is what let a herdr outage drop the record that proves this checkout
        made the pane.  Only `pane_not_found` is a definite absence.

        A pane that exists but carries a different, non-empty label is **not
        gone** (QA F1, PR #215): someone may have renamed it (`herdr pane
        rename`), and calling that "gone" dropped the record of a live pane.
        Whether it is *ours* is decided by where it is, not what it is called:
        the same server generation, the same pane id **and the tab the record
        names** make it `PANE_RENAMED` — reachable through the record.  When
        the tab is not the recorded one (or the record has none) nothing
        identifies it, and it is `PANE_UNOBSERVED`.  An empty label is not a
        mismatch — a tab is created before it is renamed.
        """
        recorded = record.get("server") if isinstance(record, dict) else None
        if not isinstance(recorded, dict):
            return PANE_UNOBSERVED
        pane_id = str(record.get("pane_id") or "")
        data = _herdr_pane_get_bound(
            pane_id, (recorded.get("endpoint"), recorded.get("generation")),
            timeout=timeout)
        if not isinstance(data, dict):
            return PANE_UNOBSERVED
        if "result" in data:
            result = data.get("result")
            pane = result.get("pane") if isinstance(result, dict) else None
            if not isinstance(pane, dict):
                return PANE_UNOBSERVED
            label = pane.get("label")
            if not (isinstance(label, str) and label
                    and label != expected_label):
                return PANE_EXISTS
            recorded_tab = str(record.get("tab_id") or "")
            if recorded_tab and str(pane.get("tab_id") or "") == recorded_tab:
                return PANE_RENAMED
            return PANE_UNOBSERVED
        err = data.get("error")
        if isinstance(err, dict) and err.get("code") == "pane_not_found":
            return PANE_GONE
        if isinstance(err, dict) and err.get("code") == "no_answer":
            return PANE_UNANSWERED
        return PANE_UNOBSERVED

    def record_existence(self, name: str, record: dict,
                         timeout: Optional[float] = None) -> str:
        return self._pane_existence(record, _pane_name(name), timeout)

    def _resolve_pane_id(self, name: str) -> Optional[str]:
        """Resolve pane_id for `name` — see `_resolve_ids()`."""
        ids = self._resolve_ids(name)
        return ids.get("pane_id") if ids else None

    def _label_lookup(self, name: str) -> Optional[dict]:
        """`{tab_id, pane_id, backend}` of the pane labelled `name`, or None."""
        ws_id = self._workspace_id()
        if ws_id is None:
            return None
        data = _herdr_run("pane_list", ["--workspace", ws_id], timeout=10)
        if data is None:
            return None
        panes = _herdr_panes(data)
        if panes is None:
            return None  # 形が読めない = 見つからない (kill / 起動の根拠にしない側)
        for pane in panes:
            if pane.get("label") == _pane_name(name):
                return {
                    "tab_id": pane.get("tab_id"),
                    "pane_id": pane.get("pane_id"),
                    "backend": "herdr",
                }
        return None

    def _leftover_tab_pane(self, ws_id: str, name: str, panes: list):
        """`(tab_id, pane_id)` of a tab we created whose create response was unreadable, else None.

        印があるのに tab list が読めないときは `_LEFTOVER_UNOBSERVED` (残りが無いとは言えない。
        呼び側は拾わずに進むが、印は消さない)。

        条件 (全部): tab list が読める・label が `name` の tab がちょうど 1 つ (tab_id が str)・
        その tab にある pane がちょうど 1 枚で label が空 (pane rename の前 = 私たちが作った素の root)。
        1 つでも崩れたら None (= 今まで通り新しい tab を作る。拾わない側)。
        加えて crewvia 自身が tab create を始めた印 (`_tabcreate_mark_fresh`) が無ければ None
        (人が手で付けた同じ label の tab には触らない)。
        """
        if not _tabcreate_mark_fresh(name):
            return None
        data = _herdr_run("tab_list", ["--workspace", ws_id], timeout=10)
        res = data.get("result") if _herdr_ok(data) else None
        tabs = res.get("tabs") if isinstance(res, dict) else None
        if not isinstance(tabs, list):
            return _LEFTOVER_UNOBSERVED
        mine = [t for t in tabs if isinstance(t, dict)
                and t.get("label") == _pane_name(name)]
        if len(mine) != 1:
            return None
        tab_id = mine[0].get("tab_id")
        if not isinstance(tab_id, str) or not tab_id:
            return None
        in_tab = [p for p in panes if p.get("tab_id") == tab_id]
        if len(in_tab) != 1 or in_tab[0].get("label"):
            return None
        pane_id = in_tab[0].get("pane_id")
        if not isinstance(pane_id, str) or not pane_id:
            return None
        return tab_id, pane_id

    def _resolve_ids(self, name: str) -> Optional[dict]:
        """Return {tab_id, pane_id} for `name`: record → label → record again.

        1. The record, when the server it names says the pane is there under
           the label we gave it.
        2. The label — a live `pane list`.  A label held by a *different* pane
           is answered as that pane; the destruction gate compares its id with
           the record rather than trusting the name, so this stays refusable.
        3. The record, when the server it names says the pane is alive **in the
           tab the record names but under another label** (`PANE_RENAMED`).
           Only reached when the label finds nothing: a renamed pane is exactly
           the case the label cannot find, and without this step capture /
           send / pid — and `kill --force` — could not reach a pane whose
           record we had (correctly) kept.  Keeping the record alone did not
           fix the orphan (Kai 2巡目 P2-1).  The record is used because of
           where the pane is (server generation + tab + pane id, all checked
           by `_pane_existence()`), never because of what it is called.

        A record whose pane is gone is dropped; one that could not be asked
        about stays (dropping it on a timeout would erase the only proof that
        this checkout made the pane, and a missing record is a permanent
        refusal at `may_destroy_pane()`).
        """
        cached = self._read_cache(name)
        renamed = None
        if cached:
            seen = self._pane_existence(cached, _pane_name(name))
            if seen == PANE_EXISTS:
                return cached
            if seen == PANE_GONE:
                # Answered: the pane is gone.  The answer is about `cached`,
                # so it ends `cached` — not a replacement that `spawn()` wrote
                # while the question was in flight (Kai 3巡目 P2-1).
                self._forget_record(name, cached)
            elif seen == PANE_RENAMED:
                renamed = cached
        return self._label_lookup(name) or renamed

    def _pane_process_state(self, pane_id: str) -> str:
        """`PANE_IDLE` / `PANE_LIVE` / `PANE_UNKNOWN` for `pane_id`.

        When the herdr server restarts it restores a workspace's tab layout but
        not the processes inside it, so panes keep their <Agent>-<role> label
        while holding nothing but a bare shell.  spawn() uses this to tell such
        a husk (safe to relaunch into) from a pane where an agent is still
        running — and, separately, to tell whether its own launch took.

        Every unreadable answer is `PANE_UNKNOWN`, which the two callers read
        in opposite directions: occupancy treats it as busy, launch
        verification as not-started.
        """
        data = _herdr_run("pane_process_info", [pane_id], timeout=10)
        if data is None:
            self._warn(f"process-info failed for {pane_id!r} — pane state unknown")
            return PANE_UNKNOWN
        try:
            procs = data["result"]["process_info"]["foreground_processes"]
        except (KeyError, TypeError):
            self._warn(
                f"process-info for {pane_id!r} has no foreground_processes "
                "— pane state unknown"
            )
            return PANE_UNKNOWN
        if not isinstance(procs, list):
            self._warn(
                f"process-info for {pane_id!r} returned a non-list "
                "foreground_processes — pane state unknown"
            )
            return PANE_UNKNOWN
        # Per entry, and in this order.  One demonstrably running process makes
        # the pane live whatever the rest are; only when nothing is live does
        # an unclassifiable entry matter, and then it is `unknown`, never
        # `live` — occupancy reads both as busy, but launch verification must
        # tell "it started" from "we could not see".
        #
        # An *empty* list stays `idle`: herdr answers a failure with no
        # `result` at all (caught above), so zero entries is a successful
        # "nothing in this pane", which is exactly the husk a server restart
        # leaves behind and which t035 requires spawn() to relaunch into.
        states = [_idle_shell_entry_state(p) for p in procs]
        if PANE_LIVE in states:
            return PANE_LIVE
        if PANE_UNKNOWN in states:
            self._warn(
                f"process-info for {pane_id!r} returned an entry that could not "
                "be classified — pane state unknown"
            )
            return PANE_UNKNOWN
        return PANE_IDLE

    def _pane_has_live_process(self, pane_id: str) -> bool:
        """True unless the pane is *demonstrably* an idle shell (see above)."""
        return self._pane_process_state(pane_id) != PANE_IDLE

    # ------------------------------------------------------------------
    # Server / workspace helpers
    # ------------------------------------------------------------------

    def _ensure_server(self) -> bool:
        """Ensure herdr server is running.  Start it if not, wait up to 10s."""
        if _herdr_ping():
            return True
        _herdr_start_server()

        deadline = time.time() + 10
        while time.time() < deadline:
            if _herdr_ping():
                return True
            time.sleep(0.3)
        return False

    def _workspace_label(self) -> str:
        return os.environ.get("CREWVIA_HERDR_WORKSPACE", "crewvia")

    def _workspace_id(self) -> Optional[str]:
        """Return the workspace id for label `crewvia` (or env override).

        Creates the workspace if it doesn't exist.
        """
        label = self._workspace_label()
        data = _herdr_run("workspace_list", [], timeout=10)
        if data is None:
            return None
        workspaces = _herdr_workspaces(data)
        if workspaces is None:
            return None  # 読めない一覧から workspace を作らない (重複作成しない側)
        for ws in workspaces:
            if ws.get("label") == label:
                wid = ws.get("workspace_id")
                return wid if isinstance(wid, str) and wid else None

        # Create workspace.
        repo_root = os.environ.get(
            "CREWVIA_REPO_ROOT",
            str(Path(__file__).parent.parent),
        )
        create_data = _herdr_run(
            "workspace_create",
            ["--label", label, "--cwd", repo_root, "--no-focus"],
            timeout=10,
        )
        if create_data is None:
            return None
        ws = _herdr_result_dict(create_data, "workspace") or {}
        wid = ws.get("workspace_id")
        return wid if isinstance(wid, str) and wid else None

    # ------------------------------------------------------------------
    # Public interface
    # ------------------------------------------------------------------

    def available(self) -> bool:
        """True if herdr binary exists and server is running (or can be started).

        Also performs version guard — warns (does not stop) if version != 0.9.0.
        ``herdr --version`` outputs plain text (not JSON), so subprocess is used
        directly rather than _herdr_run().
        """
        if shutil.which("herdr") is None:
            return False

        # Version guard (plain-text output — not JSON).
        try:
            r = subprocess.run(
                _HERDR_CLI["version"], capture_output=True, text=True, timeout=5
            )
            ver_line = (r.stdout + r.stderr).strip()
            # Expected: "herdr 0.9.0"
            ver = ver_line.split()[-1] if ver_line else ""
            if ver and ver != _HERDR_VERIFIED_VERSION:
                self._warn(
                    f"herdr version mismatch: expected {_HERDR_VERIFIED_VERSION}, got {ver!r}. "
                    "CLI interface may have changed."
                )
        except Exception:
            pass

        return self._ensure_server()

    def server_running(self) -> bool:
        """True if the herdr server answers a ping right now.

        Unlike available(), this never starts the server — callers use it to
        tell 'already running' from 'we had to start it' for the user.
        """
        return _herdr_ping()

    def spawn(self, name: str, cmd: str, cwd: Optional[str] = None) -> bool:
        """Serialise same-name spawns, then `_spawn_locked`.

        同じペイン名の spawn は直列 (tab create と pane rename の間に別の spawn が来て同じ pane へ
        2 回 pane_run しない)。lock が取れなければ SPAWN_UNREADABLE で返し、黙って続行しない。
        """
        self.last_spawn_refusal = None
        with _rex_spawn_lock(
                timeout=_HERDR_SPAWN_LOCK_TIMEOUT_SECONDS,
                lock_name=f".herdr-spawn-{_pane_name(name)}.lock") as locked:
            if not locked:
                self._warn(f"spawn {name!r}: could not take the spawn lock; nothing was launched")
                self.last_spawn_refusal = SPAWN_UNREADABLE
                return False
            return self._spawn_locked(name, cmd, cwd)

    def _spawn_locked(self, name: str, cmd: str, cwd: Optional[str] = None) -> bool:
        """Create a herdr tab named `name` and run `cmd`.

        Steps:
          1. Resolve workspace.
          2. tab create → root_pane.pane_id.
          3. pane rename <pane_id> <name>  (label does not auto-propagate).
          4. pane run <pane_id> <cmd>.
          5. Cache tab_id + pane_id.

        Returns False (without error) if a pane with this name already exists
        and still runs a live agent.  If the pane exists but holds nothing but
        an idle shell — the husk a herdr server restart leaves behind — the
        command is relaunched into that pane and True is returned.
        """
        self._guard("spawn", name)
        self.last_spawn_refusal = None
        ws_id = self._workspace_id()
        if ws_id is None:
            self._warn(f"spawn {name!r}: could not resolve workspace")
            return False

        # Check for existing pane with this name.
        existing = _herdr_run("pane_list", ["--workspace", ws_id], timeout=10)
        # _herdr_run は失敗 (非 0) でも stdout/stderr の JSON を返す。result.panes が list の
        # 成功応答だけを一覧として読む (エラー応答を空の一覧と読むと hook と tab create に進む)。
        # 要素が dict でない一覧 (文字列・None・list) も読めない扱い (pane.get で例外にしない)。
        panes = _herdr_panes(existing)
        if panes is None:
            # 占有が観測できない = 空いているとは言えない。tab create に進むと pre-launch hook が走り、
            # 生きた Worker の記録を書き換えうる。他の backend と同じく fail-closed (SPAWN_UNREADABLE)。
            self._warn(f"spawn {name!r}: could not list panes; nothing was launched")
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        for pane in panes:
            if pane.get("label") != _pane_name(name):
                continue
            existing_pane_id = pane.get("pane_id") or ""
            if not existing_pane_id:
                self.last_spawn_refusal = SPAWN_UNREADABLE
                return False
            occupant = self._pane_process_state(existing_pane_id)
            if occupant != PANE_IDLE:
                # Live agent in there (or one we cannot see past) → no-op.
                self.last_spawn_refusal = (
                    SPAWN_OCCUPIED if occupant == PANE_LIVE
                    else SPAWN_UNREADABLE)
                return False
            # Husk pane: herdr restored the label but not the process.
            # Relaunching in place keeps the tab (and its position) and is
            # what makes ./crewvia recover on its own after a server
            # restart — before this, spawn reported "already exists" and
            # start.sh went on to launch nothing at all.
            self._warn(
                f"spawn {name!r}: pane {existing_pane_id} is an idle shell "
                "(herdr restart?) — relaunching in place"
            )
            if not self._pre_launch_ok(name):
                return False
            if not _herdr_pane_run_ok(_herdr_run("pane_run", [existing_pane_id, cmd], timeout=10)):
                self._warn(f"spawn {name!r}: pane run failed on reused pane")
                return False
            if not _wait_until_launched(
                    lambda: self._pane_process_state(existing_pane_id),
                    warn=self._warn, name=name):
                return False
            self._write_cache(name, pane.get("tab_id") or "", existing_pane_id)
            return True

        # 前回の tab create が成功したのに応答が読めなかった回の残り (label = このペイン名の tab・
        # 中身は素のシェル 1 枚・pane の label は空 = 上の label 照合に掛からない) を husk として再利用する。
        # 新しい kill / tab close の経路は足さない (拾うだけ)。
        leftover = self._leftover_tab_pane(ws_id, name, panes)
        if leftover is _LEFTOVER_UNOBSERVED:
            # 印はあるが tab list が読めない = 残り (生きた前回の tab) が無いとは言えない。新しい tab を作ると
            # 同名の 2 つ目ができうるので断る。印は残す (次に tab list が読めた spawn が残りを判定する。
            # 印は 1 時間で失効するので永久には止めない)。
            self._warn(f"spawn {name!r}: tab-create mark exists but tab list is unreadable; nothing was launched")
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        if leftover is not None:
            left_tab_id, left_pane_id = leftover
            occupant = self._pane_process_state(left_pane_id)
            if occupant != PANE_IDLE:
                self.last_spawn_refusal = (
                    SPAWN_OCCUPIED if occupant == PANE_LIVE else SPAWN_UNREADABLE)
                return False
            self._warn(
                f"spawn {name!r}: reusing leftover tab {left_tab_id} "
                "(earlier tab create result was unreadable)"
            )
            if not self._pre_launch_ok(name):
                return False
            left_renamed = _herdr_ok(_herdr_run(
                "pane_rename", [left_pane_id, _pane_name(name)], timeout=5))
            if not _herdr_pane_run_ok(_herdr_run("pane_run", [left_pane_id, cmd], timeout=10)):
                self._warn(f"spawn {name!r}: pane run failed on leftover tab")
                return False
            if not _wait_until_launched(
                    lambda: self._pane_process_state(left_pane_id),
                    warn=self._warn, name=name):
                return False
            self._write_cache(name, left_tab_id, left_pane_id)
            if left_renamed:
                # label が付いた = 次からは label 照合が占有を見る。印はもう要らない。
                _tabcreate_mark_clear(name)
            return True

        # tab create.  残りが無いのに印だけある = 古い印。新しい create の印で置き換える。
        if not self._pre_launch_ok(name):
            _tabcreate_mark_clear(name)   # 残りは無かった (tab list が読めた) = 古い印。tab も作っていない
            return False
        if not _tabcreate_mark_write(name):
            self._warn(f"spawn {name!r}: could not write the tab-create mark; nothing was launched")
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        tab_args = ["--workspace", ws_id, "--label", _pane_name(name), "--no-focus"]
        if cwd:
            tab_args += ["--cwd", cwd]
        tab_data = _herdr_run("tab_create", tab_args, timeout=10)
        if tab_data is None:
            # 印は残す: timeout 等で応答が無いだけで、tab は作られているかもしれない。
            self._warn(f"spawn {name!r}: tab create failed")
            return False
        if (isinstance(tab_data, dict) and tab_data.get("error") is not None
                and tab_data.get("result") is None):
            # herdr が明確にエラーを答えた (exit 非 0 の JSON エラー) = tab は作られていない。
            _tabcreate_mark_clear(name)
            self._warn(f"spawn {name!r}: tab create failed")
            return False

        # 値の型が違う (tab / root_pane が dict でない・id が str でない) 応答も pane_id が
        # 取れないのと同じ向き (False)。tab はもう作られている (消すかどうかは範囲外)。
        _res = tab_data.get("result") if isinstance(tab_data, dict) else None
        tab_shape_ok = not (isinstance(_res, dict) and _res.get("tab") is not None
                            and not isinstance(_res.get("tab"), dict))
        tab = _herdr_result_dict(tab_data, "tab") or {}
        root_pane = _herdr_result_dict(tab_data, "root_pane") or {}
        tab_id = tab.get("tab_id", "")
        pane_id = root_pane.get("pane_id", "")

        if (not tab_shape_ok or not isinstance(pane_id, str) or not pane_id
                or not isinstance(tab_id, str)):
            # 印は残す: tab はもう作られている (次の spawn が残りを拾う証拠)。
            self._warn(f"spawn {name!r}: could not get pane_id from tab create result")
            return False
        # pane rename (Phase 0: tab label does NOT propagate to pane label).
        # 印を消すのは rename が成功したとき (`_herdr_ok`) だけ: None・エラー応答だと pane の label は空のままで、次の spawn は
        # 印が無ければ label 照合にも残りの検査にも掛からず 2 つ目の tab を作る (Worker の二重起動)。
        # 印が残っていれば次の spawn は残りとして占有を見て、生きていれば SPAWN_OCCUPIED で断る。
        if _herdr_ok(_herdr_run("pane_rename", [pane_id, _pane_name(name)], timeout=5)):
            _tabcreate_mark_clear(name)

        # pane run.
        if not _herdr_pane_run_ok(_herdr_run("pane_run", [pane_id, cmd], timeout=10)):
            self._warn(f"spawn {name!r}: pane run failed")
            return False

        # Cache ids.
        self._write_cache(name, tab_id, pane_id)
        return True

    def send(self, name: str, text: str) -> bool:
        """Send `text` to the named pane via pane run.

        Waits up to ``_SEND_PROMPT_TIMEOUT`` seconds for the ``❯`` prompt to
        appear before calling ``pane run``.  Phase 0 confirmed: ``pane run``
        submits reliably only after ``❯`` is visible; without it, Enter is
        dropped and the text sits in the input buffer unsent.

        If ``❯`` does not appear within the timeout (pane is busy with a long
        task), ``pane run`` is called anyway as a best-effort — the text is
        inserted but Enter may be dropped.

        Enter insurance: after ``pane run``, ``capture()`` is called once.
        ``_text_in_input_line()`` checks the **last 5 lines** for the first
        30 characters of ``text`` to detect whether Enter was dropped despite
        the wait (e.g., timeout fired or pane state changed mid-send).
        Searching the full screen caused a false-positive: a
        previously-executed command with the same text would appear in the
        scrollback and always trigger a spurious extra Enter.

        See ``_text_in_input_line()`` for the exact detection algorithm
        (Claude TUI ``❯`` lines vs. plain bash last-line fallback, 30-char
        prefix matching).

        Clears the input line (``ctrl+u``) immediately before ``pane_run``
        (t007, PR#189 レビュー指摘 F3): a caller that retries after
        `verify_sent()` reports the previous attempt as not-landed would
        otherwise type on top of the still-present text, concatenating
        messages ("ミッション開始…ミッション開始…"). Clearing first is a no-op
        when the line is already empty, so this is safe on a first attempt
        too.
        """
        self._guard("send", name)
        _SEND_PROMPT_TIMEOUT = 5.0   # seconds to wait for '❯'
        _SEND_PROMPT_INTERVAL = 0.5  # poll interval in seconds

        ids = self._resolve_ids(name)
        if ids is None:
            self._warn(f"send {name!r}: pane not found")
            return False
        pane_id = ids["pane_id"]

        # Wait for '❯' prompt so pane_run can submit with Enter (Phase 0).
        deadline = time.time() + _SEND_PROMPT_TIMEOUT
        while True:
            screen = self._capture_by_pane_id(pane_id)
            tail = screen.splitlines()[-5:] if screen else []
            if any(line.startswith("❯") for line in tail):
                break  # prompt ready — pane_run will type and press Enter
            if time.time() >= deadline:
                self._warn(
                    f"send {name!r}: '❯' not found after "
                    f"{_SEND_PROMPT_TIMEOUT:.0f}s (pane busy) — sending best-effort"
                )
                break
            time.sleep(_SEND_PROMPT_INTERVAL)

        # t007 F3: clear any leftover input before typing (see docstring).
        _herdr_run("pane_send_keys", [pane_id, "ctrl+u"], timeout=5)

        if not _herdr_pane_run_ok(_herdr_run("pane_run", [pane_id, text], timeout=10)):
            self._warn(f"send {name!r}: pane run failed")
            return False

        # Enter insurance: check only the input line, not the full scrollback.
        time.sleep(0.1)
        screen = self._capture_by_pane_id(pane_id)
        if _text_in_input_line(screen, text):
            # Text still in input line — Enter was not submitted, append it.
            _herdr_run("pane_send_keys", [pane_id, "enter"], timeout=5)

        return True

    def keys(self, name: str, keys: List[str]) -> bool:
        """Press named keys in the named pane — one `pane send-keys` call.

        No wait for the `❯` prompt (that is `send()`'s business: a selection
        dialog has no prompt) and no capture-based Enter insurance.
        herdr answers a refusal as `{"error": ...}` on a non-error exit, so
        an `error` in the reply is a failure here, not a delivery.
        """
        self._guard("keys", name)
        translated, unknown = translate_keys(keys, self.BACKEND_NAME)
        if unknown:
            self._warn(f"keys {name!r}: refusing unknown key name(s) {unknown!r}")
            return False
        ids = self._resolve_ids(name)
        if ids is None:
            self._warn(f"keys {name!r}: pane not found")
            return False
        data = _herdr_run("pane_send_keys", [ids["pane_id"]] + translated, timeout=5)
        if data is None or "error" in data:
            self._warn(f"keys {name!r}: pane send-keys failed")
            return False
        return True

    def _capture_by_pane_id(self, pane_id: str) -> str:
        """Internal: capture screen by pane_id directly (no name lookup).

        ``herdr pane read <pane> --source visible`` writes plain text (the
        pane's visible content) to stdout — NOT JSON.  Use _herdr_run_raw()
        so the raw stdout is returned as-is instead of being JSON-parsed into
        an empty dict.
        """
        text = _herdr_run_raw("pane_read", [pane_id], timeout=10)
        if text is None:
            return ""
        return text

    def capture(self, name: str) -> str:
        """Return the current visible screen contents of the named pane."""
        self._guard("capture", name)
        ids = self._resolve_ids(name)
        if ids is None:
            self._warn(f"capture {name!r}: pane not found")
            return ""
        return self._capture_by_pane_id(ids["pane_id"])

    def list(self, suffix: Optional[str] = None) -> List[str]:
        """Return names of live panes in the workspace, optionally filtered by suffix.

        Always queries herdr live (does not use cache) for accurate liveness.
        """
        ws_id = self._workspace_id()
        if ws_id is None:
            return []
        data = _herdr_run("pane_list", ["--workspace", ws_id], timeout=10)
        if data is None:
            return []
        # list() に「読めない」を返す口は無い (data None も [] のまま)。形の崩れた一覧は
        # 空と読み、起動の可否は spawn の fail-closed (SPAWN_UNREADABLE) が止める。例外では抜けない。
        panes = _herdr_panes(data) or []
        prefix = _pane_prefix()
        names = [_caller_name(p["label"]) for p in panes
                 if p.get("label") and p["label"].startswith(prefix)]
        if suffix:
            names = [n for n in names if n.endswith(suffix)]
        return names

    def kill(self, name: str, *, allow_foreign: bool = False) -> bool:
        """Close the tab for the named pane (terminates claude and children).

        Phase 0: tab close terminates all child processes via SIGHUP within 2s.
        Cache is deleted on success.

        `allow_foreign=True` lifts the identity backstop — see TmuxBackend.kill.
        """
        self._guard("kill", name)
        # The record as it was when this kill was decided; the drop after the
        # destruction is conditional on it (see `_forget_record()`).
        judged = read_pane_record(name)
        if allow_foreign:
            self._warn_forced_bypass(name)
        if not allow_foreign and name in DAEMON_PANE_NAMES:
            # The tab that was inspected is the tab that gets closed.  Calling
            # `_resolve_ids()` again here would re-resolve *by label*, and a
            # label is exactly what another checkout can attach to a different
            # tab while the /proc walk runs.
            tab_id, pane_pid, server = self._inspect_pane_full(name)
            if self._refuses_foreign_daemon(name, tab_id, pane_pid, server):
                return False
            if not tab_id:
                self._warn(
                    f"kill {name!r}: refused — the tab that was inspected "
                    f"could not be identified. Nothing was killed.")
                return False
            if not server:
                # Same reasoning as TmuxBackend.kill(): a tab id means nothing
                # without the generation that issued it, so there is nothing to
                # bind the close to.  `--force` remains the exit.
                self._warn(
                    f"kill {name!r}: refused — the herdr server holding the "
                    f"inspected tab could not be identified, so the close "
                    f"cannot be bound to it. Nothing was killed. Use "
                    f"`lib_daemon_watch.py restart {name} --force` when you "
                    f"mean to take the pane over.")
                return False
            if not _herdr_close_tab_bound(tab_id, server):
                return False
            self._forget_record(name, judged)
            return True
        else:
            ids = self._resolve_ids(name)
            if ids is None:
                self._warn(f"kill {name!r}: pane not found")
                return False
            tab_id = ids.get("tab_id")
            if not tab_id:
                self._warn(f"kill {name!r}: tab_id not found in cache/live")
                return False

        data = _herdr_run("tab_close", [tab_id], timeout=10)
        if data is None:
            return False

        self._forget_record(name, judged)
        return True

    def _inspect_pane(self, name: str):
        """`(tab_id, pane_pid)` from one resolution — see _Backend."""
        self._guard("pid", name)
        ids = self._resolve_ids(name)
        if ids is None:
            self._warn(f"pid {name!r}: pane not found")
            return None, None
        pane_id = ids.get("pane_id")
        tab_id = ids.get("tab_id")
        if not pane_id:
            self._warn(f"pid {name!r}: pane_id not found in cache/live")
            return None, None

        data = _herdr_run("pane_process_info", [pane_id], timeout=10)
        if data is None:
            self._warn(f"pid {name!r}: pane process-info failed")
            return tab_id, None
        try:
            shell_pid = data["result"]["process_info"]["shell_pid"]
            # bool は int() で 1 / 0 になる・0 以下は pid でない。bool でない正の int か数字だけの str のみ。
            if isinstance(shell_pid, str) and shell_pid.isascii() and shell_pid.isdigit():
                shell_pid = int(shell_pid)
            if not _is_pos_int(shell_pid):
                raise ValueError(f"shell_pid is not a positive int: {shell_pid!r}")
            return tab_id, shell_pid
        except (KeyError, TypeError, ValueError) as e:
            self._warn(f"pid {name!r}: could not parse shell_pid: {e}")
            return tab_id, None

    def pid(self, name: str) -> Optional[int]:
        """Return the shell PID of the named pane via pane process-info."""
        return self._inspect_pane(name)[1]

    def attach(self, name: str) -> bool:
        """Attach / focus the named pane's tab (called when already inside herdr).

        If HERDR_ENV=1 (already inside herdr), use tab focus to bring the pane
        into view.  When HERDR_ENV is not set, the caller should have used
        attach_cmd() + exec instead — this path returns False.

        Returns True on success, False on error.
        """
        if os.environ.get("HERDR_ENV") == "1":
            ids = self._resolve_ids(name)
            if ids is None:
                self._warn(f"attach {name!r}: pane not found")
                return False
            tab_id = ids.get("tab_id")
            if not tab_id:
                return False
            data = _herdr_run("tab_focus", [tab_id], timeout=5)
            return data is not None
        # Not inside herdr — attach_cmd() + exec should have been used.
        return False

    def attach_cmd(self, name: str) -> Optional[List[str]]:
        """Return the argv to exec in order to enter herdr from outside.

        - Inside herdr (HERDR_ENV=1): return None → caller uses attach() (tab focus).
        - Outside herdr: pre-focus the target tab so the user lands on it when
          herdr opens, then return ['herdr'] so the bash caller can exec it.
        """
        if os.environ.get("HERDR_ENV") == "1":
            return None
        # Focus the target tab before returning — so exec 'herdr' lands on it.
        ids = self._resolve_ids(name)
        if ids:
            tab_id = ids.get("tab_id")
            if tab_id:
                _herdr_run("tab_focus", [tab_id], timeout=5)
        return ["herdr"]

    def state(self, name: str) -> str:
        """Return the agent state for the named pane.

        Uses ``herdr pane get <pane_id>`` and reads ``.result.pane.agent_status``.
        Cache is used first (same re-resolution as other verbs).

        Returns one of: "blocked", "working", "idle", "done", "unknown".
        Returns "unknown" on any error (fail-safe: caller skips notification).
        """
        pane_id = self._resolve_pane_id(name)
        if pane_id is None:
            self._warn(f"state {name!r}: pane not found")
            return "unknown"
        data = _herdr_run("pane_get", [pane_id], timeout=5)
        if data is None:
            self._warn(f"state {name!r}: pane get failed")
            return "unknown"
        try:
            status = data["result"]["pane"]["agent_status"]
            if status in ("blocked", "working", "idle", "done", "unknown"):
                return status
            # Completely unexpected value → treat as unknown (safe side).
            self._warn(f"state {name!r}: unexpected agent_status={status!r} → unknown")
            return "unknown"
        except (KeyError, TypeError):
            # agent_status field absent (older herdr or non-Claude pane) → unknown.
            return "unknown"


# ---------------------------------------------------------------------------
# Rex backend (knowledge/rex-mux-backend.md)
# ---------------------------------------------------------------------------
#
# Rex (https://www.superlogical.com/rex/docs/) as a third mux.  Nothing here
# runs unless `CREWVIA_MUX=rex` / `mode: rex` selects it.
#
# The four things that make it unlike herdr (design doc §1):
#
#   * A Rex **label is not unique**.  The name <-> block_id truth is the spawn
#     record (`registry/mux/<name>.json`); a label only cross-checks it.
#   * `block close` cannot be conditioned on "the process I inspected", so it
#     is never used to destroy or to tidy up.  Destruction is a signal on a
#     **pidfd** of an inspected process (and of its descendants, enumerated
#     before the first signal).  No pidfd -> no kill (fail-closed).
#   * `may_destroy_pane()` says "yes" to every name that is not a daemon, so
#     Workers are judged by `rex_worker_provenance()` against the record.
#   * Every call goes through `_rex_run()`: `-S`, `--autostart=false`, a
#     timeout, `stdin=DEVNULL`, and never an empty block id.

#: The only `server status` api_revision this code was measured against.  Any
#: other value (or none) -> `available()` is False; no silent fall-back to
#: another backend (design doc §7).
_REX_API_REVISIONS = frozenset({9})

#: sun_path is 108 bytes on Linux; a longer endpoint cannot be bound.
_REX_SOCK_MAX_BYTES = 108

_REX_TIMEOUT = 10.0

#: `rex send` refuses a request over 65536 encoded bytes (measured: 180223 ->
#: "control message too large", exit 1).  Stay well under; a longer text is
#: refused as a whole, never cut.
_REX_MAX_SEND_BYTES = 32768

#: Claude Code's empty input line carries a placeholder hint.

#: pidfd_open / pidfd_send_signal — measured on x86_64 only; aarch64 is unmeasured.
#: Any other machine: no pidfd -> kill is refused.
_REX_SYS_PIDFD = {"x86_64": (434, 424)}

RexResult = namedtuple("RexResult", "rc out err timed_out")


def _rex_sock() -> Optional[str]:
    """The socket the test run pointed Rex at, or None.

    `CREWVIA_REX_SOCK` is **test-only**: it is read only while the test
    isolation marker is set.  In production it is not read at all (and its
    presence makes Rex unavailable, see `_rex_endpoint()`), so ping target and
    server bind target cannot drift apart the way `CREWVIA_HERDR_SOCK` could.
    """
    return os.environ.get("CREWVIA_REX_SOCK") or None


def _rex_endpoint():
    """`(ok, endpoint_or_None, problem)` for the server every call talks to.

    * production, `CREWVIA_REX_SOCK` unset -> `(True, None, "")`: Rex's own
      default endpoint (no `-S`).
    * production, `CREWVIA_REX_SOCK` set -> refused (a test knob in production).
    * test run, `CREWVIA_REX_SOCK` unset -> refused: that would be the
      production server.
    * test run, set -> `unix://<sock>`, which must fit in sun_path.
    """
    sock = _rex_sock()
    if not _test_isolation_active():
        if sock:
            return False, None, (
                "CREWVIA_REX_SOCK is set outside a test run — it is a "
                "test-only override and is not honoured in production")
        return _rex_config_endpoint()
    if not sock:
        return False, None, (
            "under test isolation CREWVIA_REX_SOCK must name the test's own "
            "server; the default socket is production's")
    if len(sock.encode("utf-8")) > _REX_SOCK_MAX_BYTES:
        return False, None, (
            f"the socket path is longer than {_REX_SOCK_MAX_BYTES} bytes "
            f"(sun_path), so a server could not bind it")
    return True, f"unix://{sock}", ""


def _config_rex_endpoint(config_path: Optional[Path] = None):
    """`(found, value_or_None)` — `rex: endpoint:` from config/crewvia.yaml.

    `(True, None)` is "the file could not be read or parsed" (never "not
    configured": an unreadable config must not silently send crewvia to Rex's
    default socket).  `(False, None)` is "no `rex.endpoint` configured".
    The value is parsed with PyYAML (flow mappings, quoted `#`); a value that
    is not a string is returned as-is for `_rex_config_endpoint` to refuse.
    `config_path` is only ever passed by tests.
    """
    data = lib_config.load_for_path(config_path)
    if is_unreadable(data):
        return True, None       # 読めない = 読めなかった。「未設定」に倒さない
    if not data:
        return False, None
    rex = data.get("rex")
    if rex is None:
        return False, None
    if not isinstance(rex, dict):
        return True, _BAD_ENDPOINT
    if "endpoint" not in rex or rex["endpoint"] is None:
        return False, None
    return True, rex["endpoint"]


#: `rex.endpoint` が文字列でなかったときの目印 (読めたが使えない値)。
_BAD_ENDPOINT = object()


def _rex_config_endpoint(config_path: Optional[Path] = None):
    """`_rex_endpoint()`'s production branch: config `rex.endpoint` or default.

    Only `unix:///absolute/path` is accepted (a server crewvia starts itself
    must be one it can bind), and the socket path must fit in sun_path
    (design doc §8) — a longer one would make `rex server run` fail to bind.
    """
    found, value = _config_rex_endpoint(config_path)
    if not found:
        return True, None, ""
    if value is None:
        return False, None, "config/crewvia.yaml could not be read (rex.endpoint)"
    if not isinstance(value, str) or not value.strip():
        return False, None, "config rex.endpoint must be a non-empty string (unix:///absolute/path)"
    value = value.strip()
    if not value.startswith("unix:///"):
        return False, None, ("config rex.endpoint must be unix:///absolute/path "
                             "(other endpoint kinds are not started by crewvia)")
    path = value[len("unix://"):]
    if len(path.encode("utf-8")) > _REX_SOCK_MAX_BYTES:
        return False, None, (f"config rex.endpoint is longer than "
                             f"{_REX_SOCK_MAX_BYTES} bytes (sun_path), so a "
                             f"server could not bind it")
    return True, value, ""


def _rex_session_label() -> str:
    return os.environ.get("CREWVIA_REX_SESSION") or _DEFAULT_SESSION


def _rex_run(args: List[str], timeout: float = _REX_TIMEOUT):
    """Run `rex ... <args>`; a `RexResult`, or None when nothing was run.

    The single place `rex` is executed.  Every call gets the endpoint,
    `--autostart=false` (a missing server must never be started by a probe),
    a timeout and `stdin=DEVNULL` (a `rex send` with no target reads stdin and
    waits forever — measured).  A selector flag (`-b` / `-s` / `-w`) with an
    empty or missing value is refused before anything runs, and so is an empty
    argument: that is how a block id that failed to resolve would otherwise
    become "send to whatever the CLI picks".
    """
    ok, endpoint, problem = _rex_endpoint()
    if not ok:
        print(f"[mux:rex] WARNING: not running rex: {problem}", file=sys.stderr)
        return None
    args = [str(a) for a in args]
    for i, a in enumerate(args):
        if a == "":
            print("[mux:rex] WARNING: refusing a rex call with an empty "
                  "argument", file=sys.stderr)
            return None
        if a in ("-b", "-s", "-w") and (i + 1 >= len(args) or not args[i + 1]):
            print(f"[mux:rex] WARNING: refusing a rex call with {a} and no "
                  f"value", file=sys.stderr)
            return None
    scope = ["-S", endpoint] if endpoint else []
    try:
        r = subprocess.run(["rex", *scope, "--autostart=false", *args],
                           stdin=subprocess.DEVNULL, capture_output=True,
                           text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return RexResult(None, "", "", True)
    except Exception as exc:  # FileNotFoundError, PermissionError, ...
        print(f"[mux:rex] WARNING: rex could not be run: {exc}",
              file=sys.stderr)
        return None
    return RexResult(r.returncode, r.stdout, r.stderr, False)


def _rex_json(res):
    """The JSON object `res` carries on a clean exit, or None.

    `None` is "could not read" — never `{}`.  Duplicate-free parsing is not
    needed (the output is Rex's own), but anything that is not a JSON object is
    unreadable.
    """
    if res is None or res.rc != 0:
        return None
    try:
        data = json.loads(res.out)
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def _rex_not_found(res) -> bool:
    """True only for a definite "that target does not exist".

    Measured: a missing block is exit 3 + `block target "…" not found`; but an
    **ambiguous** label is also exit 3 (`… is ambiguous`), and a stopped
    server is exit 4.  So the exit code alone proves nothing.
    """
    return (res is not None and res.rc == 3
            and "not found" in res.err and "ambiguous" not in res.err)


def _rex_status_from(res):
    """The validated object of a `rex server status --json` result, or None."""
    data = _rex_json(res)
    if data is None:
        return None
    endpoint, pid, iid, rev = (data.get("endpoint"), data.get("pid"),
                               data.get("instance_id"),
                               data.get("api_revision"))
    if (not isinstance(endpoint, str) or not endpoint
            or isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0
            or not isinstance(iid, str) or not iid
            or isinstance(rev, bool) or not isinstance(rev, int)):
        return None
    return data


def _rex_status(timeout: float = 5.0):
    """The validated `rex server status --json` object, or None."""
    return _rex_status_from(
        _rex_run(["server", "status", "--json"], timeout=timeout))


def _rex_generation(status: dict) -> str:
    return f"{status['instance_id']}:{status['pid']}"


def _rex_start_time(pid) -> Optional[str]:
    """Field 22 of `/proc/<pid>/stat`, or None when it cannot be read."""
    status, fields = _proc_stat_fields(pid)
    if status != _PROC_OK or len(fields) < 20:
        return None
    return fields[19]


# -- pidfd (ctypes: the uv build of python 3.12 has no os.pidfd_open) --------

def _rex_pidfd_numbers():
    return _REX_SYS_PIDFD.get(platform.machine())


#: errno of the last failed `_pidfd_open` (None after a success / when the
#: syscall is unavailable).  Callers that must tell "the process is gone"
#: (ESRCH) from "could not open it" read it right after a None return.
_PIDFD_OPEN_ERRNO: Optional[int] = None


def _pidfd_open(pid: int) -> Optional[int]:
    global _PIDFD_OPEN_ERRNO
    _PIDFD_OPEN_ERRNO = None
    nums = _rex_pidfd_numbers()
    if nums is None:
        return None
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        fd = libc.syscall(ctypes.c_long(nums[0]), ctypes.c_int(int(pid)),
                          ctypes.c_uint(0))
        if fd < 0:
            _PIDFD_OPEN_ERRNO = ctypes.get_errno()
    except Exception:
        return None
    return fd if fd >= 0 else None


def _pidfd_signal(fd: int, sig: int) -> str:
    """`"ok"` / `"gone"` (ESRCH) / `"error"`."""
    nums = _rex_pidfd_numbers()
    if nums is None:
        return "error"
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        rc = libc.syscall(ctypes.c_long(nums[1]), ctypes.c_int(fd),
                          ctypes.c_int(sig), None, ctypes.c_uint(0))
        if rc == 0:
            return "ok"
        return "gone" if ctypes.get_errno() == errno.ESRCH else "error"
    except Exception:
        return "error"


def _pidfd_exited(fd: int, timeout: float = 0.0) -> bool:
    """True once the process behind `fd` has terminated (fd readable)."""
    try:
        poller = select.poll()
        poller.register(fd, select.POLLIN)
        return bool(poller.poll(int(timeout * 1000)))
    except Exception:
        return False


def _rex_scan_tree(root_pid: int, root_sid: Optional[str], known=None):
    """`{pid: (ppid, starttime)}` for `root_pid`'s live descendants and its
    session members, from one pass over `/proc` (the root itself included).

    An entry that vanished mid-scan is skipped (`_PROC_GONE`); one that could
    not be *read* or parsed makes the whole scan `None` (unobserved) — it might
    have been a member, and the caller then refuses to claim anything.

    A descendant is anything reachable by ppid from the seeds — the root when
    `known` is None, otherwise exactly `known` (callers pass only pids they
    verified are still the process they hold; a recycled pid must not seed); a session member is anything whose session id
    equals the root's (`setsid`-detached children are caught by ppid chains,
    session-mates by sid).  `None` when `/proc` cannot be listed.
    """
    try:
        names = [e.name for e in Path("/proc").iterdir() if e.name.isdigit()]
    except OSError:
        return None
    table = {}
    for n in names:
        status, f = _proc_stat_fields(n)
        if status == _PROC_GONE:
            continue          # exited between listing and read: not a member
        if status != _PROC_OK or len(f) < 20:
            return None       # could not read it: it might be one of ours
        if f[0] in ("Z", "X"):
            continue
        try:
            table[int(n)] = (int(f[1]), f[19], f[3])
        except ValueError:
            return None
    seeds = {root_pid} if known is None else set(known)
    found = {p for p in seeds if p in table}
    changed = True
    while changed:
        changed = False
        for pid, (ppid, _st, sid) in table.items():
            if pid in found:
                continue
            if ppid in found or (root_sid is not None and sid == root_sid
                                 and pid != 0):
                found.add(pid)
                changed = True
    return {p: (table[p][0], table[p][1]) for p in found}


def _rex_grace(sig) -> float:
    """How long to wait for the processes to go after `sig`."""
    return 2.0 if sig == signal.SIGKILL else 1.5


#: Test seam: called after the descendants were enumerated and before a signal
#: is sent, so a race ("a child forks right here") can be injected.
_rex_after_enumerate = None


def _rex_destroy_tree(root_pid: int, root_start: str, *, signals, grace,
                      warn) -> bool:
    """Signal `root_pid` and its descendants through pidfds; True only when
    every one of them has terminated.

    Order of operations (design doc §5.2): the root pidfd is opened first and
    its starttime re-read *after* that, so a recycled pid is refused; the
    descendants are enumerated **before** the first signal (killing the parent
    first re-parents them to pid 1 and the tree is gone), each one pidfd-opened
    and starttime-checked against the enumeration; the enumeration is repeated
    before every later stage to catch a fork that raced the previous one.

    Threat model (design doc §5.2).  Protected: nothing that was not inspected
    is signalled, and a reported success was checked over the parent/child
    and session range (the final scan finds no survivor).  **Not followed**:
    a process that did its own `setsid` and whose parent is gone — forked
    between the last enumeration and the signal, it leaves the range the scan
    can see.  A deliberately daemonised process is not crewvia's to chase (the
    tmux / herdr backends do not follow descendants either); no freezing is
    added.  An unreadable `/proc` entry or a failed pidfd_open (other than
    "the process is gone") is *unobserved* and refuses the kill.
    """
    held = {}      # pid -> (pidfd, starttime)

    def close_all():
        for fd, _ in held.values():
            try:
                os.close(fd)
            except OSError:
                pass

    fd = _pidfd_open(root_pid)
    if fd is None:
        warn(f"kill: pidfd_open({root_pid}) is not available here — refusing "
             f"to signal by pid (a pid can be recycled). Nothing was killed.")
        return False
    held[root_pid] = (fd, root_start)
    if _rex_start_time(root_pid) != root_start:
        warn(f"kill: pid {root_pid} is not the process that was inspected "
             f"(start time changed). Nothing was killed.")
        close_all()
        return False
    try:
        sid_status, f = _proc_stat_fields(root_pid)
        root_sid = f[3] if sid_status == _PROC_OK and len(f) > 3 else None
        # Only a session leader's session id names a group that is ours.
        if root_sid != str(root_pid):
            root_sid = None

        def live_seeds():
            """Held pids whose pidfd has not terminated *and* whose /proc
            starttime still equals the recorded one.  A pid that ended and was
            recycled by an unrelated process is not a seed — its children are
            not ours."""
            out = set()
            for pid, (hfd, st) in held.items():
                if _pidfd_exited(hfd):
                    continue
                if _rex_start_time(pid) != st:
                    continue
                out.add(pid)
            return out

        def live_root_sid():
            """The session id to match members by — unless the root pid now
            belongs to a different process (then its sid is not ours)."""
            if root_sid is None:
                return None
            now = _rex_start_time(root_pid)
            if now is not None and now != root_start:
                return None
            return root_sid

        def enumerate_more() -> bool:
            tree = _rex_scan_tree(root_pid, live_root_sid(),
                                  known=live_seeds())
            if tree is None:
                return False
            for pid, (_ppid, st) in tree.items():
                if pid in held:
                    if held[pid][1] == st:
                        continue
                    # same pid, different process: the held one ended and the
                    # pid was recycled by something that is in our range.  We
                    # cannot hold both under one key — unobserved: refuse.
                    return False
                cfd = _pidfd_open(pid)
                if cfd is None:
                    err = _PIDFD_OPEN_ERRNO
                    gone_now = (err == errno.ESRCH
                                or _proc_stat_fields(pid)[0] == _PROC_GONE)
                    if gone_now:
                        continue      # it exited: nothing left to signal
                    return False      # could not open it: unobserved
                # open first, then read: if the pid was recycled between the
                # scan and the open, the start time differs.
                if _rex_start_time(pid) != st:
                    os.close(cfd)
                    continue
                held[pid] = (cfd, st)
            return True

        for sig in signals:
            if not enumerate_more():
                warn("kill: /proc could not be scanned for descendants; "
                     "refusing to go on.")
                return False
            if _rex_after_enumerate is not None:
                _rex_after_enumerate()
            ppids = {p: _rex_scan_ppid(p) for p in held}
            order = sorted(held, key=lambda p: -_depth(p, ppids))
            for pid in order:
                _pidfd_signal(held[pid][0], sig)
            deadline = time.monotonic() + grace(sig)
            while time.monotonic() < deadline:
                if all(_pidfd_exited(fd) for fd, _ in held.values()):
                    break
                time.sleep(0.05)
            if all(_pidfd_exited(fd) for fd, _ in held.values()):
                # One last look: a child forked while we waited, and still
                # alive, means the tree is not gone yet.
                late = _rex_scan_tree(root_pid, live_root_sid(),
                                      known=live_seeds())
                if late is None:
                    warn("kill: the final /proc scan failed; the tree is "
                         "not known to be gone.")
                    return False
                # Session members that lost their ancestry chain (re-parented
                # when their parent died) are stragglers too.
                stragglers = [p for p, (_pp, st) in late.items()
                              if p not in held or held[p][1] != st]
                if not stragglers:
                    return True
                if sig == signals[-1]:
                    warn(f"kill: process(es) {sorted(stragglers)} appeared "
                         f"during the last stage and are still alive.")
                    return False
        alive = [p for p, (fd, _) in held.items() if not _pidfd_exited(fd)]
        if alive:
            warn(f"kill: process(es) {sorted(alive)} did not terminate.")
            return False
        return True
    finally:
        close_all()


def _rex_scan_ppid(pid: int) -> Optional[int]:
    status, f = _proc_stat_fields(pid)
    if status != _PROC_OK or len(f) < 2:
        return None
    try:
        return int(f[1])
    except ValueError:
        return None


def _depth(pid, ppids) -> int:
    d, seen = 0, set()
    while pid in ppids and pid not in seen:
        seen.add(pid)
        pid = ppids[pid]
        d += 1
    return d


def _is_descendant_of(pid: int, held) -> bool:
    seen = set()
    while pid and pid not in seen:
        seen.add(pid)
        if pid in held:
            return True
        pid = _rex_scan_ppid(pid) or 0
    return False


def rex_record_ownership(record, *, window_id, block_id=None, repo_root=None):
    """`(ok, reason)` — is this record one *this checkout* wrote for this
    window?  Independent of the server generation, so it stands in front of
    both the normal path and the restarted-server (husk) path: a missing
    record, another checkout's record, another window's handle or a record
    bound to no server vouches for nothing, whatever the generation says.
    """
    if not isinstance(record, dict):
        return False, "there is no spawn record"
    if record.get("backend") != "rex":
        return False, (f"the spawn record was written by the "
                       f"{record.get('backend')!r} backend")
    if block_id is not None and record.get("block_id") != block_id:
        return False, "the spawn record names another block"
    written_by = record.get("checkout")
    if not written_by or str(written_by) != _record_checkout_identity(repo_root):
        return False, "the spawn record was not written by this checkout"
    handle = str(record.get("handle") or "")
    if not handle or not window_id or handle != str(window_id):
        return False, (f"the record's handle {handle!r} is not the window "
                       f"{window_id!r} the block is in now")
    bound = record.get("server")
    if not isinstance(bound, dict):
        return False, "the spawn record names no server"
    if not (str(bound.get("endpoint") or "") and str(bound.get("generation") or "")):
        return False, "the spawn record binds to an incomplete server"
    return True, "the spawn record is this checkout's, for this window"


def rex_worker_provenance(record, *, window_id, server_before, server_after,
                          pid, starttime, ppid, server_pid, repo_root=None):
    """`(ok, reason)` — does the spawn record vouch for this process?

    `may_destroy_pane()` answers "yes" to every name that is not a daemon, so a
    Worker's kill would otherwise be judged by nothing at all.  This compares
    the **record written at spawn time** with what is observed now (not two raw
    observations with each other).  Anything missing is a refusal.

    `server_before` / `server_after` are `(endpoint, generation)` read before
    and after the process pidfd was opened; both must equal the recorded
    binding.  The handle compared is the record's `window_id` — never the
    block id (that mismatch refuses every legitimate kill).
    """
    ok, why = rex_record_ownership(record, window_id=window_id,
                                   repo_root=repo_root)
    if not ok:
        return False, why
    bound = record.get("server")
    want = (str(bound.get("endpoint") or ""), str(bound.get("generation") or ""))
    for label, seen in (("before", server_before), ("after", server_after)):
        if not seen or (str(seen[0]), str(seen[1])) != want:
            return False, (f"the server {label} the process was pinned is "
                           f"{seen!r}, the record is bound to {want!r}")
    child = record.get("child")
    if not isinstance(child, dict):
        return False, "the spawn record carries no child process"
    if child.get("pid") != pid or str(child.get("starttime") or "") != str(starttime):
        return False, (f"the recorded child {child!r} is not pid {pid} "
                       f"(start time {starttime!r})")
    if ppid != server_pid:
        return False, (f"pid {pid} is not a direct child of the server "
                       f"(ppid {ppid}, server {server_pid})")
    return True, "the spawn record matches the process"


#: Variables a Rex server must not be born with *in addition to* herdr's list.
#: Measured on this machine (PR-2, design doc §10.2-7): `~/.bashrc` runs
#: `tmux attach` for an interactive shell when `SSH_CONNECTION` is set, no
#: `$TMUX` and no `$HERDR_ENV`.  The herdr deny list removes `HERDR_ENV`, so a
#: server started from an SSH session would hand every restored login shell a
#: `tmux -u attach -t main` child — the shell is then not an "empty husk" and
#: `spawn` is refused as OCCUPIED (the dispatcher / watchdog respawn with it).
#: Dropping the SSH variables from the *server's* env removes the trigger; the
#: panes themselves need none of them.  (A server that is already running
#: keeps whatever it was born with — see `rex_ensure_server`'s warning.)
_REX_SERVER_ENV_DENY_EXTRA = frozenset({
    "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY",
})
#: Every `HERDR_*` variable (HERDR_PANE_ID / HERDR_TAB_ID / HERDR_WORKSPACE_ID /
#: HERDR_BIN_PATH / HERDR_SOCKET_PATH ...) names the herdr session that started
#: `./crewvia`.  A Rex server that inherits them hands them to every pane, so a
#: Worker believes it is inside herdr.  Prefix match: no list to fall behind.
_REX_SERVER_ENV_DENY_PREFIXES = ("HERDR_",)


def _rex_server_env() -> dict:
    """os.environ without the session-scoped variables (herdr's list + SSH_*).

    A Rex server hands its own environment to every pane (design doc §6.5),
    so it is started with the agent-session variables removed.
    """
    return {
        k: v for k, v in os.environ.items()
        if k not in _HERDR_SERVER_ENV_DENY_EXACT
        and k not in _REX_SERVER_ENV_DENY_EXTRA
        and not k.startswith(_HERDR_SERVER_ENV_DENY_PREFIXES)
        and not k.startswith(_REX_SERVER_ENV_DENY_PREFIXES)
    }


def _rex_server_command(endpoint: Optional[str]):
    """argv that starts a persistent server on `endpoint` (None = Rex's default).

    The default endpoint uses `rex server start` (idempotent, detaches itself).
    An explicit endpoint cannot (`start` has no `--listen`), so it is a
    foreground `rex server run` that `_rex_start_server` detaches.  Under test
    isolation the state dir sits beside the socket and nothing is restored.
    """
    if endpoint is None:
        return ["rex", "server", "start"]
    cmd = ["rex", "server", "run", "--listen", endpoint]
    if _test_isolation_active():
        sock_dir = os.path.dirname(endpoint[len("unix://"):])
        cmd += ["--state-dir", os.path.join(sock_dir, "state"), "--restore=false"]
    return cmd


def _rex_start_server() -> Optional[str]:
    """Start a server; None on success of the *launch*, else the reason.

    Never starts anything when the endpoint is refused.  The caller verifies
    with `_rex_status()`; this only launches (detached, `/dev/null` streams,
    cleaned env, own session — the same shape as `_herdr_start_server`).
    """
    ok, endpoint, problem = _rex_endpoint()
    if not ok:
        return problem
    if shutil.which("rex") is None:
        return "the rex binary was not found on PATH"
    try:
        subprocess.Popen(_rex_server_command(endpoint),
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True,
                         env=_rex_server_env())
    except Exception as exc:  # noqa: BLE001
        return f"rex server could not be launched: {exc}"
    return None


def rex_ensure_server(wait_seconds: float = 10.0):
    """`(ok, message)` — use the server that is there, or start one and verify it.

    * A server is already running: use it.  Its environment cannot be read
      back (and was not made by us), so the message is only a warning that it
      is used as it is.
    * None running: start one with a cleaned env and wait for it to answer.
    * Either way `api_revision` must be one this code was measured against;
      otherwise `(False, reason)` — nothing else is substituted.
    """
    status = _rex_status()
    started = False
    if status is None:
        problem = _rex_start_server()
        if problem is not None:
            return False, problem
        started = True
        deadline = time.time() + wait_seconds
        while time.time() < deadline:
            time.sleep(0.2)
            status = _rex_status()
            if status is not None:
                break
        if status is None:
            return False, (f"rex server did not answer within "
                           f"{wait_seconds:.0f}s after it was started")
    if status["api_revision"] not in _REX_API_REVISIONS:
        return False, (f"rex api_revision {status['api_revision']} is not one "
                       f"this code was measured against "
                       f"{sorted(_REX_API_REVISIONS)}")
    if started:
        return True, "rex server started"
    return True, ("WARNING: a rex server was already running; using it as it "
                  "is (its environment cannot be verified — agent-session "
                  "variables may be inherited by every pane)")


#: Tail window to search for the live `❯` prompt, and the max span of the box
#: below it — mirrors `lib_irc_relay._PROMPT_WINDOW` / `_BOX_MAX_LINES` (same
#: window, same direction). t015 P2: scanning the *whole* screen for the
#: first rule pair from the top picked up a stale, empty box still sitting
#: higher in the scrollback (e.g. a previous redraw) whenever one was on
#: screen above the live box — reporting "empty" (sent) while the live box
#: further down still held unsent text. Searching the tail for the *last*
#: `❯` finds the one live box instead.
_REX_PROMPT_WINDOW = 12
_REX_BOX_MAX_LINES = 8


def _rex_input_box(screen: str):
    """The lines of Claude Code's input box (between the two rules), or None."""
    lines = screen.splitlines()
    tail_start = max(0, len(lines) - _REX_PROMPT_WINDOW)
    prompt = None
    for i in range(len(lines) - 1, tail_start - 1, -1):
        if lines[i].startswith("❯"):
            prompt = i
            break
    if prompt is None or prompt == 0:
        return None
    rule_above = lines[prompt - 1]
    if not (len(rule_above) >= 20 and set(rule_above.strip()) == {"─"}):
        return None
    for j in range(prompt + 1, min(len(lines), prompt + 1 + _REX_BOX_MAX_LINES + 1)):
        line = lines[j]
        if len(line) >= 20 and set(line.strip()) == {"─"}:
            return lines[prompt:j]
    return None


def _verify_sent_via_box(screen: str, text: str) -> bool:
    """Shared ``verify_sent()`` judgement (t019): look only inside Claude
    Code's input box (``_rex_input_box()``) when one is on screen — the
    conversation transcript echoes a submitted message as `❯ <message>` too,
    which the plain `_text_in_input_line()` tail-scan cannot tell apart from
    an unsent one still sitting in the box. Falls back to that tail-scan only
    when no box can be found at all (dialog, spinner redraw).

    Every caller captures a plain-text rendering of the same Claude Code TUI
    (``tmux capture-pane -p`` / ``herdr pane read --source visible`` / Rex
    ``capture --trim`` / hc ``read``), so the box's structure — a `❯` line
    between two horizontal rules — is identical regardless of backend; this
    is the one definition (previously copied between ``RexBackend.
    verify_sent`` and ``HcBackend.verify_sent``, with the base path used by
    Tmux / Herdr left on the tail-scan alone — see ``Mux.verify_sent()``)."""
    box = _rex_input_box(screen)
    if box is None:
        return not _text_in_input_line(
            screen, text, tail_lines=_VERIFY_SENT_TAIL_LINES)
    return text[:30] not in "\n".join(box)


def _rex_input_is_empty(screen: str) -> Optional[bool]:
    """True: the box shows only `❯`.  False: there is anything after it (real
    text *or* the dimmed suggestion — they cannot be told apart from one
    screen; `RexBackend._clear_input` tells them apart by pressing ctrl+u).
    None: no input box on screen."""
    box = _rex_input_box(screen)
    if box is None:
        return None
    if len(box) != 1:
        return False
    return box[0][1:].strip() == ""


#: A permission / choice dialog: the cursor on a numbered option (any number —
#: the cursor may sit on the 2nd choice) plus the
#: dialog's own footer or question.  Both must be present in the screen tail —
#: a bare `❯ 1.` line in task output is not a dialog.
_REX_DIALOG_OPTION_RE = re.compile(r"[❯›]\s*\d{1,2}[.)]\s*\S")
_REX_DIALOG_FOOTER_RE = re.compile(
    r"(enter to confirm|esc to cancel|do you want to|would you like to)",
    re.IGNORECASE)
_REX_TRUST_UNNUMBERED_RE = re.compile(
    r"(?:[❯›]\s*)?no,\s*exit\b[\s\S]{0,60}?yes,?\s*(?:i\s*)?(?:trust\s*this\s*folder|proceed)\b"
    r"|yes,?\s*(?:i\s*)?(?:trust\s*this\s*folder|proceed)\b[\s\S]{0,60}?no,\s*exit\b",
    re.IGNORECASE)
_REX_WORKING_RE = re.compile(r"esc to interrupt", re.IGNORECASE)
_REX_STATE_TAIL_LINES = 30

#: 「入力欄の上のスピナー」= Claude Code が作業中に出す行の唯一の定義 (Rule 5 の
#: `rex_screen_state` と IRC 中継の `lib_irc_relay._is_busy` の両方がこれを呼ぶ。
#: import の向きは lib_irc_relay -> lib_mux。lib_mux は lib_irc_relay を import しない)。
#: 今の Claude Code は作業中でも「esc to interrupt」を出さず、入力欄の罫線より上に
#: スピナー行だけを出すことがある (長い Write の間は罫線との間に空行が 5〜8 行入る)。
#: スピナー行 = 字下げなし (列 0) の記号 + 単語 + `…` + (行末 / ` (` / ` 6m` のような経過時間)。
#: 完了後の `✻ Cooked for 5s` には `…` が無いので形で外れる。記号 (`·` `*` を含む) は
#: アニメーションで回るので外さない。hooks 実行中の `running PostToolUse hooks… (5/6)` も
#: 作業中の印 (字下げ付きで出る場合はスピナー行が上にあるので読み飛ばしで足りる)。
_SPINNER_LINE_RE = re.compile(
    r"(?:[✻✽✶✳✢✦·*] [^\W\d_][\w-]*…(?: \(| \d+[smh]\b|$)"
    r"|running [\w:-]+ hooks…(?: |$))",
    re.IGNORECASE)
#: 末尾この行数だけ見る。空行 8 行 + todo 数行 + 罫線・入力欄・状態行が収まる幅。
#: 古いスクロールバックのスピナー行を拾わないための上限でもある。
SPINNER_WINDOW = 30
_SPINNER_PROMPT_WINDOW = 12


def _is_rule_line(line: str) -> bool:
    return len(line) >= 20 and set(line.strip()) == {"─"}


def spinner_above_input_box(lines) -> bool:
    """True when the live input box has a spinner line right above it.

    Pure.  The input box = the last `❯` line within the tail that has a rule
    above it; no box → False (the caller must not read that as "idle" either).
    From the rule upward, skip blank / indented / `⎿` lines (todo lists, status
    rows) and judge the first column-0 line: only a spinner shape counts, so
    idle-screen prose and `* Next steps…` bullets are not picked up.
    """
    lines = list(lines)
    start = max(0, len(lines) - _SPINNER_PROMPT_WINDOW)
    prompt = None
    for i in range(len(lines) - 1, start - 1, -1):
        if lines[i].startswith("❯"):
            prompt = i
            break
    if prompt is None or prompt == 0 or not _is_rule_line(lines[prompt - 1]):
        return False
    floor = max(0, len(lines) - SPINNER_WINDOW)
    for i in range(prompt - 2, floor - 1, -1):
        line = lines[i].rstrip()
        if not line or line[0].isspace() or line.startswith("⎿"):
            continue
        return bool(_SPINNER_LINE_RE.match(line))
    return False


def rex_screen_state(screen: str) -> str:
    """`blocked` / `working` / `idle` / `unknown` for a captured Claude Code screen.

    Pure.  Order matters: a dialog wins over the spinner line (the spinner can
    stay on screen under a dialog); `working` needs `esc to interrupt` in the
    last lines or a spinner line above the input box (`spinner_above_input_box`); `idle` needs the input box and no spinner.  Anything else —
    including an empty or unreadable capture — is `unknown` so the caller
    skips the notification instead of acting on a guess.
    """
    if not isinstance(screen, str) or not screen.strip():
        return "unknown"
    tail = screen.splitlines()[-_REX_STATE_TAIL_LINES:]
    text = "\n".join(tail)
    if _REX_DIALOG_OPTION_RE.search(text) and _REX_DIALOG_FOOTER_RE.search(text):
        return "blocked"
    # 番号なしの信頼確認ダイアログ (`❯ No, exit` / `Yes, I trust this folder` /
    # `Enter to confirm`)。実物の capture で確認した形。
    if _REX_DIALOG_FOOTER_RE.search(text) and _REX_TRUST_UNNUMBERED_RE.search(text):
        return "blocked"
    if _REX_WORKING_RE.search("\n".join(tail[-8:])):
        return "working"
    if spinner_above_input_box(screen.splitlines()):
        return "working"
    if _rex_input_box(screen) is not None:
        return "idle"
    return "unknown"


#: Serialises `RexBackend.spawn` (uniqueness check + creation), which calls
#: rex and so must NOT run under `_pane_record_lock` (that one is for the
#: instant of a record write).  A separate file in the record directory; a
#: dot-file, so the record sweep never sees it.  Longer than any rex call.
_REX_SPAWN_LOCK_NAME = ".rex-spawn.lock"
_REX_SPAWN_LOCK_TIMEOUT_SECONDS = 120.0


@contextlib.contextmanager
def _rex_spawn_lock(repo_root=None, *, timeout: float,
                    lock_name: str = _REX_SPAWN_LOCK_NAME):
    """Yield whether the spawn lock was taken (False = do not spawn).

    `lock_name` lets herdr take one lock per pane name (same mechanism, other file).
    """
    path = pane_record_dir(repo_root) / lock_name
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fh = open(path, "a+")
    except OSError as exc:
        print(f"[mux] WARNING: cannot open the spawn lock {path}: {exc}",
              file=sys.stderr)
        yield False
        return
    try:
        deadline = time.monotonic() + timeout
        while True:
            try:
                fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                if time.monotonic() >= deadline:
                    yield False
                    return
                time.sleep(0.05)
        try:
            yield True
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)
    finally:
        fh.close()


#: `program_status` (Claude Code が OSC 7501 で報告する状態) の読み方。
#: Rex の block method `com.superlogical.terminal.program_status`。写像は 1 か所:
#: working→working / blocked→blocked / idle・done→idle。
#: **error と知らない値は写さず画面判定に落とす** (state None + reason `status_error` /
#: `status_unknown_value`)。unknown (通知しない側) に倒すと Rule 5 の E 条件 (知らない値は
#: うるさく) と逆で無音になり、利用枠切れ (error で出る) の handle_usage_limit も Rex で
#: 走らなくなる (#406 レビュー)。画面なら入力欄 idle は通知・利用枠切れは同定される。
_PROGRAM_STATUS_MAP = {"working": "working", "blocked": "blocked",
                       "idle": "idle", "done": "idle"}
_PROGRAM_STATUS_APP = "claude-code"
#: 窓ごとに 2 呼び出し (program_status + process)。dispatcher のサイクルを遅くしない短さ。
_PROGRAM_STATUS_TIMEOUT = 3.0


def _is_pos_int(v) -> bool:
    return isinstance(v, int) and not isinstance(v, bool) and v > 0


def program_status_state(status, proc):
    """`(state, reason)`。Pure。state が None のときは使えない (reason = 理由コード)。

    status = `program_status` の応答 (dict)、proc = `process` の応答 (dict)。
    採用するのは root record (id 無し) で effective_app (無ければ app) が claude-code の
    ちょうど 1 件だけ。owner の pid と name が窓の今の前景プロセスと両方一致しなければ
    古い record として使わない (pid は再利用されるので name も比べる)。
    updated_at は見ない: idle の Claude Code は報告をし直さない (実測) ので古さで捨てると
    idle の窓がいつも画面判定に落ちる。
    """
    if not isinstance(status, dict):
        return None, "unreadable"
    records = status.get("records")
    if not isinstance(records, list):
        return None, "bad_shape"
    mine = []
    for r in records:
        if not isinstance(r, dict):
            return None, "bad_shape"
        app = r.get("effective_app", r.get("app"))
        if not isinstance(app, str):
            if app is None:
                continue
            return None, "bad_shape"
        rid = r.get("id")
        if rid is not None and not isinstance(rid, str):
            return None, "bad_shape"
        if app == _PROGRAM_STATUS_APP and not rid:
            mine.append(r)
    if not mine:
        return None, "no_record"
    if len(mine) > 1:
        return None, "ambiguous"
    rec = mine[0]
    state = rec.get("state")
    if not isinstance(state, str) or not state:
        return None, "bad_shape"
    owner = rec.get("owner")
    if not isinstance(owner, dict) or not _is_pos_int(owner.get("pid")) \
            or not isinstance(owner.get("name"), str) or not owner["name"]:
        return None, "no_owner"
    fg = proc.get("foreground") if isinstance(proc, dict) else None
    if not isinstance(fg, dict) or not _is_pos_int(fg.get("pid")) \
            or not isinstance(fg.get("name"), str) or not fg["name"]:
        return None, "no_foreground"
    if owner["pid"] != fg["pid"] or owner["name"] != fg["name"]:
        return None, "owner_mismatch"
    if state == "error":
        return None, "status_error"
    mapped = _PROGRAM_STATUS_MAP.get(state)
    if mapped is None:
        return None, "status_unknown_value"
    return mapped, "ok"


_PROGRAM_STATUS_LOGGED = set()


class RexBackend(_Backend):
    """Rex backend — see knowledge/rex-mux-backend.md.

    session `CREWVIA_REX_SESSION` (default `crewvia`) holds one window per
    name; the **block id in the spawn record** is the identity, the label is a
    cross-check.  `state()` reads Claude Code's `program_status` first and falls
    back to the screen (`rex_screen_state`).
    """

    BACKEND_NAME = "rex"

    # -- plumbing ----------------------------------------------------------

    def _guard(self, verb: str, name: str) -> None:
        _guard_test_isolation(self.BACKEND_NAME, verb, name,
                              _rex_session_label())
        ok, _ep, problem = _rex_endpoint()
        if not ok and _test_isolation_active():
            raise MuxTestIsolationError(
                f"[mux:rex] refusing {verb}({name!r}) under test isolation: "
                f"{problem}. Nothing was executed.")

    def server_identity(self):
        status = _rex_status()
        if status is None:
            return None
        return status["endpoint"], _rex_generation(status)

    def available(self) -> bool:
        if shutil.which("rex") is None:
            return False
        ok, _ep, problem = _rex_endpoint()
        if not ok:
            self._warn(problem)
            return False
        status = _rex_status()
        if status is None:
            return False
        if status["api_revision"] not in _REX_API_REVISIONS:
            self._warn(
                f"rex api_revision {status['api_revision']} is not one this "
                f"code was measured against {sorted(_REX_API_REVISIONS)}; "
                f"not using it (no other backend is substituted)")
            return False
        return True

    def server_running(self) -> bool:
        return _rex_status() is not None

    def _program_status(self, name: str, block_id: str):
        """`(state, reason)` from `program_status`; state None = use the screen."""
        res = _rex_run(["block", "call", "program_status", "{}", "-b", block_id],
                       timeout=_PROGRAM_STATUS_TIMEOUT)
        if res is not None and res.timed_out:
            return None, "timeout"
        status = _rex_json(res)
        if status is None:
            return None, "unavailable"
        res = _rex_run(["block", "call", "process", "{}", "-b", block_id],
                       timeout=_PROGRAM_STATUS_TIMEOUT)
        if res is not None and res.timed_out:
            return None, "timeout"
        return program_status_state(status, _rex_json(res))

    def agent_status(self, name: str) -> Optional[str]:
        """`program_status` の写像 (`working` / `blocked` / `idle`)。使えなければ None。

        画面には落とさない (`state()` との違い)。`_program_status` の写像と owner 照合を
        そのまま使う。例外・timeout・pane_not_found はすべて None。
        """
        try:
            ids = self._resolve(name)
            if ids is None:
                return None
            state, _reason = self._program_status(name, ids["block_id"])
        except Exception:  # noqa: BLE001 — 読めない = 知らない
            return None
        return state if state in ("working", "blocked", "idle") else None

    def state(self, name: str) -> str:
        """Agent state: `program_status` (OSC 7501) first, else the screen.

        Rule 5 in dispatcher.sh is the only reader (the watchdog never calls
        it).  `program_status_state` maps the Claude Code record; when there is
        no usable record (empty / unreadable / timeout / wrong shape / owner
        does not match the foreground process) the answer comes from `capture`
        via `rex_screen_state()`.  The fallback is logged once per reason per
        process.  A window's own program can write OSC 7501, so an agent can
        claim `working` falsely; the Worker is inside the trust boundary and
        the watchdog max is the last net.
        """
        ids = self._resolve(name)
        if ids is None:
            state, reason = None, "pane_not_found"
        else:
            state, reason = self._program_status(name, ids["block_id"])
        if state is not None:
            return state
        if reason not in _PROGRAM_STATUS_LOGGED:
            _PROGRAM_STATUS_LOGGED.add(reason)
            self._warn(f"state({name!r}): program_status not used ({reason}); "
                       f"reading the screen instead")
        if ids is None:
            return rex_screen_state(self.capture(name))
        # 解決済みの block id をそのまま使う (capture(name) は _resolve をやり直す)
        self._guard("capture", name)
        return rex_screen_state(self._capture_block(ids["block_id"]))

    # -- ids ---------------------------------------------------------------

    def _session_ids(self):
        """`(ids, error)` — session ids whose label is the configured one."""
        data = _rex_json(_rex_run(["ls", "--json"]))
        sessions = data.get("sessions") if data else None
        if not isinstance(sessions, list):
            return [], "sessions could not be listed"
        label = _rex_session_label()
        ids = []
        for s in sessions:
            if not isinstance(s, dict) or not isinstance(s.get("session_id"), str):
                return [], "a session entry was unreadable"
            if s.get("label") == label:
                ids.append(s["session_id"])
        return ids, None

    def _blocks(self, session_id: str):
        """The session's block entries, or None when unreadable."""
        data = _rex_json(_rex_run(["block", "ls", "-s", session_id, "--json"]))
        blocks = data.get("blocks") if data else None
        if not isinstance(blocks, list):
            return None
        out = []
        for b in blocks:
            if not isinstance(b, dict) or not isinstance(b.get("block_id"), str):
                return None
            out.append({"block_id": b["block_id"],
                        "label": b.get("label") if isinstance(b.get("label"), str) else "",
                        "window_id": b.get("window_id") if isinstance(b.get("window_id"), str) else ""})
        return out

    def _process(self, block_id: str):
        """`("ok", obj)` / `("gone", None)` / `("unreadable", None)`."""
        res = _rex_run(["block", "call", "process", "{}", "-b", block_id])
        if _rex_not_found(res):
            return "gone", None
        data = _rex_json(res)
        if not isinstance(data, dict):
            return "unreadable", None
        child = data.get("child")
        if child is not None:
            # a child must be well formed; a malformed one is not "no child"
            return (("ok", data) if self._child_of(data) is not None
                    else ("unreadable", None))
        # No child: only a positive "the shell exited" (a real last_exit)
        # counts as ended.  `{}` / null / wrong types prove nothing.
        last = data.get("last_exit")
        if isinstance(last, dict) and last:
            return "ok", data
        return "unreadable", None

    @staticmethod
    def _child_of(proc):
        """The `child` object with an int pid, or None."""
        child = proc.get("child") if isinstance(proc, dict) else None
        if isinstance(child, dict):
            pid = child.get("pid")
            if isinstance(pid, int) and not isinstance(pid, bool) and pid > 0:
                return child
        return None

    def _resolve(self, name: str):
        """`{record, block_id, window_id, session_id}` for `name`, or None.

        Name -> **record** -> block id.  The label is only checked: the block
        the record names must still carry this name's label, so a block
        somebody else created under the same label is never reached, and a
        renamed one is not mistaken for ours.
        """
        record = read_pane_record(name)
        if not isinstance(record, dict) or record.get("backend") != "rex":
            return None
        block_id = record.get("block_id")
        session_id = record.get("session_id")
        if not isinstance(block_id, str) or not block_id \
                or not isinstance(session_id, str) or not session_id:
            return None
        blocks = self._blocks(session_id)
        if blocks is None:
            return None
        for b in blocks:
            if b["block_id"] == block_id:
                if b["label"] != _pane_name(name):
                    self._warn(f"{name!r}: the recorded block now has label "
                               f"{b['label']!r}; not treating it as ours")
                    return None
                return {"record": record, "block_id": block_id,
                        "window_id": b["window_id"], "session_id": session_id}
        return None

    def record_existence(self, name: str, record: dict,
                         timeout: Optional[float] = None) -> str:
        """Asked by the id in the record, on the generation the record names.

        The server's `instance_id` is read before **and** after the question;
        a server that changed (or cannot be read) in between makes any answer —
        including "not found" — worthless, because a restored server hands the
        same block id back (design doc §4).
        """
        bound = record.get("server") if isinstance(record, dict) else None
        block_id = record.get("block_id") if isinstance(record, dict) else None
        if not isinstance(bound, dict) or not isinstance(block_id, str) or not block_id:
            return PANE_UNOBSERVED
        want = str(bound.get("generation") or "")
        t = 5.0 if timeout is None else max(timeout, 0.1)
        before = _rex_run(["server", "status", "--json"], timeout=t)
        if before is not None and before.timed_out:
            return PANE_UNANSWERED
        b = _rex_status_from(before)
        if b is None or _rex_generation(b) != want:
            return PANE_UNOBSERVED
        res = _rex_run(["block", "inspect", block_id, "--json"], timeout=t)
        if res is not None and res.timed_out:
            return PANE_UNANSWERED
        after = _rex_run(["server", "status", "--json"], timeout=t)
        a = _rex_status_from(after)
        if a is None or _rex_generation(a) != want:
            return PANE_UNOBSERVED
        if res is not None and res.rc == 0:
            return PANE_EXISTS
        if _rex_not_found(res):
            return PANE_GONE
        return PANE_UNOBSERVED

    # -- spawn -------------------------------------------------------------

    def _ensure_session(self):
        """The one session id, creating it if there is none.  None on doubt
        (unreadable, or more than one session with the label)."""
        ids, err = self._session_ids()
        if err:
            self._warn(err)
            return None
        if len(ids) > 1:
            self._warn(f"{len(ids)} sessions are labelled "
                       f"{_rex_session_label()!r}; refusing to pick one")
            return None
        if ids:
            return ids[0]
        data = _rex_json(_rex_run(
            ["new", _rex_session_label(), "--cwd",
             os.environ.get("CREWVIA_REPO_ROOT") or str(_SCRIPTS_DIR.parent),
             "--json"]))
        sid = data.get("session_id") if data else None
        if not isinstance(sid, str) or not sid:
            self._warn("creating the session failed")
            return None
        return sid

    def _husk_state(self, proc) -> str:
        """`PANE_IDLE` / `PANE_LIVE` / `PANE_UNKNOWN` for a `process` answer."""
        if not isinstance(proc, dict):
            return PANE_UNKNOWN
        child = self._child_of(proc)
        if child is None:
            return PANE_IDLE if proc.get("last_exit") is not None else PANE_UNKNOWN
        name = child.get("name")
        if not isinstance(name, str) or not name:
            return PANE_UNKNOWN
        if name.lstrip("-") not in _SHELL_PROCESS_NAMES:
            return PANE_LIVE
        # A bare shell only: a restored login shell's cmdline is exactly
        # `-bash\0` (measured, design doc §5.3).  `exec bash -c '...'` or a
        # script keeps the comm "bash" but is a program, not an idle shell;
        # an unreadable cmdline proves nothing.
        argv = _process_argv(child["pid"])
        if argv is None:
            return PANE_UNKNOWN
        if len(argv) != 1 or os.path.basename(argv[0]).lstrip("-") \
                not in _SHELL_PROCESS_NAMES:
            return PANE_LIVE
        kids = _live_children(child["pid"])
        if kids is None:
            return PANE_UNKNOWN
        return PANE_LIVE if kids else PANE_IDLE

    def _record_spawn(self, name, sid, block_id, window_id, status, child) -> bool:
        # The record binds the block to the server generation read *before*
        # `rex run`.  Re-read it now: if the server restarted in between, the
        # block belongs to another generation and must not be called managed.
        now = _rex_status()
        if now is None or _rex_generation(now) != _rex_generation(status):
            self._warn(f"spawn {name!r}: the rex server changed while the "
                       f"block was being created; no record is written and "
                       f"the block is unmanaged (block_id={block_id}, "
                       f"window_id={window_id}) — close it by hand")
            return False
        start = _rex_start_time(child["pid"]) if child else None
        if not (child and start):
            self._warn(f"spawn {name!r}: the child's start time could not be "
                       f"read; no record is written and the block is "
                       f"unmanaged (block_id={block_id}, "
                       f"window_id={window_id}) — close it by hand")
            return False
        extra = {"block_id": block_id, "window_id": window_id,
                 "session_id": sid, "instance_id": status["instance_id"],
                 "child": {"pid": child["pid"], "starttime": start}}
        ok = write_pane_record(name, self.BACKEND_NAME, window_id,
                               pane_id=block_id,
                               server=(status["endpoint"],
                                       _rex_generation(status)),
                               extra=extra)
        if not ok:
            self._warn(f"spawn {name!r}: the spawn record could not be "
                       f"written; the block is running but unmanaged "
                       f"(block_id={block_id}, window_id={window_id}) — "
                       f"close it by hand")
        return bool(ok)

    def _wait_for_child(self, block_id: str, seconds: float = 5.0):
        deadline = time.monotonic() + seconds
        while True:
            state, proc = self._process(block_id)
            child = self._child_of(proc) if state == "ok" else None
            if child is not None or time.monotonic() >= deadline:
                return child
            time.sleep(0.1)

    def spawn(self, name: str, cmd: str, cwd: Optional[str] = None) -> bool:
        self._guard("spawn", name)
        self.last_spawn_refusal = None
        status = _rex_status()
        if status is None or status["api_revision"] not in _REX_API_REVISIONS:
            self._warn(f"spawn {name!r}: the rex server is not readable or "
                       f"its api_revision is not a measured one")
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        pname = _pane_name(name)
        # The uniqueness check and the creation are one stretch under the
        # record lock; not being able to take it means no spawn (a duplicate
        # is worse than a failure).  Other lock waiters can wait this long.
        with _rex_spawn_lock(timeout=_REX_SPAWN_LOCK_TIMEOUT_SECONDS) as locked:
            if not locked:
                self._warn(f"spawn {name!r}: the spawn lock could not be "
                           f"taken (another spawn is running?); not spawning")
                return False
            sid = self._ensure_session()
            if sid is None:
                self.last_spawn_refusal = SPAWN_UNREADABLE
                return False
            blocks = self._blocks(sid)
            if blocks is None:
                self.last_spawn_refusal = SPAWN_UNREADABLE
                return False
            live = []     # same label, and something (or unknown) in it
            for b in (x for x in blocks if x["label"] == pname):
                state, proc = self._process(b["block_id"])
                if state == "gone":
                    continue
                if state == "ok" and self._child_of(proc) is None \
                        and proc.get("last_exit") is not None:
                    continue          # a shell: not counted (design doc §3.3)
                live.append((b, state, proc))
            # The record comes before the label (design doc §3.3): a block the
            # record names that is still alive must not be left behind by a
            # rename or a changed CREWVIA_REX_SESSION, whatever its session.
            raw = load_json_store(pane_record_path(name))
            if is_unreadable(raw) and not is_missing(raw):
                # "absent" and "cannot be read / broken" are different: the
                # latter may be the record of a live block (r8 F2).
                self._warn(f"spawn {name!r}: the spawn record could not be "
                           f"read; not spawning")
                self.last_spawn_refusal = SPAWN_UNREADABLE
                return False
            record = None if is_unreadable(raw) else raw
            rec_bid = (record.get("block_id")
                       if isinstance(record, dict)
                       and record.get("backend") == "rex" else None)
            if isinstance(rec_bid, str) and rec_bid \
                    and rec_bid not in [b["block_id"] for b, _s, _p in live]:
                rstate, rproc = self._process(rec_bid)
                if rstate == "unreadable":
                    self._warn(f"spawn {name!r}: the recorded block "
                               f"{rec_bid} could not be read; not spawning")
                    self.last_spawn_refusal = SPAWN_UNREADABLE
                    return False
                if rstate == "ok" and not (
                        self._child_of(rproc) is None
                        and rproc.get("last_exit") is not None):
                    self._warn(f"spawn {name!r}: the recorded block "
                               f"{rec_bid} is alive (renamed or in another "
                               f"session); not overwriting its record")
                    self.last_spawn_refusal = SPAWN_OCCUPIED
                    return False
            if len(live) > 1:
                self._warn(f"spawn {name!r}: {len(live)} live blocks carry "
                           f"the label {pname!r} — ambiguous, refusing")
                self.last_spawn_refusal = SPAWN_UNREADABLE
                return False
            if live:
                return self._respawn_in_husk(name, cmd, sid, status, *live[0],
                                             cwd=cwd)
            return self._run_new_block(name, cmd, sid, status, cwd)

    def _run_new_block(self, name, cmd, sid, status, cwd=None) -> bool:
        pname = _pane_name(name)
        if not self._pre_launch_ok(name):
            return False
        run = ["run", "-s", sid, "--label", pname, "--focus=false",
               "--json"]
        if cwd:
            run += ["--cwd", cwd]
        data = _rex_json(_rex_run(run + ["--", "bash", "-c", cmd]))
        ids = data.get("block_ids") if data else None
        window_id = data.get("window_id") if data else None
        if not (isinstance(ids, list) and ids and isinstance(ids[0], str)
                and isinstance(window_id, str) and window_id):
            self._warn(f"spawn {name!r}: rex run failed")
            return False
        _rex_run(["window", "rename", window_id, pname, "-s", sid])
        child = self._wait_for_child(ids[0])
        if child is None:
            self._warn(f"spawn {name!r}: no child process was seen in the "
                       f"new block; no record is written and the block is "
                       f"unmanaged (block_id={ids[0]}, window_id={window_id})"
                       f" — close it by hand")
            return False
        return self._record_spawn(name, sid, ids[0], window_id, status,
                                  child)

    def _respawn_in_husk(self, name, cmd, sid, status, block, state, proc,
                         cwd=None) -> bool:
        record = read_pane_record(name)
        if state != "ok":
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        occupant = self._husk_state(proc)
        if occupant != PANE_IDLE:
            self.last_spawn_refusal = (SPAWN_OCCUPIED if occupant == PANE_LIVE
                                       else SPAWN_UNREADABLE)
            return False
        ok, why = rex_record_ownership(
            record, window_id=str(block.get("window_id") or ""),
            block_id=block["block_id"])
        if not ok:
            self._warn(f"spawn {name!r}: an idle shell carries the label but "
                       f"{why}; not reusing it")
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        self._warn(f"spawn {name!r}: block {block['block_id']} is an idle "
                   f"shell (rex restart?) — ending it and launching a new one")
        # Nothing is typed into the shell (its input box cannot be shown
        # empty).  The shell is ended through the ordinary husk kill path
        # (pidfd SIGHUP, record + server generation checked), the end is
        # confirmed, and a normal `rex run` makes a new block.  The old block
        # is never `block close`d; the record is rewritten with the new id.
        if not self._kill_impl(name, forget=False, require_husk=True):
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        state, after = self._process(block["block_id"])
        if state == "unreadable" or (
                state == "ok" and self._child_of(after) is not None):
            self._warn(f"spawn {name!r}: could not confirm the old shell "
                       f"ended; not launching")
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        return self._run_new_block(name, cmd, sid, status, cwd)

    # -- send / keys / capture / list -------------------------------------

    def _capture_block(self, block_id: str) -> str:
        res = _rex_run(["capture", "-b", block_id, "--trim"])
        return res.out if res is not None and res.rc == 0 else ""

    def send(self, name: str, text: str) -> bool:
        """Type `text` and press Enter — only into a verifiably empty input.

        Rex has no "run" for an existing block: text and Enter are separate
        calls.  Order: wait for `❯` -> make sure the input box is empty
        (repeating ctrl+u, which removes one line per press and the line break
        with the next one — measured: 2 presses per extra line) -> `send` ->
        `enter` -> if the text is still in the input line, one more Enter.
        If the box cannot be shown empty, **no Enter is sent** (a leftover
        merged with new text is submitted as one message — design doc §6.3).
        """
        self._guard("send", name)
        if not text:
            self._warn(f"send {name!r}: empty text")
            return False
        if len(text.encode("utf-8")) > _REX_MAX_SEND_BYTES:
            self._warn(f"send {name!r}: text is {len(text.encode('utf-8'))} "
                       f"bytes (limit {_REX_MAX_SEND_BYTES}); not sent")
            return False
        ids = self._resolve(name)
        if ids is None:
            self._warn(f"send {name!r}: pane not found")
            return False
        bid = ids["block_id"]
        # Only a block whose foreground is a live program gets keystrokes: a
        # bare shell (PANE_IDLE, e.g. after a rex restart with the old input
        # box still on screen), an unreadable process or a missing child is
        # refused (r8 F1).  No screen parsing is involved.
        pstate, proc = self._process(bid)
        if pstate != "ok" or self._husk_state(proc) != PANE_LIVE:
            self._warn(f"send {name!r}: the block's foreground is not a "
                       f"verifiably live program (idle shell / unreadable); "
                       f"nothing was sent")
            return False
        deadline = time.time() + 5.0
        while True:
            screen = self._capture_block(bid)
            if any(l.startswith("❯") for l in screen.splitlines()[-12:]):
                break
            if time.time() >= deadline:
                self._warn(f"send {name!r}: '❯' not found after 5s (pane "
                           f"busy) — sending best-effort")
                break
            time.sleep(0.5)
        if not self._clear_input(bid):
            self._warn(f"send {name!r}: the input box could not be shown "
                       f"empty; nothing was sent")
            return False
        res = _rex_run(["send", "-b", bid, "--", text])
        if res is None or res.rc != 0:
            self._warn(f"send {name!r}: rex send failed")
            return False
        time.sleep(0.1)
        res = _rex_run(["send-key", "-b", bid, "enter"])
        if res is None or res.rc != 0:
            self._warn(f"send {name!r}: Enter failed")
            return False
        time.sleep(0.1)
        if _text_in_input_line(self._capture_block(bid), text):
            _rex_run(["send-key", "-b", bid, "enter"])
        return True

    def _clear_input(self, block_id: str) -> bool:
        """True only once an input box was *seen* empty.  An unreadable
        capture or a screen with no recognisable box is not permission to
        send (it may be a restored shell or leftover text).

        A one-line box with something after `❯` is either typed text or
        Claude Code's suggestion (any wording — no prefix is assumed).  ctrl+u
        tells them apart: typed text changes (is removed), the suggestion does
        not.  A one-line box that stays *identical* after ctrl+u is therefore
        the suggestion = empty.  A multi-line box is never a suggestion.
        Residual window (design doc §6): a UI that ignores ctrl+u (frozen) and
        holds real one-line text would be read as a suggestion."""
        for _ in range(16):
            box = _rex_input_box(self._capture_block(block_id))
            if box is not None and len(box) == 1 and box[0][1:].strip() == "":
                return True
            if box is not None:
                # ctrl+e first: with the cursor at line start ctrl+u deletes
                # nothing (real text would then look like a suggestion).  If
                # ctrl+e accepted the suggestion, ctrl+u clears it -> empty.
                res = _rex_run(["send-key", "-b", block_id, "ctrl+e",
                                "ctrl+u"])
                if res is not None and res.rc == 0:
                    time.sleep(0.15)
                    after = _rex_input_box(self._capture_block(block_id))
                    if after is not None and len(box) == 1 and after == box:
                        return True       # ctrl+u changed nothing: suggestion
                    continue
            time.sleep(0.15)
        box = _rex_input_box(self._capture_block(block_id))
        return box is not None and len(box) == 1 and box[0][1:].strip() == ""

    def keys(self, name: str, keys: List[str]) -> bool:
        self._guard("keys", name)
        translated, unknown = translate_keys(keys, self.BACKEND_NAME)
        if unknown:
            self._warn(f"keys {name!r}: refusing unknown key name(s) {unknown!r}")
            return False
        ids = self._resolve(name)
        if ids is None:
            self._warn(f"keys {name!r}: pane not found")
            return False
        res = _rex_run(["send-key", "-b", ids["block_id"], *translated])
        if res is None or res.rc != 0:
            self._warn(f"keys {name!r}: send-key failed")
            return False
        return True

    def verify_sent(self, name: str, text: str) -> bool:
        """True when `text` is no longer sitting in Claude's *input box*.

        The base heuristic accepts any `❯` line in the screen tail as "the
        input line".  Claude Code echoes a submitted message in the transcript
        as `❯ <message>` too, so a kickoff that was delivered (and is short
        enough to fit in the 30-char prefix, i.e. the Director's) was reported
        as "not confirmed" x3 + ERROR.  Rex has the real input box (the lines
        between the two rules), so look only there.  No input box on screen
        (a dialog, a spinner redraw) -> fall back to the base judgement.
        """
        screen = self.capture(name)
        if not screen:
            return False
        return _verify_sent_via_box(screen, text)

    def capture(self, name: str) -> str:
        self._guard("capture", name)
        ids = self._resolve(name)
        if ids is None:
            self._warn(f"capture {name!r}: pane not found")
            return ""
        return self._capture_block(ids["block_id"])

    def capture_styled(self, name: str) -> Optional[str]:
        self._guard("capture", name)
        ids = self._resolve(name)
        if ids is None:
            return None
        res = _rex_run(["capture", "-b", ids["block_id"], "--trim",
                        "--format=vt"])
        return res.out if res is not None and res.rc == 0 and res.out else None

    def list(self, suffix: Optional[str] = None) -> List[str]:
        ids, err = self._session_ids()
        if err or len(ids) != 1:
            if not err and len(ids) > 1:
                self._warn("more than one session carries the label; list is empty")
            return []
        blocks = self._blocks(ids[0])
        if blocks is None:
            return []
        prefix = _pane_prefix()
        labels = [b["label"] for b in blocks
                  if b["label"] and b["label"] != "shell"
                  and b["label"].startswith(prefix)]
        seen, dup = set(), set()
        for l in labels:
            (dup if l in seen else seen).add(l)
        for l in sorted(dup):
            self._warn(f"list: the label {l!r} is carried by more than one "
                       f"block — ambiguous (both are listed)")
        names = [_caller_name(l) for l in labels]
        if suffix:
            names = [n for n in names if n.endswith(suffix)]
        return names

    # -- pid / inspect / kill ---------------------------------------------

    def _facts(self, name: str):
        """`(facts, reason)`; facts = resolve() + process + child + server."""
        ids = self._resolve(name)
        if ids is None:
            return None, "pane not found"
        state, proc = self._process(ids["block_id"])
        if state == "gone":
            return None, "block is gone"
        if state != "ok":
            return None, "process info is unreadable"
        ids["proc"] = proc
        ids["child"] = self._child_of(proc)
        return ids, None

    def _inspect_pane_full(self, name: str):
        self._guard("pid", name)
        facts, why = self._facts(name)
        if facts is None:
            self._warn(f"pid {name!r}: {why}")
            return None, None, self.server_identity()
        child = facts["child"]
        return (facts["window_id"] or None,
                child["pid"] if child else None, self.server_identity())

    def _inspect_pane(self, name: str):
        handle, pid, _server = self._inspect_pane_full(name)
        return handle, pid

    def pid(self, name: str) -> Optional[int]:
        return self._inspect_pane(name)[1]

    def _judge(self, name, facts, status0, status1, st, *, advisory=False):
        """`(mode, reason)`; mode is "normal" / "husk" / None (refused)."""
        child = facts["child"]
        pid = child["pid"]
        record = facts["record"]
        server0 = (status0["endpoint"], _rex_generation(status0))
        server1 = (status1["endpoint"], _rex_generation(status1)) if status1 else None
        ppid = _rex_scan_ppid(pid)
        if ppid is None or st is None:
            return None, f"pid {pid} could not be read from /proc"
        if ppid != status0["pid"]:
            return None, (f"pid {pid} is not a direct child of the server "
                          f"(ppid {ppid}, server {status0['pid']})")
        # Ownership first, for both paths: no record / another checkout's
        # record / another window / no bound server is never a husk.
        ok, why = rex_record_ownership(record, window_id=facts["window_id"],
                                       block_id=facts.get("block_id"))
        if not ok:
            return None, why
        bound = record["server"]
        same_generation = (str(bound.get("endpoint") or ""),
                           str(bound.get("generation") or "")) == server0
        if same_generation:
            ok, why = rex_worker_provenance(
                record, window_id=facts["window_id"], server_before=server0,
                server_after=server1 if not advisory else server0,
                pid=pid, starttime=st, ppid=ppid, server_pid=status0["pid"])
            if not ok:
                return None, why
            if name in DAEMON_PANE_NAMES:
                ok, why = may_destroy_pane(name, self.BACKEND_NAME,
                                           facts["window_id"], pid,
                                           server=server0)
                if not ok:
                    return None, why
            return "normal", why
        # --- the server restarted since the record was written -----------
        if self._husk_state(facts["proc"]) != PANE_IDLE:
            return None, ("the server has restarted since this block was "
                          "spawned and what runs in it is not a bare shell "
                          "with no children — refusing (use --force)")
        if name in DAEMON_PANE_NAMES:
            ok, why = may_destroy_pane(name, self.BACKEND_NAME,
                                       facts["window_id"], pid,
                                       server=server0)
            if not ok:
                return None, why
        return "husk", "an empty shell restored by a server restart"

    def may_destroy(self, name: str):
        self._guard("pid", name)
        facts, why = self._facts(name)
        if facts is None:
            return False, why
        if facts["child"] is None:
            return True, "nothing runs in the block"
        status0 = _rex_status()
        if status0 is None:
            return False, "the rex server could not be read"
        mode, why = self._judge(name, facts, status0, status0,
                                _rex_start_time(facts["child"]["pid"]),
                                advisory=True)
        return mode is not None, why

    def kill(self, name: str, *, allow_foreign: bool = False) -> bool:
        return self._kill_impl(name, allow_foreign=allow_foreign)

    def _kill_impl(self, name: str, *, allow_foreign: bool = False,
                   forget: bool = True, require_husk: bool = False) -> bool:
        """End what runs in `name`'s block by signalling its processes.

        `forget=False` leaves the record on disk (the husk rebuild in `spawn`
        rewrites it with the new block id); `require_husk=True` refuses
        anything but the "empty shell restored by a server restart" mode.

        **Never `block close`.**  A restored block keeps its id, and `close`
        cannot be told "only if it is the process I inspected" (design doc
        §5.1), so the destruction is a pidfd signal on the inspected process
        and its descendants.  No pidfd -> refused.  The block (a shell, if one
        is left) is not touched.
        """
        self._guard("kill", name)
        judged = read_pane_record(name)
        if allow_foreign:
            self._warn_forced_bypass(name)
        facts, why = self._facts(name)
        if facts is None:
            self._warn(f"kill {name!r}: {why}")
            return False
        child = facts["child"]
        if child is None:
            self._warn(f"kill {name!r}: nothing runs in the block; it is left "
                       f"as it is (crewvia never closes a block). Processes "
                       f"the vanished root left behind are not tracked "
                       f"(design doc §5.2 — nothing binds them to this block); "
                       f"check for stragglers by hand if the Worker ran "
                       f"background jobs")
            if forget:
                self._forget_record(name, judged)
            return not require_husk
        pid = child["pid"]
        status0 = _rex_status()
        if status0 is None:
            self._warn(f"kill {name!r}: refused — the rex server could not be "
                       f"read. Nothing was killed.")
            return False
        fd = _pidfd_open(pid)
        if fd is None:
            self._warn(f"kill {name!r}: refused — no pidfd for pid {pid} "
                       f"(unsupported here); a pid-addressed signal could hit "
                       f"a recycled pid. Nothing was killed.")
            return False
        try:
            st = _rex_start_time(pid)       # read AFTER the pidfd is held
            status1 = _rex_status()
            if status1 is None or _rex_generation(status1) != _rex_generation(status0):
                self._warn(f"kill {name!r}: refused — the server changed while "
                           f"the process was being pinned. Nothing was killed.")
                return False
            if allow_foreign:
                mode = "normal"
                ppid = _rex_scan_ppid(pid)
                if st is None or ppid != status0["pid"]:
                    self._warn(f"kill {name!r}: refused even with --force — "
                               f"pid {pid} is not a direct child of the server.")
                    return False
            else:
                mode, why = self._judge(name, facts, status0, status1, st)
                if mode is None:
                    self._warn(f"kill {name!r}: refused — {why}. Nothing was "
                               f"killed. Use `lib_daemon_watch.py restart "
                               f"{name} --force` when you mean to take it over.")
                    return False
            if require_husk and mode != "husk":
                self._warn(f"kill {name!r}: refused — not an empty restored "
                           f"shell. Nothing was killed.")
                return False
        finally:
            os.close(fd)      # _rex_destroy_tree opens its own, verified one
        signals = ((signal.SIGHUP,) if mode == "husk"
                   else (signal.SIGHUP, signal.SIGTERM, signal.SIGKILL))
        ok = _rex_destroy_tree(
            pid, st, signals=signals,
            grace=_rex_grace,
            warn=lambda m: self._warn(f"{name!r}: {m}"))
        if not ok:
            return False
        if forget:
            self._forget_record(name, judged)
        return True

    # -- attach ------------------------------------------------------------

    def attach(self, name: str) -> bool:
        ids = self._resolve(name)
        if ids is None or not ids["window_id"]:
            return False
        res = _rex_run(["focus", ids["window_id"]])
        return res is not None and res.rc == 0

    def attach_cmd(self, name: str) -> Optional[List[str]]:
        # Measured (PR-2, rex 0.0.1793390926): the `rex` CLI has no terminal
        # client — bare `rex` prints help and there is no `attach`.  A person
        # enters a session with Rex.app, so there is nothing to `exec` into.
        # `attach()` focuses the window for a connected Rex app instead.
        return None


# ---------------------------------------------------------------------------
# hc (herdr-core) backend — knowledge/herdr-core-mux-backend.md
# ---------------------------------------------------------------------------
#
# Opt-in with CREWVIA_MUX=hc / config mode: hc.  Does not change TmuxBackend /
# HerdrBackend / RexBackend behaviour at all (design doc §4.4) — this is a
# fourth, independent backend class plus one shared-code change elsewhere
# (`Mux.verify_sent()`'s isinstance check, §10-5).
#
# hc's one load-bearing fact (design doc §3.0): a "finished" terminal is kept
# until `hc rm`, and its `name` can be reused by a new spawn **while the old,
# finished one is still sitting there** — `name`-based lookups always resolve
# to the most recently created terminal.  So every verb that identifies a
# *specific* terminal (kill / pid / state / record_existence / may_destroy)
# addresses it by hc's `address` (`t7`, …) — spawn-stable, never reused until
# `hc rm` — recorded as `handle` in the spawn record exactly like a tmux
# `@window_id` or a herdr `tab_id` (§3.4).  `send` / `keys` / `capture` /
# `attach_cmd` use whichever target `_target()` already has (record's handle,
# or the lower-cased pane name for a first resolution) — hc accepts either
# in the same argument position (§3.4 point 5) and the cost of being wrong
# there is small (a `name_taken` collision cannot happen while the old
# terminal is live, and a stale answer is not destructive).
#
# Two decisions this file does **not** implement, left to a later PR per the
# design doc's own "決めること" (§10):
#   - `state()`'s "error" value (hc-only; no existing backend has it) is
#     returned as-is.  dispatcher.sh's Rule 5 has no branch for it yet, so it
#     is silently treated as not-A/not-B (no notification) until a follow-up
#     task wires it in — additive, and does not touch the other backends.
#   - `may_destroy()` / `kill()` for dispatcher/watchdog's own hc pane is left
#     on the shared, fail-closed `_Backend.may_destroy()` path (§10-6): a
#     *finished* dispatcher/watchdog terminal cannot be killed without
#     `--force`.  Safe (fail-closed, not fail-open) and cheap: nothing in the
#     restart path needs to `kill()` a terminal `state()`/`pid()` have already
#     shown is not live.

#: `hello`'s `generation` (design doc §4.2): the JSON-RPC protocol's own
#: version number, not `server.status`'s per-holder `instance` (identity,
#: below) and not agent `status.state` (§3 heading note — same word, three
#: different things).  Measured: `1`.  A generation this was not measured
#: against makes `available()` False — fail-closed, like Rex's
#: `_REX_API_REVISIONS` (§4.2 point 3: hc is pre-1.0, no back-compat promise).
_HC_GENERATIONS = frozenset({1})

#: `capture()`'s window, in lines.  hc's `read` always takes `--lines`
#: (unlike herdr's `pane read --source visible`, there is no "whatever is on
#: screen" mode) — 200 matches the pane-dump convention already used
#: elsewhere in this repo (checkpoint's `pane.txt`) for "enough of a crewvia
#: pane to read the TUI footer and whatever led up to it".
_HC_CAPTURE_LINES = 200


def _hc_sh_single_quote(value: str) -> str:
    """`'...'` with embedded quotes escaped (t070 P1 — same formula as
    start.sh's `_shq` / `lib_daemon_watch._sh_single_quote`).  Duplicated
    here rather than imported: `lib_daemon_watch` imports from this module,
    so the reverse import would be circular."""
    return "'" + str(value).replace("'", "'\\''") + "'"


HcResult = namedtuple("HcResult", "rc out err timed_out")


def _hc_run(args: List[str], timeout: float = 10.0):
    """Run `hc <args>`; an `HcResult`, or None when nothing ran.

    Every call site adds `--json` itself, at the right place, rather than
    having it appended here: `run`'s argv ends with the launched program's
    own positional arguments (after `--`), and `--json` has to come before
    those, not after them.
    """
    try:
        r = subprocess.run(["hc", *[str(a) for a in args]],
                           stdin=subprocess.DEVNULL, capture_output=True,
                           text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return HcResult(None, "", "", True)
    except Exception as exc:       # FileNotFoundError, PermissionError, ...
        print(f"[mux:hc] WARNING: hc could not be run: {exc}", file=sys.stderr)
        return None
    return HcResult(r.returncode, r.stdout, r.stderr, False)


def _hc_data(res) -> Optional[dict]:
    """The JSON object `res` carries on a clean exit, or None.

    Design doc §5: hc's `--json` writes its result to **stdout on success**
    and its error envelope to **stderr on failure** — never the other way
    around.  Reading stdout unconditionally would see an empty string on
    every failure and read every error as "not JSON", i.e. `PANE_UNOBSERVED`
    for everything including a clean `not_found` (`record_existence()` could
    then never return `PANE_GONE`).
    """
    if res is None or res.timed_out or res.rc != 0:
        return None
    try:
        data = json.loads(res.out)
    except ValueError:
        return None
    return data if isinstance(data, dict) else None


def _hc_error_kind(res) -> Optional[str]:
    """The failed call's `error.kind`, read from **stderr** (design doc §5).

    None on success, a timeout, or a stderr that is not the `{"error": {...}}`
    envelope hc documents — never guessed from the exit code alone (measured,
    §5: `hc schema`'s 25-entry `kind` vocabulary is not the CLI's whole
    vocabulary either — `usage` is a measured 26th — so an unlisted string is
    still passed through here and left to the caller's own catch-all).
    """
    if res is None or res.timed_out or res.rc == 0:
        return None
    try:
        data = json.loads(res.err)
    except ValueError:
        return None
    err = data.get("error") if isinstance(data, dict) else None
    kind = err.get("kind") if isinstance(err, dict) else None
    return kind if isinstance(kind, str) else None


def _hc_connect(method: str, params: dict, timeout: float = 10.0):
    """One line-delimited JSON-RPC 2.0 round trip over `hc connect`.

    `(result, None)` on success, `(None, reason)` otherwise.  Deliberately a
    **separate, small parser** from `_hc_error_kind()` (design doc §3.5 point
    3): `hc connect`'s error envelope nests `kind` one level deeper than the
    CLI's (`error.data.kind`, not `error.kind`), so reusing the CLI parser
    here would read the wrong field and turn every API error into the same
    "could not parse" catch-all the CLI parser falls back to for its own
    unrelated failures — never noticing the difference.

    One subprocess per call (design doc §3.5 point 4): nothing in this file
    keeps a `hc connect` process alive across two verb calls, since a verb
    call is itself a fresh `python3 lib_mux.py` invocation as often as not
    (CLAUDE.md 不変条件 8) — there is no object whose lifetime a persistent
    connection could ride along with.
    """
    request = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method,
                          "params": params})
    try:
        r = subprocess.run(["hc", "connect"], input=request + "\n",
                           capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "timeout"
    except Exception as exc:
        return None, str(exc)
    line = r.stdout.splitlines()[0] if r.stdout.strip() else ""
    try:
        data = json.loads(line)
    except ValueError:
        return None, "unparseable hc connect response"
    if not isinstance(data, dict):
        return None, "unparseable hc connect response"
    if isinstance(data.get("result"), dict):
        return data["result"], None
    err = data.get("error")
    kind = None
    if isinstance(err, dict):
        edata = err.get("data")
        kind = edata.get("kind") if isinstance(edata, dict) else None
    return None, (kind if isinstance(kind, str) else "error")


class HcBackend(_Backend):
    """herdr-core (`hc`) backend — see knowledge/herdr-core-mux-backend.md.

    One hc server, one flat namespace of terminals (no session / workspace
    concept to scope to, unlike tmux / herdr / Rex).  The spawn record's
    `handle` is hc's `address` (§3.4); `server_identity()` is
    `(core.id, holder.instance)` from `hc server status` (§4.3).
    """

    BACKEND_NAME = "hc"

    # -- plumbing ------------------------------------------------------

    def _guard(self, verb: str, name: str) -> None:
        # hc has no session/workspace to compare against `_DEFAULT_SESSION`
        # (tmux/herdr/rex's "is this the production destination" half of the
        # check) — the pane-prefix half still applies, and it is the one that
        # matters here: every hc call below is addressed by `_target()`,
        # which is built from `_pane_name(name)`, so an empty test prefix
        # means a test call would otherwise address the bare, production name.
        _guard_test_isolation(self.BACKEND_NAME, verb, name, "")

    def _target(self, name: str) -> str:
        """What to pass hc as `<terminal>` for `name` — see class docstring.

        The record's `handle` (an hc `address`) when this checkout spawned
        one, so a later caller is never misled by `name` resolving to a
        newer terminal with the same label (§3.0).  Only a name that was
        never spawned here (or whose record this backend does not own) falls
        back to the lower-cased pane name — the one spelling hc's `--name`
        ever accepted for it (§3.3).
        """
        record = read_pane_record(name)
        handle = (record.get("handle") if isinstance(record, dict)
                  and record.get("backend") == self.BACKEND_NAME else None)
        if isinstance(handle, str) and handle:
            return handle
        return _pane_name(name).lower()

    def _get(self, target: str, *, timeout: float = 10.0):
        """`(data, kind)` for `hc get <target> --json` — data on success."""
        res = _hc_run(["get", target, "--json"], timeout=timeout)
        return _hc_data(res), _hc_error_kind(res)

    def server_identity(self):
        """`(core.id, holder.instance)` — see _Backend and design doc §4.3."""
        data = _hc_data(_hc_run(["server", "status", "--json"], timeout=5))
        if data is None:
            return None
        core = data.get("core")
        holder = data.get("holder")
        core_id = core.get("id") if isinstance(core, dict) else None
        instance = holder.get("instance") if isinstance(holder, dict) else None
        if not isinstance(core_id, str) or not core_id \
                or not isinstance(instance, str) or not instance:
            return None
        return core_id, instance

    def available(self) -> bool:
        """`hc` binary present, server reachable (started if needed, and that
        start is measured idempotent — design doc §2), and its JSON-RPC
        protocol generation one this code was measured against.

        Fail-closed like Rex, not warn-and-continue like herdr (design doc
        §4.2): hc is pre-1.0 and documents "Protocol generation" as a
        first-class, intentionally-bumpable number, so a mismatch here is not
        treated as "probably still fine".
        """
        if shutil.which("hc") is None:
            return False
        start = _hc_run(["server", "start", "--json"], timeout=10)
        if start is None or start.timed_out or start.rc != 0:
            self._warn("hc server could not be started")
            return False
        result, reason = _hc_connect("hello", {}, timeout=5)
        if result is None:
            self._warn(f"hc hello failed: {reason}")
            return False
        generation = result.get("generation")
        if generation not in _HC_GENERATIONS:
            self._warn(
                f"hc protocol generation {generation!r} is not one this code "
                f"was measured against {sorted(_HC_GENERATIONS)}; not using "
                f"it (no other backend is substituted)")
            return False
        return True

    def server_running(self) -> bool:
        """True if `hc server status` answers right now — never starts it."""
        res = _hc_run(["server", "status", "--json"], timeout=5)
        return res is not None and not res.timed_out and res.rc == 0

    def state(self, name: str) -> str:
        """Agent state from `hc get`'s `status` — design doc §7.

        `reported: false` means the program has never reported a status at
        all — not "idle" (§7.3): a Worker mid-launch is `reported: false`
        indistinguishably from one that will never report, and calling that
        idle is how an unfinished launch gets handed a second task.  Only
        `reported: true` lets `status.state` through, and only a value this
        file recognises — see the class docstring for why `"error"` is
        passed through rather than mapped to one of the other four.
        """
        target = self._target(name)
        data, kind = self._get(target)
        if data is None:
            self._warn(f"state {name!r}: hc get {target!r} failed"
                       + (f" ({kind})" if kind else ""))
            return "unknown"
        if data.get("reported") is not True:
            return "unknown"
        status = data.get("status")
        s = status.get("state") if isinstance(status, dict) else None
        if s in ("idle", "working", "done", "blocked", "error"):
            return s
        return "unknown"

    # -- ids / existence -------------------------------------------------

    def _inspect_pane(self, name: str):
        """`(address, pane_pid)` — see _Backend.  `pane_pid` is None unless
        the terminal is `live` (§3.4): a `finished` terminal's `pid` is a
        dead process's number, and handing that to watchdog's fail-closed
        `/proc` check is the exact bug this design doc exists to avoid."""
        self._guard("pid", name)
        target = self._target(name)
        data, kind = self._get(target)
        if data is None:
            self._warn(f"pid {name!r}: hc get {target!r} failed"
                       + (f" ({kind})" if kind else ""))
            return None, None
        address = data.get("address")
        if not isinstance(address, str) or not address:
            self._warn(f"pid {name!r}: hc get {target!r} returned no address")
            return None, None
        pid = data.get("pid")
        pane_pid = (pid if data.get("state") == "live"
                   and isinstance(pid, int) and not isinstance(pid, bool)
                   else None)
        return address, pane_pid

    def pid(self, name: str) -> Optional[int]:
        return self._inspect_pane(name)[1]

    def record_existence(self, name: str, record: dict,
                         timeout: Optional[float] = None) -> str:
        """Asked by the record's `handle`, bound to the generation it names.

        Design doc §3.1 (`record_existence` row) / §5: only `not_found` is a
        definite "that address was `hc rm`-ed" — a `finished` terminal still
        answers `hc get` successfully and is `PANE_EXISTS`, same as `live`
        (both are "not gone yet"; the sweep only ever acts on `PANE_GONE`).
        `holder.instance` is read before **and** after the question, as Rex
        does for `instance_id` (§4.3: whether hc's `address` numbering
        resets across a holder restart is unconfirmed, so a holder that
        changed in between makes any answer — "not found" included —
        worthless, because a new holder could hand the same address string
        to an unrelated terminal).
        """
        bound = record.get("server") if isinstance(record, dict) else None
        handle = record.get("handle") if isinstance(record, dict) else None
        if not isinstance(bound, dict) or not isinstance(handle, str) or not handle:
            return PANE_UNOBSERVED
        want = (str(bound.get("endpoint") or ""), str(bound.get("generation") or ""))
        t = 5.0 if timeout is None else max(timeout, 0.1)
        before = self.server_identity()
        if before is None or (str(before[0]), str(before[1])) != want:
            return PANE_UNOBSERVED
        res = _hc_run(["get", handle, "--json"], timeout=t)
        if res is not None and res.timed_out:
            return PANE_UNANSWERED
        after = self.server_identity()
        if after is None or (str(after[0]), str(after[1])) != want:
            return PANE_UNOBSERVED
        if _hc_data(res) is not None:
            return PANE_EXISTS
        return PANE_GONE if _hc_error_kind(res) == "not_found" else PANE_UNOBSERVED

    # -- spawn -------------------------------------------------------------

    def spawn(self, name: str, cmd: str, cwd: Optional[str] = None) -> bool:
        """`hc run --bg` a new terminal and record its `address`.

        No husk-reuse dance (unlike herdr/Rex): hc never blocks a spawn on an
        old, finished terminal under the same `name` (§3.0 — `name_taken`
        only fires while a *live* terminal holds it), so there is nothing to
        detect or relaunch into — every call either gets a fresh `address` or
        is refused outright.

        `cmd` is wrapped in `bash -lc "export PATH=...; " + cmd` (design doc
        §6): hc's `terminal.run` execs `argv` directly, with none of the
        login-shell PATH (`~/.local/bin`, `scripts/bin`) a tmux/herdr pane's
        shell already has — confirmed by the measured `spawn_failed` on a
        bare `claude` argv.  The `scripts/bin` literal is single-quoted
        (`_hc_sh_single_quote`, t070 P1) before being embedded — the same
        formula start.sh's `_shq` uses for the same reason: a raw embed
        breaks (or, worse, lets a crafted checkout path inject) the moment
        the path contains a shell metacharacter.  `cmd` itself may carry its
        own `export PATH=...` (`lib_daemon_watch.spawn_command()`, start.sh's
        ENV_EXPORTS) for other reasons; this prefix only guarantees a sane
        baseline exists before that runs, it does not replace it.
        """
        self._guard("spawn", name)
        self.last_spawn_refusal = None
        hc_name = _pane_name(name).lower()
        label = f"crewvia_name={_pane_name(name)}"
        scripts_bin = _hc_sh_single_quote(str(_SCRIPTS_DIR / "bin") + ":")
        path_prefix = f'export PATH={scripts_bin}"$HOME/.local/bin:$PATH"; '
        args = ["run", "--bg", "--name", hc_name, "--label", label]
        if cwd:
            args += ["--cwd", cwd]
        args += ["--json", "--", "bash", "-lc", path_prefix + cmd]
        if self.pre_launch is not None:
            # 記録を書く hook の前に「同じ名前の live な terminal が居るか」を確かめる。居れば hook を走らせず
            # name_taken (hc run の拒否) と同じ SPAWN_OCCUPIED で返す = 生きた Worker の記録に触らない。
            # 確かめと hc run の間の隙は残る (同時起動の競合と同じ P3。設計 §12)。
            listed, reason = _hc_connect("terminal.list", {"all": False}, timeout=10)
            terminals = listed.get("terminals") if isinstance(listed, dict) else None
            if not isinstance(terminals, list):
                self._warn(f"spawn {name!r}: could not list hc terminals ({reason}); nothing was launched")
                self.last_spawn_refusal = SPAWN_UNREADABLE
                return False
            want_name = _pane_name(name)
            for t in terminals:
                if not isinstance(t, dict):
                    continue
                if t.get("state") == "finished":
                    continue    # name_taken は live な terminal だけ (§3.0)
                labels = t.get("labels")
                t_name = t.get("name")
                # hc の name_taken と同じ規則: name を小文字化して比べる (ラベルの有無に頼らない)。
                # crewvia_name ラベルの完全一致も従来どおり占有とみなす。
                if ((isinstance(t_name, str) and t_name.lower() == hc_name)
                        or (isinstance(labels, dict) and labels.get("crewvia_name") == want_name)):
                    self.last_spawn_refusal = SPAWN_OCCUPIED
                    return False
        if not self._pre_launch_ok(name):
            return False
        res = _hc_run(args, timeout=15)
        data = _hc_data(res)
        if data is None:
            kind = _hc_error_kind(res)
            if kind == "name_taken":
                self.last_spawn_refusal = SPAWN_OCCUPIED
            else:
                self.last_spawn_refusal = SPAWN_UNREADABLE
                self._warn(f"spawn {name!r}: hc run failed"
                          + (f" ({kind})" if kind else ""))
            return False
        address = data.get("address")
        if not isinstance(address, str) or not address:
            self._warn(f"spawn {name!r}: hc run returned no address")
            self.last_spawn_refusal = SPAWN_UNREADABLE
            return False
        server = self.server_identity()
        if server is None:
            self._warn(
                f"spawn {name!r}: the hc server identity could not be "
                f"established; no record is written and the terminal is "
                f"unmanaged (address={address}) — close it by hand "
                f"(`hc kill {address}; hc rm {address}`)")
            return False
        ok = write_pane_record(name, self.BACKEND_NAME, address, server=server)
        if not ok:
            self._warn(
                f"spawn {name!r}: the spawn record could not be written; "
                f"the terminal is running but unmanaged (address={address}) "
                f"— close it by hand")
        return bool(ok)

    # -- send / keys / capture / list ---------------------------------------

    def send(self, name: str, text: str) -> bool:
        self._guard("send", name)
        target = self._target(name)
        res = _hc_run(["send", target, "--json", "--", text], timeout=10)
        if _hc_data(res) is None:
            kind = _hc_error_kind(res)
            self._warn(f"send {name!r}: hc send failed"
                      + (f" ({kind})" if kind else ""))
            return False
        return True

    def keys(self, name: str, keys: List[str]) -> bool:
        self._guard("keys", name)
        translated, unknown = translate_keys(keys, self.BACKEND_NAME)
        if unknown:
            self._warn(f"keys {name!r}: refusing unknown key name(s) {unknown!r}")
            return False
        target = self._target(name)
        res = _hc_run(["keys", target, "--json", "--", *translated], timeout=10)
        if _hc_data(res) is None:
            kind = _hc_error_kind(res)
            self._warn(f"keys {name!r}: hc keys failed"
                      + (f" ({kind})" if kind else ""))
            return False
        return True

    def capture(self, name: str) -> str:
        self._guard("capture", name)
        target = self._target(name)
        res = _hc_run(["read", target, "--lines", str(_HC_CAPTURE_LINES),
                      "--json"], timeout=10)
        data = _hc_data(res)
        if data is None:
            kind = _hc_error_kind(res)
            self._warn(f"capture {name!r}: hc read failed"
                      + (f" ({kind})" if kind else ""))
            return ""
        text = data.get("text")
        return text if isinstance(text, str) else ""

    def list(self, suffix: Optional[str] = None) -> List[str]:
        """Live terminals only (design doc §3.3-3 / §3.5): `terminal.list`
        with `all: false` over `hc connect`, never the CLI `hc ls` (which
        drops `labels` from every entry — the only place crewvia's name is
        recoverable from hc's own, lower-cased `name`)."""
        result, reason = _hc_connect("terminal.list", {"all": False}, timeout=10)
        if result is None:
            self._warn(f"list: hc connect terminal.list failed ({reason})")
            return []
        terminals = result.get("terminals")
        if not isinstance(terminals, list):
            return []
        prefix = _pane_prefix()
        names = []
        for t in terminals:
            if not isinstance(t, dict):
                continue
            labels = t.get("labels")
            label = labels.get("crewvia_name") if isinstance(labels, dict) else None
            if isinstance(label, str) and label.startswith(prefix):
                names.append(_caller_name(label))
        if suffix:
            names = [n for n in names if n.endswith(suffix)]
        return names

    # -- kill ----------------------------------------------------------

    def kill(self, name: str, *, allow_foreign: bool = False) -> bool:
        """End `name`'s terminal — `hc kill <address>`.

        A `finished` terminal is **not** `hc rm`-ed here (§3.0: hc already
        tolerates the old, unremoved terminal sitting around under a reused
        `name`, and nothing downstream of this file depends on prompt
        removal) — only the record is dropped, same as every other backend's
        `kill()` ending its own bookkeeping, not necessarily the OS-level
        artifact.
        """
        self._guard("kill", name)
        judged = read_pane_record(name)
        if allow_foreign:
            self._warn_forced_bypass(name)
        if not allow_foreign and name in DAEMON_PANE_NAMES:
            address, pane_pid, server = self._inspect_pane_full(name)
            if self._refuses_foreign_daemon(name, address, pane_pid, server):
                return False
            if not address:
                self._warn(
                    f"kill {name!r}: refused — the terminal that was "
                    f"inspected could not be identified. Nothing was killed.")
                return False
            target = address
        else:
            target = self._target(name)
        res = _hc_run(["kill", target, "--json"], timeout=10)
        if _hc_data(res) is None:
            kind = _hc_error_kind(res)
            if kind != "not_found":
                self._warn(f"kill {name!r}: hc kill failed"
                          + (f" ({kind})" if kind else ""))
                return False
            # Already `hc rm`-ed: nothing to kill, but also nothing left for
            # the record to name — fall through and drop it.
        self._forget_record(name, judged)
        return True

    # -- attach --------------------------------------------------------

    def attach(self, name: str) -> bool:
        # Measured (design doc §3.1 / §2): `hc attach` needs a real tty
        # ("attach needs a terminal" / "use --observe to watch from a pipe"
        # over a pipe).  crewvia's automation (dispatcher/watchdog) never has
        # one, so this always returns False — attach_cmd()'s `exec` is the
        # only path in.
        return False

    def attach_cmd(self, name: str) -> Optional[List[str]]:
        # Unlike Rex (no terminal client at all), hc ships a real one and
        # accepts either an address or a name in the same slot (measured,
        # §3.4 point 5), so there is nothing to pre-focus — just exec it.
        return ["hc", "attach", self._target(name)]

    def verify_sent(self, name: str, text: str) -> bool:
        """Screen-scrape fallback only (design doc §8.3 path 2).

        §8.3 path 1 (`reported: true` → trust `SendResult.started`) is not
        implemented: `started` is only available from the **same** `hc send`
        call that already produced `send()`'s own return value, and
        `verify_sent()` is always a separate call — frequently a separate
        `python3 lib_mux.py verify-sent` process entirely (CLAUDE.md 不変条件
        8), with no object or file either call is specified to leave behind
        for the other to read.  Implementing path 1 for real would mean
        inventing a side-channel this design does not define, which is out
        of scope here; the design doc itself marks path 1 "未検証" (§11).

        t015: this used to be the plain `_text_in_input_line()` tail-scan
        (identical to `Mux.verify_sent()`'s own default), which treats *any*
        line starting with `❯` in the last `_VERIFY_SENT_TAIL_LINES` lines as
        "the input line" — including Claude Code's own transcript echo of an
        already-submitted message (`❯ <message>` reappears above the prompt
        once Claude accepts it).  A short-enough kickoff (its first 30 chars
        fit on the echoed line) was then reported as "still stuck in the
        input line" even though it had already landed, causing start.sh to
        resend it (observed repeatedly during mission
        20261109-hc-production-switch; see
        `knowledge/start-sh-verify-sent-echo.md`). `RexBackend.verify_sent()`
        already fixed this for Rex by looking only inside the real input box
        (`_rex_input_box()`: the lines between the two horizontal rules
        around the `❯` prompt) — the same structure the IRC relay's
        `input_box_state()` reads (`lib_irc_relay.py`). hc's `capture()` is a
        screen-scrape of the same Claude Code TUI, so the identical box
        detection applies here: look only inside the box when one is on
        screen, and fall back to the old tail-scan only when no box can be
        found at all (dialog, spinner redraw) — exactly `RexBackend`'s own
        fallback, so an unconfirmable screen is no worse off than before.
        """
        screen = self.capture(name)
        if not screen:
            return False
        return _verify_sent_via_box(screen, text)


# ---------------------------------------------------------------------------
# Public Mux facade
# ---------------------------------------------------------------------------

class Mux:
    """Public facade — delegates to the selected backend.

    Usage:
      m = Mux()                        # auto-select backend
      m = Mux(backend=TmuxBackend())   # explicit backend (for testing)
    """

    def __init__(self, backend: Optional[_Backend] = None):
        if backend is not None:
            self._backend = backend
        else:
            cls = _select_backend()
            self._backend = cls()

    def available(self) -> bool:
        return self._backend.available()

    @property
    def last_spawn_refusal(self) -> Optional[str]:
        """Why the last `spawn()` declined because the pane was occupied, or
        None — see `_Backend.last_spawn_refusal`."""
        return self._backend.last_spawn_refusal

    def reap_stale_records(self) -> List[str]:
        """Drop spawn records whose pane is gone; the names dropped.

        See `reap_stale_pane_records()`.  Not part of `list()`.
        """
        try:
            return reap_stale_pane_records(self._backend)
        except Exception as e:
            print(f"[mux] WARNING: sweeping stale pane records failed: {e}",
                  file=sys.stderr)
            return []

    def server_running(self) -> bool:
        return self._backend.server_running()

    def set_pre_launch(self, hook: Optional[Callable[[], bool]]) -> None:
        """Install (or clear) the caller step `spawn()` runs once the name is
        known to be free and just before it launches (see `_Backend.pre_launch`).
        Not a `spawn()` parameter: the signature is pinned to (name, cmd, cwd)
        so nothing can hand a spawn an env or a fourth argument by position."""
        self._backend.pre_launch = hook

    def spawn(self, name: str, cmd: str, cwd: Optional[str] = None) -> bool:
        return self._backend.spawn(name, cmd, cwd=cwd)

    def send(self, name: str, text: str) -> bool:
        return self._backend.send(name, text)

    def keys(self, name: str, keys: List[str]) -> bool:
        return self._backend.keys(name, keys)

    def capture(self, name: str) -> str:
        return self._backend.capture(name)

    def capture_styled(self, name: str) -> Optional[str]:
        return self._backend.capture_styled(name)

    def list(self, suffix: Optional[str] = None) -> List[str]:
        return self._backend.list(suffix=suffix)

    def kill(self, name: str, *, allow_foreign: bool = False) -> bool:
        return self._backend.kill(name, allow_foreign=allow_foreign)

    def pid(self, name: str) -> Optional[int]:
        return self._backend.pid(name)

    def attach(self, name: str) -> bool:
        return self._backend.attach(name)

    def attach_cmd(self, name: str) -> Optional[List[str]]:
        return self._backend.attach_cmd(name)

    def state(self, name: str) -> str:
        return self._backend.state(name)

    def agent_status(self, name: str) -> Optional[str]:
        return self._backend.agent_status(name)

    def verify_sent(self, name: str, text: str) -> bool:
        """Return True if `text` has left the pane's active input line.

        `send()` is best-effort on every backend: TmuxBackend.send() never
        confirms delivery at all, HerdrBackend.send() only patches a dropped
        Enter, and neither actually proves the caller's message reached
        Claude. This re-captures the pane and checks whether `text` is still
        sitting in the input box (`_verify_sent_via_box()`), so callers
        (start.sh kickoff) can detect a message that never left the input
        line and retry instead of trusting the `True` that `send()` already
        returned.

        t019: this base path (used by Tmux / Herdr, which do not override
        `verify_sent()`) used to be the plain `_text_in_input_line()`
        tail-scan, which treats *any* `❯` line in the screen tail as "the
        input line" — including Claude Code's own transcript echo of an
        already-submitted message. `RexBackend` / `HcBackend` fixed this for
        themselves (t015) by looking only inside the real input box; this
        applies the same fix here, since every backend captures a plain-text
        rendering of the same Claude Code TUI (same `❯` / rule structure
        regardless of how the backend gets the screen).

        Returns True when `text` is NOT sitting unsent in the input line
        (i.e. it was submitted, or the pane never had it to begin with).
        Returns False when it is still stuck there, OR when the pane could
        not be captured at all (pane not found / backend error / timeout —
        t007 F2) — the caller should retry in either case. Capture failure
        must never be reported as "verified": `capture()` returns `""` both
        when the pane is genuinely empty and when it could not be reached at
        all, and there is no way to tell those apart here — so an empty
        capture is treated as "cannot confirm delivery", not as "landed".
        """
        # Rex / hc have their own verify_sent() (identical judgement, called
        # through the isinstance check so a backend-specific improvement has
        # a place to land without touching this check again — design doc
        # §10-5). Every other backend (Tmux, Herdr) falls through to the same
        # judgement here.
        if isinstance(self._backend, (RexBackend, HcBackend)):
            return self._backend.verify_sent(name, text)
        screen = self.capture(name)
        if not screen:
            return False
        return _verify_sent_via_box(screen, text)


# ---------------------------------------------------------------------------
# CLI entry point (for bash callers via lib_mux.sh)
# ---------------------------------------------------------------------------

def _cli_main(args: List[str]) -> int:
    if not args:
        print("Usage: lib_mux.py <verb> [args...]", file=sys.stderr)
        return 2

    verb = args[0]
    rest = args[1:]
    try:
        m = Mux()
    except MuxConfigUnreadable as e:
        print(f"[mux] ERROR: config unreadable ({e.code}) — fix config/crewvia.local.yaml or config/crewvia.yaml",
              file=sys.stderr)
        return 1

    if verb == "available":
        return 0 if m.available() else 1

    elif verb == "server-running":
        return 0 if m.server_running() else 1

    elif verb == "ensure-server":
        # Rex only: start.sh / ./crewvia start the server explicitly (design
        # doc §10.1 案 2).  Other backends start theirs inside available().
        if not isinstance(m._backend, RexBackend):
            return 0 if m.available() else 1
        ok, msg = rex_ensure_server()
        print(f"[crewvia] {msg}", file=sys.stderr)
        return 0 if ok else 1

    elif verb == "spawn":
        if len(rest) < 2:
            print("Usage: lib_mux.py spawn <name> <cmd> [<cwd>]", file=sys.stderr)
            return 2
        pre_cmd = None
        if "--pre-launch-cmd" in rest:
            i = rest.index("--pre-launch-cmd")
            if i + 1 >= len(rest) or not rest[i + 1]:
                print("Usage: lib_mux.py spawn <name> <cmd> [<cwd>] "
                      "[--pre-launch-cmd <shell command>]", file=sys.stderr)
                return 2
            pre_cmd = rest[i + 1]
            rest = rest[:i] + rest[i + 2:]
        if len(rest) < 2:
            print("Usage: lib_mux.py spawn <name> <cmd> [<cwd>]", file=sys.stderr)
            return 2
        name, cmd = rest[0], rest[1]
        cwd = rest[2] if len(rest) >= 3 else None
        hook = None
        if pre_cmd is not None:
            def hook():
                return subprocess.run(["bash", "-c", pre_cmd], timeout=60,
                                      stdin=subprocess.DEVNULL).returncode == 0
        m.set_pre_launch(hook)
        if m.spawn(name, cmd, cwd=cwd):
            return 0
        # 0 = launched, 1 = did not launch, 10/11 = did not launch *because the
        # pane is occupied* (a live process / one that could not be read).  A
        # caller that wants to say "already running" needs the second kind
        # only: a name in `list` after a failed spawn is also what a relaunch
        # that did not take looks like (t001).
        refusal = m.last_spawn_refusal
        if refusal == SPAWN_OCCUPIED:
            return SPAWN_EXIT_OCCUPIED
        if refusal == SPAWN_UNREADABLE:
            return SPAWN_EXIT_UNREADABLE
        if refusal == SPAWN_PRELAUNCH_FAILED:
            return SPAWN_EXIT_PRELAUNCH_FAILED
        return 1

    elif verb == "send":
        if len(rest) < 2:
            print("Usage: lib_mux.py send <name> <text>", file=sys.stderr)
            return 2
        name, text = rest[0], " ".join(rest[1:])
        return 0 if m.send(name, text) else 1

    elif verb == "keys":
        if len(rest) < 2:
            print("Usage: lib_mux.py keys <name> <key>...  "
                  f"(keys: {' '.join(sorted(_KEY_NAMES))})", file=sys.stderr)
            return 2
        # Validated before the backend is asked for anything, so a typo is a
        # usage error (2), not a delivery failure (1) — and nothing is sent.
        _, unknown = translate_keys(rest[1:], "tmux")
        if unknown:
            print(f"lib_mux.py keys: unknown key name(s) {unknown!r} — nothing was "
                  f"sent (keys: {' '.join(sorted(_KEY_NAMES))}). Use `send` for text.",
                  file=sys.stderr)
            return 2
        return 0 if m.keys(rest[0], rest[1:]) else 1

    elif verb == "capture":
        if not rest:
            print("Usage: lib_mux.py capture <name>", file=sys.stderr)
            return 2
        output = m.capture(rest[0])
        sys.stdout.write(output)
        return 0

    elif verb == "list":
        suffix = rest[0] if rest else None
        names = m.list(suffix=suffix)
        for n in names:
            print(n)
        return 0

    elif verb == "kill":
        force = "--force" in rest
        rest = [a for a in rest if a != "--force"]
        if not rest:
            print("Usage: lib_mux.py kill <name> [--force]", file=sys.stderr)
            return 2
        return 0 if m.kill(rest[0], allow_foreign=force) else 1

    elif verb == "pid":
        if not rest:
            print("Usage: lib_mux.py pid <name>", file=sys.stderr)
            return 2
        p = m.pid(rest[0])
        if p is None:
            return 1
        print(p)
        return 0

    elif verb == "attach":
        if not rest:
            print("Usage: lib_mux.py attach <name>", file=sys.stderr)
            return 2
        return 0 if m.attach(rest[0]) else 1

    elif verb == "attach-cmd":
        if not rest:
            print("Usage: lib_mux.py attach-cmd <name>", file=sys.stderr)
            return 2
        cmd = m.attach_cmd(rest[0])
        if cmd is not None:
            # Print one argument per line so bash callers can reconstruct the argv.
            for arg in cmd:
                print(arg)
        # Always exit 0 — empty output means "use attach() instead".
        return 0

    elif verb == "state":
        if not rest:
            print("Usage: lib_mux.py state <name>", file=sys.stderr)
            return 2
        print(m.state(rest[0]))
        return 0

    elif verb == "verify-sent":
        if len(rest) < 2:
            print("Usage: lib_mux.py verify-sent <name> <text>", file=sys.stderr)
            return 2
        name, text = rest[0], " ".join(rest[1:])
        return 0 if m.verify_sent(name, text) else 1

    elif verb == "reap-records":
        for n in m.reap_stale_records():
            print(n)
        return 0

    elif verb == "identity-ok":
        if not rest:
            print("Usage: lib_mux.py identity-ok <repo_root>", file=sys.stderr)
            return 2
        return 0 if repo_identity_ok(rest[0]) else 1

    else:
        print(f"Unknown verb: {verb!r}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    try:
        sys.exit(_cli_main(sys.argv[1:]))
    except MuxTestIsolationError as exc:
        # One readable line, not a traceback: the refusal is the message, and
        # every caller of this CLI reads stderr rather than a Python stack.
        print(str(exc), file=sys.stderr)
        sys.exit(MUX_TEST_ISOLATION_EXIT)

