#!/usr/bin/env python3
"""scripts/lib_rm_guard.py — 再帰 + 強制の rm (rm -r -f 系) の判定の唯一の入口。

設計: knowledge/rm-guard.md。hooks/pre-tool-use.sh が Bash の command を stdin の hook JSON で渡し、ここが判定する。

- command の中のどこかに「再帰 (-r/-R/--recursive) と強制 (-f/--force) の両方を持つ rm」が見えたら判定に入る。
  見えなければ何もしない (空出力)。見つけ損ねは素通しなので、見つける側は広く (迷ったら判定に入る)。
- 判定に入ったら、次を **全部** 満たすときだけ通す (= 何も出さない)。それ以外は deny の hook JSON を出す:
  * command 全体が rm 1 つだけ・メタ文字なし・全パスが絶対パス
  * 各パスの「親を realpath した実体 + 末尾 1 要素」が、config で許した場所の真に内側
- 許す場所は config (`scripts/lib_config.py` 経由) の `rm_guard.allowed_dirs` / `rm_guard.allowed_name_sequences`。
  既定は空 = 全部 deny。config が読めない・形が違う = deny (許可に倒さない)。

CLI:
    python3 lib_rm_guard.py [--repo-root DIR]   # stdin = hook の JSON。通す/対象外 = 空出力で exit 0、止める = deny JSON を出力して exit 0
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import sys
from pathlib import Path

_SCRIPTS_DIR = Path(__file__).resolve().parent
if str(_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPTS_DIR))

import lib_config as _config  # noqa: E402

#: 判定の対象になる rm の単語 (コマンドの頭になりうる位置: 行頭・空白・区切り・引用符・パス区切り・バックスラッシュの直後)。
_RM_WORD = re.compile(r"(?:^|[\s;&|(`{/\\\"'])rm(?=[\s\"']|$)")
#: 通すコマンドに含めてはいけない文字 (結合・置換・展開・リダイレクト・glob・エスケープ・改行)。
_FORBIDDEN = frozenset(";&|$`()<>*?[]{}~\\\n\r!")
_SEPARATOR_RE = re.compile(r"[;&|)`\n]")
_PUNCT_ONLY_RE = re.compile(r"^[();<>|&]+$")


class Verdict:
    """通す = reason が None。"""

    def __init__(self, reason=None):
        self.reason = reason


# ----------------------------------------------------------------------------------------------
# 見つける側 (広く)
# ----------------------------------------------------------------------------------------------

def _rm_flags(tokens):
    """(recursive, force)。`--` より前のオプションだけ見る。"""
    recursive = force = False
    for t in tokens:
        if t == '--':
            break
        if t == '--recursive':
            recursive = True
        elif t == '--force':
            force = True
        elif t.startswith('-') and not t.startswith('--'):
            if 'r' in t or 'R' in t:
                recursive = True
            if 'f' in t:
                force = True
    return recursive, force


def _split_loose(seg):
    try:
        return shlex.split(seg)
    except ValueError:
        return seg.split()


def _found_by_regex(cmd):
    """rm の単語から次の区切りまでを切り出して判定 (引用符の中の rm・bash -c "…" も拾う)。"""
    for m in _RM_WORD.finditer(cmd):
        seg = _SEPARATOR_RE.split(cmd[m.end():], maxsplit=1)[0]
        r, f = _rm_flags(_split_loose(seg))
        if r and f:
            return True
    return False


def _found_by_tokens(cmd):
    """引用符を理解して区切る (引用符の中の ; で切れて -f を見落とす形を拾う)。読めなければ False (他の経路に任せる)。"""
    try:
        lex = shlex.shlex(cmd.replace('\n', ' ; '), posix=True, punctuation_chars=True)
        lex.whitespace_split = True
        toks = list(lex)
    except ValueError:
        return False
    i = 0
    n = len(toks)
    while i < n:
        t = toks[i]
        if not _PUNCT_ONLY_RE.match(t) and os.path.basename(t.lstrip('\\')) == 'rm':
            j = i + 1
            seg = []
            while j < n and not _PUNCT_ONLY_RE.match(toks[j]):
                seg.append(toks[j])
                j += 1
            r, f = _rm_flags(seg)
            if r and f:
                return True
        i += 1
    return False


def looks_recursive_force(cmd):
    """command のどこかに再帰 + 強制の rm があるか。素の文字列・引用符の解釈・引用符と \\ を除いた形の 3 通りで探す。"""
    if _found_by_regex(cmd) or _found_by_tokens(cmd):
        return True
    squashed = re.sub(r"[\"'\\]", '', cmd)       # r""m / \rm / -r""f のような分割
    if squashed != cmd and (_found_by_regex(squashed) or _found_by_tokens(squashed)):
        return True
    return False


# ----------------------------------------------------------------------------------------------
# 許す場所 (config)
# ----------------------------------------------------------------------------------------------

def load_places(repo_root=None):
    """(dirs, seqs) か、読めなければ (None, 理由)。dirs = realpath 済みの絶対パス list、seqs = 名前 tuple の list。

    形が違う値は**捨てる** (許す側が狭まるだけ)。list でないものは空扱い。"""
    cfg = _config.load_effective(repo_root)
    if _config.is_unreadable(cfg):
        return None, f'config を読めない ({getattr(cfg, "reason", "unreadable")})'
    found, section = _config.get_dotted(cfg, 'rm_guard')
    if not found:
        return [], []
    if not isinstance(section, dict):
        return [], []
    dirs = []
    raw = section.get('allowed_dirs')
    for d in raw if isinstance(raw, list) else []:
        if not isinstance(d, str) or not d.startswith('/'):
            continue
        real = os.path.realpath(d)
        if real == '/':                       # 全部を許すことになる
            continue
        dirs.append(real)
    seqs = []
    raw = section.get('allowed_name_sequences')
    for s in raw if isinstance(raw, list) else []:
        if not isinstance(s, str):
            continue
        parts = [p for p in s.strip('/').split('/')]
        if not parts or any(p in ('', '.', '..') for p in parts):
            continue
        seqs.append(tuple(parts))
    return dirs, seqs


def _inside(target, dirs, seqs):
    """None = 許す。それ以外は理由。"""
    base = os.path.basename(target)
    if base in ('', '.', '..'):
        return f'パスの末尾が {base or "/"}: {target}'
    parent = os.path.realpath(os.path.dirname(target))
    real = os.path.join(parent, base)    # 末尾はたどらない: rm はリンク自体を消す
    for d in dirs:
        if real == d:
            return f'{d} そのものは消せない'
        if real.startswith(d + os.sep):
            return None
    parts = real.split(os.sep)
    for seq in seqs:
        n = len(seq)
        for i in range(len(parts) - n):
            if tuple(parts[i:i + n]) == seq:
                if parts[i + n]:
                    return None
        for i in range(len(parts) - n + 1):
            if tuple(parts[i:i + n]) == seq and i + n == len(parts):
                return f'{os.sep.join(parts)} そのものは消せない'
    return f'消してよい場所 (config の rm_guard) の外: {real}'


# ----------------------------------------------------------------------------------------------
# 判定
# ----------------------------------------------------------------------------------------------

def judge_command(cmd, repo_root=None):
    """対象外 (再帰 + 強制の rm が無い) = None。見つけたら Verdict (reason None = 通す)。"""
    if not looks_recursive_force(cmd):
        return None
    stripped = cmd.strip()
    bad = sorted(set(stripped) & _FORBIDDEN)
    if bad:
        return Verdict('rm -r -f は 1 つの rm だけを、記号 (' + ' '.join(repr(c) for c in bad) + ') を使わずに書く')
    try:
        toks = shlex.split(stripped)
    except ValueError as e:
        return Verdict(f'コマンドを読めない ({e})')
    if not toks or toks[0] != 'rm':
        return Verdict('rm -r -f は rm で始まるコマンド 1 つだけにする')
    paths = []
    after = False
    for t in toks[1:]:
        if not after and t == '--':
            after = True
        elif not after and t.startswith('-'):
            continue
        else:
            paths.append(t)
    if not paths:
        return Verdict('消すパスがない')
    dirs, seqs = load_places(repo_root)
    if dirs is None:
        return Verdict(seqs)                   # config を読めない (理由が入っている)
    if not dirs and not seqs:
        return Verdict('rm -r -f は止めています (config の rm_guard に消してよい場所が無い)')
    for p in paths:
        if len(p) > 1:
            p = p.rstrip('/') or '/'
        if not p.startswith('/'):
            return Verdict(f'絶対パスで書く: {p}')
        reason = _inside(p, dirs, seqs)
        if reason is not None:
            return Verdict(reason)
    return Verdict(None)


def deny_json(reason):
    return json.dumps({'hookSpecificOutput': {
        'hookEventName': 'PreToolUse',
        'permissionDecision': 'deny',
        'permissionDecisionReason': '[rm-guard] 止めました: ' + reason,
    }}, ensure_ascii=False)


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument('--repo-root', default=None)
    args = ap.parse_args(argv)
    try:
        data = json.loads(sys.stdin.read())
    except ValueError:
        sys.stdout.write(deny_json('hook の入力を読めない'))
        return 0
    if not isinstance(data, dict):
        sys.stdout.write(deny_json('hook の入力の形が違う'))
        return 0
    if data.get('tool_name') != 'Bash':
        return 0
    ti = data.get('tool_input')
    cmd = ti.get('command') if isinstance(ti, dict) else None
    if not isinstance(cmd, str) or not cmd:
        return 0
    verdict = judge_command(cmd, args.repo_root)
    if verdict is not None and verdict.reason is not None:
        sys.stdout.write(deny_json(verdict.reason))
    return 0


if __name__ == '__main__':
    sys.exit(main())
