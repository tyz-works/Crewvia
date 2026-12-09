#!/usr/bin/env python3
"""hooks/lib_main_repo_git_guard.py

t001 (mission 20260908-main-repo-protection): Bash 経由で主リポジトリ
($CREWVIA_REPO_ROOT) に対して破壊的な git 操作を行おうとしていないかを判定する。
hooks/pre-tool-use.sh の Bash git ガードから呼ばれる。

背景: PR#182 (t011/t014) の worktree scope guard は Edit/Write/MultiEdit/
NotebookEdit のみを対象としており、Bash 経由の
`cd $CREWVIA_REPO_ROOT && git checkout -b ...` のような操作は対象外だった。
2026-09-08 に docs Worker (worktree モードで作業中) が実際にこの経路で主
リポジトリのブランチを main から切り替える事故を起こした (Director が検知・
復旧、実害なし。Sofia でも同種の事故があり2回目)。

検証済み (Director, git 2.43.0。再調査不要): git の reference-transaction
hook は `git checkout <existing>` / `git switch <existing>` に一切発火しない
(HEAD は symbolic ref であり ref transaction を通らない)。「HEAD の移動そのもの
を止める」手段は git hook 経由では原理的に存在しないため、主防御はこの Bash
コマンド文字列ガードで行う。

呼び出し形: `python3 hooks/lib_main_repo_git_guard.py <command> <repo_abs>` (argv 形・互換) または
`<command> | python3 hooks/lib_main_repo_git_guard.py <repo_abs>` (stdin 形。hook はこちら。
command は 128KB 超になりうり、argv だと exec が E2BIG で失敗して判定が走らないため)。
出力は OK / DENY の 1 語。それ以外・非 0 終了は呼び出し側が拒否に倒す。

判定方式: コマンド文字列に「主リポジトリへの参照」($CREWVIA_REPO_ROOT /
$CREWVIA_REPO の変数表記、または主リポジトリの絶対パス) と「破壊的 git 動詞」
(checkout/switch/reset/merge/rebase/commit/clean/stash/branch -D/worktree add)
が同居していたら DENY。読み取り系 (status/log/diff/show) は対象外。

主リポジトリへの参照が `.claude/worktrees/` へ続く場合は対象外とする — それは
別の独立した worktree checkout (別の .git を持つ) への参照であり、そこでの
通常の git 操作 (checkout -b 等) を誤ってブロックしないため。これが誤爆防止の
最重要ポイント (worktree Worker が一切作業できなくなる事故を防ぐ)。

判定前に、コマンド文字列内のクォート区間 (シングル/ダブル) の中身を空白で
マスクする。plan.sh done の Result 引数のように、事故を説明する文章の中で
偶然 "git checkout" や "$CREWVIA_REPO_ROOT" という文字列が引用されただけの
ケース (このタスク自身の Result がまさにそれに該当しうる) を誤検知しないため。
ただしコマンド置換 ($(...) / `...`) を含む場合、クォート内であっても実際に
シェルへ渡されて実行されるため、見逃しを避けるためマスクせず元のコマンド文字列
全体で判定する (フェイルセーフ: 検出漏れより誤検知の方が安全な方向)。

t001 (20261209-git-guard-cwd / knowledge/git-policy.md §17.17) で `--cwd` (hook 入力 JSON の .cwd) と
evaluate_by_cwd() を追加し、cwd が主 checkout の素の git・二重引用符・相対パスの cd も止める (下の
「t001」節)。以下は文字列判定そのものの限界 (解決できないときだけこちらに倒れる):
  - 変数に一度代入してから使う形 (`R=$CREWVIA_REPO_ROOT; cd $R && git ...`) は
    検出できない。
  - 相対パスでの到達 (`cd ../../.. && git checkout ...`) は、.cwd が無いとき検出できない。
  - クォートの対応を厳密にパースしていない (エスケープされたクォート等は
    考慮しない) ベストエフォートのヒューリスティックである。

t005 (Seo/Opus 5 レビュー [P1][P2] への対応。PR#186 の同 branch に追加):

[P1] 当初の判定は「参照」と「破壊的動詞」が同一コマンド文字列のどこかに
同居していれば DENY としていたが、これは「参照が main repo を操作対象に
している」ことを見ておらず、read-only な呼び出し (`cat $CREWVIA_REPO_ROOT/
knowledge/bash.md` 等) の隣に別コマンドとして破壊的 git 操作 (worktree 内・
main repo 非対象) があるだけで誤爆していた。加えて DESTRUCTIVE_VERB_RE の
`[^|;&]*` に改行が含まれておらず、複数行スクリプトでは行をまたいだ誤マッチ
(1 行目の `git` と 3 行目の `stash` が「同一コマンド」として結合される等) も
発生していた。Seo 実測 (本番同形 env) で 5 パターンの誤爆を確認、修正案の
「検出 14/14 を維持したまま誤爆だけ消える」ことも実測で裏取り済み。

修正:
  - `[^|;&]*` → `[^|;&\n]*` (改行を制御演算子と同格に扱う)
  - has_main_repo_reference() を「参照の直前が操作対象を指定する構文
    (`cd `/`pushd `/`git -C `/`--git-dir=`/`--work-tree=`) の場合のみ真」に
    変更。QA (t003) が確認した検出 14 ケースはすべて `cd <ref> &&` 形か
    `git -C <ref>` 形であり、この条件を満たす。

[P2] decide() は `$(` またはバッククォートがコマンド文字列に 1 つでもあれば
クォートマスクを丸ごとスキップしていたが、シングルクォート内のバッククォート
はシェル的に完全に無害 (展開されない) であるにも関わらず区別していなかった。
結果、事故コマンドをシングルクォートで引用しただけの報告コマンド
(plan done t003 '(バッククォート)cd $CREWVIA_REPO_ROOT && git checkout -b x(バッククォート) を確認')
まで誤って DENY していた (PR#183 [P2] と同型の自己矛盾)。

修正: コマンド置換記法 (`$(` / バッククォート) が **シングルクォート区間の
外** (裸の位置、またはダブルクォート内 — ダブルクォート内でもシェルは実際に
展開・実行するため「外」扱いにする) にある場合だけフェイルセーフ (マスク
省略) に倒す。シングルクォート区間の外に実在する場合のみ意味があるため、
検出漏れは生まれない。

t007 (Seo の差分検証 (旧 d331ba6 vs 新 3ed0e13) が検出した検出力の退行への対応。
PR#186 の同 branch に追加):

t005 [P1] の `_OPERAND_PREFIX_RE` は「操作対象指定トークンの直後に参照が直接
隣接している」ことを要求していたため、間にオプションが1語でも入ると判定が
外れていた (`cd -- <ref>` / `cd -P <ref>` / `pushd -n <ref>` /
`git --no-pager -C <ref>` がいずれも旧 DENY → 新 OK に劣化)。
`git -C<ref>` の密着形は git 自身が unknown option で拒否するため到達経路で
はない (Director 実測確認済み)。

修正: `_OPERAND_PREFIX_RE` の cd/pushd/git -C いずれも「ハイフンで始まる
オプション語の連続 (`(?:[ \t]+-[^ \t]*)*`) を挟んでよい」形に緩和した。
git 側は `-C` までの任意文字列で緩めるのではなく、cd/pushd と同じ「オプション
語の連続のみ」に絞った — `git log -C` / `git diff -C` / `git blame -C`
(コピー検出オプションで repo path 指定ではない) まで誤って main repo 操作
とみなし、同一文字列中の無関係な別コマンドの破壊的動詞と組み合わさって誤 DENY
する新規の P1 型退行を避けるため (詳細は _OPERAND_PREFIX_RE のコメント参照)。

t001 (§17.17): `--cwd <abs>` (stdin 形のみ) を渡すと、コマンドを語に割って cd / pushd / git -C /
--git-dir / --work-tree を追い、破壊的 git の実効ディレクトリが anchor の配下で .claude/worktrees/ の外なら
DENY。全部解決でき anchor の外なら OK (文字列判定の誤爆を上書き)。解決できないとき (知らない変数・
コマンド置換・.cwd 無し・git が先頭の語でない。`/usr/bin/git` のような basename が git の語は git として数える) は従来の文字列判定の答え。
§17.18: 評価器の OK が文字列判定を上書きするのは、引用符の外の git の出現数 (境界に - . _ / を含めない) が評価器の
解釈した git の呼び出しの数と一致するときだけ (語の位置は問わない。シェルに渡るヒアドキュメントの本文も数える)。

使い方: python3 lib_main_repo_git_guard.py "<command>" "<main_repo_abs_path>"
  stdout に "DENY" または "OK" を1行出力する。
"""
import os
import re
import sys


# `git <...破壊的動詞...>` — 制御演算子 (|;&) および改行を挟まない範囲で動詞を
# 探す。改行を除外するのは t005 の修正: bash では改行は `;` と同格の区切りだが
# 正規表現上は素通りするため、除外しないと複数行スクリプトが事実上ひとつの窓に
# なり、無関係な行の動詞まで拾ってしまう。
# `git -C $X branch -D foo` / `git -C $X worktree add ...` のように git と動詞の
# 間にオプション (-C ${CREWVIA_REPO_ROOT} 等) が挟まるケースもあるため、
# `branch`/`worktree` と `-D`/`add` の間も同様に [^|;&\n]* で緩く許容する
# (実測: `\bgit\s+branch\b` のように git 直後の空白必須にすると
# `git -C ${CREWVIA_REPO_ROOT} branch -D x` を見逃していた)。
DESTRUCTIVE_VERB_RE = re.compile(
    r'\bgit\b[^|;&\n]*\b(?:checkout|switch|reset|merge|rebase|commit|clean|stash)\b'
    r'|\bgit\b[^|;&\n]*\bbranch\b[^|;&\n]*-D\b'
    r'|\bgit\b[^|;&\n]*\bworktree\b[^|;&\n]*\badd\b'
)

# t005 [P1]: 主リポジトリへの参照は、その直前が「操作対象を指定する構文」の
# 場合のみ「main repo を操作対象にしている」とみなす。単に文字列中のどこかに
# 参照が出現するだけ (read-only コマンドの引数、他コマンドの一部等) では
# 真としない。クォート文字 (`'`/`"`) が参照の直前に挟まるケース
# (`cd "$CREWVIA_REPO_ROOT"` 等) も許容する。
#
# t007 (t005 [P1] の検出力退行への対応。Seo の差分検証で発覚。PR#186 の同
# branch に追加): 上記は「cd/pushd/git -C の直後に参照が続く」ことを要求して
# おり、間にオプションが1語でも挟まると検出できなかった (`cd -- <ref>` /
# `cd -P <ref>` / `pushd -n <ref>` / `git --no-pager -C <ref>`)。
# `(?:[ \t]+-[^ \t]*)*` で「ハイフンで始まるオプション語の連続」だけを許容
# するよう緩和した (cd/pushd 側・git 側とも同じ形)。
#
# git 側を `\bgit\b[^|;&\n]*?[ \t]-C` のように「-C までの任意文字列」で緩め
# なかったのは意図的: それだと `git log -C <ref>` / `git diff -C <ref>` /
# `git blame -C <ref>` (これらの `-C` はコピー検出オプションで repo path
# 指定ではない) まで「main repo を操作対象にしている」と誤認し、同一コマンド
# 文字列中の無関係な箇所 (worktree ローカルの `git checkout -b` 等、`&&` で
# つながれた別コマンド) と組み合わさって誤 DENY するリスクがあった
# (P1 で直したばかりの「read-only な参照 + 別コマンドの破壊的動詞」誤爆の
# 再発)。実測: `git log -C $CREWVIA_REPO_ROOT -- f && git checkout -b x`
# ( worktree ローカルの正当な branch 作成) が緩めた版では DENY になることを
# 確認済み。オプション語 (`-` で始まるトークン) の連続のみを許容する形なら
# `log`/`diff`/`blame` のようなサブコマンド語でチェーンが途切れるため、
# この誤爆を避けつつ 4 パターンの検出も回復できる。
_OPERAND_PREFIX_RE = re.compile(
    r'(?:\bcd|\bpushd)(?:[ \t]+-[^ \t]*)*[ \t]+[\'"]?$'
    r'|\bgit\b(?:[ \t]+-[^ \t]*)*[ \t]+-C[ \t]+[\'"]?$'
    r'|--git-dir=[\'"]?$'
    r'|--work-tree=[\'"]?$'
)


def mask_quotes(command: str) -> str:
    """シングル/ダブルクォート区間の中身を空白に置換する (長さ・オフセットは維持)。

    エスケープされたクォート (`\\"` 等) は考慮しないベストエフォート実装。
    クォートの外側にある実際のシェル構文 (&&, ;, 裸の git コマンド等) は
    そのまま残るため、正規表現による検出対象として引き続き機能する。
    """
    out = list(command)
    i, n = 0, len(command)
    while i < n:
        ch = command[i]
        if ch in ("'", '"'):
            quote = ch
            j = i + 1
            while j < n and command[j] != quote:
                j += 1
            end = min(j + 1, n)
            for k in range(i, end):
                out[k] = ' '
            i = end
        else:
            i += 1
    return ''.join(out)


def has_main_repo_reference(command: str, repo_abs: str, target_dir: str = "") -> bool:
    ref_patterns = [
        re.escape(repo_abs),
        r'\$\{?CREWVIA_REPO_ROOT\}?',
        r'\$\{?CREWVIA_REPO\}?',
    ]
    if target_dir:
        # PR-3 (knowledge/git-policy.md §17.6): target_dir の task の Worker は主 checkout (TARGET_DIR) で
        # git を動かしてはいけない (作業は target の .claude/worktrees/ の worktree)。anchor に足す。
        # 絶対パスは後ろが名前の続き (`/repo` に対する `/repo-other`) でないときだけ参照とみなす (誤爆防止)
        ref_patterns += [re.escape(target_dir.rstrip('/')) + r'(?![\w.\-])', r'\$\{?TARGET_DIR\}?']
    ref_re = re.compile('(?:' + '|'.join(ref_patterns) + ')')
    for m in ref_re.finditer(command):
        tail = command[m.end():]
        if tail.startswith('/.claude/worktrees'):
            continue  # 別の独立した worktree checkout への参照 — 対象外
        head = command[:m.start()]
        if not _OPERAND_PREFIX_RE.search(head):
            continue  # main repo を操作対象にしていない (t005 [P1]) — 対象外
        return True
    return False


def _has_command_substitution_outside_single_quotes(command: str) -> bool:
    """`$(` または `` ` `` がシングルクォート区間の外にあるかを判定する (t005 [P2])。

    シングルクォート区間の中は展開が一切発生しない安全な位置なので対象外とする。
    ダブルクォート区間の中はシェルが実際にコマンド置換を展開・実行するため、
    「外」として扱う (裸の位置と同様にフェイルセーフの対象とする)。
    エスケープされたクォート等は考慮しないベストエフォート実装 (mask_quotes と
    同じ前提)。
    """
    in_single = False
    i, n = 0, len(command)
    while i < n:
        ch = command[i]
        if ch == "'":
            in_single = not in_single
        elif not in_single and (ch == '`' or command[i:i + 2] == '$('):
            return True
        i += 1
    return False


# ---------------------------------------------------------------------------
# t001 (mission 20261209-git-guard-cwd / knowledge/git-policy.md §17.17):
# 作業ディレクトリ (.cwd) とコマンド内の cd / -C を追って「その git が走るディレクトリ」を決める。
#
# 文字列判定 (上の has_main_repo_reference + DESTRUCTIVE_VERB_RE) はコマンド文字列に参照が
# 無い素の `git checkout -b x` (作業ディレクトリが主 checkout のまま) を見逃し、
# `cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit` (正当) を誤爆した。
# ここではコマンドを引用符を意識して語に割り、cd / pushd / git -C / --git-dir / --work-tree で
# 実効ディレクトリを追い、破壊的な git が anchor の配下で `.claude/worktrees/` の外で走るなら拒否する。
#
# 3 値: DENY / OK (全部解決でき anchor の外) / UNCERTAIN (解決できない・解釈しきれない)。
# UNCERTAIN は従来の文字列判定に任せる (= 今までと同じ答え。cwd が無い・cd の行き先が変数・
# コマンド置換のときは今までと変わらない)。
#
# §17.18 (20261209-git-guard-cwd-ifs): この評価器が OK で文字列判定の DENY を上書きしてよいのは、
# コマンド中のすべての git の呼び出しを解釈できたときだけ。判定は数の一致: 引用符の外に git の語として
# 現れた数 (`_GIT_TOKEN_RE`。境界に - . _ / を含めない) == 評価器が解釈した git の呼び出しの数。
# 語の位置は問わない (`sudo git${IFS}checkout`・`xargs git${IFS}…`・`bash -c git${IFS}…` の先頭以外の語も数える)。
# シェルに渡りうるヒアドキュメント (`bash <<EOF` / `… | sh`) は本文も数える。一致しなければ UNCERTAIN
# (= 文字列判定に任せる)。引用符の中身 (説明文)・パスの部品 (`t001-git-foo`・`notes/git.md`)・`git-lfs`
# は数えないので、#468 より誤爆は増えない。
# ---------------------------------------------------------------------------
_DESTRUCTIVE_SUBCOMMANDS = frozenset(
    {"checkout", "switch", "reset", "merge", "rebase", "commit", "clean", "stash"})
_LEADING_SKIP_WORDS = frozenset(
    {"!", "{", "}", "then", "do", "else", "elif", "if", "while", "until", "time",
     "command", "builtin", "exec", "nohup"})
_ASSIGN_RE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*=')
_VAR_RE = re.compile(r'\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))')

OK_ = "OK"
DENY_ = "DENY"
UNCERTAIN_ = "UNCERTAIN"


class _Word(str):
    """語の本文 (str)。`bare` = 引用符の外に書かれた部分 (引用符の中身・既知の変数の展開結果は 'Q' に置換)。
    評価器が git として数えなかった語に、裸の git が潜んでいないかを見るのに使う (§17.18)。"""
    bare = ''


class _Parsed:
    """tokens: ('seg', [words]) / ('push',) / ('pop',)。word = (text, resolved: bool)"""

    def __init__(self):
        self.tokens = []
        self.ok = True  # False = 引用符の未閉じ等で解釈しきれない
        self.heredoc_bodies = []  # 読み飛ばしたヒアドキュメントの本文 (§17.18: シェルに渡る形では git を数える)


def _expand(text, known, quoted_single=False):
    """$VAR / ${VAR} を known で展開。未知の変数・`$(`・バッククォートがあれば resolved=False。"""
    if quoted_single:
        return text, True
    resolved = True
    if '`' in text or '$(' in text:
        resolved = False

    def sub(m):
        nonlocal resolved
        name = m.group(1) or m.group(2)
        if name in known and known[name]:
            return known[name]
        resolved = False
        return m.group(0)
    out = _VAR_RE.sub(sub, text)
    if resolved and '$' in out:
        resolved = False  # `$1` `$$` `$?` など
    return out, resolved


def _tokenize(command, known):
    parsed = _Parsed()
    words = []        # 現在の segment の語
    buf = None        # 現在の語 (None = 語の途中でない)
    bare = ''         # 現在の語の「引用符の外」の部分 (引用された所は 'Q')
    res = True        # 現在の語が解決済みか
    pending_heredocs = []
    i, n = 0, len(command)

    def end_word():
        nonlocal buf, bare, res
        if buf is not None:
            w = _Word(buf)
            w.bare = bare
            words.append((w, res))
        buf, bare, res = None, '', True

    def end_seg():
        nonlocal words
        end_word()
        if words:
            parsed.tokens.append(('seg', words))
        words = []

    def add(text, ok=True, bare_text=None):
        # bare_text: 引用符の外に書かれた生の文字列 (None なら text 全部が裸。引用符の中身は 'Q' を渡す)
        nonlocal buf, bare, res
        buf = (buf or '') + text
        bare += text if bare_text is None else bare_text
        if not ok:
            res = False

    while i < n:
        ch = command[i]
        if ch in ' \t':
            end_word(); i += 1
        elif ch == '\n':
            end_seg(); i += 1
            while pending_heredocs:  # ヒアドキュメントの本文は読み飛ばす
                delim, strip_tabs = pending_heredocs.pop(0)
                body = []
                while i < n:
                    j = command.find('\n', i)
                    line = command[i:] if j < 0 else command[i:j]
                    i = n if j < 0 else j + 1
                    if (line.lstrip('\t') if strip_tabs else line) == delim:
                        break
                    body.append(line)
                parsed.heredoc_bodies.append('\n'.join(body))
        elif ch == '\\':
            if i + 1 < n:
                if command[i + 1] != '\n':
                    add(command[i + 1])
                i += 2
            else:
                i += 1
        elif ch == "'":
            j = command.find("'", i + 1)
            if j < 0:
                parsed.ok = False; break
            add(command[i + 1:j], bare_text='Q'); i = j + 1
            if buf is None:
                buf = ''
        elif ch == '"':
            j = i + 1
            seg = []
            while j < n and command[j] != '"':
                if command[j] == '\\' and j + 1 < n and command[j + 1] in '"\\$`\n':
                    seg.append(command[j + 1] if command[j + 1] != '\n' else ''); j += 2
                    continue
                if command[j] == '$' and command[j + 1:j + 2] == '(':  # 置換の中は丸ごと
                    depth, k = 0, j + 1
                    while k < n:
                        if command[k] == '(':
                            depth += 1
                        elif command[k] == ')':
                            depth -= 1
                            if depth == 0:
                                break
                        k += 1
                    seg.append(command[j:k + 1]); j = k + 1
                    continue
                seg.append(command[j]); j += 1
            if j >= n:
                parsed.ok = False; break
            text, ok = _expand(''.join(seg), known)
            add(text, ok, bare_text='Q')
            if buf is None:
                buf = ''
            i = j + 1
        elif ch == '$':
            if command[i + 1:i + 2] == '(':
                depth, k = 0, i + 1
                while k < n:
                    if command[k] == '(':
                        depth += 1
                    elif command[k] == ')':
                        depth -= 1
                        if depth == 0:
                            break
                    k += 1
                add(command[i:k + 1], ok=False); i = k + 1
            else:
                m = _VAR_RE.match(command, i)
                if m:
                    text, ok = _expand(m.group(0), known)
                    add(text, ok, bare_text=None if not ok else 'Q'); i = m.end()
                else:
                    add('$', ok=False); i += 1
        elif ch == '`':
            j = command.find('`', i + 1)
            if j < 0:
                parsed.ok = False; break
            add(command[i:j + 1], ok=False); i = j + 1
        elif ch == '#' and buf is None:
            j = command.find('\n', i)
            i = n if j < 0 else j
        elif ch in ';|':
            end_seg(); i += 1
        elif ch == '&':
            prev = command[i - 1] if i > 0 else ''
            nxt = command[i + 1] if i + 1 < n else ''
            if prev in '<>' or nxt == '>':
                add('&'); i += 1  # `2>&1` / `&>file` はリダイレクト
            else:
                end_seg(); i += 1
        elif ch == '(':
            end_seg(); parsed.tokens.append(('push',)); i += 1
        elif ch == ')':
            end_seg(); parsed.tokens.append(('pop',)); i += 1
        elif command.startswith('<<<', i):
            # here-string。`<<<` を 1 つの語として進める (2 文字目から `<<` を heredoc と読み、続く語を
            # 区切り語として飲み込まない。§17.18: `bash <<< git${IFS}checkout` の git を数える)
            end_word(); i += 3
        elif ch == '<' and command[i:i + 2] == '<<':
            j = i + 2
            strip_tabs = command[j:j + 1] == '-'
            if strip_tabs:
                j += 1
            while j < n and command[j] in ' \t':
                j += 1
            k = j
            delim = []
            quote = None
            while k < n and (quote or command[k] not in ' \t\n;&|()<>'):
                if command[k] in '\'"' and quote in (None, command[k]):
                    quote = None if quote else command[k]
                else:
                    delim.append(command[k])
                k += 1
            pending_heredocs.append((''.join(delim), strip_tabs))
            end_word(); i = k
        else:
            add(ch); i += 1
    end_seg()
    if pending_heredocs:
        pass  # 本文が無い (here-string 風の入力など)。読み飛ばす物が無いだけ
    return parsed


def _abs(path, cur):
    """path を cur 基準で正規化。cur が None で path が相対なら None。"""
    path = os.path.expanduser(path) if path.startswith('~') else path
    if not os.path.isabs(path):
        if cur is None:
            return None
        path = os.path.join(cur, path)
    return os.path.realpath(path)


def _in_main_checkout(path, anchors):
    rp = os.path.realpath(path)
    for a in anchors:
        if rp == a or rp.startswith(a + '/'):
            wt = a + '/.claude/worktrees'
            if rp == wt or rp.startswith(wt + '/'):
                continue
            return True
    return False


def _git_effective_dir(words, cur):
    """words (git の後ろ) から (サブコマンド, その引数, 実効ディレクトリ or None) を返す。"""
    eff, eff_known = cur, cur is not None
    git_dir = work_tree = None
    unresolved = False
    i = 0
    while i < len(words):
        w, ok = words[i]
        if w == '-C' and i + 1 < len(words):
            v, vok = words[i + 1]
            nxt = _abs(v, eff) if vok else None
            if nxt is None:
                unresolved = True
            else:
                eff = nxt
            i += 2
        elif w in ('-c', '--exec-path', '--namespace') and i + 1 < len(words):
            i += 2
        elif w.startswith('--git-dir=') or w == '--git-dir':
            v, vok = (w.split('=', 1)[1], ok) if '=' in w else (words[i + 1] if i + 1 < len(words) else ('', False))
            git_dir = _abs(v, eff) if vok else None
            if git_dir is None:
                unresolved = True
            i += 1 if '=' in w else 2
        elif w.startswith('--work-tree=') or w == '--work-tree':
            v, vok = (w.split('=', 1)[1], ok) if '=' in w else (words[i + 1] if i + 1 < len(words) else ('', False))
            work_tree = _abs(v, eff) if vok else None
            if work_tree is None:
                unresolved = True
            i += 1 if '=' in w else 2
        elif w.startswith('-'):
            i += 1
        else:
            break
    sub = words[i][0] if i < len(words) else ''
    rest = [x[0] for x in words[i + 1:]]
    if work_tree:
        eff = work_tree
    elif git_dir:
        eff = os.path.dirname(git_dir) if os.path.basename(git_dir) == '.git' else git_dir
    if unresolved:
        eff = None
    return sub, rest, eff


def _is_git_word(word):
    """`git` か、パスで書いた git (`/usr/bin/git` / `./git`) なら True。"""
    return word == 'git' or ('/' in word and os.path.basename(word) == 'git')


# §17.18: 「git の語として現れた」の数え方。境界に - . _ / (と英数字) を含めない:
# `-git-` (パスの部品の t001-git-foo)・`git-lfs`・`notes/git.md`・`.git`・`git/` は数えない。
# 左の `/` だけは境界に含める (`/usr/bin/git${IFS}checkout` を数える)。左の `-` は直前が英数字・`.` のとき
# だけ名前の続きとみなす (`${G:-git}` の `:-git` は数える。`my-git` は数えない)。
_GIT_TOKEN_RE = re.compile(r'(?<![\w.])(?<![\w.]-)git(?![\w.\-/])')
# ヒアドキュメントの本文がシェルに渡りうる形 (この語がコマンド中のどこかにある) では、本文の git も数える
# (`bash <<EOF` / `cat <<EOF | sh`)。それ以外 (plan.sh の Result 等) の本文は説明文なので数えない。
_SHELL_LIKE = frozenset(
    {"sh", "bash", "zsh", "dash", "ksh", "mksh", "ash", "fish", "busybox", "eval", "source", ".",
     "xargs", "env", "sudo", "doas", "su", "ssh", "script", "exec", "parallel"})


def _count_git_tokens(text):
    return len(_GIT_TOKEN_RE.findall(text))


def _is_destructive(sub, rest):
    if sub in _DESTRUCTIVE_SUBCOMMANDS:
        return True
    if sub == 'branch' and any(r == '-D' or (r.startswith('-') and not r.startswith('--') and 'D' in r) for r in rest):
        return True
    if sub == 'worktree' and rest and rest[0] == 'add':
        return True
    return False


def evaluate_by_cwd(command, anchors, cwd, known):
    """DENY / OK / UNCERTAIN を返す。anchors は realpath 済みの主 checkout の集合。"""
    parsed = _tokenize(command, known)
    if not parsed.ok:
        return UNCERTAIN_
    # git の対象を env で変える形 (GIT_DIR= / GIT_WORK_TREE= / GIT_INDEX_FILE= の代入・export) は追わない。
    # 評価器の「実効ディレクトリ」と git の本当の対象がずれるので、OK で文字列判定を上書きしない。
    if re.search(r'\bGIT_(?:DIR|WORK_TREE|INDEX_FILE|COMMON_DIR)\b', command):
        return UNCERTAIN_
    # コマンド置換 ($(...) / バッククォート) の中の git はこの評価器では追わない。従来の文字列判定
    # (置換があればクォートを剥がさず元の文字列で見る = 検出漏れより誤検知) に任せる。
    if _has_command_substitution_outside_single_quotes(command) \
            and re.search(r'(?:\$\(|`).*\bgit\b', command, re.S):
        return UNCERTAIN_
    cur = os.path.realpath(cwd) if cwd and os.path.isabs(cwd) else None
    stack = []
    handled_git = 0
    all_git = 0
    uncertain = False
    bare_parts = []    # 引用符の外に書かれた部分 (§17.18 の git の出現数を数える対象)
    shell_like = False
    for tok in parsed.tokens:
        if tok[0] == 'push':
            stack.append(cur); continue
        if tok[0] == 'pop':
            cur = stack.pop() if stack else None
            continue
        words = tok[1]
        # `/usr/bin/git` のようにパスで書いた git も git として数える (先頭の語の basename)。
        all_git += sum(1 for w, _ in words if _is_git_word(w))
        for w, _ in words:
            bare_parts.append(getattr(w, 'bare', ''))
            if os.path.basename(w) in _SHELL_LIKE:
                shell_like = True
        k = 0
        while k < len(words) and (words[k][0] in _LEADING_SKIP_WORDS or _ASSIGN_RE.match(words[k][0])):
            k += 1
        if k >= len(words):
            continue
        head = words[k][0]
        args = words[k + 1:]
        if head in ('cd', 'pushd'):
            pos = [a for a in args if not (a[0].startswith('-') and a[0] != '-')]
            if not pos:
                cur = _abs(os.environ.get('HOME', ''), cur) if os.environ.get('HOME') else None
            else:
                t, ok = pos[0]
                cur = _abs(t, cur) if (ok and t != '-') else None
        elif head == 'popd':
            cur = None
        elif _is_git_word(head):
            handled_git += 1
            sub, rest, eff = _git_effective_dir(args, cur)
            if not _is_destructive(sub, rest):
                continue
            if eff is None:
                uncertain = True
            elif _in_main_checkout(eff, anchors):
                return DENY_
    if uncertain or handled_git != all_git:
        return UNCERTAIN_
    # §17.18 の不変条件: OK で文字列判定の DENY を上書きしてよいのは、コマンド中の git の出現数 (引用符の外。
    # 境界は _GIT_TOKEN_RE) が、評価器が解釈した git の呼び出しの数と一致するときだけ。一致しなければ評価器の
    # 知らない git (`git${IFS}checkout`・`sudo git${IFS}…`・`xargs git${IFS}…`・`{git,checkout}`・`${G:-git}`・
    # シェルに渡るヒアドキュメントの中の git) があるので UNCERTAIN (= 文字列判定に任せる)。語の位置は問わない。
    seen = _count_git_tokens(' '.join(bare_parts))
    if shell_like:
        seen += sum(_count_git_tokens(b) for b in parsed.heredoc_bodies)
    if seen != handled_git:
        return UNCERTAIN_
    return OK_


def decide(command: str, repo_abs: str, target_dir: str = "", cwd: str = "") -> str:
    # 1) 作業ディレクトリと cd / -C を追った判定 (§17.17)。DENY は確定。OK は「破壊的な git が全部
    #    解決でき、どれも主 checkout の外」のとき確定 (文字列判定の誤爆 P3-2 を消す)。
    anchors = [os.path.realpath(repo_abs)]
    known = {"CREWVIA_REPO_ROOT": repo_abs, "CREWVIA_REPO": repo_abs}
    if target_dir:
        anchors.append(os.path.realpath(target_dir))
        known["TARGET_DIR"] = target_dir
    verdict = evaluate_by_cwd(command, anchors, cwd, known)
    if verdict == DENY_:
        return "DENY"
    if verdict == OK_:
        return "OK"
    # 2) 解決できない・解釈しきれないときは従来の文字列判定 (今までと同じ答え)
    return _decide_by_string(command, repo_abs, target_dir)


def _decide_by_string(command: str, repo_abs: str, target_dir: str = "") -> str:
    if _has_command_substitution_outside_single_quotes(command):
        # クォート外 (またはダブルクォート内) のコマンド置換はクォートマスクを
        # 素通りして実際にシェルへ渡されるため、見逃しを避けて元の文字列で判定する
        check_cmd = command
    else:
        check_cmd = mask_quotes(command)

    if not has_main_repo_reference(check_cmd, repo_abs, target_dir):
        return "OK"
    if DESTRUCTIVE_VERB_RE.search(check_cmd):
        return "DENY"
    return "OK"


def main() -> int:
    # 2 引数 (repo_abs) + stdin = command を stdin から読む (hook 用。argv は 128KB で E2BIG)。
    # 3 引数 (command repo_abs) は互換のため残す。
    target_dir = ""
    cwd = ""
    if "--cwd" in sys.argv:
        # `--cwd <abs>` (stdin 形のときだけ。hook の入力 JSON の .cwd。無ければ付けない)。値が無ければ拒否側に倒す
        i = sys.argv.index("--cwd")
        if i + 1 >= len(sys.argv):
            return 2
        cwd = sys.argv[i + 1]
        del sys.argv[i:i + 2]
    if "--target-dir" in sys.argv:
        # `--target-dir <abs>` (stdin 形のときだけ。hook が target の Worker に付ける)。値が無ければ拒否側に倒す
        i = sys.argv.index("--target-dir")
        if i + 1 >= len(sys.argv):
            return 2
        target_dir = sys.argv[i + 1]
        del sys.argv[i:i + 2]
    if len(sys.argv) == 2:
        command = sys.stdin.read()
        if command.endswith("\n"):  # here-string が足す 1 個の改行
            command = command[:-1]
        sys.argv.insert(1, command)
    if len(sys.argv) != 3:
        print("OK")
        return 0
    command, repo_abs = sys.argv[1], sys.argv[2]
    print(decide(command, repo_abs, target_dir, cwd))
    return 0


if __name__ == "__main__":
    sys.exit(main())
