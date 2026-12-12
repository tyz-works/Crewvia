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
--git-dir / --work-tree を追い、破壊的 git の実効ディレクトリが anchor の配下で linked worktree の外 (§17.20) なら
DENY。全部解決でき anchor の外なら OK (文字列判定の誤爆を上書き)。解決できないとき (知らない変数・
コマンド置換・.cwd 無し) は従来の文字列判定の答え。
§17.18: 評価器の OK が文字列判定を上書きするのは、コマンド全体が許可リストの「素直な形」(`_is_plain`) のときだけ。
segment の先頭が cd / git / 読み取りコマンド / plan.sh で、語は安全な文字だけの裸の語か 1 つの引用だけ、区切りは
&& || ; | 改行、ヒアドキュメントは plan.sh の --result-file - だけ。それ以外 (包み・展開・引用のつなぎ・ファイルに
書いて実行 …) は git の数を数えずに UNCERTAIN (= #468 前と同じ文字列判定の答え)。DENY は今までどおり確定。
§17.19 (t003): 素直な形でも OK にするのは、(1) cd が確実に効いた (`_cd_surely_effective`: 最後の git より前に || が無い・
最初の cd から最後の git まで && だけ・cd がパイプに無い) ときと、(2) 文字列判定 (DESTRUCTIVE_VERB_RE) が破壊的と
みなしうる segment が主 checkout で動かない (動くのに評価器の _is_destructive に当たらなければ UNCERTAIN) ときだけ。
#477: 破壊的の集合に pull を含む (主 checkout の素の git pull も §17.22 で DENY。git fetch は含まない)。
§17.22 (P3-d・#474 差し戻し 2 でユーザーが方式を決定): 出発点 (.cwd) が主 checkout で、コマンドに破壊的な git が
ありうる (_may_run_destructive_git。包み・bash -c / eval・置換・引用の中も) のに評価器が OK を言い切れないなら、
decide が最後に DENY (文字列判定の「参照が無いので OK」で上書きしない)。評価器の早い UNCERTAIN (GIT_* の前置き・置換の
中の git・読めない) も全部この規則を通る。OK を言い切れるかは評価器を rule_view でもう一度呼んで決める (追跡は同じで、最後の
門が _rule_chain_ok: 同じ _tokenize の語で、cd から破壊的な git まで && だけ・間の段が cwd を動かさない (export / 代入 /
cd の直後の source .crewvia-env / git / gh / 読み取り) ・置換は読み取りだけの git と引用された区切り語の cat ヒアドキュメント
だけ)。答えを足すのは DENY の側だけ (出発点が主 checkout でなければ何も変えない)。
§17.20 (F-1): 「主 checkout の外 (= worktree の中)」は _is_linked_worktree_under の 1 か所で決める。その位置から上に
たどって最初の .git が `gitdir: ` で始まるファイルで、`<anchor>/.claude/worktrees/` の下にあるときだけ外。パスの文字列
(`.claude/worktrees/` で始まるか) では決めない (worktree の root でない中間ディレクトリ・消した後の残り・W/.. では git は
主 checkout を使う)。言えなければ主 checkout (DENY の側)。cd / git -C の行き先がフック時点で無くても位置はそこに移す
(前の段の git worktree add / clone / init が実行時に作りうる。無い場所は「worktree だと言えない」= DENY の側。§17.20.4)。
§17.21 (P3-c): 主 checkout の git dir を別の場所に結び付ける git は、破壊的な動詞でなくてもそれ自体を主 checkout を
壊しうる操作として DENY (_binds_main_git_dir: init / clone の --separate-git-dir (省略形も。行き先を問わず常に。
#472 差し戻し 2)・行き先が主 checkout / その
git dir の init・--git-dir=<主 checkout の git dir> と init / worktree / config・core.worktree / core.bare の書き込み)。
破壊的な動詞の位置は repo と --work-tree の両方を見る。_is_linked_worktree_under は .git ファイルの指し先も見る
(主 checkout の git dir そのものを指す .git の下は worktree ではない)。行き先を決められないとき (.cwd 無しの相対・
包み) は文字列判定の string_binds_git_dir が DENY。
§17.21.3 (#472 P2): その検査は mask_quotes 後の文字列に加え、引用符・バックスラッシュを剥がした文字列 (strip_quote_chars) にも
当てる (`env git init "--separate-git-dir=x" .` / `nice git config "core.worktree" /x` を DENY)。結び付けの語の検査だけで、
他の規則の引用の扱いは変えない。評価器が OK を出せる形 (git commit -m "… --separate-git-dir …") は評価器の答えのまま。
§17.21.4 (20261210-git-guard-string-judgement-fixes): 文字列判定・heredoc・source の読み方をシェルに揃える。(1) $(cat <<'D' … D) の本文は
最初の区切り語の行で終わり、その行の後が空白と ) だけでなければ安全な置換でない (_RULE_SAFE_SUBST_RE)。(2) 規則の門の source .crewvia-env は
先頭から source までに git / gh / plan.sh の段が 1 つでもあれば断る (cd では戻さない)。(3) 評価器が UNCERTAIN のとき、先頭が git の init / clone /
config の segment も sub の後ろの引用付きの語を見る。(4) 包みの option の値 (env -u cat 等) は命令でない (_WRAPPER_OPTS・読めない option は
説明文の受け手とみなさない)。(5) $'…' / $"…" の $ も剥がす。(6) 「バックスラッシュ + 改行」を取り除いた形と元の形の両方を判定し、どちらかが DENY なら DENY。
(7) gh は説明文の受け手にしない (gh alias set --shell / '!…' で文字列を実行できる)。
§17.23 (20261210-git-guard-from-worktree): worktree 出発で主 checkout へ戻る形と anchor の下の .git を壊す形。DENY を足すだけ。
(A) anchor の下の .git (T/.git・linked worktree の .git ファイル・その中) を rm / mv / cp / ln / > / truncate / mkdir / tee /
dd / find -delete / bash -c の中身で消す・動かす・上書きする・作り直す命令は、出発点・後ろの git を問わず DENY (_dotgit_clobbered)。
`git worktree remove / move` の対象の上で後ろの破壊的 git が動く形も DENY。`.gitignore` 等の別名は対象外 (語が .git そのもの・
`.` で始まる glob・波括弧だけ)。(B/C) 出発点が linked worktree で評価器が UNCERTAIN のとき (_departure_deny): 置換の中身を
その位置で評価器に通す (DENY なら DENY)・評価器が追えない segment (包み・GIT_* の前置き) に破壊的 git と主 checkout へ戻る語
(行き先が決まらない・主 checkout)・パイプで sh / bash に渡る文字列・書いて実行するファイル・sed e・awk system・bash -c / eval
の中身に、結び付けの語か破壊的 git、があれば DENY。読み方は評価器と同じ _tokenize の語・worktree の中かは
_is_linked_worktree_under の 1 か所。差し戻し 1: 置換の中身は _tokenize の語から取り規則の置換 (引用 heredoc の cat) は
見ない・find -exec は消す命令 / シェルだけ数える・export / 代入した GIT_* と同じコマンドの代入 (_local_known) を追う・
git dir を問い合わせる置換の cd は主 checkout へ戻る・決まらない削除 + 破壊的 git は DENY・here-string の語と
heredoc の本文 (_Parsed.herestrings / heredocs) を実行経路の中身として見る・位置は評価器と同じ _seg_head_index / _cd_step。

使い方: python3 lib_main_repo_git_guard.py "<command>" "<main_repo_abs_path>"
  stdout に "DENY" または "OK" を1行出力する。
"""
import fnmatch
import os
import re
import shlex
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
    r'\bgit\b[^|;&\n]*\b(?:checkout|switch|reset|merge|rebase|commit|clean|stash|pull)\b'
    r'|\bgit\b[^|;&\n]*\bbranch\b[^|;&\n]*-D\b'
    r'|\bgit\b[^|;&\n]*\bworktree\b[^|;&\n]*\badd\b'
    # #489 (§17.19): git subtree の pull / merge / add は作業ツリーを動かす。split は --rejoin を伴うときだけ merge する
    r'|\bgit\b[^|;&\n]*\bsubtree\b[^|;&\n]*\b(?:pull|merge|add)\b'
    r'|\bgit\b[^|;&\n]*\bsubtree\b[^|;&\n]*\b(?:split|push)\b[^|;&\n]*--r(?:e(?:j(?:o(?:i(?:n)?)?)?)?)?(?![A-Za-z-])'
)

# t001 (20261209-git-guard-separate-git-dir / §17.21): 文字列判定の「結び付け」。主 checkout の git dir を別の場所に
# 結び付けうる git (init / clone の --separate-git-dir (省略形を含む)・config の core.worktree / core.bare の書き込み) を、
# 行き先を解決せずに拒否する。評価器が行き先を決められないとき (.cwd 無しの相対パス・包み `env git …`・展開) にだけ
# 効く (評価器が決められれば評価器の答え)。区切りは DESTRUCTIVE_VERB_RE と同じ (| ; & 改行)。
_SEGMENT_SPLIT_RE = re.compile(r'[|;&\n]')
_SEPARATE_GIT_DIR = '--separate-git-dir'


def _is_git_token(w: str) -> bool:
    """語が git か。`!git` (alias の値・gh alias set の値の先頭。#478) も git (先頭の `!` は剥がす)。"""
    w = w.lstrip('!')
    return w == 'git' or w.endswith('/git')


def string_binds_git_dir(text: str) -> bool:
    """text (クォートを剥がした後のコマンド文字列でよい) に、主 checkout の git dir を結び付けうる git があるか。"""
    for seg in _SEGMENT_SPLIT_RE.split(text):
        words = seg.split()
        if not any(_is_git_token(w) for w in words):
            continue
        for w in words:
            key = w.split('=', 1)[0]
            if key.startswith('--') and len(key) >= 4 and _SEPARATE_GIT_DIR.startswith(key):
                return True
        lowered = [w.lower() for w in words]
        if 'config' in lowered and any(w in ('core.worktree', 'core.bare') for w in lowered) \
                and not any(w in ('--get', '--get-all', '--get-regexp', '-l', '--list', 'get', 'list') for w in lowered) \
                and _config_writes_binding_key(words[lowered.index('config') + 1:]):
            # #472 差し戻し 1 (P3-2): 読み取り (key だけ) かは評価器と同じ関数で決める (= 集合は評価器と同じ)
            return True
    return False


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


def strip_quote_chars(command: str) -> str:
    """引用符 (' \") とバックスラッシュを取り除く (中身は残す)。シェルが語をつなぎ直した後の形に近づける。

    §17.21.4-5 (t001 20261210-git-guard-string-judgement-fixes): `$'…'` (ANSI-C) と `$"…"` の `$` も引用の一部として剥がす
    (`env git init $'--separate-git-dir=x' .` の語が `$--separate-git-dir=x` になって見えなくなるのを防ぐ)。
    escape で語を作る形 ($'\\x67it') は直さない (§17.21.4-5 に書いてある)。"""
    return re.sub(r'[\'"\\]', '', re.sub(r'\$(?=[\'"])', '', command))


def join_line_continuations(command: str) -> str:
    """§17.21.4-6: 「バックスラッシュ + 改行」を取り除いた形を返す (シングルクォートの中は文字のまま)。
    コメントの中・引用された区切り語のヒアドキュメントの本文ではシェルは取り除かないが、この関数はそこを区別しない。
    だから decide はこの形だけで判定せず、元の形と両方を (評価器と文字列判定の両方で) 判定して DENY の側を取る
    (改行で segment に割れて `env git init \\<改行> --separate-git-dir=x` の語が見えなくなるのを防ぐ)。
    エスケープされたバックスラッシュ (2 連続) の直後の改行は継続ではない。"""
    if '\\\n' not in command:
        return command
    out = []
    i, n = 0, len(command)
    in_single = False
    while i < n:
        ch = command[i]
        if in_single:
            out.append(ch)
            if ch == "'":
                in_single = False
            i += 1
        elif ch == "'":
            in_single = True
            out.append(ch)
            i += 1
        elif ch == '\\':
            if command[i + 1:i + 2] == '\n':
                i += 2
            else:
                out.append(command[i:i + 2])
                i += 2
        else:
            out.append(ch)
            i += 1
    return ''.join(out)


# 語を実行せず文字として扱うだけの先頭の語 (echo "… --separate-git-dir=x" 等)。包みとみなさない
_TEXT_ONLY_HEADS = frozenset({'echo', 'printf', 'cat', 'grep', 'egrep', 'fgrep', 'rg', 'ugrep', 'less', 'man', 'head',
                              'tail', 'wc', 'sed', 'awk', 'diff', 'test', '[', '[[', 'tee', 'type', 'which', 'file'})
# gh は足さない (§17.21.4-7): `gh alias set --shell NAME '…'` / `gh alias set NAME '!…'` で引数の文字列をシェルで実行できる


_WRAPPER_WORDS = frozenset({'env', 'nice', 'command', 'builtin', 'exec', 'time', 'timeout', 'nohup', 'sudo', 'xargs', 'ionice'})

# §17.21.4-4: 包みごとの (値を取る短い option, 値を取る長い option, 値を取らない option)。値は命令ではない
# (`env -u cat git …` の cat)。ここに無い option は読めない = 説明文の受け手とみなさない = 結び付けの語の検査をする
# (DENY の側)。_WRAPPER_WORDS の全ての包みに行がある (scripts/test_main_repo_git_guard.sh の Test 48 が確かめる)。
# 短い option の値は `-uNAME` のように付けて書ける (付いていれば次の語は値でない)。長い option は `--opt=値` か `--opt 値`。
_WRAPPER_OPTS = {
    'env': (frozenset({'-u', '-C', '-S'}), frozenset({'--unset', '--chdir', '--split-string'}),
            frozenset({'-i', '-0', '-v', '--ignore-environment', '--null', '--debug'})),
    'nice': (frozenset({'-n'}), frozenset({'--adjustment'}), frozenset()),
    'command': (frozenset(), frozenset(), frozenset({'-p', '-v', '-V', '--'})),
    'builtin': (frozenset(), frozenset(), frozenset()),
    'exec': (frozenset({'-a'}), frozenset(), frozenset({'-c', '-l'})),
    'time': (frozenset({'-f', '-o'}), frozenset({'--format', '--output'}),
             frozenset({'-p', '-v', '-a', '--portability', '--verbose', '--append'})),
    'timeout': (frozenset({'-s', '-k'}), frozenset({'--signal', '--kill-after'}),
                frozenset({'--foreground', '--preserve-status', '-v', '--verbose'})),
    'nohup': (frozenset(), frozenset(), frozenset()),
    'sudo': (frozenset({'-u', '-g', '-h', '-p', '-C', '-D', '-r', '-t', '-U', '-T'}),
             frozenset({'--user', '--group', '--host', '--prompt', '--close-from', '--chdir', '--role', '--type',
                        '--other-user', '--command-timeout'}),
             frozenset({'-E', '-H', '-n', '-S', '-s', '-i', '-b', '-A', '-B', '-e', '-K', '-k', '-l', '-V', '-v', '-P', '--'})),
    'xargs': (frozenset({'-I', '-n', '-L', '-s', '-P', '-E', '-d', '-a'}),
              frozenset({'--max-args', '--max-lines', '--max-chars', '--max-procs', '--replace', '--eof', '--delimiter',
                         '--arg-file'}),
              frozenset({'-0', '-r', '-t', '-p', '-x', '--null', '--no-run-if-empty', '--verbose', '--interactive',
                         '--exit', '--open-tty'})),
    'ionice': (frozenset({'-c', '-n', '-p', '-P', '-u'}), frozenset({'--class', '--classdata', '--pid', '--pgid', '--uid'}),
               frozenset({'-t', '--ignore'})),
}


def _wrapper_real_head(pre):
    """§17.21.4-4: pre (git の前の、代入でない語) から、包みの option とその値を読み飛ばした「本物の命令」の語を返す。
    包みだけで終わる (本物の命令が git そのもの) か、読めない option があれば None (= 説明文の受け手とみなさない)。"""
    wrapper = None
    i = 0
    while i < len(pre):
        w = pre[i]
        if w in _WRAPPER_WORDS:
            wrapper = w
            i += 1
            continue
        if wrapper is not None and w.startswith('-') and w != '-':
            short_v, long_v, flags = _WRAPPER_OPTS[wrapper]
            if w in short_v or w in long_v:
                i += 2  # 値は次の語 (`env -u cat git …` の cat は命令でない)
            elif w in flags or (w.startswith('--') and w.split('=', 1)[0] in long_v) \
                    or (not w.startswith('--') and w[:2] in short_v and len(w) > 2):
                i += 1  # 値を付けて書いた形 (`-uNAME` `--unset=NAME`)・値を取らない option
            else:
                return None  # 読めない包みの option
            continue
        if wrapper == 'timeout' and re.fullmatch(r'[0-9.]+[smhd]?', w):
            i += 1  # timeout の最初の位置引数は時間 (`timeout 5 …`)
            wrapper = None
            continue
        if w.isdigit() or w == '-':
            i += 1
            continue
        return w
    return None


def string_binds_git_dir_unquoted(command: str) -> bool:
    """引用符・バックスラッシュを剥がした形で結び付けの語を探す (§17.21.3)。

    包み (`env git …` 等。git の前に代入以外の語がある segment) は segment 全体を string_binds_git_dir に当てる。
    git が先頭の segment は、評価器が init / clone / config の語を引用の中身まで見て確かめるので、ここでは
    sub (最初の `-` で始まらない語) より前の語 (`git "--separate-git-dir=x" init`) だけを見る。sub より後ろの語は
    引数の値 (`git commit -m "… --separate-git-dir …"`・`git log --grep=…`) なので見ない。
    """
    for seg in _SEGMENT_SPLIT_RE.split(strip_quote_chars(command)):
        words = seg.split()
        gi = next((i for i, w in enumerate(words) if _is_git_token(w)), None)
        if gi is None:
            continue
        pre = [w for w in words[:gi] if not _ASSIGN_RE.match(w)]
        if pre:
            real = _wrapper_real_head(pre)  # §17.21.4-4: 包みの option の値 (`env -u cat git …`) は命令でない
            if real in _TEXT_ONLY_HEADS:
                continue  # echo "…" 等: git の語は文字として出るだけ (誤爆させない)
            if string_binds_git_dir(seg):
                return True
            continue
        for w in words[gi + 1:]:
            if not w.startswith('-'):
                break
            key = w.split('=', 1)[0]
            if len(key) >= 4 and key.startswith('--') and _SEPARATE_GIT_DIR.startswith(key):
                return True
        # §17.21.4-3 (t001 20261210-git-guard-string-judgement-fixes): この関数は評価器が OK を言わなかったとき (UNCERTAIN) だけ
        # 呼ばれる (_decide_by_string)。評価器が決められなかった (置換があって早く UNCERTAIN を返した) とき、先頭が git の
        # segment の init / clone / config も sub の後ろの語を含めて結び付けの語を見る (`git init "--separate-git-dir=x" n; echo $(git log)`)。
        # sub が他 (commit・log …) のときは引数の値なので見ない。評価器が OK を出した形はここへ来ない (答えは変わらない)。
        if any(w in ('init', 'clone', 'config') for w in words[gi + 1:]) and string_binds_git_dir(seg):
            return True
    return False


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
# 実効ディレクトリを追い、破壊的な git が anchor の配下で linked worktree の外 (§17.20: _is_linked_worktree_under) で走るなら拒否する。
#
# 3 値: DENY / OK (全部解決でき anchor の外) / UNCERTAIN (解決できない・解釈しきれない)。
# UNCERTAIN は従来の文字列判定に任せる (= 今までと同じ答え。cwd が無い・cd の行き先が変数・
# コマンド置換のときは今までと変わらない)。
#
# §17.18 (20261209-git-guard-cwd-ifs): OK で文字列判定の DENY を上書きしてよいのは、コマンド全体が下の
# `_is_plain` の許可リストの形のときだけ (git の出現を数えて決めない。数える方式は git''${IFS} / "git" で
# 数の相殺 / 書いて ./x.sh で実行、のように書き方の数だけ穴が出た)。DENY の判定 (実効ディレクトリの追跡) は
# 素直かどうかに関わらず確定 (#468 と同じ)。だから答えは常に「#468 の答え」か「文字列判定の答え」のどちらか。
# ---------------------------------------------------------------------------
_DESTRUCTIVE_SUBCOMMANDS = frozenset(
    {"checkout", "switch", "reset", "merge", "rebase", "commit", "clean", "stash", "pull"})
_LEADING_SKIP_WORDS = frozenset(
    {"!", "{", "}", "then", "do", "else", "elif", "if", "while", "until", "time",
     "command", "builtin", "exec", "nohup"})
_ASSIGN_RE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*=')
_VAR_RE = re.compile(r'\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))')

OK_ = "OK"
DENY_ = "DENY"
UNCERTAIN_ = "UNCERTAIN"


class _Parsed:
    """tokens: ('seg', [words], sep) / ('push',) / ('pop',)。word = (text, resolved: bool)。sep = segment の後ろの
    区切り `&&` `||` `;` `|` `&` `\n` か None (末尾・`(` `)` で切れた)。§17.22 の検出 (_may_run_destructive_git) が
    `|` (出力を次へ流す) を見る。"""

    def __init__(self):
        self.tokens = []
        self.ok = True  # False = 引用符の未閉じ等で解釈しきれない
        # §17.22 (#474 差し戻し 3): 規則の確かめ (_rule_chain_ok) が見る、同じ読み方で拾った事実
        self.substs = 0          # 引用の外 / "…" の中のコマンド置換のうち _RULE_SAFE_SUBST_RE に当たらないものの数
        self.heredoc_unsafe = False  # 区切り語が引用されていない本文に $ ` \ がある・本文が終わらない
        self.redir_words = []    # 引用の外に < か > を含む語 (リダイレクト。`2>&1` / `>/dev/null` 以外は規則で断る)
        # §17.23 (差し戻し 1 の 6): 文字列を実行する経路が読む、同じ読み方で拾った事実
        self.herestrings = []    # `<<<` の直後の語 (展開後の文字列)
        self.heredocs = {}       # 本文を読み飛ばしたヒアドキュメント: 宣言した segment の tokens の位置 -> [本文, …]
        self.pop_seps = {}       # #495: `)` の直後の区切り (`(…) |`): pop の tokens の位置 -> sep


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


_ANSI_C_SIMPLE = {'a': '\a', 'b': '\b', 'e': '\x1b', 'E': '\x1b', 'f': '\f', 'n': '\n', 'r': '\r', 't': '\t',
                  'v': '\v', '\\': '\\', "'": "'", '"': '"', '?': '?'}


def _ansi_c_decode(body):
    """§17.24: bash の `$'…'` の中身の escape を解く (\\xHH・\\NNN (8 進)・\\uHHHH・\\UHHHHHHHH・\\cX・\\n 等)。
    解けない escape はそのまま (バックスラッシュも残す)。"""
    out, i, n = [], 0, len(body)
    while i < n:
        c = body[i]
        if c != '\\' or i + 1 >= n:
            out.append(c); i += 1; continue
        d = body[i + 1]
        if d in _ANSI_C_SIMPLE:
            out.append(_ANSI_C_SIMPLE[d]); i += 2
            continue
        m = None
        if d == 'x':
            m = re.match(r'[0-9A-Fa-f]{1,2}', body[i + 2:])
            base, skip = 16, 2
        elif d in '01234567':
            m = re.match(r'[0-7]{1,3}', body[i + 1:])
            base, skip = 8, 1
        elif d == 'u':
            m = re.match(r'[0-9A-Fa-f]{1,4}', body[i + 2:])
            base, skip = 16, 2
        elif d == 'U':
            m = re.match(r'[0-9A-Fa-f]{1,8}', body[i + 2:])
            base, skip = 16, 2
        elif d == 'c' and i + 2 < n:
            out.append(chr(ord(body[i + 2]) & 0x1f)); i += 3
            continue
        if m:
            v = int(m.group(0), base)
            try:
                out.append(chr(v & 0xff if base == 8 else v))
            except (ValueError, OverflowError):
                out.append(body[i:i + skip + len(m.group(0))])
            i += skip + len(m.group(0))
        else:
            out.append(c + d); i += 2
    return ''.join(out)


def _tokenize(command, known):
    parsed = _Parsed()
    words = []        # 現在の segment の語
    buf = None        # 現在の語 (None = 語の途中でない)
    res = True        # 現在の語が解決済みか
    pending_heredocs = []
    i, n = 0, len(command)

    redir_here = False  # 現在の語に引用の外の < > があるか
    herestring_next = False  # 次に終わる語が `<<<` の語か

    def end_word():
        nonlocal buf, res, redir_here, herestring_next
        if buf is not None:
            words.append((buf, res))
            if redir_here:
                parsed.redir_words.append(buf)
            if herestring_next:
                parsed.herestrings.append(buf)
                herestring_next = False
        buf, res, redir_here = None, True, False

    def end_seg(sep=None):
        nonlocal words
        end_word()
        if words:
            parsed.tokens.append(('seg', words, sep))
        elif sep and parsed.tokens and parsed.tokens[-1] == ('pop',):
            parsed.pop_seps[len(parsed.tokens) - 1] = sep
        words = []

    def add(text, ok=True):
        nonlocal buf, res
        buf = (buf or '') + text
        if not ok:
            res = False

    while i < n:
        ch = command[i]
        if ch in ' \t':
            end_word(); i += 1
        elif ch == '\n':
            end_seg('\n'); i += 1
            while pending_heredocs:  # ヒアドキュメントの本文は読み飛ばす
                delim, strip_tabs, quoted_delim, seg_at = pending_heredocs.pop(0)
                body, ended = [], False
                while i < n:
                    j = command.find('\n', i)
                    line = command[i:] if j < 0 else command[i:j]
                    i = n if j < 0 else j + 1
                    if (line.lstrip('\t') if strip_tabs else line) == delim:
                        ended = True
                        break
                    body.append(line)
                parsed.heredocs.setdefault(seg_at, []).append('\n'.join(body))
                # 区切り語が引用されていなければ本文は展開される ($(…) / `…` が今のシェルで走る)
                if not ended or (not quoted_delim and any(c in '\n'.join(body) for c in '$`\\')):
                    parsed.heredoc_unsafe = True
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
            add(command[i + 1:j]); i = j + 1
            if buf is None:
                buf = ''
        elif ch == '"':
            j = i + 1
            seg = []
            while j < n and command[j] != '"':
                if command[j] == '\\' and j + 1 < n and command[j + 1] in '"\\$`\n':
                    seg.append(command[j + 1] if command[j + 1] != '\n' else ''); j += 2
                    continue
                if command[j] in '$`':
                    m = _RULE_SAFE_SUBST_RE.match(command, j)
                    if m:  # §17.22: 規則が読める置換は丸ごと 1 つの (決まらない) 語の一部
                        seg.append(m.group(0)); j = m.end()
                        continue
                    if command[j] == '`' or command[j + 1:j + 2] == '(':
                        parsed.substs += 1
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
            add(text, ok)
            if buf is None:
                buf = ''
            i = j + 1
        elif ch == '$' and command[i + 1:i + 2] == "'":
            # §17.24 (#478): ANSI-C 引用 `$'…'`。escape (\xHH・\NNN・\uHHHH …) を解いた語にする (`$'\x2d-separate-git-dir=x'`)
            j = i + 2
            while j < n and command[j] != "'":
                j += 2 if command[j] == '\\' else 1
            if j >= n:
                parsed.ok = False; break
            add(_ansi_c_decode(command[i + 2:j])); i = j + 1
            if buf is None:
                buf = ''
        elif ch == '$':
            m = _RULE_SAFE_SUBST_RE.match(command, i)
            if m:  # §17.22: 規則が読める置換 (読み取りだけの git・引用された区切り語の cat ヒアドキュメント)
                add(m.group(0), ok=False); i = m.end()
            elif command[i + 1:i + 2] == '(':
                parsed.substs += 1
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
                    add(text, ok); i = m.end()
                else:
                    add('$', ok=False); i += 1
        elif ch == '`':
            j = command.find('`', i + 1)
            if j < 0:
                parsed.ok = False; break
            if not _RULE_SAFE_SUBST_RE.match(command, i):
                parsed.substs += 1
            add(command[i:j + 1], ok=False); i = j + 1
        elif ch == '#' and buf is None:
            j = command.find('\n', i)
            i = n if j < 0 else j
        elif command.startswith('||', i):
            end_seg('||'); i += 2
        elif ch in ';|':
            end_seg(ch); i += 1
        elif ch == '&':
            prev = command[i - 1] if i > 0 else ''
            nxt = command[i + 1] if i + 1 < n else ''
            if prev in '<>' or nxt == '>':
                add('&'); i += 1  # `2>&1` / `&>file` はリダイレクト
            elif nxt == '&':
                end_seg('&&'); i += 2
            else:
                end_seg('&'); i += 1
        elif ch == '(':
            end_seg(); parsed.tokens.append(('push',)); i += 1
        elif ch == ')':
            end_seg(); parsed.tokens.append(('pop',)); i += 1
        elif command.startswith('<<<', i):
            # here-string。`<<<` を 1 つの語として進める (2 文字目から `<<` を heredoc と読み、続く語を
            # 区切り語として飲み込まない)
            end_word(); i += 3
            herestring_next = True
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
            quoted_delim = False
            while k < n and (quote or command[k] not in ' \t\n;&|()<>'):
                if command[k] in '\'"' and quote in (None, command[k]):
                    quote = None if quote else command[k]
                    quoted_delim = True
                elif command[k] == '\\' and not quote:
                    quoted_delim = True  # `<<\EOF` も引用 (本文は展開されない)。区切り語は `\` を除いた形
                else:
                    delim.append(command[k])
                k += 1
            # 宣言した segment は、この後の end_seg で tokens の今の末尾の位置に入る
            pending_heredocs.append((''.join(delim), strip_tabs, quoted_delim, len(parsed.tokens)))
            end_word(); i = k
        else:
            if ch in '<>':
                redir_here = True
            add(ch); i += 1
    end_seg()
    if pending_heredocs:
        parsed.heredoc_unsafe = True  # 本文が無い (here-string 風の入力など)。規則の確かめでは終わらない本文として断る
    return parsed


def _abs(path, cur):
    """path を cur 基準で正規化。cur が None で path が相対なら None。"""
    path = os.path.expanduser(path) if path.startswith('~') else path
    if not os.path.isabs(path):
        if cur is None:
            return None
        path = os.path.join(cur, path)
    return os.path.realpath(path)


def _main_git_dirs(anchor):
    """t001 (20261209-git-guard-separate-git-dir / §17.21): anchor (主 checkout) の git dir の realpath の集合。
    `<anchor>/.git` そのもの (ディレクトリ)。`.git` が `gitdir: ` のファイルなら指し先も入れる (読めなければ足さない)。"""
    dotgit = anchor + '/.git'
    out = {os.path.realpath(dotgit)}
    if os.path.isfile(dotgit) and not os.path.islink(dotgit):
        target = _read_gitdir_file(dotgit)
        if target:
            out.add(target)
    return out


def _read_gitdir_file(dotgit):
    """`gitdir: <path>` のファイルなら指し先の realpath (相対はファイルの置き場所基準)。読めない・形が違えば None。"""
    try:
        with open(dotgit, 'rb') as f:
            data = f.read(4096)
    except OSError:
        return None
    if not data.startswith(b'gitdir: '):
        return None
    line = data[len(b'gitdir: '):].split(b'\n', 1)[0].rstrip(b'\r')
    if not line:
        return None
    try:
        target = os.fsdecode(line)
    except (UnicodeDecodeError, ValueError):
        return None
    return os.path.realpath(os.path.join(os.path.dirname(dotgit), target))


def _is_main_git_dir(path, anchors):
    """t001 (§17.21): path (realpath 済みでなくてよい) が主 checkout の git dir か、その中か。"""
    rp = os.path.realpath(path)
    for a in anchors:
        for g in _main_git_dirs(a):
            if rp == g or rp.startswith(g + '/'):
                return True
    return False


def _is_linked_worktree_under(rp, anchor):
    """t001 (20261209-git-guard-worktree-root / §17.20): rp で git が使うのが anchor の `.claude/worktrees` の下の
    linked worktree だと言えるときだけ True。

    rp から上へたどって最初に見つかる `.git` が「`gitdir:` で始まるファイル」で、それを持つディレクトリが
    `<anchor>/.claude/worktrees/` の下 (それ自体は含まない) にあること。走査は anchor の手前で打ち切る
    (anchor の `.git` は主 checkout のもの。ファイルシステムの root までは行かない)。rp が存在しない・
    ディレクトリでない・`.git` が読めない・ディレクトリ (入れ子の clone) なら「言えない」= False。
    パスの文字列 (`.claude/worktrees/` で始まるか) だけでは決めない: worktree の root でない場所
    (`.claude/worktrees` そのもの・`<mission>` の中間・worktree を消した後の残り) では git は親をたどって
    主 checkout を見つける。

    t001 (20261209-git-guard-separate-git-dir / §17.21): `.git` ファイルの指し先も見る。主 checkout の git dir
    そのもの (`git init --separate-git-dir=<anchor>/.git <dir>` が作る形)、またはその中の
    `worktrees/<名前>` 以外を指していれば、そこで動く git は主 checkout の HEAD・index を使う = False。
    指し先が読めなければ False。主 checkout の git dir の外 (独立の repo の git dir) を指すなら今までどおり True。"""
    wt = anchor + '/.claude/worktrees'
    if not rp.startswith(wt + '/') or not os.path.isdir(rp):
        return False
    d = rp
    while d != anchor and d.startswith(anchor + '/'):
        dotgit = d + '/.git'
        if os.path.lexists(dotgit):
            if not d.startswith(wt + '/') or os.path.islink(dotgit) or not os.path.isfile(dotgit):
                return False
            target = _read_gitdir_file(dotgit)
            if target is None:
                return False
            for g in _main_git_dirs(anchor):
                if target == g:
                    return False
                if target.startswith(g + '/'):
                    tail = target[len(g) + 1:]
                    if not (tail.startswith('worktrees/') and tail.count('/') == 1 and len(tail) > len('worktrees/')):
                        return False
            return True
        d = os.path.dirname(d)
    return False


def _in_main_checkout(path, anchors):
    """path で動く git が anchor (主 checkout) のどれかに当たるか。「外 (= worktree の中)」とみなすのは
    _is_linked_worktree_under が言えるときだけ (それ以外の anchor の配下は全部主 checkout = DENY の側)。"""
    rp = os.path.realpath(path)
    for a in anchors:
        if rp == a or rp.startswith(a + '/'):
            if _is_linked_worktree_under(rp, a):
                continue
            return True
    return False


def _git_effective_dir(words, cur, aliases=None):
    """words (git の後ろ) を読む。返り値は _GitCall。

    - sub / rest / rest_words: サブコマンド・その引数 (rest_words は (text, resolved) の組)
    - base: -C を当てた後の位置 (git が repo を探し始める位置。--git-dir / --work-tree は当てない)。決まらなければ None
    - git_dir / work_tree: --git-dir / --work-tree の realpath (無ければ None)
    - places: git が触る repo と作業ツリーの位置。repo = git_dir があればその持ち主 (`.git` なら親)、無ければ base。
      作業ツリー = work_tree (指定されたとき)。t001 (§17.21): --work-tree だけを外へ向けても repo は base から探される
      (`cd <主 checkout> && git --work-tree=/tmp/x checkout y` は主 checkout の HEAD を動かす) ので、両方を見る。
      #472 差し戻し 1 (P3-1): 決まらない位置は None の要素として残す (全体を None にしない)。決まった位置が 1 つでも
      主 checkout なら DENY にできる (`.cwd` 無しの `git --work-tree="$TARGET_DIR" checkout -b y`)。
    - eff: 互換のための代表の位置 (work_tree > git_dir の持ち主 > base)。決まらなければ None。
    - #478 #479 #489 (§17.24): xsub / xrest_words / xrest = alias を展開した後のサブコマンドとその引数 (alias が無ければ
      sub / rest_words / rest と同じ)。alias は同じ呼び出しの `-c alias.<名前>=<値>` と、呼び出し側が渡す aliases
      (同じコマンドの `git config alias.<名前> <値>`) から引く。値が決まらない・`!` の shell・global option 始まりは
      alias_danger (= 破壊的がありうる)。sub / rest_words は変えない (呼び出し側が語の数を数えて pre を割るため)。"""
    eff = cur
    local_aliases = {}
    git_dir = work_tree = None
    unresolved = gd_unresolved = wt_given = False
    i = 0
    while i < len(words):
        w, ok = words[i]
        if w == '-C' and i + 1 < len(words):
            v, vok = words[i + 1]
            nxt = _abs(v, eff) if vok else None
            if nxt is None:
                unresolved = True
            eff = nxt  # 決まらなければ以降の相対パスも決まらない (古い位置を基準にしない)
            i += 2
        elif w in ('-c', '--exec-path', '--namespace') and i + 1 < len(words):
            if w == '-c':
                m = _ALIAS_DEF_RE.match(words[i + 1][0])
                if m:
                    local_aliases[m.group(1).lower()] = (m.group(2), words[i + 1][1])
            i += 2
        elif w.startswith('--git-dir=') or w == '--git-dir':
            v, vok = (w.split('=', 1)[1], ok) if '=' in w else (words[i + 1] if i + 1 < len(words) else ('', False))
            git_dir = _abs(v, eff) if vok else None
            if git_dir is None:
                unresolved = gd_unresolved = True
            i += 1 if '=' in w else 2
        elif w.startswith('--work-tree=') or w == '--work-tree':
            v, vok = (w.split('=', 1)[1], ok) if '=' in w else (words[i + 1] if i + 1 < len(words) else ('', False))
            work_tree = _abs(v, eff) if vok else None
            wt_given = True
            if work_tree is None:
                unresolved = True
            i += 1 if '=' in w else 2
        elif w.startswith('-'):
            i += 1
        else:
            break
    call = _GitCall()
    call.sub = words[i][0] if i < len(words) else ''
    call.rest_words = list(words[i + 1:])
    call.rest = [x[0] for x in call.rest_words]
    call.git_dir, call.work_tree = git_dir, work_tree
    call.sub_ok = words[i][1] if i < len(words) else True
    call.local_aliases = local_aliases
    _expand_alias(call, local_aliases, aliases)
    call.base = None if unresolved else eff
    if gd_unresolved:
        repo = None
    else:
        repo = (os.path.dirname(git_dir) if os.path.basename(git_dir) == '.git' else git_dir) if git_dir else eff
    call.places = [repo] + ([work_tree] if wt_given else [])
    call.eff = None if unresolved else (work_tree or repo)
    return call


_ALIAS_DEF_RE = re.compile(r'alias\.([^=]+)=(.*)$', re.S | re.I)


def _alias_value_words(value, ok):
    """alias の値を (語のリスト, shell か, 決まらないか) にする。引用された cat ヒアドキュメントの置換は本文に置き換える
    (値が命令の文字列になる位置)。置換・変数が残れば決まらない。"""
    text = _expand_rule_substs(value) if ('$(' in value or '`' in value) else value
    unresolved = ('$' in text or '`' in text) if not ok or text != value else False
    text = text.strip()
    if text.startswith('!'):
        return [text[1:]], True, unresolved
    try:
        words = shlex.split(text)
    except ValueError:
        return [], False, True
    return words, False, unresolved or not words


def _shell_alias_payload(value, rest_words):
    """#491 (§17.25): git が `!` の alias を実行する形 = 値 + 呼び出しの残りの引数 (git は `"$@"` として引数を付け足す)。
    `-c alias.x='!git' x checkout -b y` の中身は `git checkout -b y`。shell alias の中身を作る 1 か所 (呼び出しの評価と
    _alias_deny が共有する)。引数は引用して付ける (決まらない語は引用された文字列になり、サブコマンドとして読めない = 破壊的がありうる側)。"""
    return value + ''.join(' ' + shlex.quote(w) for w, _ok in rest_words)


def _worktree_top(path):
    """#491 (§17.25): git が `!` の alias を実行する位置 = 作業ツリーの最上位 (path から上にたどって最初の .git の場所。
    W なら W・T/scripts なら T)。決まらなければ None。"""
    if not path or not os.path.isabs(path):
        return None
    d = os.path.realpath(path)
    while d != '/' and not os.path.lexists(d + '/.git'):
        d = os.path.dirname(d)
    return d if d != '/' else None


def _expand_alias(call, local_aliases, aliases):
    """#478 #479 #489 (§17.24): call.sub が alias なら、展開したサブコマンドと引数を xsub / xrest_words / xrest に置く
    (git は alias を入れ子に展開する。5 段まで)。決まらない値は alias_danger。"""
    call.xsub, call.xrest_words, call.alias_danger = call.sub, list(call.rest_words), False
    amap = dict(aliases or {})
    amap.update(local_aliases)
    seen = set()
    for _ in range(5):
        name = call.xsub.lower()
        if not call.xsub or name in seen or name not in amap or not call.sub_ok:
            break
        seen.add(name)
        value, vok = amap[name]
        words, shell, unresolved = _alias_value_words(value, vok)
        if unresolved:
            call.alias_danger = True
            call.xsub = '!'
            if shell:  # #491: 決まらない値でも `!` の shell なら、読める範囲を中身 (値 + 残りの引数) として最上位から評価させる
                call.alias_shell = _shell_alias_payload(words[0], call.xrest_words)
            break
        if shell:
            # `!<shell の文字列>`: 中身を _shell_value_may_destroy (shell の値を読む 1 か所) で見る。主 checkout へ戻る語・
            # 結び付けの語は、定義の値として _alias_defs_deny が出発点ごとに見る (-c / git config / gh alias set 共通)
            # #491: 中身は値 + 呼び出しの残りの引数 (`'!git' x checkout -b y` は `git checkout -b y`)
            payload = _shell_alias_payload(words[0], call.xrest_words)
            call.alias_danger = call.alias_danger or _shell_value_may_destroy(payload)
            call.xsub = '!'
            call.alias_shell = payload
            break
        if words[0].startswith('-'):
            call.alias_danger = True  # global option 始まりの値は読まない
            call.xsub = '!'
            break
        call.xsub = words[0]
        call.xrest_words = [(w, True) for w in words[1:]] + call.xrest_words
    call.xrest = [x[0] for x in call.xrest_words]


class _GitCall:
    sub = ''
    sub_ok = True
    xsub = ''
    xrest = ()
    xrest_words = ()
    alias_danger = False
    alias_shell = ''
    local_aliases = {}
    rest = ()
    rest_words = ()
    base = None
    git_dir = None
    work_tree = None
    places = None
    eff = None


def _option_matches(word, name, min_len):
    """`word` が長いオプション `name` (git の parse-options は一意な前方一致の省略を受け付ける) か。
    `--name=v` / `--name` / `--na=v` の形。min_len は省略を認める最短の長さ (曖昧でも拒否の側に倒すので短めでよい)。"""
    if not word.startswith('--'):
        return False
    key = word.split('=', 1)[0]
    return len(key) >= min_len and name.startswith(key)


_CONFIG_BINDING_KEYS = frozenset({"core.worktree", "core.bare"})
_CONFIG_READ_WORDS = frozenset(
    {"--get", "--get-all", "--get-regexp", "--get-urlmatch", "--get-color", "--get-colorbool",
     "-l", "--list", "get", "list"})


# git config の値を別の語で取るオプション (値を位置引数と取り違えないため)。
_CONFIG_VALUE_OPTIONS = frozenset({"-f", "--file", "--blob", "--type", "--default", "--comment", "--value"})
# 値の有無に関わらず書き込みになる語 (旧来のオプション形と新しいサブコマンド形)
_CONFIG_WRITE_WORDS = frozenset(
    {"--unset", "--unset-all", "--replace-all", "--add", "--rename-section", "--remove-section", "-e", "--edit",
     "set", "unset", "rename-section", "remove-section", "edit"})


def _config_writes_binding_key(rest):
    """#472 差し戻し 1 (P3-2): `git config …` (rest はサブコマンドの後ろ) が core.worktree / core.bare を書くか。
    書き込みの語 (--unset / set / --add …) があれば書く。無ければ、位置引数の中の key の後ろに値があれば書く
    (`git config core.bare true`)、key だけなら読み取り (`git config core.bare` / `--show-origin core.worktree` /
    `--type=bool core.bare`)。分からない形は書き込みの側に倒す (拒否の側)。"""
    if any(r in _CONFIG_WRITE_WORDS for r in rest):
        return True
    positional = []
    k = 0
    while k < len(rest):
        r = rest[k]
        if r in _CONFIG_VALUE_OPTIONS:
            k += 2
            continue
        if r == '--':
            positional.extend(rest[k + 1:])
            break
        if not r.startswith('-'):
            positional.append(r)
        k += 1
    for idx, r in enumerate(positional):
        if r.lower() in _CONFIG_BINDING_KEYS:
            return idx + 1 < len(positional)
    return True  # key が位置引数に無い (オプションの値の位置にある等) = 分からない → 書く側


def _config_alias_values(rest):
    """§17.24: `git config …` (rest はサブコマンドの後ろ) が alias.<名前> に書く値の語 (位置引数の key の次)。無ければ空。"""
    pos = [r for r in rest if not r.startswith('-')]
    for idx, r in enumerate(pos):
        if r.lower().startswith('alias.') and idx + 1 < len(pos):
            return [pos[idx + 1]]
    return []


def _config_aliases(parsed):
    """§17.24: 同じコマンドの `git config [--local] alias.<名前> <値>` が定義する alias の写し (名前 -> (値, 解決済み))。"""
    out = {}
    for tok in parsed.tokens:
        if tok[0] != 'seg':
            continue
        words = tok[1]
        k = _seg_head_index(words)
        if k >= len(words) or not _is_git_word(words[k][0]):
            continue
        call = _git_effective_dir(words[k + 1:], None)
        if call.sub != 'config':
            continue
        pos = [(w, ok) for w, ok in call.rest_words if not w.startswith('-')]
        for idx, (w, _ok) in enumerate(pos):
            if w.lower().startswith('alias.') and idx + 1 < len(pos):
                out[w[len('alias.'):].lower()] = pos[idx + 1]
                break
    return out


def _binds_main_git_dir(call, anchors):
    """t001 (20261209-git-guard-separate-git-dir / §17.21): この git の呼び出しが主 checkout の git dir を別の場所に
    結び付ける (または主 checkout の git dir の性質を変えて作業ツリーとの結び付きを変える) か。

    DENY_ = 結び付ける / UNCERTAIN_ = 行き先が決まらない / None = 結び付けない。洗い出しは §17.21 の表:
      - `git init` / `git clone` に `--separate-git-dir[=]<p>` (省略形 `--sep=` も・どの位置でも) があれば、行き先・cwd・
        前の段に関係なく常に DENY (#472 差し戻し 2・ユーザー決定)。行き先の状態で決める方式 (差し戻し 1 の
        「行き先の真下の `.git` を見る」) は、前の段が実行時に作る `.git` がフック時点で見えないので漏れ続ける
        (`git worktree add --detach $S/nw && git init --separate-git-dir=$S/gd $S/nw` で T/.git が移った)
      - `git init [<dir>]` の行き先 (引数が無ければ実効の位置) が主 checkout そのもの・その git dir (の中)
        (`git init --bare <anchor>/.git` は core.bare=true を書く。`cd <anchor> && git init --bare` も同じ)
      - `--git-dir=<主 checkout の git dir>` と組み合わせた init / worktree / config の書き込み
        (`git --git-dir=<anchor>/.git --work-tree=/x init` は core.worktree を書く)
      - `git config` の core.worktree / core.bare の書き込みで、書き先が主 checkout の config
        (主 checkout・その linked worktree (共通の config) から・`--file <anchor>/.git/...`)"""
    sub = call.xsub  # #478 #479 (§17.24): alias を展開した後のサブコマンド (`-c alias.i='init --separate-git-dir=…' i`)
    git_dir_is_main = call.git_dir is not None and _is_main_git_dir(call.git_dir, anchors)
    if sub in ('init', 'clone'):
        words = call.xrest_words
        # #472 差し戻し 2 (ユーザー決定): `--separate-git-dir` (= あり / なし・省略形・どの位置でも) を伴う init / clone は
        # 行き先・cwd・前の段に関係なく DENY。行き先の状態 (フック時点の `.git`) で決める方式は、前の段が実行時に
        # 行き先へ `.git` を作る形 (`git worktree add --detach $S/nw && git init --separate-git-dir=$S/gd $S/nw`) で漏れる。
        # 展開できない語の中の `--separate-git-dir` も同じ (語の文字列で見る)。
        if any(_option_matches(w, _SEPARATE_GIT_DIR, 4) for w, _ok in words):
            return DENY_
        targets = []
        for w, ok in words:
            if not ok:
                return UNCERTAIN_
            if sub == 'init' and not w.startswith('-'):
                targets.append(w)
        if sub == 'clone':
            return None
        if git_dir_is_main:
            return DENY_
        # init の行き先。オプションの値 (-b <名前> 等) も行き先の候補として見る (拒否の側に倒すだけ)
        if not targets:
            targets_abs = [call.base] if call.git_dir is None else []
        else:
            targets_abs = [_abs(t, call.base) for t in targets]
        for t in targets_abs:
            if t is None:
                return UNCERTAIN_
            for a in anchors:
                if os.path.realpath(t) == a:
                    return DENY_
            if _is_main_git_dir(t, anchors):
                return DENY_
        return None
    if sub == 'worktree' and git_dir_is_main:
        return DENY_
    if sub == 'config':
        rest = call.xrest
        # #478 (§17.24): alias の定義 (`git config alias.<名前> <値>`) の値が結び付ける git なら、定義の時点で DENY
        # (後で `git <名前>` として実行される。実行側が別のコマンド・別のセッションでも同じ)。
        alias_vals = _config_alias_values(rest)
        if alias_vals and any(string_binds_git_dir(v.lstrip('!').strip() if v.lstrip().startswith('!') else 'git ' + v)
                              for v in alias_vals):
            return DENY_
        if not any(r.lower() in _CONFIG_BINDING_KEYS for r in rest):
            return None
        if any(r in _CONFIG_READ_WORDS for r in rest):
            return None
        if any(not ok for _w, ok in call.xrest_words):
            return UNCERTAIN_
        if not _config_writes_binding_key(rest):
            return None
        files = []
        k = 0
        while k < len(rest):
            r = rest[k]
            if r in ('-f', '--file') and k + 1 < len(rest):
                files.append(rest[k + 1]); k += 2; continue
            if r.startswith('--file='):
                files.append(r.split('=', 1)[1])
            k += 1
        if files:
            for f in files:
                p = _abs(f, call.base)
                if p is None:
                    return UNCERTAIN_
                if _is_main_git_dir(p, anchors):
                    return DENY_
            return None
        if any(r in ('--global', '--system', '--blob') or r.startswith('--blob=') for r in rest):
            return None
        if git_dir_is_main:
            return DENY_
        repo = call.git_dir or call.base
        if repo is None:
            return UNCERTAIN_
        # 主 checkout の中、またはその linked worktree の中 (config は共通 = 主 checkout の .git/config に書かれる)
        rp = os.path.realpath(repo)
        if any(rp == a or rp.startswith(a + '/') for a in anchors):
            gd = _discover_git_dir(rp)
            if gd is None or _is_main_git_dir(gd, anchors) or _is_main_git_dir(_common_dir(gd), anchors):
                return DENY_
        return None
    return None


def _discover_git_dir(rp):
    """rp から上へたどって最初の `.git` の git dir (ディレクトリならそれ・`gitdir:` のファイルなら指し先)。読めなければ None。"""
    d = rp
    while True:
        dotgit = os.path.join(d, '.git')
        if os.path.lexists(dotgit):
            if os.path.isdir(dotgit) and not os.path.islink(dotgit):
                return os.path.realpath(dotgit)
            if os.path.isfile(dotgit) and not os.path.islink(dotgit):
                return _read_gitdir_file(dotgit)
            return None
        parent = os.path.dirname(d)
        if parent == d:
            return None
        d = parent


def _common_dir(gd):
    """linked worktree の git dir なら `commondir` の指し先 (読めなければ gd のまま)。"""
    try:
        with open(os.path.join(gd, 'commondir'), encoding='utf-8') as f:
            line = f.readline().strip()
    except (OSError, UnicodeDecodeError):
        return gd
    return os.path.realpath(os.path.join(gd, line)) if line else gd


def _is_git_word(word):
    """`git` か、パスで書いた git (`/usr/bin/git` / `./git`) なら True。"""
    return word == 'git' or ('/' in word and os.path.basename(word) == 'git')


# §17.18: 評価器の OK を確定させてよい「素直な形」の許可リスト。git の数は数えない。ここに無い形は全部素直でない。
#   - 区切り: `&&` `||` `;` `|` 改行 だけ (`&` 単独・`(` `)` サブシェルは素直でない)。
#   - 語: (a) 裸の語 = 安全な文字 (_PLAIN_CHARS) だけ。先頭にだけ既知の変数 ($TARGET_DIR 等・値が空でない) を置ける。
#         (b) 1 つの引用だけで出来た語 ('…' / "…"。"…" の中に $ ` \\ が無い)。
#     語の中の $ ` \\ { } * ? [ ] ( ) < > ! # や、語にくっついた引用 (git'' / "git" / ''git / -m"x") は素直でない。
#   - segment の先頭: cd (-P/-L と裸の行き先 1 つ) / git (`git` か `/…/git` の絶対パス。前置きは -C <裸の語> と
#     _PLAIN_GIT_FLAGS だけ。サブコマンドは裸の英小文字) / 副作用の無い読み取りコマンド (_PLAIN_READONLY) /
#     plan.sh (`…scripts/plan.sh`)。それ以外 (env / xargs / eval / sh -c / nice / timeout / find / command / exec /
#     time / ./x.sh / 代入の前置き …) は素直でない。
#   - ヒアドキュメント: plan.sh の `--result-file -` に渡すときだけ (説明文の受け手。#468 Test 34)。区切り語が
#     引用されていない (本文が展開される) なら本文に $ ` \\ が無いこと。here-string (<<<) は素直でない。
#   - リダイレクト: `N>&M` と `>/dev/null` (`2>` `>>` `&>`) だけ。ファイルへの書き出し・< は素直でない。
_PLAIN_CHARS = frozenset('ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./:=@%+,~^-')
_PLAIN_READONLY = frozenset(
    {"cat", "ls", "pwd", "echo", "printf", "head", "tail", "wc", "grep", "rg", "diff", "stat", "file",
     "realpath", "basename", "dirname", "true", "sort", "uniq"})
_PLAIN_GIT_FLAGS = frozenset({"--no-pager", "-P", "--no-optional-locks"})
_PLAIN_REDIRECT_RE = re.compile(r'(?:[0-9]?>>?&[0-9]|(?:[0-9]|&)?>>?/dev/null)')
_PLAIN_GIT_HEAD_RE = re.compile(r'(?:/[A-Za-z0-9_.\-]+)*/git')
_PLAIN_SUBCOMMAND_RE = re.compile(r'[a-z][a-z\-]*')
_PLAIN_DELIM_RE = re.compile(r'[A-Za-z0-9_]+')


# §17.22: 規則 (_rule_chain_ok) が「git の動く場所を変えない」と読めるコマンド置換。_tokenize がこれに当たる置換を丸ごと
# 1 つの (決まらない) 語の一部として読み、_Parsed.substs に数えない。これ以外の置換は規則の OK を出さない。
#   (a) 読み取りだけの git: `$(git rev-parse --short HEAD)` とバッククォートの形。git の直後がサブコマンドで (前置きの
#       -c / -C は置かない)、サブコマンドは何も書かない 4 つだけ、語は全部 _PLAIN_CHARS の裸の語。
#   (b) 区切り語を引用した cat のヒアドキュメント: `$(cat <<'EOF'` … `EOF` `)` (Claude Code の既定の commit の書き方)。
#       区切り語が引用されているので本文は展開されない。区切り語の行の後は空白と `)` だけ。
_PLAIN_GIT_SUBST_BODY = r'git (?:rev-parse|describe|merge-base|rev-list)(?: +[A-Za-z0-9_./:=@%+,~^-]+)*'
_RULE_SAFE_SUBST_RE = re.compile(
    r'\$\(' + _PLAIN_GIT_SUBST_BODY + r'\)|`' + _PLAIN_GIT_SUBST_BODY + '`'
    r'|\$\(cat[ \t]+<<(?P<dash>-?)[ \t]*(?P<q>[\'"])(?P<delim>[A-Za-z0-9_]+)(?P=q)[ \t]*\n'
    r'(?:(?!(?(dash)\t*)(?P=delim)\n)[^\n]*\n)*(?(dash)\t*)(?P=delim)\n[ \t\n]*\)')


# #482: 読み取りだけの git (§17.19 の破壊的の集合の外) の置換。_RULE_SAFE_SUBST_RE の 4 つより広い (log / show / diff / status 等)。
# 語は全部 _PLAIN_CHARS 相当の裸の語 (変数・入れ子の置換・; & | < > を含まない)。git の直後がサブコマンド。
_READONLY_GIT_SUBST_BODY = (r'git (?:rev-parse|describe|merge-base|rev-list|log|show|diff|status|ls-files|ls-tree|name-rev|'
                            r'cat-file|shortlog)(?: +[A-Za-z0-9_./:=@%+,~^-]+)*')
_READONLY_GIT_SUBST_RE = re.compile(r'\$\(' + _READONLY_GIT_SUBST_BODY + r'\)|`' + _READONLY_GIT_SUBST_BODY + '`')


def _has_unruled_subst(word, with_cat_heredoc):
    """語に、読めない置換 ($( ) / バッククォート) が残っているか。読み取りだけの git の置換は数えない。with_cat_heredoc なら
    引用された区切り語の cat ヒアドキュメント (_RULE_SAFE_SUBST_RE) も数えない (出力がデータになる位置だけで使う)。"""
    # --output=<path> は git が書くので読み取りだけではない (`git log --output=.git` は W の .git を上書きする)
    w = _READONLY_GIT_SUBST_RE.sub(lambda m: m.group(0) if '--output' in m.group(0) else '', word)
    if with_cat_heredoc:
        w = _RULE_SAFE_SUBST_RE.sub('', w)
    return '$(' in w or '`' in w


def _git_substs_are_data(words, cur, anchors):
    """#482 (§17.23.6): 素の git segment (置換を含む) を「評価器が追えない segment」として扱わなくてよいか。評価器は置換が
    あると UNCERTAIN を返し位置も -C も追わないので、ここで次の全部を確かめる (どれか欠けたら False = 従来どおり)。
    - サブコマンドまでの語は `git <サブコマンド>` だけ (-C / --git-dir / --work-tree / -c が無い・サブコマンドも置換でない)
    - 置換はサブコマンドより後ろの引数の値 (`commit -m "$(cat <<'EOF' …)"`・`-m "$(git log -1 --format=%s)"`) だけで、
      読み取りだけの git の置換か引用された区切り語の cat ヒアドキュメントだけ。読み取りだけの git の置換の中身は
      _nested_deny が別に評価する。cat ヒアドキュメントの本文は引数の値 (データ) なので評価しない (_nested_deny も
      _subst_bodies で読み飛ばす)。本文が命令になる位置 (bash -c / eval の中身・命令の位置・git の exec 系の値) は
      _string_exec_danger が _expand_rule_substs で本文に置き換えて見る (§17.23.7)
    - git の動く位置 (cur) が主 checkout でない (決まらない = 素の `cd $UNKNOWN && git commit` と同じ OK)"""
    if cur is not None and _in_main_checkout(cur, anchors):
        return False
    call = _git_effective_dir(words[1:], None)
    n_rest = len(call.rest_words)
    pre, rest = words[:len(words) - n_rest], words[len(words) - n_rest:]
    if len(pre) != 2 or any(('$(' in w or '`' in w or w.startswith('-')) for w, _ in pre):
        return False
    return not any(_has_unruled_subst(w, True) for w, _ in rest)


def _plain_bare_word(text, known):
    """裸の語が素直か。先頭にだけ既知の変数 ($NAME / ${NAME}・値が空でない) を置ける。"""
    m = _VAR_RE.match(text)
    if m:
        name = m.group(1) or m.group(2)
        if not known.get(name):
            return False
        text = text[m.end():]
        if not text:
            return True
    return bool(text) and all(c in _PLAIN_CHARS for c in text)


def _plain_segments(command, known):
    """素直な形なら [(words, has_heredoc, sep)] を返す (word = (text, quoted)・sep = 後ろの区切り
    `&&` `||` `;` `|` `\n` か末尾の None)。素直でなければ None。"""
    segs = []
    words = []
    heredoc_here = False
    pending = []      # (delim, quoted_delim, strip_tabs)
    i, n = 0, len(command)

    def end_seg(sep=None):
        nonlocal words, heredoc_here
        if words:
            segs.append([words, heredoc_here, sep])
        elif heredoc_here:
            return False
        words, heredoc_here = [], False
        return True

    while i < n:
        ch = command[i]
        if ch in ' \t':
            i += 1
        elif ch == '\n':
            if not end_seg('\n'):
                return None
            i += 1
            while pending:
                delim, quoted_delim, strip_tabs = pending.pop(0)
                found = False
                while i < n:
                    j = command.find('\n', i)
                    line = command[i:] if j < 0 else command[i:j]
                    i = n if j < 0 else j + 1
                    if (line.lstrip('\t') if strip_tabs else line) == delim:
                        found = True
                        break
                    if not quoted_delim and any(c in line for c in '$`\\'):
                        return None
                if not found:
                    return None
        elif command.startswith('&&', i) or command.startswith('||', i):
            if not words or not end_seg(command[i:i + 2]):
                return None
            i += 2
        elif ch in ';|':
            if not words or not end_seg(ch):
                return None
            i += 1
        elif command.startswith('<<<', i):
            return None
        elif command.startswith('<<', i):
            j = i + 2
            strip_tabs = command[j:j + 1] == '-'
            if strip_tabs:
                j += 1
            while j < n and command[j] in ' \t':
                j += 1
            quoted_delim = command[j:j + 1] in ("'", '"')
            if quoted_delim:
                k = command.find(command[j], j + 1)
                if k < 0:
                    return None
                delim, end = command[j + 1:k], k + 1
            else:
                m = _PLAIN_DELIM_RE.match(command, j)
                if not m:
                    return None
                delim, end = m.group(0), m.end()
            if not _PLAIN_DELIM_RE.fullmatch(delim) or heredoc_here:
                return None
            if end < n and command[end] not in ' \t\n;|&':
                return None
            pending.append((delim, quoted_delim, strip_tabs))
            heredoc_here = True
            i = end
        elif ch == '&':
            m = _PLAIN_REDIRECT_RE.match(command, i)  # `&>/dev/null` / `&>>/dev/null`
            if not m or (m.end() < n and command[m.end()] not in ' \t\n;|&'):
                return None
            i = m.end()
        elif ch in ("'", '"'):
            k = command.find(ch, i + 1)
            if k < 0:
                return None
            body = command[i + 1:k]
            if ch == '"' and any(c in body for c in '$`\\'):
                return None
            if k + 1 < n and command[k + 1] not in ' \t\n;|&':
                return None  # 引用の後ろに語がくっつく ("git"x / 'a'b)
            words.append((body, True))
            i = k + 1
        else:
            k = i
            while k < n and command[k] not in ' \t\n;|&<\'"':
                k += 1
            if k < n and command[k] in '\'"':
                return None  # 語にくっついた引用 (git'' / -m"x")
            text = command[i:k]
            if k < n and command[k] == '&' and _PLAIN_REDIRECT_RE.fullmatch(command[i:k + 2]):
                text, k = command[i:k + 2], k + 2  # `2>&1`
            if _PLAIN_REDIRECT_RE.fullmatch(text):
                i = k
                continue
            if not _plain_bare_word(text, known):
                return None
            words.append((text, False))
            i = k
    if pending or not end_seg():
        return None
    return [tuple(x) for x in segs]


def _plain_segment(words, has_heredoc, known):
    head, quoted = words[0]
    if quoted:
        return False
    args = words[1:]
    if has_heredoc:
        # 説明文の受け手だけ: plan.sh の --result-file - (#468 Test 34)
        if not (head.endswith('scripts/plan.sh')
                and any(a == ('--result-file', False) and b == ('-', False) for a, b in zip(args, args[1:]))):
            return False
    if head == 'cd':
        pos = [a for a in args if a not in (('-P', False), ('-L', False))]
        return len(pos) == 1 and not pos[0][1] and pos[0][0] != '-'
    if head == 'git' or _PLAIN_GIT_HEAD_RE.fullmatch(head):
        k = 0
        while k < len(args):
            t, q = args[k]
            if q:
                return False
            if t == '-C' and k + 1 < len(args) and not args[k + 1][1]:
                k += 2
            elif t in _PLAIN_GIT_FLAGS:
                k += 1
            else:
                break
        return k < len(args) and not args[k][1] and bool(_PLAIN_SUBCOMMAND_RE.fullmatch(args[k][0]))
    if head in _PLAIN_READONLY:
        return True
    if head.endswith('scripts/plan.sh') and (head == 'scripts/plan.sh' or head.endswith('/scripts/plan.sh')):
        return True
    return False


def _is_plain(command, known):
    """コマンド全体が §17.18 の許可リストの形か (評価器の OK を確定させてよいか)。"""
    segs = _plain_segments(command, known)
    if not segs:
        return False
    if not all(_plain_segment(w, h, known) for w, h, _ in segs):
        return False
    return _cd_surely_effective(segs)


def _cd_surely_effective(segs):
    """t003 (#469 レビュー P1-1): 評価器は cd がすべて今のシェルで効いたとして追う。それが構造で言えるときだけ True。

    cd を含むなら: (1) 最後の git より前に `||` を置かない (`a || cd W && git …` は a が成功すると cd を飛ばして git が
    動く)。(2) 最初の cd から最後の git までの区切りは `&&` だけ (`;` / 改行 / `|` / `||` の後ろの git は cd が
    失敗しても動く。cd が失敗すれば `&&` で後続が止まるので行き先の存在は確かめなくてよい)。(3) cd はパイプの
    どちら側にも置かない (パイプの中の cd はサブシェルで動き、元のシェルに効かない)。"""
    cds = [i for i, (w, _h, _s) in enumerate(segs) if w[0] == ('cd', False)]
    if not cds:
        return True
    gits = [i for i, (w, _h, _s) in enumerate(segs)
            if not w[0][1] and (w[0][0] == 'git' or _PLAIN_GIT_HEAD_RE.fullmatch(w[0][0]))]
    last_git = max(gits) if gits else -1
    if any(segs[i][2] == '||' for i in range(last_git)):
        return False
    if any(segs[i][2] != '&&' for i in range(cds[0], last_git)):
        return False
    for i in cds:
        if segs[i][2] == '|' or (i > 0 and segs[i - 1][2] == '|'):
            return False
    return True


def _is_destructive(sub, rest):
    if sub in _DESTRUCTIVE_SUBCOMMANDS:
        return True
    if sub == 'branch' and any(r == '-D' or (r.startswith('-') and not r.startswith('--') and 'D' in r) for r in rest):
        return True
    if sub == 'worktree' and rest and rest[0] == 'add':
        return True
    # #489 (§17.24): git subtree の pull / merge / add は作業ツリーを動かす。split は --rejoin を伴うときだけ merge する
    # 差し戻し 1 (P2-3): verb はオプション (と -P / --prefix 等の値) を飛ばした最初の位置引数 (git-subtree は rev-parse --parseopt
    # でオプションを並べ替えるので `git subtree -P a pull o m` も有効)
    if sub == 'subtree':
        verb, rejoin, unknown = _subtree_parse(rest)
        # #491 (§17.25): 長いオプションは git の parseopt と同じ前方一致 (`--pre` / `--rej`)。読めないオプションは破壊的がありうる
        if unknown or verb in ('pull', 'merge', 'add') or (verb in ('split', 'push') and rejoin):
            return True
    return False


# git-subtree の OPTS_SPEC (長いオプション -> 値を取るか)。git-subtree は `git rev-parse --parseopt` で読むので、長いオプションは
# 曖昧でない前方一致 (`--pre` = --prefix・`--rej` = --rejoin) と `--no-` 付きの否定形を受け付ける (#491)
_SUBTREE_LONG = {'quiet': False, 'debug': False, 'prefix': True, 'message': True, 'annotate': True, 'branch': True,
                 'ignore-joins': False, 'onto': True, 'rejoin': False, 'squash': False}
_SUBTREE_VERBS = frozenset({'add', 'merge', 'split', 'pull', 'push', 'diff'})
# #495 (§17.28.6): -h / --help / --help-all は parseopt が使い方を出して終わる (exit 129。何も書かない。fixture で実測)。
# 読めないオプション (破壊的がありうる) に数えない。verb を伴う形 (`-h pull`) は verb で今までどおり判定する
_SUBTREE_SHORT = {'q': False, 'd': False, 'P': True, 'm': True, 'b': True, 'h': False}
_SUBTREE_HELP_LONG = frozenset({'help', 'help-all'})


def _subtree_long(name):
    """parseopt の長いオプションの読み方: 完全一致 → 曖昧でない前方一致。(正式名, 値を取るか) か None (読めない・曖昧)。"""
    if name in _SUBTREE_LONG:
        return name, _SUBTREE_LONG[name]
    hits = [k for k in _SUBTREE_LONG if name and k.startswith(name)]
    return (hits[0], _SUBTREE_LONG[hits[0]]) if len(hits) == 1 else None


def _subtree_parse(rest):
    """§17.24 / §17.25 (#491): `git subtree` の引数を読む。(verb, rejoin, unknown)。verb = オプションと値を飛ばした最初の位置引数 (無ければ '')。
    rejoin = --rejoin (前方一致・`--no-rejoin` も数える = 破壊的の側)。unknown = 読めないオプション (未知・曖昧な前方一致)。
    #495 (§17.28.2-8): `-h` と `--help` / `--help-all` (完全一致) は読めるオプション (parseopt が使い方を出して終わる)。"""
    verb, rejoin, unknown = '', False, False
    i = 0
    while i < len(rest):
        r = rest[i]
        if r == '--':
            verb = verb or (rest[i + 1] if i + 1 < len(rest) else '')
            break
        if not r.startswith('-') or r == '-':
            verb = verb or r  # 最初の位置引数が verb。後ろのオプション (`split --rejoin`) も読み続ける
            i += 1
            continue
        if r.startswith('--'):
            name, eq, _val = r[2:].partition('=')
            if name in _SUBTREE_HELP_LONG and not eq:
                i += 1
                continue
            neg = name.startswith('no-')
            hit = _subtree_long(name[3:] if neg else name)
            if hit is None:
                unknown = True
                i += 1
                continue
            canon, takes = hit
            rejoin = rejoin or canon == 'rejoin'
            i += 2 if (takes and not eq and not neg) else 1
        else:
            j, consumed_next = 1, False
            while j < len(r):
                if r[j] not in _SUBTREE_SHORT:
                    unknown = True
                    break
                if _SUBTREE_SHORT[r[j]]:
                    consumed_next = j == len(r) - 1  # `-P a` は値が次の語・`-Pa` は同じ語の残り
                    break
                j += 1
            i += 2 if consumed_next else 1
    # verb が読めない (前方一致の値取りオプションが verb を値に食った形 `--p pull --pre a o m` 等。git 自身は unknown command で
    # 止まるが、読み違いを OK にしない = 破壊的の側)
    if verb and verb not in _SUBTREE_VERBS:
        unknown = True
    return verb, rejoin, unknown


# #489 (§17.24): git 本体のサブコマンド (git --list-cmds=main の集合 + 付属の補助)。alias は組み込みの名前を上書きできない
# ので、これに無いサブコマンドは alias (設定済み・別の場所で定義された) か外部コマンド (git-foo) の可能性がある。
# alias の先は破壊的がありうる (§17.19) ので、評価器は主 checkout で動く / 動きうる位置ではこれを「破壊的がありうる」に数える。
_GIT_BUILTIN_SUBS = frozenset(
    'add am annotate apply archive bisect blame branch bugreport bundle cat-file check-attr check-ignore check-mailmap '
    'check-ref-format checkout checkout-index cherry cherry-pick clean clone column commit commit-graph commit-tree config '
    'count-objects credential describe diagnose diff diff-files diff-index diff-tree difftool fast-export fast-import fetch '
    'fetch-pack filter-branch fmt-merge-msg for-each-ref for-each-repo format-patch fsck gc get-tar-commit-id grep '
    'hash-object help hook index-pack init init-db interpret-trailers log ls-files ls-remote ls-tree mailinfo mailsplit '
    'maintenance merge merge-base merge-file merge-tree mergetool mktag mktree multi-pack-index mv name-rev notes '
    'pack-objects pack-refs patch-id prune prune-packed pull push range-diff read-tree rebase reflog remote repack replace '
    'request-pull rerere reset restore rev-list rev-parse revert rm send-email shortlog show show-branch show-index '
    'show-ref sparse-checkout stage stash status stripspace submodule subtree switch symbolic-ref tag unpack-file '
    'unpack-objects update-index update-ref update-server-info var verify-commit verify-pack verify-tag version '
    'whatchanged worktree write-tree'.split())


def _call_destructive(call):
    """評価器と §17.22 の検出が使う「この git は破壊的がありうる」の 1 か所 (§17.24)。alias を展開した後のサブコマンドで、
    §17.19 の集合 (_is_destructive) に当たる・サブコマンドの語が決まらない・alias の値が決まらない/shell が危険・
    git 本体に無い名前 (alias か外部コマンドの可能性)。サブコマンド無し (`git`・`git --version`) は破壊的でない。"""
    if call.alias_danger or not call.sub_ok:
        return True
    if call.xsub and call.xsub != '!' and call.xsub not in _GIT_BUILTIN_SUBS:
        return True
    return _is_destructive(call.xsub, [x[0] for x in call.xrest_words])


def _cd_step(head, args, cur):
    """cd / pushd / popd の後の位置 (評価器と §17.23 の _walk_segments が共有する 1 か所)。決まらなければ None。"""
    if head == 'popd':
        return None
    pos = [a for a in args if not (a[0].startswith('-') and a[0] != '-')]
    if not pos:
        return _abs(os.environ.get('HOME', ''), cur) if os.environ.get('HOME') else None
    t, ok = pos[0]
    # §17.20.4: 行き先がフック時点で無くても「cd は失敗するから元の位置のまま」とはみなさない。同じコマンドの
    # 前の段が実行時に作りうる (許可リストの中の worktree add / clone / init は途中のディレクトリを作る)。
    # 無い行き先はそのまま位置にし、_in_main_checkout が「worktree だと言えない」(= anchor の配下なら主 checkout)
    # の側に倒す。
    return _abs(t, cur) if (ok and t != '-') else None


def _seg_head_index(words):
    """評価器が segment の命令とみなす語の位置 (先頭の skip 語・代入を飛ばす)。無ければ len(words)。"""
    k = 0
    while k < len(words) and (words[k][0] in _LEADING_SKIP_WORDS or _ASSIGN_RE.match(words[k][0])):
        k += 1
    return k


def evaluate_by_cwd(command, anchors, cwd, known, rule_view=False):
    """DENY / OK / UNCERTAIN を返す。anchors は realpath 済みの主 checkout の集合。

    rule_view (§17.22): decide が規則 (出発点が主 checkout の破壊的 git) の OK を言い切れるかを確かめるときだけ True。
    答えは「OK か、それ以外か」だけが使われる (それ以外 = DENY)。DENY の判定 (実効ディレクトリの追跡) は同じで、
    最後の OK の門が §17.18 の _is_plain でなく §17.22 の _rule_chain_ok になる。GIT_* と置換の早い UNCERTAIN は通らず、
    門が同じ _tokenize の語と事実 (_Parsed.substs 等) で断る (主 checkout 出発でないときの答えは変わらない)。"""
    parsed = _tokenize(command, known)
    if not parsed.ok:
        return UNCERTAIN_
    # git の対象を env で変える形 (GIT_DIR= / GIT_WORK_TREE= / GIT_INDEX_FILE= の代入・export) は追わない。
    # 評価器の「実効ディレクトリ」と git の本当の対象がずれるので、OK で文字列判定を上書きしない。
    if not rule_view and re.search(r'\bGIT_(?:DIR|WORK_TREE|INDEX_FILE|COMMON_DIR)\b', command):
        return UNCERTAIN_
    # コマンド置換 ($(...) / バッククォート) の中の git はこの評価器では追わない。従来の文字列判定
    # (置換があればクォートを剥がさず元の文字列で見る = 検出漏れより誤検知) に任せる。
    if not rule_view and _has_command_substitution_outside_single_quotes(command) \
            and re.search(r'(?:\$\(|`).*\bgit\b', command, re.S):
        return UNCERTAIN_
    cur = os.path.realpath(cwd) if cwd and os.path.isabs(cwd) else None
    stack = []
    uncertain = False
    cfg_aliases = _config_aliases(parsed)  # §17.24: 同じコマンドの git config alias.<名前> <値>
    for tok in parsed.tokens:
        if tok[0] == 'push':
            stack.append(cur); continue
        if tok[0] == 'pop':
            cur = stack.pop() if stack else None
            continue
        words = tok[1]
        # t003 (#469 レビュー P1-2): 文字列判定 (DESTRUCTIVE_VERB_RE) が破壊的とみなしうる segment か。語を全部
        # (引用の中身も・展開後も) つないで当てるので文字列判定の集合より広い (= 漏れが無い)。評価器自身の
        # 「破壊的」(_is_destructive) に当たらないのにこれに当たる segment が主 checkout (または決まらない場所) で
        # 動くなら、評価器は答えを出さず UNCERTAIN (= 文字列判定の答え)。DENY は足さない (誤爆を増やさない)。
        seg_text = ' '.join(w for w, _ in words)
        string_destructive = bool(DESTRUCTIVE_VERB_RE.search(seg_text))
        # §17.21: 文字列判定の「結び付け」(string_binds_git_dir) も文字列判定の集合に入る。git が先頭で sub が
        # init / clone / config の segment では評価器自身が同じ語 (init / clone の --separate-git-dir は常に DENY・
        # config の core.worktree / core.bare は書き先まで) を _binds_main_git_dir で確かめるので、食い違いの印には
        # 足さない。git でない先頭 (env git … 等の包み) と、git が先頭でも sub が他 (`git --separate-git-dir=x init`
        # のように sub の前に置いた形) では足す (UNCERTAIN = 文字列判定の DENY)。
        string_binding = string_binds_git_dir(seg_text)
        cur_before = cur
        k = _seg_head_index(words)
        if k >= len(words):
            continue
        head = words[k][0]
        args = words[k + 1:]
        if not _is_git_word(head) and (string_destructive or string_binding) \
                and (cur_before is None or _in_main_checkout(cur_before, anchors)):
            uncertain = True
        if not _is_git_word(head) and string_binding:
            uncertain = True  # 包みの中の結び付けは行き先を追えない (どこで動いても主 checkout の git dir を指しうる)
        if head in ('cd', 'pushd', 'popd'):
            cur = _cd_step(head, args, cur)
        elif _is_git_word(head):
            call = _git_effective_dir(args, cur, cfg_aliases)
            # §17.21: 主 checkout の git dir を結び付ける git は、破壊的な動詞でなくてもそれ自体が主 checkout を壊しうる
            bind = _binds_main_git_dir(call, anchors)
            if string_binding and call.xsub not in ('init', 'clone', 'config'):
                uncertain = True
            if bind == DENY_:
                return DENY_
            if bind == UNCERTAIN_:
                uncertain = True
            # #472 差し戻し 1 (P3-1): 決まった位置が 1 つでも主 checkout なら主 checkout。決まらない位置があって
            # 主 checkout が無ければ「言えない」(UNCERTAIN)。
            places = call.places
            in_main = any(p is not None and _in_main_checkout(p, anchors) for p in places)
            unknown = any(p is None for p in places)
            if not _call_destructive(call):  # §17.24: alias の先・決まらないサブコマンド・git 本体に無い名前も数える
                if string_destructive and (in_main or unknown):
                    uncertain = True
                continue
            if in_main:
                return DENY_
            if unknown:
                uncertain = True
    if uncertain:
        return UNCERTAIN_
    # §17.18: OK で文字列判定の DENY を上書きしてよいのは、コマンド全体が許可リストの「素直な形」のときだけ。
    # 素直でなければ (包み・展開・引用のつなぎ・ヒアドキュメント等) UNCERTAIN = 文字列判定 (#468 前の答え)。
    if rule_view:
        return OK_ if _rule_chain_ok(parsed, anchors, cwd) else UNCERTAIN_
    if not _is_plain(command, known):
        return UNCERTAIN_
    return OK_


# §17.22 (#474 差し戻し 3): 規則の門で「cwd を動かさない」とみなす段の補助。
# 代入・export で書き換えると git の対象や cd の行き先・実行されるコマンドが変わる名前 (書けば規則の OK を出さない)
_RULE_BAD_ASSIGN_RE = re.compile(
    r'(?:GIT_[A-Za-z0-9_]*|CDPATH|PATH|HOME|PWD|OLDPWD|IFS|ENV|BASH_ENV|SHELLOPTS|BASHOPTS|PROMPT_COMMAND'
    r'|BASH_FUNC_.*|LD_[A-Za-z0-9_]*)')
_NAME_RE = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
# plan.sh pull が書く .crewvia-env の行 (shlex.quote の出力: 安全な文字だけの裸の値か '…')。これ以外の行があれば断る
_CREWVIA_ENV_LINE_RE = re.compile(r"export CREWVIA_[A-Z0-9_]+=(?:[A-Za-z0-9@%+=:,./_-]*|'[^']*')")
_CREWVIA_ENV_NAME = '.crewvia-env'


def _crewvia_env_only_exports(directory):
    """directory/.crewvia-env が plan.sh pull の書く形 (export CREWVIA_*=<値> の行だけ) か。読めない・symlink・
    通常ファイルでない・大きい (4KB 超) なら False。source しても cd も git もしないと言えるのはこの形のときだけ。"""
    path = os.path.join(directory, _CREWVIA_ENV_NAME)
    try:
        if os.path.islink(path) or not os.path.isfile(path) or os.path.getsize(path) > 4096:
            return False
        with open(path, encoding='utf-8') as f:
            text = f.read()
    except (OSError, UnicodeDecodeError):
        return False
    return all(not line or _CREWVIA_ENV_LINE_RE.fullmatch(line) for line in text.split('\n'))


def _rule_assign_ok(word):
    """代入の語 (NAME=値) / export の引数 (NAME か NAME=値) の名前が _RULE_BAD_ASSIGN_RE でないか。"""
    name = word.split('=', 1)[0]
    return bool(_NAME_RE.fullmatch(name)) and not _RULE_BAD_ASSIGN_RE.fullmatch(name)


def _rule_chain_ok(parsed, anchors, cwd):
    """§17.22 の門: 出発点が主 checkout のコマンドで、評価器の追跡 (破壊的な git は全部 linked worktree の中) を
    そのまま信じてよい形か。語と区切りは評価器と同じ _tokenize の結果 (parsed) だけを見る。

    - 置換は _RULE_SAFE_SUBST_RE だけ (parsed.substs == 0)。引用されていない区切り語のヒアドキュメントの本文に
      $ ` \\ が無い。リダイレクトは `N>&M` と `>/dev/null` だけ (ファイルに書かない)。サブシェル `( )` を置かない。
    - 各段の先頭 (前置きの代入は名前が _RULE_BAD_ASSIGN_RE でないものだけ。値は問わない) は次のどれか:
      cd (-P/-L と決まった行き先 1 つ。`-` 不可) / export (引数は全部 NAME か NAME=値) / 代入だけ /
      source・. の `.crewvia-env` (cd の直後 = 間に代入・export・読み取りコマンドしか無く、**先頭から source までに
      git / gh / plan.sh の段が 1 つも無く** (cd では戻さない。git がファイルを書き換えうる)、その位置が主 checkout で
      なく、ファイルが plan.sh pull の書く export の行だけ) / git (`git` か絶対パス。サブコマンドより前は -C <決まった語>
      と _PLAIN_GIT_FLAGS だけ、サブコマンドは決まった英小文字の語。引数は問わない) / gh / 読み取りコマンド
      (_PLAIN_READONLY) / plan.sh。それ以外 (包み・bash -c・eval・pushd・awk …) は断る。
    - cd が確実に効く (_cd_surely_effective。gh と plan.sh は git と同じに数える: 最初の cd から最後の git / gh /
      plan.sh まで && だけ・その前に || が無い・cd がパイプに無い)。
    どの git がどこで動くかは評価器の追跡が決めている (主 checkout か決まらない位置なら、ここに来る前に DENY か
    UNCERTAIN)。ここは「追跡の前提 (cd が効く・場所を変える語が無い・段が cwd を動かさない) が成り立つか」だけを見る。"""
    if parsed.substs or parsed.heredoc_unsafe or not cwd:
        return False
    if any(not _PLAIN_REDIRECT_RE.fullmatch(w) for w in parsed.redir_words):
        return False
    cur = os.path.realpath(cwd)
    after_cd = False
    file_writer_seen = False  # §17.22 (t001 20261210): ファイルを書き換えうる段 (git / gh / plan.sh) を通った (cd では戻さない)
    segs = []
    for tok in parsed.tokens:
        if tok[0] != 'seg':
            return False
        words, sep = tok[1], tok[2]
        k = 0
        while k < len(words) and _ASSIGN_RE.match(words[k][0]):
            if not _rule_assign_ok(words[k][0]):
                return False
            k += 1
        if k >= len(words):
            segs.append(([('', False)], False, sep))
            continue
        (head, head_ok), args = words[k], words[k + 1:]
        if not head_ok:
            return False
        kind = head
        if head == 'cd':
            pos = [a for a in args if a[0] not in ('-P', '-L')]
            if len(pos) != 1 or not pos[0][1] or pos[0][0].startswith('-'):
                return False
            cur = _abs(pos[0][0], cur)
            if cur is None:
                return False
            after_cd = True
        elif head == 'export':
            if k or not all(_rule_assign_ok(t) for t, _ok in args):
                return False
        elif head in ('source', '.'):
            if k or args != [(_CREWVIA_ENV_NAME, True)] or not after_cd or _in_main_checkout(cur, anchors) \
                    or file_writer_seen or not _crewvia_env_only_exports(cur):
                return False
        elif head == 'git' or _PLAIN_GIT_HEAD_RE.fullmatch(head):
            j = 0
            while j < len(args):
                t, ok = args[j]
                if t == '-C' and j + 1 < len(args) and args[j + 1][1]:
                    j += 2
                elif t in _PLAIN_GIT_FLAGS:
                    j += 1
                else:
                    break
            if j >= len(args) or not args[j][1] or not _PLAIN_SUBCOMMAND_RE.fullmatch(args[j][0]):
                return False
            kind, after_cd = 'git', False
            file_writer_seen = True
        elif head == 'gh' or (head.endswith('scripts/plan.sh')
                              and (head == 'scripts/plan.sh' or head.endswith('/scripts/plan.sh'))):
            kind, after_cd = 'git', False
            file_writer_seen = True
        elif head not in _PLAIN_READONLY:
            return False
        segs.append(([(kind, False)], False, sep))
    return _cd_surely_effective(segs)


def _starts_in_main_checkout(cwd, anchors):
    """§17.22: 出発点 (.cwd) が主 checkout (anchor かその下で linked worktree の中でない) か。.cwd が無い・相対なら False。"""
    return bool(cwd) and os.path.isabs(cwd) and _in_main_checkout(os.path.realpath(cwd), anchors)


_GIT_WORD_IN_TEXT_RE = re.compile(r'(?<![\w.\-])git(?![\w.\-])')
# §17.22 (#474 差し戻し 3 の 1): _TEXT_ONLY_HEADS のうち、引数の文字列をコマンドとして実行できるもの (awk の system()・
# sed の e・rg / ugrep の --pre / --filter・man -P・less の !)。規則の検出ではこれらを説明文の受け手とみなさない
# (包みと同じ: git の語があれば「ありうる」)。文字列判定 (string_binds_git_dir_unquoted) の扱いは変えない。
_EXEC_CAPABLE_TEXT_HEADS = frozenset({'awk', 'sed', 'rg', 'ugrep', 'man', 'less'})
_HEREDOC_OP_RE = re.compile(r'(?<!<)<<(?!<)')


def _inert_text_segment(head, texts, sep, readonly_substs_ok=False):
    """説明文の受け手 (_TEXT_ONLY_HEADS から _EXEC_CAPABLE_TEXT_HEADS を除いたものと plan.sh) が、出力をパイプに流さず・
    ファイルに書かず・置換を含まない segment か (git の語は文字として出るだけ)。§17.22 と §17.23 が共有する 1 か所。
    readonly_substs_ok (#482。§17.23 の _departure_deny / _may_return_to_main からだけ True): 読み取りだけの git の置換
    (_READONLY_GIT_SUBST_RE。--output を含むものは数える) は「置換を含む」に数えない。§17.22 (出発点が主 checkout) は
    False のまま (b4110c4 で DENY の形を OK にしない)。"""
    text_only = (head in _TEXT_ONLY_HEADS and head not in _EXEC_CAPABLE_TEXT_HEADS) or head.endswith('scripts/plan.sh')
    writes = any('>' in w and not _PLAIN_REDIRECT_RE.fullmatch(w) for w in texts)
    has_subst = any(_has_unruled_subst(w, False) if readonly_substs_ok else ('$(' in w or '`' in w) for w in texts)
    return text_only and sep != '|' and not writes and not has_subst


def _may_run_destructive_git(command, known, readonly_substs_ok=False):
    """§17.22: command に破壊的な git (§17.19 の集合 = 文字列判定の DESTRUCTIVE_VERB_RE) がありうるか。言えなければ True。

    語は評価器と同じ _tokenize で読む (引用・バックスラッシュを剥がした後の語。置換は中身のまま語に残る)。
    - 読めない (引用符の未閉じ等)・segment の先頭の語が決まらない (`$G checkout …`) → True。
    - 先頭が git: 評価器の _is_destructive か、サブコマンドまでの語 (`git -c alias.co=checkout co`) が DESTRUCTIVE_VERB_RE
      に当たるか。サブコマンドより後ろの語は引数の値 (`git log --grep=checkout`・`git commit -m "…"`) なので見ない
      (string_binds_git_dir_unquoted と同じ扱い)。ただし置換を含む segment は語を全部見る (`git log "$(git checkout …)"`)。
    - 先頭が git でサブコマンドの語 (とそれより前の語) が決まらない (`git $SUB -b y`・`git ch$X`) → True。
    - 先頭が説明文の受け手 (_TEXT_ONLY_HEADS から _EXEC_CAPABLE_TEXT_HEADS を除いたものと plan.sh): 出力をパイプに流さず・ファイルに書かず・置換を含まなければ見ない
      (`plan.sh done … "git checkout は禁止"`・`echo "git checkout"`)。
    - それ以外の先頭 (env / nice / timeout / command / exec / bash -c / sh -c / eval / xargs …): git の語が 1 つでもあれば
      True (包みの中の git は行き先も動詞も追えない)。
    - シェルに渡るヒアドキュメントの本文は _tokenize が読み飛ばすので、ヒアドキュメントがあれば元の文字列にも
      DESTRUCTIVE_VERB_RE を当てる。"""
    parsed = _tokenize(command, known)
    if not parsed.ok:
        return True
    if _HEREDOC_OP_RE.search(mask_quotes(command)) and DESTRUCTIVE_VERB_RE.search(command):
        return True
    cfg_aliases = _config_aliases(parsed)
    for tok in parsed.tokens:
        if tok[0] != 'seg':
            continue
        words, sep = tok[1], tok[2]
        k = 0
        while k < len(words) and (words[k][0] in _LEADING_SKIP_WORDS or _ASSIGN_RE.match(words[k][0])):
            k += 1
        if k >= len(words):
            continue
        head, head_ok = words[k]
        if not head_ok:
            return True
        texts = [w for w, _ in words[k:]]
        text = ' '.join(texts)
        has_subst = any('$(' in w or '`' in w for w in texts)
        if _is_git_word(head):
            call = _git_effective_dir(words[k + 1:], None, cfg_aliases)
            if _call_destructive(call):  # §17.24
                return True
            # #474 差し戻し 3 の 2: サブコマンドの語 (とそれより前の語 = 値を取るオプションの値) が決まらなければ、
            # どのサブコマンドかを言えない (`git $SUB -b y`・`git ch$X …`)。先頭の語が決まらない `$G checkout` と同じ扱い
            if not all(ok for _t, ok in words[k + 1:len(words) - len(call.rest)]):
                return True
            upto = texts[:len(texts) - len(call.rest)]
            if DESTRUCTIVE_VERB_RE.search(' '.join(upto)) or (has_subst and DESTRUCTIVE_VERB_RE.search(text)):
                return True
            continue
        if _inert_text_segment(head, texts, sep, readonly_substs_ok):  # #482 (§17.23 の判定だけ): 読み取りだけの git の置換は破壊的 git に数えない
            continue
        if _GIT_WORD_IN_TEXT_RE.search(text) or DESTRUCTIVE_VERB_RE.search(text):
            return True
    return False


# ---------------------------------------------------------------------------
# §17.23 (20261210-git-guard-from-worktree): worktree 出発で主 checkout へ戻る・anchor の下の .git を壊す形。
# 読み方は評価器と同じ _tokenize の語 (置換の中身・here-string・ヒアドキュメントの本文も _tokenize が拾った事実から取る)。
# 位置の追い方は評価器と同じ _seg_head_index + _cd_step。判定は DENY を足すだけ (OK で何かを上書きしない)。
# A: anchor の下の .git (T/.git・linked worktree の .git ファイル・その中) を消す・動かす・上書きする命令は、出発点も
#    後ろの git の有無も問わず DENY。`.git` で始まる別名 (.gitignore 等) は対象外 (語が .git そのものか、. で始まる
#    glob / 波括弧で .git になりうるものだけ)。同じコマンドの代入 (D=.git) は追ってから判定する (_local_known)。
# B/C: 出発点が linked worktree で評価器が UNCERTAIN のとき、(i) 主 checkout へ戻りうる語 (cd / pushd / -C / --git-dir /
#    --work-tree / GIT_* (前置き・export・代入) の行き先が主 checkout か決まらない・cd の行き先が git dir を問い合わせる
#    置換) と破壊的 git が同じコマンドにある、(ii) 置換の中身・bash -c の文字列・パイプ / here-string / ヒアドキュメントで
#    sh に渡る文字列・書いて実行するファイル・sed e / awk system が、評価器で DENY になる (主 checkout で動く・結び付ける)
#    か、結び付けの語 (§17.21 の string_binds_git_dir)・破壊的 git (§17.19) を含む、(iii) 行き先の決まらない削除
#    (rm $X 等) の後ろに破壊的 git がある、なら DENY。
# ---------------------------------------------------------------------------
# 以下の集合は §17.23 で新設した (既存の集合の言い換えではない)。シェル・インタプリタ・.git を壊しうる命令。
_SHELL_HEADS = frozenset({'sh', 'bash', 'zsh', 'dash', 'ksh', 'eval', 'source', '.'})
_INTERPRETER_HEADS = frozenset({'python', 'python3', 'perl', 'ruby', 'node', 'lua'})
_WT_DESTROY_ALL = frozenset({'rm', 'unlink', 'rmdir', 'shred', 'mv', 'truncate', 'mkdir', 'tee'})
_WT_DESTROY_DEST = frozenset({'cp', 'ln', 'install'})
_WT_ANCESTOR_CMDS = frozenset({'rm', 'unlink', 'rmdir', 'shred', 'mv'})
_WT_UNRESOLVED_DESTROY = _WT_ANCESTOR_CMDS | {'truncate'}
_GIT_ENV_NAMES = frozenset({'GIT_DIR', 'GIT_WORK_TREE', 'GIT_COMMON_DIR', 'GIT_INDEX_FILE'})
_GIT_ENV_RE = re.compile(r'^(?:export\s+)?GIT_(?:DIR|WORK_TREE|COMMON_DIR|INDEX_FILE)=')
_DECLARE_HEADS = frozenset({'export', 'declare', 'typeset', 'local', 'readonly'})
# 差し戻し 1 の 5 (a): cd / pushd の行き先に置くと主 checkout (の git dir の近く) へ戻る、git dir を問い合わせる置換
_GIT_DIR_PROBE_RE = re.compile(
    r'(?:\$\(|`)[^)`]*\bgit\b[^)`]*?(?:\brev-parse\b[^)`]*?--(?:git-common-dir|git-dir|absolute-git-dir)\b|\bworktree\s+list\b)')
_NESTED_MAX_DEPTH = 3


def _comp_is_dotgit(c):
    """パスの 1 要素が `.git` を指しうるか。`.git` そのもの・`.` で始まる glob (.g* / .gi? / .*)・波括弧の選択肢。
    先頭が * ? [ の glob はシェルでは . で始まる名前に当たらない。`.gitignore` 等の別名は当たらない。"""
    if c == '.git':
        return True
    if '{' in c and '.git' in re.split(r'[{},]', c):
        return True
    return c[:1] == '.' and any(ch in c for ch in '*?[') and fnmatch.fnmatchcase('.git', c)


def _known_dotgits(anchors):
    """anchor の `.git` と、`<anchor>/.claude/worktrees` の下 (深さ 3 まで) にある `.git` の realpath の集合。"""
    out = set()
    for a in anchors:
        out.add(a + '/.git')
        base = a + '/.claude/worktrees'

        def walk(d, depth):
            try:
                with os.scandir(d) as it:
                    for e in it:
                        if e.name == '.git':
                            out.add(os.path.join(d, '.git'))
                        elif depth < 3 and e.is_dir(follow_symlinks=False):
                            walk(os.path.join(d, e.name), depth + 1)
            except OSError:
                pass
        walk(base, 1)
    return out


def _path_hits_dotgit(text, ok, cur, dotgits, ancestor):
    """text の指すパスが anchor の下の .git (またはその中) か。ancestor なら .git を含む上位のディレクトリそのものも当たり
    (`rm -r W` は W/.git を消す)。解決できないパスは、語に .git の要素があれば当たり (DENY の側)。"""
    comps = text.split('/')
    p = _abs(text, cur) if ok else None
    if p is None:
        return any(_comp_is_dotgit(c) for c in comps)
    parts = p.split('/')
    for idx, c in enumerate(parts):
        if _comp_is_dotgit(c) and '/'.join(parts[:idx] + ['.git']) in dotgits:
            return True
    return ancestor and any(d == p or d.startswith(p.rstrip('/') + '/') for d in dotgits)


def _seg_command(words):
    """segment の本物の命令 (先頭の skip 語・代入・包みの option を飛ばす)。(basename, 引数の語の組, 位置) か None。"""
    k = 0
    while k < len(words):
        w = words[k][0]
        if w in _LEADING_SKIP_WORDS or _ASSIGN_RE.match(w):
            k += 1
        elif os.path.basename(w) in _WRAPPER_WORDS and w not in ('command', 'builtin', 'exec', 'time', 'nohup'):
            k += 1
            while k < len(words) and (words[k][0].startswith('-') or _ASSIGN_RE.match(words[k][0])
                                      or words[k][0].isdigit()):
                k += 1
        else:
            break
    if k >= len(words):
        return None
    return os.path.basename(words[k][0]), words[k + 1:], k


def _walk_segments(parsed, cwd):
    """(words, sep, cur) を順に返す。cur はその segment の前の位置。位置の追い方は評価器と同じ (_seg_head_index で
    命令を決め、_cd_step で cd / pushd / popd を追い、`( )` は stack)。決まらなければ None。"""
    cur = os.path.realpath(cwd) if cwd and os.path.isabs(cwd) else None
    stack = []
    for tok in parsed.tokens:
        if tok[0] == 'push':
            stack.append(cur); continue
        if tok[0] == 'pop':
            cur = stack.pop() if stack else None
            continue
        words, sep = tok[1], tok[2]
        yield words, sep, cur
        k = _seg_head_index(words)
        if k < len(words) and words[k][0] in ('cd', 'pushd', 'popd'):
            cur = _cd_step(words[k][0], words[k + 1:], cur)


def _operands(args):
    out, rest_literal = [], False
    for w, ok in args:
        if not rest_literal and w == '--':
            rest_literal = True
        elif rest_literal or not w.startswith('-'):
            out.append((w, ok))
    return out


def _assignments(words):
    """segment が代入だけ (`X=…` / `export X=…` / `declare X=…`) なら、その (名前, 値, 解決済み) の組。
    命令の前置きの代入 (`X=1 cmd`) は空 (その命令にだけ効く)。"""
    k = _seg_head_index(words)
    if k >= len(words):
        cand = words
    elif words[k][0] in _DECLARE_HEADS:
        cand = [w for w in words[k + 1:] if not w[0].startswith('-')]
    else:
        return []
    return [(w.split('=', 1)[0], w.split('=', 1)[1], ok) for w, ok in cand if _ASSIGN_RE.match(w)]


def _local_known(command, known):
    """差し戻し 1 の 4・5 (b): 同じコマンドの代入 (`D=.git && rm $D`・`X=../../../.. && cd $X`) を known に足した写し。
    値の決まる代入だけを足す (2 巡: `X=.git; Y=$X`)。DENY を足す判定 (§17.23) だけが使い、評価器の OK の門には渡さない。"""
    out = dict(known)
    for _ in range(2):
        parsed = _tokenize(command, out)
        if not parsed.ok:
            break
        for tok in parsed.tokens:
            if tok[0] == 'seg':
                for name, val, ok in _assignments(tok[1]):
                    if ok and val:
                        out[name] = val
    return out


def _find_exec_destroys(rest):
    """差し戻し 1 の 2: find の -exec / -execdir / -ok / -okdir が動かす命令が、消す・書く命令かシェル・インタプリタか
    (決まらなければ True)。grep / ls 等の読み取りは数えない。"""
    sc = _seg_command(rest)
    if sc is None:
        return True
    head, _args, k = sc
    if not rest[k][1] or head == '{}':
        return True
    return (head in _WT_DESTROY_ALL or head in _WT_DESTROY_DEST or head in _SHELL_HEADS or head in _INTERPRETER_HEADS
            or head in ('dd', 'find', 'xargs') or bool(re.match(r'python[0-9.]*$', head)))


def _dotgit_clobbered(command, anchors, known, cwd, depth=0):
    """§17.23 A。command が anchor の下の .git を消す・動かす・上書きする・作り直す形か。"""
    known = _local_known(command, known)
    parsed = _tokenize(command, known)
    if not parsed.ok:
        return False
    dotgits = _known_dotgits(anchors)
    removed = []  # `git worktree remove / move` の対象 (realpath。決まらなければ None)
    for words, sep, cur in _walk_segments(parsed, cwd):
        # リダイレクト (> >> >| の行き先)。fd の複製 (2>&1) と /dev/null は対象外
        for i, (w, ok) in enumerate(words):
            if w in parsed.redir_words and '>' in w and not _PLAIN_REDIRECT_RE.fullmatch(w):
                m = re.match(r'^[0-9&]?>>?\|?(.*)$', w)
                if not m:
                    continue
                t, tok_ok = (m.group(1), ok) if m.group(1) else (words[i + 1] if i + 1 < len(words) else ('', False))
                if t and _path_hits_dotgit(t, tok_ok, cur, dotgits, False):
                    return True
        sc = _seg_command(words)
        if sc is None:
            continue
        head, args, _k = sc
        ops = _operands(args)
        if head in _WT_DESTROY_ALL:
            anc = head in _WT_ANCESTOR_CMDS
            if any(_path_hits_dotgit(t, ok, cur, dotgits, anc) for t, ok in ops):
                return True
        elif head in _WT_DESTROY_DEST:
            dest = None
            for i, (w, ok) in enumerate(args):
                if w in ('-t', '--target-directory') and i + 1 < len(args):
                    dest = args[i + 1]
                elif w.startswith('--target-directory='):
                    dest = (w.split('=', 1)[1], ok)
            if dest is None and ops:
                dest = ops[-1]
            if dest and _path_hits_dotgit(dest[0], dest[1], cur, dotgits, False):
                return True
        elif head == 'dd':
            if any(w.startswith('of=') and _path_hits_dotgit(w[3:], ok, cur, dotgits, False) for w, ok in args):
                return True
        elif head == 'find':
            ws = [w for w, _ in args]
            destroys = '-delete' in ws or any(
                _find_exec_destroys(args[i + 1:]) for i, w in enumerate(ws) if w in ('-exec', '-execdir', '-ok', '-okdir'))
            if destroys:
                roots = []
                for w, ok in args:
                    if w.startswith('-') or w in ('(', '!', ')'):
                        break
                    roots.append((w, ok))
                pats = [(ws[i], ws[i + 1]) for i in range(len(ws) - 1)
                        if ws[i] in ('-name', '-iname', '-path', '-ipath', '-wholename', '-regex', '-iregex')]
                may_match = not pats or any(
                    f in ('-regex', '-iregex') or any(fnmatch.fnmatchcase(c, p) for c in ('.git', './.git', '/.git'))
                    for f, p in pats)
                if may_match and any(_path_hits_dotgit(t, ok, cur, dotgits, True) for t, ok in (roots or [('.', True)])):
                    return True
        elif head in _SHELL_HEADS and depth < _NESTED_MAX_DEPTH:
            payload = None
            if head == 'eval':
                payload = ' '.join(w for w, _ in args)
            else:
                for i, (w, _ok) in enumerate(args):
                    if w.startswith('-') and not w.startswith('--') and 'c' in w and i + 1 < len(args):
                        payload = args[i + 1][0]
                        break
            if payload and _dotgit_clobbered(payload, anchors, known, cur or '', depth + 1):
                return True
        elif head == 'git':
            call = _git_effective_dir(args, cur)
            if call.sub == 'worktree' and call.rest and call.rest[0] in ('remove', 'rm', 'move'):
                for t, ok in _operands(call.rest_words[1:]):
                    p = _abs(t, call.base) if ok else None
                    if p:
                        removed.append(p)  # 決まらない対象は照合できない (限界。§17.23.4)
            elif removed and _is_destructive(call.sub, call.rest):
                # worktree を消して作り直した場所 (消えた W は git が上の主 checkout を見つける) で後ろの破壊的 git が動く
                for p in call.places:
                    if p is None or any(p == r or p.startswith(r + '/') for r in removed):
                        return True
    return False


def _subst_bodies(text):
    """text (_tokenize が読んだ 1 語) の中の $( … ) とバッククォートの中身 (一番外側だけ)。差し戻し 1 の 1: _tokenize が
    丸ごと 1 つの語として読んだ規則の置換 (_RULE_SAFE_SUBST_RE = 読み取りだけの git・引用された区切り語の cat
    ヒアドキュメント) は中身を見ない (引用された本文は展開されない。本文の `1)` で置換が閉じたと読まない)。"""
    out = []
    i, n = 0, len(text)
    while i < n:
        if text[i] in '$`':
            m = _RULE_SAFE_SUBST_RE.match(text, i)
            if m:
                i = m.end()
                continue
        if text.startswith('$(', i):
            depth, k = 0, i + 1
            while k < n:
                if text[k] == '(':
                    depth += 1
                elif text[k] == ')':
                    depth -= 1
                    if depth == 0:
                        break
                k += 1
            out.append(text[i + 2:k]); i = k + 1
        elif text[i] == '`':
            j = text.find('`', i + 1)
            if j < 0:
                out.append(text[i + 1:]); break
            out.append(text[i + 1:j]); i = j + 1
        else:
            i += 1
    return out


def _rule_heredoc_body(m):
    """_RULE_SAFE_SUBST_RE の 1 回の一致が引用された区切り語の cat ヒアドキュメントなら、その本文 (それ以外は None)。"""
    delim = m.group('delim')
    if not delim:
        return None
    s = m.group(0)
    body = []
    for ln in s[s.index('\n') + 1:].split('\n'):
        if (ln.lstrip('\t') if m.group('dash') else ln) == delim:
            break
        body.append(ln)
    return '\n'.join(body)


def _expand_rule_substs(text):
    """#481 (§17.23.6): 実行される位置 (bash -c / eval の中身・命令の位置・git が引数をシェルで実行するサブコマンドの値) では、
    引用された区切り語の cat ヒアドキュメントの置換は「出力がデータになる」のではなく出力が命令になる。その置換を本文に置き換えた
    文字列を返す (本文は引用されているので展開されない = そのまま実行される文字列)。読み取りだけの git の置換はそのまま。"""
    out, i = [], 0
    for m in _RULE_SAFE_SUBST_RE.finditer(text):
        body = _rule_heredoc_body(m)
        if body is None:
            continue
        out.append(text[i:m.start()])
        out.append(body)
        i = m.end()
    out.append(text[i:])
    return ''.join(out)


def _word_probes(w, probe_vars):
    """#480: 語が git dir を問い合わせる置換か、問い合わせの値を入れた変数 (probe_vars) の参照を含むか。"""
    if _GIT_DIR_PROBE_RE.search(w):
        return True
    return any(re.search(r'\$(?:\{' + re.escape(n) + r'(?![A-Za-z0-9_])|' + re.escape(n) + r'(?![A-Za-z0-9_]))', w)
               for n in probe_vars)


def _probe_in_git_target(words, probe_vars):
    """#480: git の -C / --git-dir / --work-tree の行き先に、問い合わせの変数の参照があるか。"""
    for i, (w, _ok) in enumerate(words):
        if w in ('-C', '--git-dir', '--work-tree'):
            if i + 1 < len(words) and _word_probes(words[i + 1][0], probe_vars):
                return True
        elif (w.startswith('--git-dir=') or w.startswith('--work-tree=')) and _word_probes(w.split('=', 1)[1], probe_vars):
            return True
    return False


_FILTER_OPT_RE = re.compile(r'--(?:setup|env-filter|tree-filter|index-filter|parent-filter|msg-filter|commit-filter|'
                            r'tag-name-filter)(?:=(.*))?$', re.S)
_ALIAS_SHELL_RE = re.compile(r'alias\.[^=]+=!(.*)$', re.S | re.I)
# #487 (§17.25) / #495 (§17.28.3): git が値をシェル (または外部コマンド) として実行する設定キーの表 (この 1 か所)。git の
# ドキュメント (git-config(1)) で「値をシェルで実行する・コマンドとして起動する」と書かれたキーを洗い出した。値は評価器に
# 通すだけなので、日常の値 (`core.editor=vim`・`core.pager=less`・`gpg.program=gpg2`・`filter.lfs.clean='git-lfs clean -- %f'`。
# 主 checkout へ戻る語も破壊的 git も無い) は OK のまま。キーは大文字小文字を区別しない (subsection は区別するが .+ で受ける)
_EXEC_CONFIG_KEYS = (
    r'core\.(?:pager|editor|sshcommand|askpass|fsmonitor|gitproxy|alternaterefscommand)',
    r'sequence\.editor',
    r'pager\..+',
    r'interactive\.difffilter',
    r'diff\.external',
    r'diff\..+\.(?:command|textconv)',
    r'(?:difftool|mergetool)\..+\.(?:cmd|path)',
    r'merge\..+\.driver',
    r'filter\..+\.(?:clean|smudge|process)',
    r'gpg\.program',
    r'gpg\.[^.]+\.program',
    r'gpg\.ssh\.defaultkeycommand',
    r'credential\..*helper',
    r'sendemail\.(?:.+\.)?(?:sendmailcmd|smtpserver|tocmd|cccmd|headercmd)',
    r'(?:browser|man)\..+\.(?:cmd|path)',
    r'remote\..+\.(?:uploadpack|receivepack)',
    r'trailer\..+\.(?:cmd|command)',
    r'submodule\..+\.update',
    r'uploadpack\.packobjectshook',
)
_EXEC_CONFIG_KEY_RE = re.compile('(?:' + '|'.join(_EXEC_CONFIG_KEYS) + ')', re.I)
_EXEC_CONFIG_KV_RE = re.compile(r'([^=]+)=(.*)$', re.S)
# #495 (§17.28.2): git が env の値をシェル (またはコマンド) として実行する env の名前。前置き (`GIT_PAGER=… git log`)・
# `env X=… git`・同じコマンドの `export X=…` / 代入 (既に export された名前なら代入だけで子に渡る) のどれでも値を見る
_EXEC_ENV_NAMES = frozenset({'GIT_EDITOR', 'GIT_PAGER', 'PAGER', 'GIT_SEQUENCE_EDITOR', 'GIT_EXTERNAL_DIFF',
                             'GIT_SSH_COMMAND', 'GIT_SSH', 'GIT_ASKPASS', 'SSH_ASKPASS', 'GIT_PROXY_COMMAND',
                             'EDITOR', 'VISUAL'})
# filter.<driver>.* の値の git-lfs (`git lfs install` が書く既定の値)。文字列規則 (DESTRUCTIVE_VERB_RE) は `git-lfs clean` の
# `git` と `clean` を語として読むので、ここでだけ外す (filter の値は main の判定では見ていなかった = OK にする側の変更ではない)
_FILTER_KEY_RE = re.compile(r'filter\..+\.(?:clean|smudge|process)', re.I)
_GIT_LFS_FILTER_RE = re.compile(r'git-lfs(?: +[A-Za-z0-9_%./=-]+)*')
_GIT_CONFIG_PARAM_RE = re.compile(r"'([^']*)'(?:='([^']*)')?")


def _exec_config_value(text):
    """`key=value` (-c の値) が _EXEC_CONFIG_KEY_RE の設定なら value (先頭の `!` は外す)。そうでなければ None。"""
    m = _EXEC_CONFIG_KV_RE.match(text)
    if m and _EXEC_CONFIG_KEY_RE.fullmatch(m.group(1).strip()):
        return m.group(2).lstrip('!')
    return None


def _config_pair_exec(key, kok, value, vok, out):
    """#495 (§17.28.1): 設定 1 つ (key, value) が、git が値を実行する設定 (表のキー・`!` の alias) なら out に (値, 決まるか)
    を足す。-c / git config の各書き方 / GIT_CONFIG_* / --config-env / GIT_CONFIG_PARAMETERS が共有する 1 か所。
    key が決まらなければ、どのキーか言えないので値を見る (破壊的がありうる側)。"""
    k = key.strip()
    if not kok:
        out.append((value.lstrip('!'), vok))
    elif k.lower().startswith('alias.'):
        if value.lstrip().startswith('!'):
            out.append((value.lstrip()[1:], vok))
        elif not vok:  # 決まらない値は `!` の shell でありうる (--config-env=alias.x=VAR・GIT_CONFIG_VALUE_n 等)
            out.append((value, vok))
    elif _EXEC_CONFIG_KEY_RE.fullmatch(k):
        if vok and _FILTER_KEY_RE.fullmatch(k) and _GIT_LFS_FILTER_RE.fullmatch(value.strip()):
            return  # git-lfs の filter (`git-lfs clean -- %f`) は git-lfs を起動するだけ (git の clean ではない)
        out.append((value.lstrip('!'), vok))


def _config_positionals(rest_words):
    """#495 (§17.28.1): `git config …` (サブコマンドの後ろ) の位置引数 (値を取るオプションの値・`set` の語を除く)。
    `--file .git/config` / `-f x` / `--type bool` 等の値を位置引数と取り違えない (旧: 先頭 2 つの位置引数だけを見た)。"""
    pos = []
    k = 0
    while k < len(rest_words):
        r = rest_words[k][0]
        if r in _CONFIG_VALUE_OPTIONS:
            k += 2
            continue
        if r == '--':
            pos.extend(rest_words[k + 1:])
            break
        if not r.startswith('-'):
            pos.append(rest_words[k])
        k += 1
    if pos and pos[0][0] == 'set':  # git 2.46 以降の `git config set [--append] <key> <value>` (2.43 は key "set" と読んで断る)
        pos = pos[1:]
    return pos


def _env_exec_values(env, out):
    """#495 (§17.28.2): git の env (名前 -> (値, 決まるか)) の中で、git が実行する値。_EXEC_ENV_NAMES・GIT_CONFIG_COUNT /
    GIT_CONFIG_KEY_n / GIT_CONFIG_VALUE_n・GIT_CONFIG_PARAMETERS (git が -c を子に渡す形)。"""
    for name, (value, ok) in env.items():
        if name in _EXEC_ENV_NAMES:
            out.append((value, ok))
        elif name == 'GIT_CONFIG_PARAMETERS':
            pairs = _GIT_CONFIG_PARAM_RE.findall(value)
            if not ok or not pairs:
                out.append((value, ok))
            for key, val in pairs:
                _config_pair_exec(key, True, val, ok, out)
        else:
            m = re.fullmatch(r'GIT_CONFIG_KEY_([0-9]+)', name)
            if m:
                val, vok = env.get('GIT_CONFIG_VALUE_' + m.group(1), ('', False))  # 値が無ければ外から来る = 決まらない
                _config_pair_exec(value, ok, val, vok, out)


def _git_exec_values(args, env=None):
    """#481 (§17.23.6) / #495 (§17.28): `git …` (args = git の後ろの語・(text, resolved) の組) で、git が値をシェル
    (またはコマンド) として実行する入口の値を集める 1 か所。返り値は (値, 決まるか) の列 (無ければ空)。
    入口: rebase -x / --exec・bisect run・submodule foreach・filter-branch の各 filter・difftool -x / --extcmd・
    `-c key=value` (_EXEC_CONFIG_KEY_RE のキー・`!` の alias)・同じコマンドの `git config` (どの書き方・ファイル指定でも)・
    `--config-env=<key>=<VAR>` (VAR は env から)・env (前置き・export・代入。_EXEC_ENV_NAMES・GIT_CONFIG_*)。
    env は名前 -> (値, 決まるか) (呼び出し側が _git_env で作る)。
    #495 差し戻し 1 (§17.28.4): 返り値は (値, 決まるか, env の入口か) の列。env の入口 = env の名前・GIT_CONFIG_*・
    --config-env (main が値を見ていなかった入口。T での外から来た変数の読み方だけが違う。_exec_value_text)。"""
    env = env or {}
    call = _git_effective_dir(args, None)
    out = []
    env_out = []
    _env_exec_values(env, env_out)
    n_pre = len(args) - len(call.rest_words) - (1 if call.sub else 0)
    i = 0
    while i < max(n_pre, 0):
        w, ok = args[i]
        if w == '-c' and i + 1 < len(args):
            kv, kvok = args[i + 1]
            m = _EXEC_CONFIG_KV_RE.match(kv)
            if m:
                _config_pair_exec(m.group(1), kvok or '$' not in m.group(1), m.group(2), kvok, out)
            elif not kvok:
                out.append((kv, False))
            i += 2
            continue
        if w == '--config-env' or w.startswith('--config-env='):
            spec, sok = (w.split('=', 1)[1], ok) if '=' in w else (args[i + 1] if i + 1 < len(args) else ('', False))
            key, _eq, var = spec.rpartition('=')
            val, vok = env.get(var, ('', False)) if sok and _NAME_RE.fullmatch(var or '') else ('', False)
            _config_pair_exec(key, sok, val if vok else '$' + (var or '_'), vok, env_out)
            i += 1 if '=' in w else 2
            continue
        i += 1
    rest = call.rest
    if call.sub == 'config':  # 同じコマンドで設定する形 (`git config [--file f|--local|set|--add …] core.pager '…' && git log`)
        pos = _config_positionals(call.rest_words)
        if len(pos) >= 2:
            _config_pair_exec(pos[0][0], pos[0][1], pos[1][0], pos[1][1], out)
    if call.sub == 'difftool':  # -x / --extcmd (rebase -x と同じ読み方。値は git がシェルで実行する)
        for i, r in enumerate(rest):
            if r == '--':
                break
            if r == '--extcmd' or re.fullmatch(r'-[A-Za-z]*x', r):
                if i + 1 < len(rest):
                    out.append((rest[i + 1].lstrip('!'), call.rest_words[i + 1][1]))
            elif r.startswith('--extcmd='):
                out.append((r[len('--extcmd='):].lstrip('!'), call.rest_words[i][1]))
            elif re.fullmatch(r'-[A-Za-z]*x.+', r):
                out.append((r.split('x', 1)[1].lstrip('!'), call.rest_words[i][1]))
    if call.sub == 'rebase':
        for i, r in enumerate(rest):
            if r == '--exec' or re.fullmatch(r'-[A-Za-z]*x', r):
                if i + 1 < len(rest):
                    out.append((rest[i + 1], call.rest_words[i + 1][1]))
            elif r.startswith('--exec='):
                out.append((r[len('--exec='):], call.rest_words[i][1]))
            elif r.startswith('-x') and len(r) > 2:
                out.append((r[2:], call.rest_words[i][1]))
    elif call.sub == 'bisect' and rest[:1] == ['run'] and rest[1:]:
        rw = call.rest_words[1:]
        out.append((' '.join(rest[1:]), all(ok for _w, ok in rw)))
        out += rw  # git は語を空白でつないでシェルに渡す。引用で 1 語に書いた形 (`run "cd … && …"`) の語自体も値として見る
    elif call.sub == 'submodule':
        j = 0
        while j < len(rest) and rest[j].startswith('-'):
            j += 1
        if rest[j:j + 1] == ['foreach']:
            j += 1
            while j < len(rest) and rest[j].startswith('-'):
                j += 1
            if rest[j:]:
                rw = call.rest_words[j:]
                out.append((' '.join(rest[j:]), all(ok for _w, ok in rw)))
                out += rw
    elif call.sub == 'filter-branch':
        for i, r in enumerate(rest):
            m = _FILTER_OPT_RE.match(r)
            if m:
                if m.group(1) is not None:
                    out.append((m.group(1), call.rest_words[i][1]))
                elif i + 1 < len(rest):
                    out.append((rest[i + 1], call.rest_words[i + 1][1]))
    return [(v, ok, False) for v, ok in out] + [(v, ok, True) for v, ok in env_out]


def _git_env(words, k, cmd_env):
    """#495 (§17.28.2): segment の git (words[k]) に渡る env (名前 -> (値, 決まるか))。同じコマンドの export / 代入
    (cmd_env) に、命令の前置き・`env X=…` の代入 (words[:k]) を重ねる。"""
    env = dict(cmd_env)
    for name, val, ok in _prefix_assigns(words, k):
        env[name] = (val, ok)
    return env


def _prefix_assigns(words, k=None):
    """#495 差し戻し 2 (§17.28.4): segment の命令 (words[k]。既定は _seg_command の位置) の前に書いた代入 (名前, 値, 決まるか) の列。
    命令の前置き (`Q=… git`) と包みの引数 (`env Q=… git`・`env -i Q=…`・`X=1 env A=1 Q=…`・`command`) を同じ 1 か所で数える
    (_git_env が git に渡る env を、_command_unresolved_names が同じコマンドで定義した名前を、どちらもここから読む)。"""
    if k is None:
        sc = _seg_command(words)
        k = sc[2] if sc is not None else len(words)
    return [tuple(w.split('=', 1)) + (ok,) for w, ok in words[:k] if _ASSIGN_RE.match(w)]


def _command_env(parsed):
    """#495 (§17.28.2): 同じコマンドの代入だけの segment (`export X=…` / `X=…` / `declare -x X=…`) の値 (名前 -> (値, 決まるか))。
    git より後ろの代入も含める (位置を問わない = 破壊的がありうる側。日常の値は評価器に通しても OK)。"""
    env = {}
    for tok in parsed.tokens:
        if tok[0] == 'seg':
            for name, val, ok in _assignments(tok[1]):
                env[name] = (val, ok)
    return env


# #495 差し戻し 1 (§17.28.4): 値の中の変数の参照 (`$NAME`・`${NAME…}`。`${#NAME}` / `${!NAME}` / 配列の添字も)
_VALUE_VAR_REF_RE = re.compile(r'\$(?:\{[#!]?([A-Za-z_][A-Za-z0-9_]*)|([A-Za-z_][A-Za-z0-9_]*))')
# 同じコマンドで変数に「決まらない値」を入れる命令 (語の名前を定義する)。source / . / eval は何を定義するか読めない
_DEFINE_HEADS = frozenset({'read', 'mapfile', 'readarray', 'printf', 'for', 'select', 'getopts'})
_DEFINE_ANY_HEADS = frozenset({'source', '.', 'eval'})


def _command_unresolved_names(parsed, cwd):
    """#495 差し戻し 1 (§17.28.4): 同じコマンドの中で「決まらない形で作られた値」を持つ変数の名前。(名前の集合, 何でもありうるか)。
    - 代入 (`X=…` / export / declare … / 命令の前置き・`env X=…` の引数 (_prefix_assigns)) の値が置換 (`$(…)`・`` `…` ``・`<(…)`) を含むか、この集合の変数を参照する
      (2 段以上の `a=$(…); b="$a"` も追う)。外から来た変数だけを参照する代入 (`K="$HOME/.ssh/k"`) は入れない
    - read / mapfile / readarray / printf -v / for / select / getopts が定義しうる名前 (語のうち名前の形のもの全部 = 多めに数える。
      mapfile / readarray は既定の MAPFILE も)
    - source / . / eval があれば、何を定義するか読めないので「何でもありうる」。ただし plan.sh pull が書く形の `.crewvia-env`
      (_crewvia_env_only_exports。CREWVIA_* の export だけ) は CREWVIA_* だけを定義する
    - `declare` / `typeset` / `local` の `-n` (nameref。参照先の値になる) があれば「何でもありうる」
    位置は問わない (git より後ろの定義も数える = 破壊的がありうる側)。
    返り値の 3 つ目は、同じコマンドの代入の値 (名前 -> 書いた値の列。_inherited_env_text が外から来た変数と取り違えないため)。"""
    names, assigns, any_def = set(), [], False
    for words, _sep, cur in _walk_segments(parsed, cwd):
        assigns += _prefix_assigns(words)  # 命令の前置き・`env Q=…` の引数 (差し戻し 2: 前置きと同じ 1 か所で数える)
        for name, val, ok in _assignments(words):
            assigns.append((name, val, ok))
        sc = _seg_command(words)
        if sc is None:
            continue
        head, args, _k = sc
        if head in ('declare', 'typeset', 'local') and any(re.fullmatch(r'-[A-Za-z]*n[A-Za-z]*', w) for w, _ok in args):
            any_def = True
        if head in _DEFINE_ANY_HEADS:
            target = args[0][0] if args else ''
            if (head in ('source', '.') and len(args) == 1 and args[0][1] and os.path.basename(target) == _CREWVIA_ENV_NAME
                    and cur and _crewvia_env_only_exports(os.path.dirname(os.path.join(cur, target)))):
                with open(os.path.join(cur, target), encoding='utf-8') as f:
                    names.update(re.findall(r'CREWVIA_[A-Z0-9_]+', f.read()))
            else:
                any_def = True
        elif head in _DEFINE_HEADS:
            names.update(w for w, _ok in args if _NAME_RE.fullmatch(w))
            if head in ('mapfile', 'readarray'):
                names.add('MAPFILE')
            if head == 'read':
                names.add('REPLY')
    defs = {}
    for name, val, _ok in assigns:
        defs.setdefault(name, []).append(val)
    changed = True
    while changed:
        changed = False
        for name, val, ok in assigns:
            if name not in names and not ok and _exec_value_unresolved(val, ok, (names, any_def, defs)):
                names.add(name)
                changed = True
    return names, any_def, defs


def _exec_value_unresolved(text, ok, unres):
    """#495 (§17.28.4) 差し戻し 1: 値が「同じコマンドの中で決まらない形で作られた」か (破壊的がありうる側に倒す値)。
    置換 (`$(…)`・`` `…` ``・`<(…)`。引用された cat ヒアドキュメントの置換は本文に置き換えた後で) を含むか、
    unres (_command_unresolved_names の結果) の変数を参照するか。外から来た変数 (このコマンドで定義していない `$EDITOR` /
    `$PAGER` / `$HOME` / `$KEY`。起動時の環境の値で、Bash の呼び出しをまたいで持ち越せない) を含むだけなら False
    (main と同じく値を評価器・_shell_value_may_destroy に通す)。"""
    if ok:
        return False
    text = _expand_rule_substs(text)
    if '`' in text or '$(' in text or '<(' in text:
        return True
    # 位置・特殊パラメータ (`$1`・`$@`・`${1}`。`set --` / 関数の引数で同じコマンドが決める) と間接参照 (`${!n}`) は追わない
    if re.search(r'\$(?:[0-9@*#?$!-]|\{[0-9@*#?$!-]|\{!)', text):
        return True
    names, any_def, _defs = unres
    for m in _VALUE_VAR_REF_RE.finditer(text):
        if any_def or (m.group(1) or m.group(2)) in names:
            return True
    return False


def _inherited_env_text(text, defs, seen=()):
    """#495 差し戻し 1 (§17.28.4): 値の中の外から来た変数 (このコマンドで定義していない) を、起動時の環境の値 (このコマンドで
    決められない・持ち越せない) として語から外した文字列。`${NAME:-word}` 等は word を残す (書いた文字列は実行されうる)。
    同じコマンドで代入する名前 (defs。`v="git <V> $X"` のように値が決まらなくても書いた文字列を持つ) は、書いた値 (の中の
    外から来た変数も外した形。複数の代入は全部を ` ; ` でつなぐ) に置き換える。`PAGER="$PAGER"` の右辺のような自分自身は外す。
    位置・特殊パラメータと `${!…}` は _exec_value_unresolved が先に DENY にするので、ここには来ない。"""
    def value_of(name):
        if name in defs and name not in seen:
            return ' ; '.join(_inherited_env_text(v, defs, seen + (name,)) for v in defs[name])
        return None

    def brace(m):
        body = m.group(1)
        op = re.match(r'([A-Za-z_][A-Za-z0-9_]*)(?:\[[^]]*\])?(?:(:?[-=+?])(.*))?$', body, re.S)
        if not op:
            return m.group(0)  # `${X#…}` / `${X/…}` 等は外さない (先頭の語が決まらない側)
        val = value_of(op.group(1))
        word = _inherited_env_text(op.group(3), defs, seen) if op.group(2) else ''
        return ' ; '.join(t for t in (val, word) if t) if val is not None else word
    text = re.sub(r'\$\{([^{}]*)\}', brace, text)
    return re.sub(r'\$([A-Za-z_][A-Za-z0-9_]*)', lambda m: value_of(m.group(1)) or '', text)


def _exec_value_danger(text, cur, anchors, known, depth):
    """#481: 実行される文字列 (git の exec 系の値) が、評価器で DENY になる (主 checkout へ戻る・結び付ける) か。
    引用された cat ヒアドキュメントの置換は本文に置き換えてから通す。bash -c の中身と同じ _departure_deny(force) を使う。"""
    return depth < _NESTED_MAX_DEPTH and _departure_deny(_expand_rule_substs(text), anchors, known, cur or '', depth + 1, True)


def _exec_values_deny(command, anchors, known, cwd, depth=0, from_main=False):
    """#481: 出発点が linked worktree のとき、評価器が OK を言った形も含め、git の exec 系の値が危険か
    (`git rebase --exec "cd ../../../.. && …"` は評価器からは W の中の git 1 つに見える)。git が動く位置が決まらなければ
    出発点 (cwd) から評価する (相対の cd は決まらない位置から解かない = 出発点の側に倒す)。
    #493 (§17.26): from_main (出発点が主 checkout) のときは、値を alias の shell の値と同じ見方 (_shell_value_may_destroy =
    破壊的 git の語・結び付け・破壊的がありうる git) で読む (T では値の中の git がそのまま主 checkout で動く)。
    #495 (§17.28): 値は _git_exec_values の 1 か所から (env の前置き・export・GIT_CONFIG_*・--config-env・config の各書き方も)。
    同じコマンドの中で決まらない形で作られた値 (置換・read・source の後の変数 …。_exec_value_unresolved) は、出発点が T でも
    W でも破壊的がありうる側 (DENY)。外から来た変数を含むだけの値は main と同じく評価器・_shell_value_may_destroy に通す
    (差し戻し 1)。加えて、外から来た変数を語から外した形 (_inherited_env_text) でも同じ評価に通し、どちらかが危険なら DENY
    (`"$X && cd <UP> && git …"` の決まった後ろを、先頭の語が決まらないことで見失わない)。T の env の入口 (main は値を
    見ていなかった) だけは外した形だけで読む (`GIT_PAGER="$PAGER" git log` の `$PAGER` を「先頭の語が決まらない git」と読まない)。"""
    lk = _local_known(command, known)
    parsed = _tokenize(command, lk)
    if not parsed.ok:
        return False
    cmd_env = _command_env(parsed)
    unres = _command_unresolved_names(parsed, cwd)
    # 同じコマンドの中で決まらない形で作った値かは、同じコマンドの代入を展開しない語で見る (`declare -n P=v` の P は
    # _local_known が文字列 `v` に解いてしまう。source / eval の後の `$P` も展開前の語で見る)
    raw = _tokenize(command, known) if lk != known else parsed
    if raw.ok:
        raw_env = _command_env(raw)
        for words, _sep, _cur in _walk_segments(raw, cwd):
            sc = _seg_command(words)
            if sc is not None and sc[0] == 'git' and any(
                    _exec_value_unresolved(v, vok, unres)
                    for v, vok, _e in _git_exec_values(sc[1], _git_env(words, sc[2], raw_env))):
                return True
    for words, _sep, cur in _walk_segments(parsed, cwd):
        sc = _seg_command(words)
        if sc is None or sc[0] != 'git':
            continue
        for v, vok, via_env in _git_exec_values(sc[1], _git_env(words, sc[2], cmd_env)):
            if _exec_value_unresolved(v, vok, unres):
                return True
            text = _expand_rule_substs(v)
            dropped = None if vok else _inherited_env_text(text, unres[2])
            if from_main:
                if not (via_env and not vok) and _shell_value_may_destroy(text, lk):
                    return True
                if dropped is not None and _shell_value_may_destroy(dropped, lk):
                    return True
            elif _exec_value_danger(v, cur or cwd, anchors, lk, depth) or (
                    dropped is not None and _exec_value_danger(dropped, cur or cwd, anchors, lk, depth)):
                return True
    return False


_TEXT_PUNCT_RE = re.compile(r'[(){}\[\]"\'`;|&<>]')


def _text_danger(text):
    """文字列 (実行されるかもしれない説明文) に、破壊的 git (§17.19 の DESTRUCTIVE_VERB_RE) か主 checkout の git dir の
    結び付け (§17.21 の string_binds_git_dir。config の読み取りの除外も同じ) があるか。awk の `system("git …")` のように
    語が記号でつながる形は、記号を空白にしてから当てる。"""
    if not _GIT_WORD_IN_TEXT_RE.search(text):
        return False
    return bool(DESTRUCTIVE_VERB_RE.search(text)) or string_binds_git_dir(_TEXT_PUNCT_RE.sub(' ', text))


def _target_may_be_main(text, ok, cur, anchors):
    """行き先 (cd の引数・-C / --git-dir / --work-tree / GIT_* の値) が主 checkout か、決まらないか。"""
    p = _abs(text, cur) if ok else None
    if p is None:
        return True
    if os.path.basename(p) == '.git':
        p = os.path.dirname(p)
    return _in_main_checkout(p, anchors)


def _has_unresolved_cd(parsed, cwd):
    """cd / pushd の行き先が決まらない (未知の変数・置換) segment があるか。"""
    for words, _sep, _cur in _walk_segments(parsed, cwd):
        k = _seg_head_index(words)
        if k < len(words) and words[k][0] in ('cd', 'pushd'):
            pos = [a for a in words[k + 1:] if not (a[0].startswith('-') and a[0] != '-')]
            if pos and not pos[0][1]:
                return True
    return False


def _may_return_to_main(parsed, anchors, cwd):
    """§17.23 B (i): 出発点から主 checkout へ戻りうる語があるか (行き先が主 checkout か決まらない cd / pushd / -C /
    --git-dir / --work-tree / GIT_*=)。W の中に留まる相対 (`cd scripts` `cd ..` from W/scripts) は戻りではない。"""
    env_targets = []  # 差し戻し 1 の 3: export / 代入だけの segment で設定した GIT_* の (値, 解決済み, 設定した位置)
    probed = False  # 差し戻し 1 の 5 (a): 直前の cd の行き先が git dir を問い合わせる置換だった (#480: 絶対パスで決まる cd まで続く)
    probe_vars = set()  # #480: 値が git dir の問い合わせの置換 (または問い合わせの変数) の変数名
    for words, sep, cur in _walk_segments(parsed, cwd):
        k = _seg_head_index(words)
        if k >= len(words) or words[k][0] in _DECLARE_HEADS:
            asg = _assignments(words)
            env_targets += [(v, ok, cur) for name, v, ok in asg if name in _GIT_ENV_NAMES]
            probe_vars |= {name for name, v, _ok in asg if _word_probes(v, probe_vars)}
            continue
        sc = _seg_command(words)
        if sc is None:
            continue
        head, args, kk = sc
        if head in ('cd', 'pushd'):
            # 差し戻し 1 の 5 (a): 行き先が git dir を問い合わせる置換 (`cd "$(git rev-parse --git-common-dir)/.."`) は
            # 主 checkout へ戻るとみなす。素の cd は評価器が追う (位置が決まらなければ後ろの git 側で UNCERTAIN)
            # (後ろの segment は主 checkout とみなす。破壊的 git が後ろにあるときだけ DENY = 読み取りの git status は OK)
            # #480: 問い合わせの cd の後の位置は「主 checkout か決まらない」まま。次の相対の cd (`cd ..` / `cd scripts`) や
            # 決まらない cd では解かない。印を下ろすのは、絶対パスで決まる cd (`$` を含まない `/…`) が来たときだけ。
            # 値が問い合わせの置換の変数 (`X=$(git rev-parse --git-common-dir) && cd "$X/.."`) も問い合わせと同じ扱い
            pos = [a for a in args if not (a[0].startswith('-') and a[0] != '-')]
            if any(_word_probes(w, probe_vars) for w, _ in args):
                probed = True
            elif pos and pos[0][1] and pos[0][0].startswith('/') and '$' not in pos[0][0] and '`' not in pos[0][0]:
                probed = False
            continue
        if head == 'popd' or _inert_text_segment(words[kk][0], [w for w, _ in words[kk:]], sep):
            continue  # echo "git checkout …" 等の説明文は git を動かさない (§17.22 と同じ 1 か所で決める)
        seg_text = ' '.join(w for w, _ in words)
        destructive = bool(DESTRUCTIVE_VERB_RE.search(seg_text))
        if not destructive and _is_git_word(words[kk][0]):
            # §17.24 (#478): サブコマンドが決まらない (置換・変数)・alias の先が破壊的・git 本体に無い名前の git も破壊的がありうる
            destructive = _call_destructive(_git_effective_dir(words[kk + 1:], None))
        if destructive and probed:
            return True
        if destructive and probe_vars and _probe_in_git_target(words[kk:], probe_vars):
            return True  # #480: git -C "$X/.." (X = git dir の問い合わせの値) は cd と同じ扱い
        if destructive and any(_target_may_be_main(v, ok, c, anchors) or _target_may_be_main(v, ok, cur, anchors)
                               for v, ok, c in env_targets):
            return True  # export した GIT_DIR 等は後ろの git 全部に効く (git が動く位置でも、設定した位置でも見る)
        has_env = any(_GIT_ENV_RE.match(w) for w, _ in words)
        bare = kk == k and not any(_ASSIGN_RE.match(w) for w, _ in words[:k])  # 包みも前置きの代入も無い
        if head == 'git' and bare and not has_env and (
                not any('$(' in w or '`' in w for w, _ in words) or _git_substs_are_data(words[kk:], cur, anchors)):
            continue  # 素の git の -C / --git-dir / --work-tree も評価器が追う
        # 評価器が追えない segment (包み・bash -c・GIT_* の前置き・置換): 破壊的 git がありうるなら、その位置が主
        # checkout か決まらない、または行き先を主 checkout へ向ける語があれば戻りうる
        if not destructive:
            continue  # 読み取りだけの git (env git -C .. status) は戻っても実害が無い
        if cur is None or _in_main_checkout(cur, anchors):
            return True
        for i, (w, ok) in enumerate(words):
            val = None
            if _GIT_ENV_RE.match(w):
                val = (w.split('=', 1)[1], ok)
            elif w in ('-C', '--git-dir', '--work-tree'):
                val = words[i + 1] if i + 1 < len(words) else ('', False)
            elif w.startswith('--git-dir=') or w.startswith('--work-tree='):
                val = (w.split('=', 1)[1], ok)
            if val is not None and _target_may_be_main(val[0], val[1], cur, anchors):
                return True
    return False


def _unresolved_destroy(parsed):
    """差し戻し 1 の 4: 行き先の決まらない語 (`rm $D`・`mv "$X" y`) を消す・動かす segment があるか。後ろに破壊的 git が
    あれば、W の .git を消して上の主 checkout で動きうる (出発点が linked worktree のときだけ使う)。"""
    for tok in parsed.tokens:
        if tok[0] != 'seg':
            continue
        sc = _seg_command(tok[1])
        if sc and sc[0] in _WT_UNRESOLVED_DESTROY and any(not ok for _t, ok in _operands(sc[1])):
            return True
    return False


_FD_PFX = r'(?:[0-9]*|\{[A-Za-z_][A-Za-z0-9_]*\})'  # fd 番号か `{name}` (bash の fd 変数)
# `<&N` / `0<&N` / `<&$fd` と、fd 0 への出力向きの書き方の複製 `0>&N` (#495 §17.27: dup2 は向きを見ない)。N は同じコマンドで
# `exec N<f` した fd。数字でなければ決まらない fd
_REDIR_IN_FD_RE = re.compile(r'(?:' + _FD_PFX + r'<&|0>&)([^-].*)')
_REDIR_IN_DUP_BARE_RE = re.compile(r'(?:' + _FD_PFX + r'<&|0>&)')  # `<& N` (空白あり。N は次の語)
_REDIR_IN_BARE_RE = re.compile(_FD_PFX + r'<>?')  # `<` / `0<` / `<>` / `0<>` だけの語 (入力ファイルは次の語)
_REDIR_IN_FILE_RE = re.compile(_FD_PFX + r'<>?(?![<&(>])(.+)', re.S)  # `<f` / `0<f` / `<>f` / `0<>f` (`<<` `<<<` `<&` `<(` は除く)
_REDIR_BARE_ANY_RE = re.compile(_FD_PFX + r'(?:<>?|>>?|>\||&>>?|[<>]&)')  # 対象が次の語になるリダイレクトだけの語
_SUBST_WORD_RE = re.compile(r'"[^"]*"|\'[^\']*\'|[^\s;|&()<>"\'`$]+')
_PWD_RE = re.compile(r'\$\{PWD\}|\$PWD(?![A-Za-z0-9_])')
_ANY_PARAM_RE = re.compile(r'\$[A-Za-z_0-9{@*#?!]')
_DEV_FD_RE = re.compile(r'/(?:dev|proc/self)/fd/([0-9]+)')
# #495 §17.27: 複合命令の開きと閉じ (閉じの語に付いたリダイレクトとパイプは中の全部の segment に効く)
_GROUP_OPEN = frozenset({'{', 'while', 'until', 'for', 'select', 'if', 'case'})
_GROUP_CLOSE = frozenset({'}', 'done', 'fi', 'esac'})
_GROUP_LEAD = frozenset({'do', 'then', 'else', 'elif', '!', 'time'})


def _redirect_inputs(ops, fdmap):
    """#493 (§17.26): 語の列 ops ((語, 解決済み) の組) の中の入力の指定 (`< f` / `N< f` / `N<f` / `<>f` / `N<>f` / `<&N` /
    `<& N` / `0>&N`) を読む 1 か所。(入力ファイルの (語, 解決済み) の列, 指定でない語の列, 決まらない fd があるか) を返す。
    `<&N` の N は `exec N<f` で覚えた fdmap (fd -> 絶対パス) から引き、無ければ「決まらない fd」(呼び出し側は書いた
    ファイルのどれかが危険なら危険に倒す)。"""
    files, rest, unknown = [], [], False
    i = 0

    def dup(src):
        nonlocal unknown
        if src == '-':
            return
        f = fdmap.get(src) if src.isdigit() else None
        if f is None:
            unknown = True
        else:
            files.append((f, True))

    while i < len(ops):
        w, ok = ops[i]
        m = _REDIR_IN_FD_RE.fullmatch(w)
        if m:
            dup(m.group(1))
            i += 1
        elif _REDIR_IN_DUP_BARE_RE.fullmatch(w):
            if i + 1 < len(ops):
                dup(ops[i + 1][0])
            i += 2
        elif _REDIR_IN_BARE_RE.fullmatch(w):
            if i + 1 < len(ops):
                files.append(ops[i + 1])
                i += 2
            else:
                i += 1
        else:
            m = _REDIR_IN_FILE_RE.fullmatch(w)
            if m:
                files.append((m.group(1), ok))
            else:
                rest.append(ops[i])
            i += 1
    return files, rest, unknown


def _procsubst_bodies(text):
    """text の中の `<( … )` の中身 (一番外側だけ)。"""
    out = []
    i = 0
    while True:
        i = text.find('<(', i)
        if i < 0:
            return out
        depth, k = 0, i + 1
        while k < len(text):
            if text[k] == '(':
                depth += 1
            elif text[k] == ')':
                depth -= 1
                if depth == 0:
                    break
            k += 1
        out.append(text[i + 2:k])
        i = k + 1


def _input_path(text, ok, cur):
    """入力のパスの絶対パス。`$PWD` は cur で解き、それでも決まらなければ None。"""
    if not ok:
        if cur:
            text = _PWD_RE.sub(lambda _m: cur, text)
        if '$' in text or '`' in text:
            return None
    return _abs(text, cur) if text else None


def _written_subst_texts(text, cur, written):
    """#487 / #493 (§17.25・§17.26): 文字列 text の中の置換 (`$( … )` / バッククォート / `<( … )`) の中で、「同じコマンドで書いた
    ファイル」(written: realpath -> その時点までの文字列) を名指しするものの、書いた側の文字列。置換の中身を読み取りだけの
    コマンドの種類 (cat / head / tail / sed -n …) で分けず、中の語のどれかが written なら、そのファイルの中身が置換の値に
    なりうるとして返す (fail-closed)。#495 (§17.27): 置換の中の `$PWD` は cur で解き、ほかの変数が残ってパスが決まらなければ
    書いたファイルの全部を返す (決まらない fd と同じ)。"""
    out = []
    for body in _subst_bodies(text) + _procsubst_bodies(text):
        if cur:
            body = _PWD_RE.sub(lambda _m: cur, body)
        if _ANY_PARAM_RE.search(body):
            out += [t for t in written.values() if t not in out]
            continue
        for w in _SUBST_WORD_RE.findall(body):
            f = w.strip('"\'')
            p = _abs(f, cur) if f else None
            if p and p in written and written[p] not in out:
                out.append(written[p])
    return out


def _stdin_structure(parsed):
    """#495 (§17.27): 「segment の stdin がどこから来るか」の構造を読む 1 か所。
    feeds[i] = segment i へ直接パイプでつながる segment (閉じた複合命令なら中の全部) の tokens の位置。
    outer[i] = i を囲む複合命令 (`{ }` `( )` while / for / if / case) の (閉じのリダイレクトを持つ segment の位置か None,
    複合命令へパイプする segment の列, 複合命令の最初の segment の位置) を内側から順に。"""
    toks = parsed.tokens
    feeds, outer = {}, {}
    frames = [{'members': [], 'feed': [], 'kind': None}]
    pipe = []

    def procsubst_end(j):
        """toks[j] の segment に続く `<( … )` (複数なら続く分も) の最後の pop の位置と、その後ろの区切り。"""
        while True:
            depth, k = 0, j + 1
            while k < len(toks):
                if toks[k][0] == 'push':
                    depth += 1
                elif toks[k][0] == 'pop':
                    depth -= 1
                    if depth <= 0:
                        break
                k += 1
            nxt = toks[k + 1] if k + 1 < len(toks) else None
            nxt2 = toks[k + 2] if k + 2 < len(toks) else None
            if nxt and nxt[0] == 'seg' and nxt[1][-1][0] == '<' and nxt2 and nxt2[0] == 'push':
                j = k + 1
                continue
            return k, parsed.pop_seps.get(k)

    def open_frame(kind):
        nonlocal pipe
        frames.append({'members': [], 'feed': pipe, 'kind': kind})
        pipe = []

    def close_frame(redir_idx, sep):
        nonlocal pipe
        fr = frames.pop()
        for m in fr['members']:
            # 閉じのリダイレクトのパスは、複合命令の最初の segment の位置 (= 複合命令の外の位置) で解く
            outer.setdefault(m, []).append((redir_idx, fr['feed'], fr['members'][0]))
        frames[-1]['members'] += fr['members']
        pipe = list(fr['members']) if sep == '|' else []

    i = 0
    while i < len(toks):
        tok = toks[i]
        if tok[0] == 'push':
            open_frame('(')
            i += 1
            continue
        if tok[0] == 'pop':
            # `case` の型の `)` (`x)` `*)`) は `(` の枠を閉じない (周りの loop / case の枠を早く閉じると、閉じのリダイレクトを失う)
            if frames[-1]['kind'] == '(':
                # `(…) < f`: pop の直後の「リダイレクトだけの segment」が閉じのリダイレクト
                nxt = toks[i + 1] if i + 1 < len(toks) else None
                if nxt and nxt[0] == 'seg' and re.match(_FD_PFX + r'(?:[<>&]|&>)', nxt[1][0][0]):
                    end, sep = i + 1, nxt[2]
                    if nxt[1][-1][0] == '<' and i + 2 < len(toks) and toks[i + 2][0] == 'push':
                        end, sep = procsubst_end(i + 1)
                    close_frame(i + 1, sep)
                    i = end + 1
                else:
                    close_frame(None, parsed.pop_seps.get(i))
                    i += 1
            else:
                i += 1
            continue
        words, sep = tok[1], tok[2]
        ps_end = None
        if words[-1][0] == '<' and i + 1 < len(toks) and toks[i + 1][0] == 'push':
            ps_end, sep = procsubst_end(i)
        k = 0
        while k < len(words) and (words[k][0] in _GROUP_LEAD or words[k][0] in _GROUP_OPEN):
            if words[k][0] in _GROUP_OPEN:
                open_frame(words[k][0])
            k += 1
        if k < len(words) and words[k][0] in _GROUP_CLOSE and len(frames) > 1:
            close_frame(i, sep)
        else:
            frames[-1]['members'].append(i)
            feeds[i] = pipe
            pipe = [i] if sep == '|' else []
            if ps_end is not None and parsed.pop_seps.get(ps_end) is None:
                pipe = [i]  # `cat <(…) -n | …`: 置換の後ろに同じ命令の続きがある
        i = i + 1 if ps_end is None else ps_end + 1
    while len(frames) > 1:
        close_frame(None, None)
    return feeds, outer


def _read_names(head, args):
    """read / mapfile / readarray の (代入先の変数名の列, -u の fd か None)。"""
    value_opts = 'adinNptu' if head == 'read' else 'dnOsuCc'
    names, fd, i = [], None, 0
    words = [w for w, _ in args]
    while i < len(words):
        w = words[i]
        if re.match(_FD_PFX + r'[<>]|&>', w):
            i += 2 if _REDIR_BARE_ANY_RE.fullmatch(w) else 1
            continue
        if w.startswith('-') and len(w) > 1:
            for n, c in enumerate(w[1:], 1):
                if c in value_opts:
                    val = w[n + 1:] or (words[i + 1] if i + 1 < len(words) else '')
                    if not w[n + 1:]:
                        i += 1
                    if c == 'u':
                        fd = val
                    elif c == 'a' and head == 'read':
                        names.append(val)
                    break
        elif _NAME_RE.fullmatch(w):
            names.append(w)
        i += 1
    return names or ['REPLY' if head == 'read' else 'MAPFILE'], fd


def _string_exec_danger(parsed, command, anchors, known, cwd, depth):
    """§17.23 B/C (ii): 文字列をシェルが実行する経路の中に、危険なものがあるか。経路に乗る文字列は _tokenize が拾った
    語・here-string の語 (parsed.herestrings)・ヒアドキュメントの本文 (parsed.heredocs) から取る (差し戻し 1 の 6)。
    #487 / #493 / #495 (§17.25〜§17.27): 同じコマンドで書いたファイル f の中身 (written) は、f を実行するすべての形で中身と
    して見る。「segment の stdin が何か」を決めるのは stdin() の 1 か所で、自分の入力の指定 (命令の前・後ろ・
    `< <(…)`)・パイプの前段 (前段の出力 = output())・囲む複合命令 (全段) のリダイレクト / パイプ・`exec` の fd 0 を
    どれかで置き換えずに全部合わせる (#495 差し戻し 1。`cat f | bash < /dev/stdin` の /dev/stdin は前段そのもの)。
    シェルの -s は最初の operand より前のオプションにあるときだけ stdin から実行とみなし、ファイル引数の判定は残す。
    消費側はシェル (stdin・/dev/stdin・/dev/fd/N・ファイル引数)・xargs のシェル・source / `.`・置換 (bash -c / eval /
    here-string / 命令の位置)・read / mapfile / 代入 / for で f の中身を持った変数 (tainted) の参照。"""
    seg_index = {id(tok[1]): i for i, tok in enumerate(parsed.tokens) if tok[0] == 'seg'}
    herestrings = set(parsed.herestrings)
    feeds, outer = _stdin_structure(parsed)

    def extras_at(i):
        """segment に付いた here-string の語とヒアドキュメントの本文。"""
        words = parsed.tokens[i][1]
        return [w for w, _ in words if w in herestrings] + parsed.heredocs.get(i, [])

    def payload_danger(text, cur):
        if _text_danger(text):
            return True
        return depth < _NESTED_MAX_DEPTH and _departure_deny(text, anchors, known, cur or '', depth + 1, True)

    def danger(texts):
        return any(_text_danger(t) for t in texts)

    written = {}  # 書いたファイル (realpath) -> それまでの segment の文字列 (本文・here-string を含む)
    fdmap = {}  # #493: `exec N<f` で開いた fd -> 絶対パス (`bash <&N` の入力)。None は決まらない fd
    tainted = {}  # #495: 書いたファイルの中身 (危険なもの) を持った変数 -> その文字列
    cur_of = {}  # segment の位置 -> その前の作業ディレクトリ
    pending_ps = {}  # #493 差し戻し 1: `< <(cat f) bash` の `<( … )` の書いた側の文字列 -> 後ろの命令の segment (位置)
    redir_set = set(parsed.redir_words)

    def texts_of(paths, unknown):
        """絶対パスの列 (None は決まらない) が指す書いたファイルの文字列。unknown なら書いたファイルの全部。"""
        if unknown or any(p is None for p in paths):
            return list(written.values())
        return [written[p] for p in paths if p in written]

    def procsubst_texts(words, cur):
        """#493: segment の最後の語が `<` だけのとき、_tokenize は `bash <(cat f)` の `<( … )` を「語 `<` + 入れ子の segment」に
        割る。その入れ子 (`<(a) <(b)` なら続く分も) の中の命令を `<( … )` の形に戻し、書いたファイルを名指しするものの書いた側
        の文字列を返す。"""
        i = seg_index.get(id(words))
        if i is None or not words or words[-1][0] != '<':
            return [], None
        toks, out, depth_, inner, j = parsed.tokens, [], 0, [], i + 1
        while j < len(toks):
            t = toks[j]
            if t[0] == 'push':
                depth_ += 1
            elif t[0] == 'pop':
                depth_ -= 1
                if depth_ <= 0:
                    out += _written_subst_texts('<(' + ' ; '.join(inner) + ')', cur, written)
                    inner = []
                    nxt = toks[j + 1] if j + 1 < len(toks) else None
                    nxt2 = toks[j + 2] if j + 2 < len(toks) else None
                    if not (nxt and nxt[0] == 'seg' and [w for w, _ in nxt[1]] == ['<'] and nxt2 and nxt2[0] == 'push'):
                        break
                    j += 1  # 次の `<` の segment を飛ばす
                    depth_ = 0
            elif t[0] == 'seg' and depth_ > 0:
                inner.append(' '.join(w for w, _ in t[1]))
            j += 1
        return out, j

    def head_words(words):
        """#493 差し戻し 1 の P2-a: 命令の前に置いたリダイレクト (`< f bash`・`0<>f bash`・`<&3 bash`) を飛ばした語の列。
        _seg_command は `<` を命令とみなすので、命令 (シェル・xargs・git …) を決めるときはこの列で見る。入力の指定は
        飛ばした語も含めて own_input が読む。"""
        out, i, lead = [], 0, True
        while i < len(words):
            w = words[i][0]
            # 代入と複合命令の語 (`X=1 < f bash`・`{ < f bash`) は飛ばし続ける。skip 語 (`exec 0<f` の exec 等) で止める:
            # その後ろのリダイレクトはその語のもの (exec の fd の付け替え) なので消さない
            if lead and (_ASSIGN_RE.match(w) or w in _GROUP_LEAD or w == '{'):
                out.append(words[i])
                i += 1
            elif lead and w in redir_set:
                i += 2 if (_REDIR_BARE_ANY_RE.fullmatch(w) or _REDIR_IN_DUP_BARE_RE.fullmatch(w)) else 1
            else:
                lead = False
                out.append(words[i])
                i += 1
        return out

    def _shell_opts_read_stdin(args):
        """#495 差し戻し 1 の 2: シェル自身のオプション (最初の operand より前) に -s があるか。最初の operand より後ろの
        -s (`bash f -s`) はスクリプトへの引数で、bash は f を実行する。入力の指定 (`0</dev/null`) は飛ばす。
        `-o` / `-O` / `+o` / `+O` は値を 1 語取る。"""
        n = 0
        while n < len(args):
            w = args[n][0]
            if w in redir_set:
                n += 2 if (_REDIR_BARE_ANY_RE.fullmatch(w) or _REDIR_IN_DUP_BARE_RE.fullmatch(w)) else 1
                continue
            if w == '--' or not re.match(r'[-+].', w):
                return False
            if re.fullmatch(r'-[abd-z]*s[abd-z]*', w):
                return True
            n += 2 if w in ('-o', '+o', '-O', '+O') else 1
        return False

    def own_input(i, at=None):
        """segment 自身の入力の指定 (命令の前・後ろのどちらに置いても・`< <(…)` も)。(指定があるか, 中身の文字列)。
        at は相対パスを解く位置の segment (複合命令の閉じは、その segment より前に読むので最初の segment の位置)。"""
        words, cur = parsed.tokens[i][1], cur_of.get(i if at is None else at)
        fl, _rest, unk = _redirect_inputs([o for o in words if o[0] not in herestrings], fdmap)
        ps = pending_ps.get(i, []) + (procsubst_texts(words, cur)[0] if words[-1][0] == '<' else [])
        return bool(fl or unk or ps), texts_of([_input_path(f, ok, cur) for f, ok in fl], unk) + ps

    def stdin(i, memo):
        """segment i の stdin が書いたファイルに由来するときの中身の文字列。
        #495 差し戻し 1: 自分の入力の指定・パイプの前段・囲む複合命令 (全段) のリダイレクトとパイプ・exec の fd 0 は、どれかで
        置き換えずに全部を合わせて見る (fail-closed)。`cat f | bash < /dev/stdin` の /dev/stdin は前段そのもので、自分の入力の
        指定で前段を捨てると f の実行を見逃す。main が DENY にしていた範囲 (前段と自分の入力を合わせて見る) も縮めない。"""
        if not written:
            return []
        if ('in', i) in memo:
            return memo[('in', i)]
        memo[('in', i)] = []
        out = list(own_input(i)[1])
        out += [t for j in feeds.get(i, []) for t in output(j, memo)]
        for redir_idx, feed, first in outer.get(i, []):
            if redir_idx is not None:
                out += own_input(redir_idx, first)[1]
            out += [t for j in feed for t in output(j, memo)]
        if '0' in fdmap:
            out += texts_of([fdmap['0']], False)
        out = list(dict.fromkeys(out))
        memo[('in', i)] = out
        return out

    def output(j, memo):
        """segment j の出力に流れうる書いたファイルの中身 (入力のリダイレクト・ファイル引数・置換・stdin の素通し)。
        コマンドの種類 (cat / head / grep …) は分けない (fail-closed)。"""
        if not written:
            return []
        if ('out', j) in memo:
            return memo[('out', j)]
        words, cur = parsed.tokens[j][1], cur_of.get(j)
        out = list(own_input(j)[1]) + stdin(j, memo)
        sc = _seg_command(head_words(words))
        args = [o for o in _operands(sc[1] if sc else []) if o[0] not in herestrings]
        _fl, rest, _unk = _redirect_inputs(args, fdmap)
        for t, ok in rest:
            fd = _dev_fd(t)
            if fd is not None:
                out += fd_texts(j, fd, memo)
            elif t:
                p = _input_path(t, ok, cur) if ok or _PWD_RE.search(t) else None
                if p in written:
                    out.append(written[p])
        for w, _ok in words:
            if '$' in w or '`' in w:
                out += derived(w, j, memo)
        out = list(dict.fromkeys(out))  # 長いパイプラインで同じ文字列が積み重ならないようにする
        memo[('out', j)] = out
        return out

    def _dev_fd(text):
        """`/dev/stdin`・`/dev/fd/N`・`/proc/self/fd/N` の fd 番号 (そうでなければ None)。"""
        n = os.path.normpath(text) if text.startswith('/') else text
        if n == '/dev/stdin':
            return '0'
        m = _DEV_FD_RE.fullmatch(n)
        return m.group(1) if m else None

    def fd_texts(i, fd, memo):
        """segment i から見た fd の中身: 自分と囲む複合命令の `N<f` → exec で開いた fd → 決まらない fd。"""
        if fd == '0':
            return stdin(i, memo)
        for k, at in [(i, i)] + [(r, first) for r, _f, first in outer.get(i, []) if r is not None]:
            words = parsed.tokens[k][1]
            for n, (w, ok) in enumerate(words):
                m = re.fullmatch(fd + r'<>?(?![<&(>])(.*)', w, re.S)
                if m:
                    f, fok = (m.group(1), ok) if m.group(1) else (words[n + 1] if n + 1 < len(words) else ('', False))
                    return texts_of([_input_path(f, fok, cur_of.get(at))], False)
        return texts_of([fdmap.get(fd)], False)

    def derived(text, i, memo):
        """文字列 text が展開されたとき、書いたファイルの中身になりうる文字列。置換 (名指し・stdin を読む形・fd を読む形) と、
        中身を持った変数の参照。"""
        out = _written_subst_texts(text, cur_of.get(i), written)
        if '$(' in text or '`' in text or '<(' in text:
            out += stdin(i, memo)  # `$(cat)` のように暗黙の stdin を読む置換
            if re.search(r'<&|/dev/fd/|/proc/self/fd/|/dev/stdin', text):
                out += texts_of([p for p in fdmap.values()], False)
        for name, t in tainted.items():
            if re.search(r'\$(?:\{[#!]?)?' + name + r'(?![A-Za-z0-9_])', text):
                out.append(t)
        return out

    def taint(names, texts):
        for t in texts:
            if _text_danger(t):
                for name in names:
                    if _NAME_RE.fullmatch(name):
                        tainted[name] = t
                return

    def feeder_segs(i):
        """segment i の stdin へパイプでつながる segment を遡った全部。"""
        out, todo = set(), list(feeds.get(i, [])) + [j for _r, f, _s in outer.get(i, []) for j in f]
        while todo:
            j = todo.pop()
            if j not in out:
                out.add(j)
                todo += list(feeds.get(j, [])) + [k for _r, f, _s in outer.get(j, []) for k in f]
        return sorted(out)

    def seg_literal(j):
        return '\n'.join([' '.join(w for w, _ in parsed.tokens[j][1])] + extras_at(j))

    so_far_words = []
    cmd_env = _command_env(parsed)  # #495 (§17.28.2): 同じコマンドの export / 代入 (git に渡る env)
    unres = _command_unresolved_names(parsed, cwd)  # #495 差し戻し 1 (§17.28.4): 同じコマンドで決まらない形で作った変数

    for words, _sep, cur in _walk_segments(parsed, cwd):
        i = seg_index[id(words)]
        cur_of[i] = cur
        memo = {}
        if written:
            # 前段を先頭から順に解いて覚える (長いパイプラインで output() の再帰が深くならない)
            for j in feeder_segs(i):
                output(j, memo)
        hw = head_words(words)
        sc = _seg_command(hw)
        ext = extras_at(i)
        if sc is None and words[-1][0] == '<':
            ps_texts, ps_end = procsubst_texts(words, cur)
            nxt = parsed.tokens[ps_end + 1] if ps_end is not None and ps_end + 1 < len(parsed.tokens) else None
            if ps_texts and nxt is not None and nxt[0] == 'seg':
                pending_ps[ps_end + 1] = ps_texts
        seg_text = ' '.join(w for w, _ in words)
        seg_full = '\n'.join([seg_text] + ext)
        so_far = ' '.join(so_far_words)
        so_far_words += [w for w, _ in words]
        # 書き込み先 (リダイレクト・tee) を覚える。#493: `<>` / `N<>` は読み書きで開く入力の指定 (中身を書かない) なので、
        # 出力の `>` と取り違えて書いた側の文字列を上書きしない (`bash <> f` で f の中身が消えて OK になった)
        for n, (w, ok) in enumerate(words):
            if w in redir_set and '>' in w and not _PLAIN_REDIRECT_RE.fullmatch(w) and not re.match(r'[0-9]*<', w):
                m = re.match(r'^[0-9&]?>>?\|?(.*)$', w)
                t = m.group(1) if m and m.group(1) else (words[n + 1][0] if n + 1 < len(words) else '')
                p = _abs(t, cur) if t else None
                if p:
                    written[p] = so_far + '\n' + seg_full
        k0 = _seg_head_index(hw)
        if k0 < len(hw) and hw[k0][0].startswith('$(cat'):
            # #481: 命令の位置の引用された cat ヒアドキュメントの置換は、本文がそのまま命令として実行される
            body = _expand_rule_substs(hw[k0][0])
            if body != hw[k0][0] and payload_danger(body, cur):
                return True
        if k0 < len(hw) and hw[k0][0][:1] in '$`' and danger(derived(hw[k0][0], i, memo)):
            return True  # #487 / #495: `$(cat f)` / `$l` が命令の位置。書いた側の文字列がそのまま命令になる
        for name, val, _ok in _assignments(words):
            if '$' in val or '`' in val:
                taint([name], derived(val, i, memo))
        ke = next((n for n, (w, _ok) in enumerate(hw)
                   if not (_ASSIGN_RE.match(w) or w in _GROUP_LEAD or w == '{')), len(hw))
        if ke < len(hw) and hw[ke][0] == 'exec':
            # (_seg_head_index は skip 語の exec を飛ばすので、exec は代入の後の最初の語で見る)
            # #493: `exec 3<f` / `exec 3< f` は fd 3 を f の入力にする (後ろの `bash <&3` が f を実行する)。
            # 差し戻し 1 の P2-b: fd を書かない `exec <f` / `exec < f` は fd 0 (後ろの stdin を指定しないシェル・xargs が f を読む)
            # 差し戻し 2 の 2: `exec 0<&3` / `exec <&3` / `exec 3<f 0<&3` (fd の複製) は fdmap[N] = fdmap[M] (N 省略は 0)。
            # #495: 出力向きの `0>&3` も同じ複製 (N 省略は 1)。M が決まらない (`<&$fd`・開いていない fd) なら fdmap[N] = None
            # (決まらない fd。読む側は fail-closed)。`N<&-` は何もしない。解決できないファイル (`exec 3<"$X"`) も決まらない fd
            xops = [o for o in hw[ke + 1:] if o[0] not in herestrings]
            n = 0
            while n < len(xops):
                w = xops[n][0]
                md = re.fullmatch(r'([0-9]*|\{[A-Za-z_][A-Za-z0-9_]*\})([<>])&(.*)', w, re.S)
                if md and (md.group(3) or n + 1 < len(xops)):
                    src = md.group(3) if md.group(3) else xops[n + 1][0]
                    dst = md.group(1) or ('0' if md.group(2) == '<' else '1')
                    if src != '-':  # `N<&-` (閉じる) は対応を消さない (DENY を足すだけ。消すと前の DENY が OK になる)
                        fdmap[dst] = fdmap.get(src) if src.isdigit() else None
                    n += 1 if md.group(3) else 2
                    continue
                m = re.fullmatch(r'([0-9]*|\{[A-Za-z_][A-Za-z0-9_]*\})<>?(?![<&(>])(.*)', w, re.S)
                if m and (m.group(2) or n + 1 < len(xops)):
                    f, fok = (m.group(2), xops[n][1]) if m.group(2) else xops[n + 1]
                    fdmap[m.group(1) or '0'] = _input_path(f, fok, cur)
                    n += 1 if m.group(2) else 2
                else:
                    n += 1
        xi = next((n for n, (w, _ok) in enumerate(words) if os.path.basename(w) == 'xargs'), None)
        if xi is not None:
            # #487 (P3) / #493: `xargs … sh -c …` — 書いたファイル f が xargs の入力 (-a / --arg-file / stdin) で、シェルを
            # 起動するなら f の中身が命令の引数になる (xargs は包みなので sc の先頭は sh)。書いた側の文字列を中身として見る
            xw = words[xi + 1:]
            af = []
            for n, (w, ok) in enumerate(xw):
                if w in ('-a', '--arg-file') and n + 1 < len(xw):
                    af.append(xw[n + 1])
                elif w.startswith('--arg-file='):
                    af.append((w.split('=', 1)[1], ok))
                elif re.fullmatch(r'-a.+', w):
                    af.append((w[2:], ok))
            if any(os.path.basename(w) in _SHELL_HEADS for w, _ok in xw):
                for f, fok in af:
                    fd = _dev_fd(f)
                    if danger(fd_texts(i, fd, memo) if fd is not None else texts_of([_input_path(f, fok, cur)], False)):
                        return True
                if danger(stdin(i, memo)):
                    return True
        if sc is None:
            continue
        head, args, _k = sc
        if head == 'tee':
            for t, ok in _operands(args):
                p = _abs(t, cur) if ok else None
                if p:
                    written[p] = so_far + '\n' + seg_full
        all_ops = [o for o in _operands(args) if o[0] not in herestrings]
        # #481 / #487 / #493: `bash < f` の < f (`N< f` / `<>f` / `<&N` も) は実行するファイルの指定 (引数ではない)
        _f, ops, _u = _redirect_inputs(all_ops, fdmap)
        if head == 'git' and depth < _NESTED_MAX_DEPTH:
            # #495 (§17.28): 値は _git_exec_values の 1 か所から (env の前置き・同じコマンドの export も)。同じコマンドの中で
            # 決まらない形で作った値は危険の側。外から来た変数を含むだけの値は評価器に通す (差し戻し 1)
            if any(_exec_value_unresolved(v, vok, unres) or _exec_value_danger(v, cur or cwd, anchors, known, depth)
                   or (not vok and _exec_value_danger(_inherited_env_text(_expand_rule_substs(v), unres[2]),
                                                      cur or cwd, anchors, known, depth))
                   for v, vok, _via_env in _git_exec_values(args, _git_env(hw, _k, cmd_env))):
                return True
        if head == 'for' and len(args) > 2 and args[1][0] == 'in':
            taint([args[0][0]], [t for w, _ in args[2:] for t in derived(w, i, memo)])
        elif head in ('read', 'mapfile', 'readarray'):
            # #495: 読み込んだ変数は書いたファイルの中身を持つ (後ろの eval / -c / 命令の位置で実行される)
            names, fd = _read_names(head, args)
            texts = fd_texts(i, fd, memo) if fd is not None else stdin(i, memo)
            texts = texts + ext + [t for x in ext for t in derived(x, i, memo)]
            texts += [seg_literal(j) for j in feeder_segs(i)
                      if (_seg_command(head_words(parsed.tokens[j][1])) or ('',))[0] in ('echo', 'printf')]
            taint(names, texts)
        elif head in _SHELL_HEADS:
            # #493: `bash <(cat f)` / `source <(cat f)` — 置換の出力がファイルとして実行される
            if any(danger(derived(w, i, memo)) for w, _ in args if '<(' in w) or danger(procsubst_texts(words, cur)[0]):
                return True
            if words[-1][0] == '<' and danger(stdin(i, memo)):
                return True  # `exec <f; bash <(cat)`
            payload = None
            raw_payload = None
            if head == 'eval':
                raw_payload = ' '.join(w for w, _ in args)
            elif head not in ('source', '.'):
                for n, (w, _ok) in enumerate(args):
                    if w.startswith('-') and not w.startswith('--') and 'c' in w and n + 1 < len(args):
                        raw_payload = args[n + 1][0]
                        break
            if raw_payload is not None:
                payload = _expand_rule_substs(raw_payload)
                # #487 / #495: 中身が `$(cat f)` / `$(cat)` / `$l` なら、書いた側の文字列が中身
                if danger(derived(raw_payload, i, memo)):
                    return True
            file_fd = _dev_fd(ops[0][0]) if ops else None
            reads_stdin = head not in ('source', '.') and _shell_opts_read_stdin(args)
            if payload is not None:
                if depth < _NESTED_MAX_DEPTH and _departure_deny(payload, anchors, known, cur or '', depth + 1, True):
                    return True
            elif file_fd not in (None, '0'):
                if danger(fd_texts(i, file_fd, memo)):
                    return True  # #495: `bash /dev/fd/3 3<f`
            elif file_fd is None and (head in ('source', '.') or ops):
                # ファイルを実行: 同じコマンドで書いたファイルなら、書いた側の文字列を見る。#495 差し戻し 1 の 2: -s があっても
                # この判定は落とさない (`bash -s f` は main も DENY。`bash f -s` の -s は f への引数で、bash は f を実行する)
                fp = _input_path(ops[0][0], ops[0][1], cur) if ops else None
                if fp and fp in written and _text_danger(written[fp]):
                    return True
            if payload is None and (file_fd == '0' or reads_stdin or (not ops and head not in ('source', '.'))):
                # 標準入力から実行 (パイプ・複合命令・exec・ヒアドキュメント・here-string。#495: /dev/stdin も)
                if danger(stdin(i, memo)):
                    return True
                chain = [seg_literal(j) for j in feeder_segs(i)]
                ext = ext + [t for r, _f, _s in outer.get(i, []) if r is not None for t in extras_at(r)]
                if _text_danger('\n'.join(chain)) or _text_danger(seg_text):
                    return True
                if any(payload_danger(t, cur) for t in ext):
                    return True
                # #487: `bash <<< "$(cat f)"` — here-string の中身が書いたファイルの置換 (`<<< "$l"` も)
                if any(danger(derived(t, i, memo)) for t in ext):
                    return True
        elif head == 'sed':
            if any(re.search(r'(?:^|[\s;{}!0-9$,])e(?:\s|;|$)', w) or re.search(r's(.).*\1.*\1[A-Za-z0-9]*e[A-Za-z0-9]*$', w)
                   for w, _ in args) and _text_danger(seg_text):
                return True
        elif head in ('awk', 'gawk', 'mawk', 'nawk'):
            if any('system(' in w or '|&' in w or re.search(r'\|\s*"|"\s*\|\s*getline', w) for w, _ in args) \
                    and _text_danger(seg_text):
                return True
        elif head in _INTERPRETER_HEADS or re.match(r'python[0-9.]*$', head):
            # インタプリタは結び付けの語だけ見る (§17.21。破壊的 git の語は文字列の値でありうる)
            if any(w in ('-c', '-e') for w, _ in args) and _GIT_WORD_IN_TEXT_RE.search(seg_text) \
                    and string_binds_git_dir(_TEXT_PUNCT_RE.sub(' ', seg_text)):
                return True
    return False


def _nested_deny(parsed, anchors, known, cwd, depth):
    """§17.23 B: 置換 ($( ) / バッククォート) の中身を、その位置の作業ディレクトリで評価器に通す。DENY か、主 checkout に
    戻りうる語と破壊的 git を含み評価器が OK を言えないなら True。"""
    for words, _sep, cur in _walk_segments(parsed, cwd):
        cs = cur or ''
        for w, _ok in words:
            if '$(' not in w and '`' not in w:
                continue
            for body in _subst_bodies(w):
                if evaluate_by_cwd(body, anchors, cs, known) == DENY_:
                    return True
                bp = _tokenize(body, known)
                # 置換の中は、行き先の決まらない cd も戻りうる語に数える (外の素の cd は評価器が UNCERTAIN にして既存の答え)
                if bp.ok and _may_run_destructive_git(body, known) \
                        and (_may_return_to_main(bp, anchors, cs) or _has_unresolved_cd(bp, cs)) \
                        and evaluate_by_cwd(body, anchors, cs, known) != OK_:
                    return True
                if depth < _NESTED_MAX_DEPTH and bp.ok and _departure_deny(body, anchors, known, cs, depth + 1, True):
                    return True
    return False


_LEADING_TOPLEVEL_CD_RE = re.compile(
    r'^([ \t]*cd[ \t]+)"?\$\(git rev-parse --show-toplevel\)(?P<suffix>(?:/[A-Za-z0-9_.\-]*)*)"?(?=[ \t]*(?:&&|;|\n|$))')


def _resolve_leading_toplevel(command, cwd, anchors, with_suffix=False):
    """差し戻し 1 の 5: 出発点が linked worktree で、先頭の cd の行き先が `$(git rev-parse --show-toplevel)` なら、行き先は
    その worktree の root (出発点から上にたどって最初の .git ファイルの場所)。その path に置き換えた形を返す
    (`cd "$(git rev-parse --show-toplevel)" && git commit -m "$(cat <<'EOF' …)"` を誤爆させない)。DENY を足す判定だけが使う。"""
    m = _LEADING_TOPLEVEL_CD_RE.match(command)
    if not m or not (cwd and os.path.isabs(cwd)):
        return command
    if m.group('suffix') and not with_suffix:
        return command  # 後ろに path が続く形は DENY を足す判定 (with_suffix) だけが使う。OK の側へは使わない
    d = os.path.realpath(cwd)
    while d != '/' and not os.path.lexists(d + '/.git'):
        d = os.path.dirname(d)
    if "'" in d or not os.path.isfile(d + '/.git') or not _starts_in_linked_worktree(d, anchors):
        return command
    return m.group(1) + "'" + d + m.group('suffix') + "'" + command[m.end():]


def _departure_deny(command, anchors, known, cwd, depth=0, force=False):
    """§17.23 B/C。出発点が linked worktree で評価器が UNCERTAIN のコマンド (force: 入れ子の文字列は評価器の答えを問わない)
    が、主 checkout へ戻る・結び付ける形か。"""
    verdict = evaluate_by_cwd(command, anchors, cwd, known)
    if force and verdict == DENY_:
        return True
    if not force and verdict != UNCERTAIN_:
        return False
    # #480: show-toplevel を worktree の root に置き換えた形 (後ろに path が続く形も) を評価器に通し、DENY なら DENY
    with_path = _resolve_leading_toplevel(command, cwd, anchors, True)
    if with_path != command and evaluate_by_cwd(with_path, anchors, cwd, known) == DENY_:
        return True
    command = _resolve_leading_toplevel(command, cwd, anchors)
    # 差し戻し 1 の 4・5 (b): 同じコマンドの代入を追った known で、評価器が主 checkout の破壊的 git を見つけるなら DENY
    lk = _local_known(command, known)
    if lk != known and evaluate_by_cwd(command, anchors, cwd, lk) == DENY_:
        return True
    parsed = _tokenize(command, lk)
    if not parsed.ok:
        return False
    if _nested_deny(parsed, anchors, lk, cwd, depth):
        return True
    if _may_run_destructive_git(command, lk, True) and (_may_return_to_main(parsed, anchors, cwd) or _unresolved_destroy(parsed)):
        return True
    return _string_exec_danger(parsed, command, anchors, lk, cwd, depth)


def _starts_in_linked_worktree(cwd, anchors):
    """出発点 (.cwd) が anchor の下の linked worktree の中か (_is_linked_worktree_under で決める。1 か所)。"""
    if not (cwd and os.path.isabs(cwd)):
        return False
    rp = os.path.realpath(cwd)
    return any(rp.startswith(a + '/') and _is_linked_worktree_under(rp, a) for a in anchors) \
        and not _in_main_checkout(rp, anchors)


def decide(command: str, repo_abs: str, target_dir: str = "", cwd: str = "") -> str:
    # §17.21.4-6 (差し戻し 1 の 1・2): 「バックスラッシュ + 改行」を取り除くかはシェルの文脈で決まる (コメントの中・
    # 引用された区切り語のヒアドキュメントの本文では取り除かない)。読み方を新しく作らず、結合した形と結合しない形の
    # 両方を同じ判定 (_decide_one = 評価器 + 文字列判定) に通し、どちらかが DENY なら DENY (fail-closed)。
    # 結合しない形の答えは継続を扱う前と同じなので、この合成で DENY → OK になる形は無い。
    first = _decide_one(command, repo_abs, target_dir, cwd)
    joined = join_line_continuations(command)
    if first == "DENY" or joined == command:
        return first
    return _decide_one(joined, repo_abs, target_dir, cwd)


def _alias_deny(command, anchors, known, cwd):
    """§17.24 (#478 #479 #489): git の alias (同じ呼び出しの `-c alias.<名前>=<値>`・同じコマンドの `git config alias.<名前> <値>`) を
    展開した後のサブコマンドで、主 checkout の git dir を結び付ける・主 checkout で破壊的がありうる git か。評価器は置換があると
    早く UNCERTAIN を返すので (`-c alias.x="$(cat <<'EOF' … EOF)" x`)、置換を含む形も語だけで見るこの経路が別に要る。
    DENY を足すだけ。alias を使っていない git (xsub == sub) は評価器の答えに任せる (ここでは見ない)。"""
    parsed = _tokenize(command, known)
    if not parsed.ok:
        return False
    cfg = _config_aliases(parsed)
    for words, _sep, cur in _walk_segments(parsed, cwd):
        sc = _seg_command(words)
        if sc is None or sc[0] != 'git' or not _is_git_word(words[sc[2]][0]):
            continue
        call = _git_effective_dir(sc[1], cur, cfg)
        if call.xsub == call.sub and not call.alias_danger:
            continue
        if _binds_main_git_dir(call, anchors) == DENY_:
            return True
        if _call_destructive(call) and any(p is not None and _in_main_checkout(p, anchors) for p in call.places):
            return True
        if call.alias_shell:
            # #491 (§17.25): git は `!` の alias を作業ツリーの最上位で実行する (cwd ではない)。中身 (値 + 残りの引数) を
            # その位置から評価する。位置が決まらなければ cwd 不明 ('') で評価する
            top = _worktree_top(call.base) if call.base else None
            ak = _git_prefix_known(known, call.base, top)  # #495 (§17.28.5): 値の中の $GIT_PREFIX は呼んだ位置の最上位からの相対
            if _nested_payload_deny(call.alias_shell, anchors, ak, top or ''):
                return True
            # 値が引数を転送する形 (`"$@"` / `$1` / 関数) は、残りの引数が git に渡る: 引数だけの git も評価する
            if re.search(r'\$[@*1-9]|\$\{[@*1-9]', call.alias_shell) and call.xrest_words:
                if _nested_payload_deny(_shell_alias_payload('git', call.xrest_words), anchors, ak, top or ''):
                    return True
    return False


def _alias_def_payloads(parsed):
    """§17.24 (#478 項目 6・差し戻し 1 の P2-1): alias の定義が実行する shell の文字列 (`!` を剥がす)。3 つの定義の形を同じ扱いにする:
    `gh alias set <名前> '!…'` / `gh alias set --shell <名前> …` の値・`git config alias.<名前> '!…'` の値・
    `git -c alias.<名前>='!…'` の値。置換で組んだ値は引用された cat ヒアドキュメントの本文に置き換える。"""
    out = []

    def add(value):
        value = _expand_rule_substs(value) if ('$(' in value or '`' in value) else value
        out.append(value.strip().lstrip('!'))

    for words, _sep, _cur in _walk_segments(parsed, ''):
        sc = _seg_command(words)
        if sc is None:
            continue
        head, args, k = sc
        if head == 'gh':
            ops = _operands(args)
            if len(ops) >= 3 and ops[0][0] == 'alias' and ops[1][0] == 'set':
                value = ops[3][0] if len(ops) >= 4 else ''
                if _expand_rule_substs(value).lstrip().startswith('!') or any(a[0] in ('--shell', '-s') for a in args):
                    add(value)
            continue
        if not _is_git_word(words[k][0]):
            continue
        call = _git_effective_dir(args, None)
        for value, _ok in call.local_aliases.values():
            if _expand_rule_substs(value).lstrip().startswith('!'):
                add(value)
        if call.sub == 'config':
            pos = [w for w, _ok in call.rest_words if not w.startswith('-')]
            for idx, w in enumerate(pos):
                if w.lower().startswith('alias.') and idx + 1 < len(pos):
                    if _expand_rule_substs(pos[idx + 1]).lstrip().startswith('!'):
                        add(pos[idx + 1])
                    break
    return out


def _shell_value_may_destroy(text, known=None):
    """§17.24 (差し戻し 1 の P2-2): alias の shell の値 (`!` を剥がした文字列) を読む 1 か所。中身に破壊的 git・結び付けの語
    (_text_danger) があるか、中の git が破壊的がありうる (§17.22 の _may_run_destructive_git = _call_destructive: 未知の
    サブコマンド・変数や置換で決まらない語・先頭の語が決まらない `$g …`・包みの中の git) なら True。同じ値の中の代入
    (`g=git; $g …`) は _local_known で追う。読めなければ True。"""
    known = known or {}
    if _text_danger(text):
        return True
    return _may_run_destructive_git(text, _local_known(text, known))


def _alias_defs_deny(command, anchors, known, cwd):
    """§17.24 (#478 項目 6・差し戻し 1 の P2-1/P2-2): alias の定義の shell の値 (gh alias set・git config alias・-c alias。
    _alias_def_payloads) を、実行経路の中身として見る。定義の時点で見るので、同じコマンドで呼ぶ形も後で別のコマンドで呼ぶ形も
    同じ答えになる。結び付けの語を含むなら DENY・出発点が主 checkout なら破壊的がありうる中身 (_shell_value_may_destroy) で
    DENY・出発点が linked worktree なら中身を cwd と作業ツリーの最上位 (git の alias の実行位置。#491 / §17.25) の両方から
    _departure_deny に通し、主 checkout へ戻る形で DENY。値は同じコマンドの代入 (`v='!…'; … "$v"`) を追って読む。"""
    known = _local_known(command, known)  # #491: 変数で渡した定義の値 (`v='!git …'; git config alias.zz "$v"`) も読む
    parsed = _tokenize(command, known)
    if not parsed.ok:
        return False
    payloads = _alias_def_payloads(parsed)
    if not payloads:
        return False
    from_main = _starts_in_main_checkout(cwd, anchors)
    from_wt = _starts_in_linked_worktree(cwd, anchors)
    for text in payloads:
        if string_binds_git_dir(text) or string_binds_git_dir(_TEXT_PUNCT_RE.sub(' ', text)):
            return True
        if from_main and _shell_value_may_destroy(text, known):  # 差し戻し 1 の P2-2
            return True
        if from_wt or not cwd:
            # #491: git の alias は作業ツリーの最上位で実行される (gh の alias は cwd)。両方の位置から評価して、どちらかが DENY なら DENY
            top = _worktree_top(cwd)
            if _nested_payload_deny(text, anchors, known, cwd):
                return True
            # #495 (§17.28.5): git は最上位で実行し、GIT_PREFIX に呼んだ位置 (最上位からの相対・末尾 /) を入れる
            # (W/scripts から呼ぶと `scripts/`)。最上位からの評価では値の中の $GIT_PREFIX をその値で解く
            if top and (top != cwd or '$' in text) and _nested_payload_deny(text, anchors, _git_prefix_known(known, cwd, top), top):
                return True
    return False


def _git_prefix_known(known, cwd, top):
    """#495 (§17.28.5): git が `!` の alias を最上位 (top) で実行するときの GIT_PREFIX (cwd の top からの相対 + `/`。
    top そのものなら空) を known に足した写し。位置が決まらなければ known のまま (値の中の $GIT_PREFIX は決まらない)。
    空の値は _expand が「決まらない」と読むので、top では `./` で解く (`./"$GIT_PREFIX"../..` は同じ行き先。`"$GIT_PREFIX"/x`
    は実際には `/x` だが `.//x` と読む = 行き先を出発点の側に倒すだけ)。"""
    if not (cwd and top and os.path.isabs(cwd)):
        return known
    rp = os.path.realpath(cwd)
    if rp == top:
        return dict(known, GIT_PREFIX='./')
    if not rp.startswith(top + '/'):
        return known
    return dict(known, GIT_PREFIX=os.path.relpath(rp, top) + '/')


def _nested_payload_deny(text, anchors, known, cwd):
    return _departure_deny(text, anchors, known, cwd or '', 1, True)


def _expanded_binds(command, known):
    """§17.24 (#478 項目 2): 同じコマンドの代入 (`X=--separate-git-dir; git init $X=R/.git n`) と `$'…'` の escape を解いた語で、
    結び付けの語を探す (_decide_by_string と同じ 2 つの検査)。評価器が決められなかったときだけ使う。"""
    parsed = _tokenize(command, _local_known(command, known))
    if not parsed.ok:
        return False
    text = '\n'.join(' '.join(w for w, _ in tok[1]) for tok in parsed.tokens if tok[0] == 'seg')
    return string_binds_git_dir_unquoted(text)  # 語を空白でつないだ形なので引用の外の説明文は包みの規則で除かれる


def _decide_one(command: str, repo_abs: str, target_dir: str = "", cwd: str = "") -> str:
    # 1) 作業ディレクトリと cd / -C を追った判定 (§17.17)。DENY は確定。OK は「破壊的な git が全部
    #    解決でき、どれも主 checkout の外」のとき確定 (文字列判定の誤爆 P3-2 を消す)。
    anchors = [os.path.realpath(repo_abs)]
    known = {"CREWVIA_REPO_ROOT": repo_abs, "CREWVIA_REPO": repo_abs}
    if target_dir:
        anchors.append(os.path.realpath(target_dir))
        known["TARGET_DIR"] = target_dir
    # §17.23 A: anchor の下の .git を消す・動かす・上書きする・作り直す形は、出発点・後ろの git を問わず DENY
    if _dotgit_clobbered(command, anchors, known, cwd):
        return "DENY"
    verdict = evaluate_by_cwd(command, anchors, cwd, known)
    if verdict == DENY_:
        return "DENY"
    # §17.24: alias の展開・gh の alias の値・同じコマンドの代入で組んだ語は、評価器が OK を言う形でも DENY を足す
    lk = _local_known(command, known)
    if _alias_deny(command, anchors, lk, cwd) or _alias_defs_deny(command, anchors, known, cwd) \
            or (lk != known and evaluate_by_cwd(command, anchors, cwd, lk) == DENY_):
        return "DENY"
    # #481: git が引数の値をシェルで実行するサブコマンド (rebase --exec 等) の値は、評価器が OK を言う形でも見る
    if _starts_in_linked_worktree(cwd, anchors) and _exec_values_deny(command, anchors, known, cwd):
        return "DENY"
    # #493 (§17.26): 出発点が主 checkout でも、git が値をシェルで実行する入口の値は alias の値と同じ見方で読む
    if _starts_in_main_checkout(cwd, anchors) and _exec_values_deny(command, anchors, known, cwd, from_main=True):
        return "DENY"
    if verdict == OK_:
        return "OK"
    # §17.23 B/C: 出発点が linked worktree で評価器が決められないとき、主 checkout へ戻る・結び付ける形は DENY
    if _starts_in_linked_worktree(cwd, anchors) and _departure_deny(command, anchors, known, cwd):
        return "DENY"
    # §17.22 (#474 差し戻し 2・ユーザー決定): 出発点 (.cwd) が主 checkout で、コマンドに破壊的な git がありうるのに
    # 評価器が OK を言い切れない (UNCERTAIN) なら DENY。文字列判定の「参照が無いので OK」で上書きしない
    # (cd の行き先が前の段で消える・包み・GIT_* の前置き・置換の中の git … は出発点のまま git が動きうる)。
    # 読み取りだけの git の置換を素直な語として読む評価器が OK を出せる形だけ、今までどおり文字列判定に任せる。
    if _starts_in_main_checkout(cwd, anchors) and _may_run_destructive_git(command, known) \
            and evaluate_by_cwd(command, anchors, cwd, known, rule_view=True) != OK_:
        return "DENY"
    # 2) 解決できない・解釈しきれないときは従来の文字列判定 (今までと同じ答え)
    if _expanded_binds(command, known):  # §17.24: 代入・`$'…'` の escape を解いた語の結び付け
        return "DENY"
    return _decide_by_string(command, repo_abs, target_dir)


def _decide_by_string(command: str, repo_abs: str, target_dir: str = "") -> str:
    if _has_command_substitution_outside_single_quotes(command):
        # クォート外 (またはダブルクォート内) のコマンド置換はクォートマスクを
        # 素通りして実際にシェルへ渡されるため、見逃しを避けて元の文字列で判定する
        check_cmd = command
    else:
        check_cmd = mask_quotes(command)

    # §17.21: 主 checkout の git dir を結び付けうる git は、参照の有無に関わらず拒否 (評価器が決められなかったときだけここに来る)。
    # §17.21.3 (#472 P2): 結び付けの語の検査だけは、引用符とバックスラッシュを「剥がした」文字列にも当てる
    # (mask_quotes は引用の中身を消すので `env git init "--separate-git-dir=x" .` の語が見えない)。
    # 他の規則 (DESTRUCTIVE_VERB_RE・参照の検査) の引用の扱いは変えない。
    if string_binds_git_dir(check_cmd) or string_binds_git_dir_unquoted(command):
        return "DENY"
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
