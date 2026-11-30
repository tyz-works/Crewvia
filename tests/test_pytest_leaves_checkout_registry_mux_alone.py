#!/usr/bin/env python3
"""pytest は本物の checkout の `registry/mux` に何も書かない (lock・印・記録)。

#458 の P3: `HerdrBackend.spawn` の `.herdr-spawn-*.lock`、`.tabcreate` の印、pane 記録、
`.records.lock` は `lib_mux._own_repo_root()` (= lib_mux.py の置き場所) の下に書かれる。
`tests/conftest.py` の autouse fixture (`_registry_mux_isolated_from_checkout`) が
それをテストごとの tmp に向ける。この検査は「1 ファイルを回した前後で checkout の
registry/mux (隠しファイル含む) が増えていない」ことを別プロセスの pytest で見る。
"""

import os
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
MUX_DIR = REPO_ROOT / "registry" / "mux"

#: registry/mux に書く経路を通るファイル (spawn lock・印・記録・subprocess の CLI)。
FILES = (
    "tests/test_mux_production_safety.py",
    "tests/test_herdr_leftover_tab_and_shell_pid.py",
)


def _listing():
    if not MUX_DIR.is_dir():
        return set()
    return {p.name for p in MUX_DIR.iterdir()}


def test_running_mux_tests_adds_nothing_to_the_checkout_registry_mux():
    before = _listing()
    env = dict(os.environ)
    # 入れ子の pytest は自分の宛先・隔離を conftest で作り直す。
    env.pop("PYTEST_XDIST_WORKER", None)
    out = subprocess.run(
        [sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider", *FILES],
        cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=300)
    assert out.returncode == 0, out.stdout[-2000:] + out.stderr[-2000:]
    added = sorted(_listing() - before)
    assert added == [], f"pytest left files in the checkout's registry/mux: {added}"
