# rm guard — 再帰 + 強制の rm の判定

## 経緯

`.claude/settings.json` の deny `Bash(rm -rf:*)` は先頭一致しかできず、deny は他の設定で上書きできない。
「消してよい場所」の中でも `rm -rf` を一律で止めていた。これを crewvia 自身の PreToolUse フック
（`hooks/pre-tool-use.sh`）の判定に置き換え、**config で許した場所の内側だけ**通す。
公開リポジトリなので、設定をしていない利用者には今と同じ（rm -r -f は全部止まる）かそれより厳しい。

## 判定の流れ（`scripts/lib_rm_guard.py`）

1. Bash の command 以外は対象外。
2. **見つける（広く）**: command のどこかに、再帰（`-r` `-R` `--recursive`）と強制（`-f` `--force`）の両方を持つ rm
   （`--` より前のオプション）があれば判定に入る。見つける経路は 3 つで、どれか 1 つでも当たれば入る:
   - 正規表現（rm の単語から次の区切りまで。`bash -c "…"`・`xargs`・`find -exec`・`/bin/rm`・`\rm`・`"rm"` を拾う）
   - 引用符を理解した分割（`rm -r "a;b" -f` のように引用符の中の `;` で切れて `-f` を見落とす形）
   - 引用符と `\` を取り除いた形（`r""m -rf x`）
   入った後に通らなければ deny なので、**過検出は「止める側」に倒れるだけ**。
3. **通す（狭く）**: 次を全部満たすときだけ。
   - コマンド全体が `rm` で始まる 1 つだけ。`; & | $ ` ( ) < > * ? [ ] { } ~ \ !` と改行を含まない
   - パスが 1 つ以上・全部絶対パス
   - 各パス（末尾の `/` は 1 つ外す）の「親を realpath した実体 + 末尾 1 要素」が、許す場所の**真に内側**
     （場所そのもの・`.`・`..` は不可。末尾のシンボリックリンクはリンク自体を消すので内側扱い、途中のリンクは実体で判定）
4. 許す場所が空・config が読めない（`Unreadable`）・形が違うなら deny。

rm -r -f 以外の rm（`rm file`・`rm -r dir`・`rm -f x`）には何もしない（今と同じ）。

## hook での位置

`hooks/pre-tool-use.sh` で stdin の JSON を読んだ直後、**Director の承認スキップ（role 判定）より前**。
全ロールに効き、skill・Taskvia では外れない。command は stdin で渡す（argv の E2BIG を避ける）。
python の起動失敗・非 0・不正な出力は deny（fail-closed）。lib が無い fixture は deny になるので、
hooks を写すテストは `scripts/` も写す（`tests/test_hook_big_command_argv_e2big.py` の `hook_root`）。

## config の書き方

共通の `config/crewvia.yaml` の既定は空。マシン固有の値は `config/crewvia.local.yaml`（git 管理外）に書く:

```yaml
rm_guard:
  allowed_dirs:                 # 絶対パスのディレクトリ。その真に内側だけ
    - /home/<user>/disposable
  allowed_name_sequences:       # どの深さでも一致するディレクトリ名の並び
    - .superpowers/sdd          # <任意>/.superpowers/sdd/<何か> を許す
```

- `allowed_dirs` は絶対パスのみ。`/` は無視する（全部を許すことになる）。realpath で解決して比べる。
- `allowed_name_sequences` は `/` 区切り。空要素・`.`・`..` を含むものは捨てる。
- 形が違う値は**捨てる**（許す側が狭まるだけ）。hook は呼び出しのたびに読むので、変えても再起動は要らない。
- local のキーとして `rm_guard` を `lib_config.ALLOWED_KEYS` に足した。

## 既知の取りこぼし

- 変数・コマンド置換で rm を組み立てる形（`$(echo rm) -rf x`、`R=rm; $R -rf x`）は rm の単語が見えず見つからない。
  rm の単語が見つからない形は**素通し**（止まらない）。見つけた形は、通す条件（全体が `rm` で始まる）を満たせないので止まる。
  `$(which rm) -rf x` / `` `which rm` -rf x `` のように rm の直後が `)` / `` ` `` の形は見つけて止める。
- 見つける形（rm-guard 差し戻し t003）: 長オプションの一意な省略形（`--rec --for`・GNU rm は getopt_long）・
  ブレース（`{rm,-rf,/x}`）・ANSI-C 引用（`$'\x72m'` / `$'\162m'`）は、ほどいた形でも探す。
- **見つける側は「安い正規化を重ねる」方式**（t005・ユーザー決定 2026-12-18。ブレースを本当に展開する方式は、上限を足すと誤 deny・広げると素通しが交互に出て収束しなかったので廃止）。
  行継続（`\` + 改行）を消す・`$IFS` / `${IFS}` / `${IFS:0:1}` を空白に・`{X..Y}` を X に・`{ } ,` を空白にした形と消した形（`r{m,}` → `rm`）・
  glob の語（最後の要素が fnmatch で `rm` に一致する `r[m]` `r?` `r*` `/usr/bin/r?`。`*` だけ・`?` だけは対象外）を `rm` に、の各形で探す。
  **rm が見えなければ何もしない**（上限で deny に倒す経路は無い。`{a,b}` が何個あっても・長い python / JSON の heredoc でも素通し）。
  この正規化は rm を見つけるためだけで、判定後に通す条件（全体が `rm` で始まる 1 つ・記号なし・絶対パス・許す場所の内側）は変えていない。
  この機の全体フック（`~/.claude/hooks/guard-destructive.py` の `normalized()`）と同じ方式。
- 正規化は近似（security review 指摘への対応）: glob は bash の `[^x]`（否定）と `[[:alpha:]]` を広く一致させる側に寄せた。1 文字の範囲 `{q..s}` は r R f m を含むならその文字に置き換えた形と `rf` に置き換えた形でも探す。
  範囲の全展開はしない（長い範囲・数値の範囲・多段の組み合わせは見逃しうる。上限で deny に倒す方式に戻さない）。
- `git rm -rf --cached dir` は止まる（全体が `rm` で始まらない。以前の settings の deny は先頭一致で通っていた）。安全側だが日常の形。
- 既知の取りこぼし（P3）: `R=rm; $R -rf x`（変数に入れた rm）・`rm -r --interactive=never x`（`--interactive=never` は強制として数えない）は素通し。
  末尾 `/` 付きのシンボリックリンク（`D/link/`）はリンク先の中身を消すので、外した後が symlink なら止める。
- `-r` と `-f` が別の rm にまたがる形（`rm -r a; rm -f b`）は両方持つ rm が無いので対象外（今も止まらない）。
- 引用符の中の rm（`grep "rm -rf"`）は止まる（安全側。今も止まる）。
- 実行時のファイルシステムの変化（判定と実行の間の symlink の差し替え）は防げない。
- この機の全体フック（`~/.claude/hooks/guard-destructive.py`）は別系統で、同じ判定が二重に走る。

## テスト

`tests/test_rm_guard.py`: task の表（ALLOW / DENY / PASS）・config 空で ALLOW が全部 DENY・config 壊れ / 不在・
形の違う値・hook 経由（Director ロールを含む）・lib が壊れているときの fail-closed・settings の deny 行が無いこと。

## 戻し方

PR revert。`.claude/settings.json` の deny が戻り、config の `rm_guard` は無視される。
