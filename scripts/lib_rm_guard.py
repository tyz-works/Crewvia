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
_RM_WORD = re.compile(r"(?:^|[\s;&|(`{,/\\\"'])rm(?=[\s;\"')`,}]|$)")
#: rm の直後の `)` / バッククォート (空白・; を挟んでもよい)。その後ろが rm の引数として続く ($(which rm) -rf x)。
_AFTER_RM_CLOSE = re.compile(r"[\s;]*[)`]+")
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
        if t.startswith('--') and len(t) > 2:
            # GNU rm は getopt_long なので一意な省略形を受け付ける (--rec / --for / --r / --f)。
            # r で始まる長オプションは recursive だけ、f で始まるのは force だけ。
            name = t[2:].split('=', 1)[0]
            if name and 'recursive'.startswith(name):
                recursive = True
            if name and 'force'.startswith(name):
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
        rest = cmd[m.end():]
        # $(which rm) -rf x / `which rm` -rf x: rm の直後の ) や ` を読み飛ばして、その後ろの引数を見る。
        close = _AFTER_RM_CLOSE.match(rest)           # `rm )` `rm;)` のように空白や ; を挟む形も
        if close:
            rest = rest[close.end():]
        seg = _SEPARATOR_RE.split(rest, maxsplit=1)[0]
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


_ANSI_C_RE = re.compile(r"\$'((?:[^'\\]|\\.)*)'", re.S)
_ANSI_SIMPLE = {'a': '\a', 'b': '\b', 'e': '\x1b', 'E': '\x1b', 'f': '\f', 'n': '\n', 'r': '\r',
                't': '\t', 'v': '\v', '\\': '\\', "'": "'", '"': '"', '?': '?'}
_ANSI_ESC_RE = re.compile(r"\\(?:x([0-9A-Fa-f]{1,2})|u([0-9A-Fa-f]{1,4})|U([0-9A-Fa-f]{1,8})|([0-7]{1,3})|(.))", re.S)


def _decode_ansi_c(body):
    """$'…' の中身を bash と同じ規則でほどく (\\xHH・\\NNN・\\uHHHH・\\n など)。"""
    def one(m):
        x, u, bu, octal, other = m.groups()
        try:
            if x is not None:
                return chr(int(x, 16))
            if u is not None:
                return chr(int(u, 16))
            if bu is not None:
                return chr(int(bu, 16))
            if octal is not None:
                return chr(int(octal, 8) & 0xFF)
        except (ValueError, OverflowError):
            return ''
        return _ANSI_SIMPLE.get(other, '\\' + other)
    return _ANSI_ESC_RE.sub(one, body)


def _unwrap_ansi_c(cmd):
    """$'…' を中身 (ほどいた文字列) に置き換えた形。無ければ cmd のまま。"""
    return _ANSI_C_RE.sub(lambda m: _decode_ansi_c(m.group(1)), cmd)


class _TooManyExpansions(Exception):
    pass


#: ブレース展開の結果の上限。超えたら展開しきれないので「見つかった」側に倒す (judge_command が { を理由に止める)。
_BRACE_LIMIT = 1024
#: 展開で作る文字列の長さの合計の上限 (処理量の上限。超えたら同じく止める側)。
_BRACE_CHARS = 200_000
#: 1 つの単語の中の { の数・長さの上限 (これを超える単語は展開せず止める側)。
_BRACE_WORD_MAX_OPEN = 16
_BRACE_WORD_MAX_LEN = 1024
#: カンマを持つ {…} の中に引用符・バックスラッシュ・空白がある (単語ごとの展開では確かめられない形)。
def _has_risky_brace_group(s):
    """カンマを持つ {…} (入れ子のどの深さでも・閉じていなくても) の中に引用符・\\・空白がある。深さを数える 1 回の走査。"""
    stack = []                                    # 各要素 = [カンマがあるか, 引用・空白があるか]
    for c in s:
        if c == '{':
            stack.append([False, False])
        elif c == '}':
            if stack:
                comma, odd = stack.pop()
                if comma and odd:
                    return True
        elif stack:
            if c == ',':
                stack[-1][0] = True
            elif c in '"\'\\$()`<>;&|' or c.isspace():     # 単語ごとの展開が扱えない文字
                for g in stack:
                    g[1] = True
    return any(comma and odd for comma, odd in stack)
_WORD_SPLIT_RE = re.compile(r"(\s+|[;&|()`<>])")


def _brace_expand_words(s, counter):
    """単語ごとに展開する (区切りや空白・; & | ( ) ` < > はそのまま残す)。`{rm,-rf,/x}; true` の `; true` を複製しない。"""
    out = []
    for piece in _WORD_SPLIT_RE.split(s):
        if '{' in piece:
            if piece.count('{') > _BRACE_WORD_MAX_OPEN or len(piece) > _BRACE_WORD_MAX_LEN:
                raise _TooManyExpansions()
            piece = _brace_expand(piece, counter)
        out.append(piece)
    return ''.join(out)


def _brace_expand(s, counter):
    """bash の {a,b} 展開 (引用符は無視 = 展開しすぎる側)。結果の単語を空白でつないだ 1 つの文字列を返す。

    `{rm,-rf,/x}` → `rm -rf /x`・`r{m,}` → `rm r`・`-{r,f}` → `-r -f`。カンマの無い {…} は展開しない。"""
    i = 0
    while True:
        start = s.find('{', i)
        if start < 0:
            return s
        depth = 0
        commas = []
        end = -1
        for j in range(start, len(s)):
            c = s[j]
            if c == '{':
                depth += 1
            elif c == '}':
                depth -= 1
                if depth == 0:
                    end = j
                    break
            elif c == ',' and depth == 1:
                commas.append(j)
        if end < 0 or not commas:
            i = start + 1
            continue
        pre, post = s[:start], s[end + 1:]
        cuts = [start] + commas + [end]
        alts = [s[cuts[k] + 1:cuts[k + 1]] for k in range(len(cuts) - 1)]
        out = []
        for a in alts:
            counter[0] += 1
            counter[1] += len(pre) + len(a) + len(post)
            if counter[0] > _BRACE_LIMIT or counter[1] > _BRACE_CHARS:
                raise _TooManyExpansions()
            out.append(_brace_expand(pre + a + post, counter))
        return ' '.join(out)


def _candidate_forms(cmd):
    """探す形の一覧。素の文字列・$'…' をほどいた形・ブレース展開した形、それぞれ引用符と \\ を除いた形も。

    ブレース展開が上限を超えたら _TooManyExpansions (呼び出し側が「見つかった」に倒す)。"""
    bases = [cmd]
    ansi = _unwrap_ansi_c(cmd)
    if ansi != cmd:
        bases.append(ansi)
    seen = set()

    def fresh(f):
        if f in seen:
            return False
        seen.add(f)
        return True

    for b in bases:
        for v in (b, re.sub(r"[\"'\\]", '', b)):                 # r""m / \rm / -r""f のような分割
            if fresh(v):
                yield v
            if '{' not in v:
                continue
            counter = [0, 0]                                     # この v の展開全部で 1 つ (上限を回数・文字数の合計で数える)
            cheap = re.sub(r"[{},]", ' ', v)                     # 旧来の区切り置換 (安い。先に見る)
            if fresh(cheap):
                yield cheap
            words = _brace_expand_words(v, counter)              # 単語ごとの展開 (区切りの後ろを複製しない)
            if fresh(words):
                yield words
            if len(v) <= _BRACE_WORD_MAX_LEN * 4:
                whole = _brace_expand(v, counter)                # 全体を 1 つとして展開 (空白を含む引用が {} の中にある形)
                if fresh(whole):
                    yield whole
            elif _has_risky_brace_group(v):
                raise _TooManyExpansions()                       # 長すぎて全体を展開できず、確かめられない形。止める側


def looks_recursive_force(cmd):
    """command のどこかに再帰 + 強制の rm があるか。_candidate_forms の各形を、正規表現と引用符を理解した分割の両方で探す。"""
    try:
        for form in _candidate_forms(cmd):
            if _found_by_regex(form) or _found_by_tokens(form):
                return True
    except _TooManyExpansions:
        return True          # 展開しきれない = 見つけられない。素通しにせず判定に入れる (judge_command が { で止める)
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
        trailing_slash = len(p) > 1 and p.endswith('/')
        if len(p) > 1:
            p = p.rstrip('/') or '/'
        if not p.startswith('/'):
            return Verdict(f'絶対パスで書く: {p}')
        if trailing_slash and os.path.islink(p):
            # 末尾 / 付きのリンクは rm がリンク先に降りて中身を消す (リンク自体ではない)。
            return Verdict(f'末尾 / 付きのシンボリックリンクはリンク先の中身を消す: {p}')
        reason = _inside(p, dirs, seqs)
        if reason is not None:
            return Verdict(reason)
    return Verdict(None)


def deny_json(reason):
    return json.dumps({'hookSpecificOutput': {
        'hookEventName': 'PreToolUse',
        'permissionDecision': 'deny',
        'permissionDecisionReason': '[rm-guard] 止めました: ' + reason,
    }}, ensure_ascii=False, separators=(',', ':'))   # hook が空白なしの接頭辞で前方一致を見る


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
