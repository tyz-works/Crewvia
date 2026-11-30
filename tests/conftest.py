#!/usr/bin/env python3
"""tests/conftest.py — 本番 mux をテストから触れなくする。

## なぜこれが要るのか (2026-09-23 の本番障害)

t036 の赤いテストが、本番の dispatcher ペインを乗っ取って約 4 時間半、
Worker の割り当てを止めた。

    tests/test_daemon_watch_hardening.py::test_restart_cli_exits_nonzero_when_it_refuses

このテストは `lib_daemon_watch.py restart dispatcher --repo-root <pytest tmpdir>`
を **本物の subprocess** で走らせる。CLI は `Mux()` を **周囲の環境変数から**
組み立てるので、手元の shell が herdr・既定ワークスペース `crewvia` を指していれば、
`--repo-root` がどれだけ隔離されていようと、kill と spawn が向かう先は
**本番のペイン `dispatcher`** だった。修正前の `restart()` は pause マーカーの
書き込み失敗を見ずに先へ進む — それがまさにこの赤いテストが証明したかった欠陥
なので、テストは**必ず**その破壊的経路を通る。ペインは pytest の一時ディレクトリを
指すコマンドで置き換えられ、テスト終了後にそのディレクトリが消えて死んだ。

    cd /tmp/pytest-of-tkadmin/pytest-199/test_restart_cli_exits_nonzero0/crewvia \
      && ... bash .../scripts/dispatcher.sh
    bash: /tmp/pytest-of-tkadmin/.../scripts/dispatcher.sh: No such file or directory

教訓は「そのテストを直す」ではない。**赤いテストは定義上、欠陥のある破壊的経路を
通る**のだから、隔離をテストの作法に任せてはいけない。仕組みで禁じる。

## 仕組み

ここで pytest セッション全体の環境変数を書き換え、`lib_mux` 側のガードを起動する:

  - `CREWVIA_MUX_TEST_ISOLATION=1` … `lib_mux` に「今はテスト中」と伝える印。
    `os.environ` に置くので、**subprocess で起動された CLI にも継承される**
    (これが上の障害で効いていなかった唯一のもの)。
  - `CREWVIA_TMUX_SESSION` / `CREWVIA_HERDR_WORKSPACE` … 毎回ユニークな宛先。
    既定値 `crewvia` は使わない。
  - `CREWVIA_MUX_PANE_PREFIX` … ペイン名の名前空間。`dispatcher` を spawn しても
    実際に触るのは `<prefix>dispatcher` になるので、本番の `dispatcher` /
    `watchdog` という名前そのものがテストから到達不能になる。

そのうえで `lib_mux` は、テスト中に宛先が既定値のまま／接頭辞が空のまま破壊的な
verb (spawn / send / kill / attach) を呼ばれたら `MuxTestIsolationError` を投げる。
つまり **env が無ければ落ちる**。黙って本番へ行く経路は残らない。

個別のテストが `monkeypatch.setenv` で自分用のセッション名に差し替えるのは自由
(test_daemon_husk_respawn.py がそうしている)。既定値でさえなければガードは通る。
"""

import os
import re
import uuid

import pytest

#: 本番が使う宛先の既定値。テスト中はここへ到達できない。
PRODUCTION_DESTINATION = "crewvia"

#: このセッションの名前空間。pid まで入れるのは、xdist や複数チェックアウトで
#: 同時に走っても衝突しないようにするため。
_NONCE = f"{os.getpid()}-{uuid.uuid4().hex[:8]}"

TEST_DESTINATION = f"crewvia-pytest-{_NONCE}"
TEST_PANE_PREFIX = f"pytest-{_NONCE}-"


def pytest_configure(config):
    """Runs before collection, so even module-import-time mux calls are covered."""
    # 構造ガード (全ファイルを走査する単一定義・呼び出し元の許可表・読み書きの入口の検査)。
    # `python3 -m pytest tests/ -m structural` が push 前の 1 コマンド (knowledge/ci-wait-operations.md §3)。
    # 新しいガードは module の `pytestmark = pytest.mark.structural` (または関数に @pytest.mark.structural) で足す。
    config.addinivalue_line("markers", "real_checkout: lib_mux._own_repo_root() の本物の答え (この checkout) を意図して使う。autouse の registry/mux 隔離から外す")
    config.addinivalue_line("markers", "structural: 全ファイルを走査する構造ガード (push 前に -m structural で回す)")
    os.environ["CREWVIA_MUX_TEST_ISOLATION"] = "1"
    os.environ["CREWVIA_TMUX_SESSION"] = TEST_DESTINATION
    os.environ["CREWVIA_HERDR_WORKSPACE"] = TEST_DESTINATION
    # Rex: 宛先 (session) だけを隔離する。socket (CREWVIA_REX_SOCK) は**ここでは置かない**:
    # 置かないと lib_mux は rex を一切実行しない (既定の socket = 本番の server を指さない)。
    # 本物 / 偽の rex を使うテストだけが自分の socket を置く (tests/rex_harness.py)。
    os.environ["CREWVIA_REX_SESSION"] = TEST_DESTINATION
    os.environ.pop("CREWVIA_REX_SOCK", None)
    os.environ["CREWVIA_MUX_PANE_PREFIX"] = TEST_PANE_PREFIX

    # テストが起こした子孫プロセスを、テストの終わりまでに残させない (t029 / backlog #32)。
    # 印を os.environ に置くので、mux の隔離と同じくここ (collection の前) で入れる。
    import leaked_descendants
    leaked_descendants.install(config)


def pytest_unconfigure(config):
    """終わるときに、このセッションが作った宛先 (と、死んだ pytest の残骸) を片付ける。

    上の隔離は「本番 `crewvia` を撃たない」ための宛先を毎回作るが、herdr は初回
    アクセスで workspace を自動作成し、以前は誰も閉じなかった (backlog #15: 50 個
    溜まった)。後始末は `tests/pytest_workspace_sweep.py` にある。何があっても
    テストの結果は変えない (例外を出さない)。**隔離の仕組みには触れない。**

    `pytest_sessionfinish` ではなくここなのは、collection エラーや中断でも走るため。
    残骸掃除を「開始時」でなく「終了時」にしたのは、開始時に置くと掃除のぶんだけ
    最初のテストが遅れるから。**このフックは `--collect-only` や `--help` でも走る**
    (一覧の取得だけで、書き込みは無い)。SIGKILL された回の残骸は、次に正常終了した回が拾う。
    """
    import pytest_workspace_sweep
    pytest_workspace_sweep.run_cleanup(TEST_DESTINATION, PRODUCTION_DESTINATION)


def pytest_sessionfinish(session, exitstatus):
    """xdist の worker なら、構造ガードの件数を controller へ渡す。

    `pytest_terminal_summary` は controller でしか走らないが、`guard_report.record()` は worker のプロセスに
    残る。渡さないと並列にした回の CI ログから `[structural-guard]` の行が消える。直列では `workeroutput` が
    無いので何もしない。"""
    out = getattr(session.config, "workeroutput", None)
    if out is not None:
        import guard_report
        out["crewvia_structural_guard"] = guard_report.snapshot()


@pytest.hookimpl(optionalhook=True)
def pytest_testnodedown(node, error):
    """xdist の controller: worker が終わるたびに、その件数を集める (xdist が無ければ呼ばれない)。"""
    out = getattr(node, "workeroutput", None) or {}
    if "crewvia_structural_guard" in out:
        import guard_report
        guard_report.merge(out["crewvia_structural_guard"])
    guard = node.config.pluginmanager.get_plugin("crewvia-leak-guard")
    data = out.get("crewvia_leak_guard")
    if guard is not None and data is not None:
        guard.absorb(data)


def pytest_terminal_summary(terminalreporter):
    """構造ガードが検査した件数を、成功しても最後に出す (`tests/guard_report.py`。01a backlog 2)。
    ガードのテストが走らなかった回 (一部だけ選んだ回) は何も出さない。"""
    import guard_report
    report = guard_report.lines()
    if report:
        terminalreporter.write_sep("-", "structural guards: inspected counts")
        for line in report:
            terminalreporter.write_line(line)


#: 本物の checkout (`lib_mux._own_repo_root()` の本物の答え) を意図して読むテストは、これを付けて
#: autouse の隔離から外れる。付けるときは理由を 1 行書く。
REAL_CHECKOUT_MARK = "real_checkout"


@pytest.fixture(autouse=True)
def _registry_mux_isolated_from_checkout(request, tmp_path_factory, monkeypatch):
    """pytest は本物の checkout の `registry/mux` に何も書かない (lock・印・記録)。

    `lib_mux` の spawn lock (`.herdr-spawn-*.lock`)・`.tabcreate` の印・pane 記録は
    `_own_repo_root()` (= `lib_mux.py` の置き場所) の下の `registry/mux` に書かれる。
    隔離しないテストは、本物の checkout にそれらを残していた (#458 の P3)。ここで
    `_own_repo_root` をテストごとの tmp に向ける。個別のテストが自分で
    `monkeypatch.setattr(lib_mux, "_own_repo_root", ...)` するのは自由 (後から効く)。
    本物の checkout を読むテストは `@pytest.mark.real_checkout` で外す。
    subprocess の CLI にはこの差し替えは届かない (そのテストは `--repo-root` で自分の root を渡す)。
    """
    if request.node.get_closest_marker(REAL_CHECKOUT_MARK) is not None:
        return
    import sys
    scripts = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "scripts")
    if scripts not in sys.path:
        sys.path.insert(0, scripts)
    import lib_mux
    from pathlib import Path
    root = Path(tmp_path_factory.mktemp("own_repo_root"))
    monkeypatch.setattr(lib_mux, "_own_repo_root", lambda: root)


@pytest.fixture
def production_destination(monkeypatch):
    """Put the environment back the way the 2026-09-23 incident found it.

    ガード自身を検証するテスト専用。これを使うテストは「本番を狙ったら止まるか」
    を確かめるものなので、**止まらなかったら本番に当たる**。必ず tmux / herdr の
    実行層を差し替えたうえで使うこと (下の `recording_tmux` がその役)。
    """
    monkeypatch.setenv("CREWVIA_TMUX_SESSION", PRODUCTION_DESTINATION)
    monkeypatch.setenv("CREWVIA_HERDR_WORKSPACE", PRODUCTION_DESTINATION)
    monkeypatch.setenv("CREWVIA_MUX_PANE_PREFIX", "")
    return PRODUCTION_DESTINATION


# ---------------------------------------------------------------------------
# 束縛された破壊 (`tmux if-shell -F`) を偽 tmux で解く
# ---------------------------------------------------------------------------
#
# t043 以降、保護されたペインの kill は
#
#     tmux -S <endpoint> if-shell -F '#{==:#{pid},<世代>}' \
#          'kill-window -t @7' 'display-message -p -- <印>'
#
# という **1 回の呼び出し** になる。検証と破壊が同じサーバーで起きることが
# 安全性の中身なので、偽 tmux も「条件が外れたら then 側は実行されない」を
# 模さなければならない。条件を無視して then 側を実行する偽物にすると、束縛を
# 外した欠陥版でも緑になる。
#
# 偽 tmux は 4 つのテストファイルに散っているので、条件の解き方はここに 1 つ
# だけ置く。3 つの写しが少しずつずれる、というのがこのリポジトリが何度も踏んだ
# 壊れ方である。

def fake_tmux_if_shell(argv, answers):
    """`(then_argv, stdout)` — tmux と同じ順で `if-shell` を解く。

    `then_argv` が None なら条件が外れたので then 側は実行されない。
    `answers` は書式トークン → 値 (`{"#{pid}": "900"}` 等)。
    """
    at = argv.index("-F")
    condition = argv[at + 1]
    for token, value in answers.items():
        condition = condition.replace(token, str(value))
    m = re.fullmatch(r"#\{==:([^,}]*),([^,}]*)\}", condition)
    if m is None:
        raise AssertionError(
            f"fake tmux が評価できない条件式: {argv[at + 1]!r} → {condition!r}")
    branches = argv[at + 2:]
    if m.group(1) == m.group(2):
        return ["tmux"] + branches[0].split(), ""
    if len(branches) > 1:
        # `display-message -p -- <印>` の最後の語が印。
        return None, branches[1].split()[-1] + "\n"
    return None, ""


# ---------------------------------------------------------------------------
# 本物の「空のペイン」 — idle なシェルを pty の上に立てる
# ---------------------------------------------------------------------------
#
# t041 (Codex 6 巡目 P1-1) で、ペインが空であることは**積極的に示す**ものになった:
# root プロセスがシェルで、argv が 1 語で、端末を持ち、その端末の前景グループで、
# 眠っていて、子が居ない。それ以前は「中の人を認識できなかった」だけで空と
# 見なされていたので、テストは *python プロセス自身* を husk の代わりに使えていた。
# python は idle なシェルではないので、もう代わりにならない。
#
# 代わりにここで本物を 1 つ用意する。fake が返す pid がこれになることで、
# 「husk は今まで通り片付けられる」というテストが、**本物の husk** に対して
# 行われるようになる。

@pytest.fixture
def idle_pane_shell(tmp_path):
    """実在する idle なペインシェルの pid を返す。"""
    import os
    import pty
    import signal
    import sys
    import time

    sys.path.insert(0, str(__import__("pathlib").Path(__file__).resolve().parent.parent / "scripts"))
    import lib_mux

    # 素の HOME。実機の ~/.bashrc は自前でプロセスを起こす (tmux auto-attach 等) ので、
    # それを読むと「子の居ないシェル」ではなくなる。
    home = tmp_path / "pane-home"
    home.mkdir(exist_ok=True)

    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.environ["HOME"] = str(home)
            os.environ["PS1"] = "$ "
            for leak in ("BASH_ENV", "ENV"):
                os.environ.pop(leak, None)
            os.execvp("bash", ["bash"])     # argv 1 語、tty 上で対話
        except BaseException:
            os._exit(127)

    # idle で、かつ**少し後もまだ idle**であること。起動ファイルにまだ取りかかって
    # いないシェルは、読み終えて待っているシェルと見分けがつかない。
    deadline = time.time() + 10.0
    stable = 0
    while time.time() < deadline:
        if lib_mux._pane_shell_state(pid) == lib_mux.PANE_IDLE:
            stable += 1
            if stable >= 3:
                break
        else:
            stable = 0
        time.sleep(0.1)
    else:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        os.close(fd)
        pytest.skip("could not bring up an idle shell on a pty")

    try:
        yield pid
    finally:
        try:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        except (ProcessLookupError, ChildProcessError):
            pass
        os.close(fd)
