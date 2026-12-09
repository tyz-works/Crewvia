"""使い捨ての target repo (bare の origin + clone)。

target_dir の task は PR-2 (knowledge/git-policy.md §17) から、target repo の主 checkout の中に worktree を作る。
旧仕様 (worktree を作らない) を前提に「ただの空 dir」を target_dir にしていたテストは、これで本物の git repo を作る。
git の identity は env に頼らず `-c` で渡す。
"""

from __future__ import annotations

import pathlib
import subprocess

_ID = ["-c", "user.name=t", "-c", "user.email=t@example.com"]


def make_target_repo(clone: pathlib.Path, origin: pathlib.Path | None = None) -> pathlib.Path:
    """`clone` (主 checkout) を origin 付きの git repo にして返す。`clone` は無いか空の dir。origin は clone の隣の `<名前>-origin.git`。"""
    clone = pathlib.Path(clone)
    origin = pathlib.Path(origin) if origin else clone.parent / f"{clone.name}-origin.git"
    subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(origin)], check=True, capture_output=True)
    clone.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "init", "-q", "-b", "main", str(clone)], check=True, capture_output=True)
    (clone / "README").write_text("x\n")
    for args in (["add", "README"], [*_ID, "commit", "-q", "-m", "init"],
                 ["remote", "add", "origin", str(origin)], ["push", "-q", "origin", "main"],
                 ["remote", "set-head", "origin", "main"]):
        subprocess.run(["git", "-C", str(clone), *args], check=True, capture_output=True)
    return clone
