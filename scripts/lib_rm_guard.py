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
import fnmatch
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
_RM_WORD = re.compile(r"(?:^|[\s;&|(`{,/\\\"'])rm(?=[\s;\"')`,}$\\]|$)")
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


_LINE_CONT_RE = re.compile(r"\\\r?\n")
#: `$IFS` / `${IFS}` / `${IFS:0:1}` (bash は空白で語を割る)。
_IFS_RE = re.compile(r"\$(?:\{IFS[^}]*\}|IFS\b)")
#: `{r..r}` のような連番のブレース (カンマ無し)。先頭の要素に置き換える。
_SEQ_BRACE_RE = re.compile(r"\{([^{}.,\s]*)\.\.[^{}\s]*\}")
_BRACE_CHARS_RE = re.compile(r"[{},]")
#: `{a,b}` (入れ子なし)。各ブレースの 1 つめの選択肢だけを残す (本物の展開はしない)。
_FIRST_ALT_RE = re.compile(r"\{([^{},]*),[^{}]*\}")
_SHELL_WORD_RE = re.compile(r"[^\s;&|()`]+")
_ENDS_WITH_RM_RE = re.compile(r"(?:^|/)r" + "m$")


def _first_alt(s):
    prev = None
    while prev != s:
        prev, s = s, _FIRST_ALT_RE.sub(r"\1", s)
    return s


def _first_alt_rm_words(s):
    """語ごとに、各ブレースを 1 つめの選択肢に置き換えた結果が rm か …/rm で終わる語だけ置き換える。

    ほかの語は元のまま残す (フラグ側の `-r{x,f}` / `{-r,-f}` は _cheap が全選択肢を見えるようにする)。
    本物の展開はしない。"""
    if '{' not in s:
        return s
    s = _IFS_RE.sub(' ', s)      # `${IFS}` の `{}` を語の中に残さない (空白で語が割れる)

    def one(m):
        w = _first_alt(m.group(0))
        return w if _ENDS_WITH_RM_RE.search(w) else m.group(0)
    return _SHELL_WORD_RE.sub(one, s)


def _glob_words_to_rm(s):
    """glob の語 (r[m] / r? / r* / /usr/bin/r?) で、最後の要素が fnmatch で "rm" に一致するものを rm に置き換える。

    語ごとに調べる (長い 1 語に対する正規表現のバックトラックを避ける)。`*` だけ・`?` だけは対象にしない (cp * など)。"""
    def one(m):
        w = m.group(0)
        if not any(c in w for c in '?*['):
            return w
        head, sep, base = w.rpartition('/')
        # bash の [^x] は否定 (fnmatch は ! だけ)。[:alpha:] 等のクラスは m として扱う (広く一致させる = 止める側)。
        base = re.sub(r"\[:[a-z]+:\]", 'm', base)
        base = re.sub(r"\[\^", '[!', base)
        if re.search(r"[rm]", base) and fnmatch.fnmatchcase('rm', base):
            return head + sep + 'rm'
        return w
    return _SHELL_WORD_RE.sub(one, s)


_LETTER_SEQ_RE = re.compile(r"\{([A-Za-z])\.\.([A-Za-z])(?:\.\.-?[0-9]+)?\}")      # {a..z..2} の増分つきも (範囲を広めに見る = 止める側)


def _seq_forms(s):
    """{q..s} のような 1 文字の範囲を、rm の語・フラグの文字 (r R f m) を含むならその文字に置き換えた形 (と rf に置き換えた形)。

    bash は範囲の全部を展開するが、ここでは rm を見つけるための近似 (範囲が長い・多段の組み合わせは見逃しうる。knowledge/rm-guard.md)。"""
    if '..' not in s:
        return
    for c in 'rRfm':
        def one(m, c=c):
            lo, hi = sorted((m.group(1), m.group(2)))
            return c if lo <= c <= hi else m.group(1)
        f = _LETTER_SEQ_RE.sub(one, s)
        if f != s:
            yield f
    f = _LETTER_SEQ_RE.sub('rf', s)
    if f != s:
        yield f


def _cheap(s, brace_to=' '):
    """rm を見つけるためだけの安い正規化 (判定後の「許す形」の条件には使わない)。

    $IFS を空白に・{X..Y} を X に・{ } , を空白に (brace_to='' なら消してつなげる: r{m,} -> rm)・glob の語を rm に。
    ブレースを本当には展開しない。"""
    s = _IFS_RE.sub(' ', s)
    s = _SEQ_BRACE_RE.sub(r"\1", s)
    s = _BRACE_CHARS_RE.sub(brace_to, s)
    return _glob_words_to_rm(s)


def _candidate_forms(cmd):
    """探す形の一覧。行継続を消した上で、素の形・$'…' をほどいた形、それぞれ引用符と \\ を除いた形と、その安い正規化。"""
    cmd = _LINE_CONT_RE.sub('', cmd)
    bases = [cmd]
    ansi = _unwrap_ansi_c(cmd)
    if ansi != cmd:
        bases.append(ansi)
    seen = set()
    for b in bases:
        for v in (b, re.sub(r"[\"'\\]", '', b)):                 # r""m / \rm / -r""f のような分割
            fa = _first_alt_rm_words(v)
            forms = [v, _cheap(v), _cheap(v, ''), _cheap(fa), _cheap(fa, '')]
            forms += [_cheap(x, y) for z in (v, fa) for x in _seq_forms(z) for y in (' ', '')]
            for f in forms:
                if f not in seen:
                    seen.add(f)
                    yield f


def looks_recursive_force(cmd):
    """command のどこかに再帰 + 強制の rm があるか。_candidate_forms の各形を、正規表現と引用符を理解した分割の両方で探す。

    rm が見えなければ False (何もしない)。上限で「見つかった」に倒す経路は持たない。"""
    for form in _candidate_forms(cmd):
        if _found_by_regex(form) or _found_by_tokens(form):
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
