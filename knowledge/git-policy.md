# Git Policy (vNext 01b) — 設計 (ADR)

vNext 01b の実装 PR (G1〜G4) はこの設計に従う。**コードの根拠はすべて main `48ca12e` の行番号**
(01a の記録 t025 / PR #262 が入った版)。

- 入力:
  - 原案 `~/obsidian/proposals/crewvia/crewvia-vnext-mission-01-control-plane-foundation.md`
    (§3.2 Phase 1 / §7.3 Git Policy Resolver / §8.3 GIT-01〜05 / §10.4 / §11 AC-02 / §12.3 / §14)
  - 改訂案 `~/obsidian/proposals/crewvia/20260930_crewvia-vnext-mission-01-revision.md`
    (§1 表の 3・5・6・7 行 / §2-B「worktree 作成の失敗」/ §2-F / §4-R3 の 01b 行 / §4-R4「GIT（01b）」/ §7)
  - 01a の設計と実績 `knowledge/state-store.md` (§0 の 01b 行 / §2 回復 / §5.2 / §6 構造ガード / §10.3「01b へ」)
- ユーザー決定 (改訂案 §7): **R2** — 呼び出し元ゼロの lib は通常どおり merge する。
  **呼び出し側を移す PR は merge 前にユーザーの承認を取る**。`plan.sh` は主 checkout から直接実行されるので、
  merge がそのまま cutover になる。env の停止スイッチで新旧を切り替えない (不変条件 5)。
- PR と段の対応:

  | 段 | task | 内容 |
  |---|---|---|
  | G1 | t004 | GIT-05。cutover |
  | G2 | t008 | Resolver。呼び出し元ゼロ |
  | G3 | t012 | 委譲・`.crewvia-env`・構造ガード。cutover |
  | G4 | t016 | 文書の書き換え。cutover (実績は §15) |
  | 本番確認 | t019 | |
  | 記録 | t020 | |

- 情報が取れないときに既定値へ倒す箇所の全一覧と、自前の Git の規則を本物の git と突き合わせる手順は §11。
- 順序: G1 は G2 より先に入る (t004 の blocked_by は t003 だけ)。そのため **G1 は Resolver なしで書ける形**にする (§1.7)。
  G3 は G1 と G2 の両方の後に入る。

## 0. このミッションでやらないこと

| 項目 | 扱い |
|---|---|
| `target_dir` の task の branch / base / PR base | **範囲外** (01b の時点。**§17 が改訂案**: target_dir の task にも worktree を作る。実装されるまで下の記述が今の挙動)。今の挙動を保つ。worktree を作らず `worktree_path: null` を返し (plan.sh:3496)、Worker は TARGET_DIR の checkout で作業する (worker.md:182)。文書の `--base main` は TARGET_DIR の Worker には既定値 `main` のまま届く (§5) |
| mode `direct` 以外 (`integration` 等) | **実装しない**。指定されたら黙って direct に倒さず停止する (§2) |
| Execution ID・attempt・Task Controller・呼び出し元の照合・pull の冪等化 | **01c**。G1 の後始末は「pull 自身が今作った予約か」を card の `worker` / `started_at` で確かめるだけで (§1.2)、新しい ID は作らない |
| worktree の削除・`git worktree prune` | しない。片付けは今どおり `worktree_gc.py` の手動運用 (`knowledge/worktree-gc.md`)。`crewvia_remove_worktree` (git-helpers.sh:92-114) は呼び出し元が無いまま残す |
| 主 checkout の同期 (`sync-main-checkout.sh` / drift 検出) | Resolver に寄せない (§4)。task の policy ではなく、本番 crewvia の更新手順 |
| stacked PR の base / review の diff base を PR の実 base にする | 範囲外 (§4 の kai-review 行・§10)。Policy の `pr_base` に揃えるところまでがこのミッション |

---

## 1. GIT-05 — worktree を作れないとき (G1 / t004)

### 1.1 実測: `worktree_path` が null / 空になる経路 (main 48ca12e)

pull の流れ。

1. ロックの中で card を `in_progress` にする (plan.sh:3414-3417)。
2. 同じロックの中で `.identity` と assignment を公開する (:3423-3424)。
3. ロックの外で Taskvia に同期する (:3478)。
4. `crewvia_create_worktree` を呼ぶ (:3495-3505)。
5. `.crewvia-env` を書く (:3506-3522)。
6. JSON を出す (:3529-3532)。

4 以降の失敗は、すでに 1 と 2 が確定した後に起きる。

| # | 経路 | 根拠 | 今の結果 |
|---|---|---|---|
| N1 | task に `target_dir` がある | plan.sh:3496 | `worktree_path: null`。**意図どおり** (範囲外) |
| N2 | `scripts/git-helpers.sh` が無い | plan.sh:3495-3496 `os.path.exists(git_helpers)` | null。stderr にも何も出ない |
| N3 | worktree の path がもうある | git-helpers.sh:67-70 `path already exists` → return 1 | plan.sh:3523-3527 が `WARNING: worktree creation skipped` を出して**成功扱い**。null |
| N4 | `git worktree add` が失敗する (branch が別の worktree で checkout 済み / prunable な登録が残っている / base の `main` も無い / ディスク) | git-helpers.sh:82-86 (`set -euo pipefail` :2) | N3 と同じ (WARNING・成功・null) |
| N5 | 引数が空 | git-helpers.sh:57-60 | N3 と同じ。`_slugify` (plan.sh:3482-3487) が task_id に fallback するので、今は起きない |
| N6 | `crewvia_create_worktree` が rc=0 で stdout が空 | plan.sh:3507 `wt.stdout.strip()` | `worktree_path: ""`。Worker の `jq -r '.worktree_path // empty'` (worker.md:295) は空文字を空と読むので、cd しない |
| N7 | `.crewvia-env` が書けない (耐久性だけの失敗を除く) | plan.sh:3518-3520 `die(...)` | exit 1・JSON なし。card は `in_progress` で assignment もあり、worktree もできている。**同じ task の再 pull は `already in_progress` で拒否される** (:3238-3243)。Worker は動けず、card は誰も片付けない |
| N8 | pull のプロセスが 2 と 6 の間で死ぬ | — | N7 と同じ形 (JSON なし・card は in_progress) |

Worker 側の読み方。

- Worker は `WORKTREE_PATH` が空なら cd しない (worker.md:294-301)。
- 起動した場所は `WORK_DIR="$REPO_ROOT"` (start.sh:403)、つまり**主 checkout** になる。
- hook の編集ガード (pre-tool-use.sh:245-251) は Edit/Write を止める。しかしその前提のコメント
  (pre-tool-use.sh:205-207「TARGET_DIR 未設定なら plan.sh pull は必ず worktree を作り worktree_path を返す」) は
  **N2〜N4 で破れている**。Bash 経由の書き込みは止まらない (worker.md の「既知の限界」)。

**正当な再 pull が N3 を必ず踏む**。

- worktree の path は `mission_slug` / `task_id` / title 由来の `task_slug` から決定的に決まる (git-helpers.sh:62・:65)。
- 片付ける者もいない (§0)。
- だから、一度 pull された task をもう一度 pull すると、**毎回** path が既にあって N3 になる。
  例: `update --reset` → 再割り当て、`needs-director` → Director が pending に戻す、
  S4 の回復 (R-2) の後の `pull --task`、Kai-codex の codex-review の再実行。
- `.crewvia-env` が書き直されない問題 (state-store.md §0 の 01b 行・§5.2) も、根は同じ N3。

### 1.2 決定: 失敗の出口

| 案 | 内容 | 判定 | 理由 |
|---|---|---|---|
| A. 予約を解く | 2 つ目のロックで card を `pending` に戻し (`worker` / `started_at` を消す)、assignment を撤去する | **捨てる** | N3〜N4 のほとんどは**決定的**で、もう一度やっても同じく失敗する (path が残っている・branch が別 worktree に握られている)。pending に戻すと dispatcher はすぐ同じ task を配る。skill と TARGET_DIR が合うのが同じ Worker なら、同じ Worker に配り直して**失敗し続ける無限ループ**になる。回数を数えて止めるには、card に新しい欄 (attempt) が要る。それは 01c の Execution の仕事で、ここで先取りすると二重定義になる |
| B. **`needs_director` に送る** | 2 つ目のロックで、card を `needs-director` と同じ遷移で `needs_director` にする。理由は `needs_director_reason` に書く。assignment は撤去する | **採る** | `needs_director` は pull の候補にならない (`_TASK_STATUS.accepts('pull', ...)` plan.sh:3316 は pending だけ)。dispatcher も配らないので、**ループが構造的に起きない**。dispatcher は needs_director を状態ベースで **1 回だけ** Director に通知する (`notify_state_once`、scripts/CLAUDE.md「通知・記録」)。出口は既存のもの。Director が原因 (残った dir・握っている worktree) を片付け、`plan.sh update <id> --status pending --reset` で戻す。Worker は card の `worker` が残るので「判断待ち」と読まれ、退役されない (dispatcher.sh:651 `worker_waits_on_director` / :2518) |
| C. `failed` にする | `plan.sh fail` と同じ遷移 | 捨てる | `failed` は依存先を**保留**にし (`release-dep` が要る。不変条件 3)、`--head` も要る (scripts/CLAUDE.md「plan.sh」)。作業は 1 行も始まっていないので、失敗の記録として重すぎる |
| D. 1 回だけ自動で再試行してから B | git の一時的な失敗 (`index.lock` の競合) を吸収する | 捨てる | 再試行で直る形は実測で見つかっていない。再試行の前後で「何が変わったら成功するか」を言えないものは、待ち時間だけが増える。B の 1 回の Director 対応で足りる |

B の細部。G1 はこのとおり実装する。

- **2 つ目のロック**。worktree の作成はロックの外 (原案 §14-15・plan.sh:3475-3477)。失敗が分かったら、もう一度 `with_lock` を取って次の順で動く。
  1. 先に `recover_before(cards=[(slug, tid)])` を呼ぶ (01a の規則。scripts/CLAUDE.md「回復」)。
  2. card を読み直し、**`status == in_progress` かつ `worker == <この pull の agent>` かつ `started_at == <この pull が書いた世代>`**
     のときだけ書く。この pull 自身が作った予約かどうかを確かめる compare-and-set で、01c の呼び出し元照合ではない。
  3. 合わなければ何も書かない。その間に Director が reset した・別の Worker が取った、のどちらかなので、stderr に 1 行出して exit 1 にする。
- **遷移は `cmd_needs_director` (plan.sh:3832) と同じ関数を通す**。今の `_do` の本体
  (status・`needs_director_reason`・長文の退避・`retire_assignment`) を 1 つの関数に切り出し、needs-director と pull の失敗の両方から呼ぶ。
  コピーしない (原案 §14-7)。撤去する assignment の名前は、env の `AGENT_NAME` ではなく **pull の `agent`** (`--agent` 優先。plan.sh:3129) を使う。
- **理由の文言** (`needs_director_reason`) は `worktree を作れませんでした (<分類>): <git-helpers の stderr の最後の 1 行>` にする。
  全文は今の `split_long_freeform` の規則で本文の `## Needs-Director 詳細` に入る。分類は §1.3 の表の W 番号。
- **exit code は 1**。exit 2 は「task が無い = idle」なので使わない (memory `pull-exit-2-is-idle-usage-errors-must-be-1`)。
  exit 3 (PRECONDITION_UNMET plan.sh:1961) は「1 バイトも書いていない」の約束なので使わない (B は card を書く)。
  stdout には **JSON を出さない**。Worker には「取れなかった」以外の読み方をさせない。
- `agent` が空の pull (`--agent` なし・`AGENT_NAME` なし) でも同じ。card の `worker` は空のまま比べ、撤去する枠は無い。

### 1.3 再 pull と既存の worktree の判定

置き場所は `crewvia_create_worktree` (git-helpers.sh:52)。G3 の後も、git の**観測と副作用**はここに残す。Resolver は値を決めるだけ (§3)。
plan.sh には git の知識を増やさない。

判定は `git worktree list --porcelain -z` (git 2.36 以降。手元は 2.43.0。`worktree_gc.py:246-273` が同じ形を Python で読んでいる)。
この出力を NUL 区切りで読み、**期待する path と完全一致する `worktree <path>` の段落**を探す。比べる前に、両側の path を
`realpath` (bash では `cd -P` + `pwd -P`) で正規化する。正規化できなければ「一致しない」側に倒す (W5 になる。安全側)。

| # | 観測 | 動作 | 結果 |
|---|---|---|---|
| W0 | path が無い・branch が無い | `git worktree add -b <branch> <path> <base>` (今の :85) | 作成 |
| W1 | path が無い・branch がある・どの worktree にも checkout されていない | `git worktree add <path> <branch>` (今の :83。**base は無視**して既存の branch を使う。GIT-04 の現状維持) | 作成 |
| W2 | path がある・**その path が登録済みで `branch refs/heads/<この task の branch>`**・`prunable` でない・dir である | 何もしない。path を返す | **再利用**。`.crewvia-env` は pull が毎回原子的に書き直す (§1.4) |
| W3 | path がある・登録済みだが branch が違う / detached | 失敗 | B (needs_director) |
| W4 | path がある・未登録 (残骸の dir) | 失敗。**dir を消さない** | B |
| W5 | path が無い・`git worktree add` が失敗 (branch が別の path の worktree で checkout 済み・prunable な登録・base が無い・ディスク) | 失敗 | B |
| W6 | `git fetch origin` が失敗 | 警告して**続行** (今の :72。GIT-04)。警告は stderr に出し続ける (§1.5) | W0〜W5 のどれか |
| W7 | `origin/main` が無い | local `main` に fallback して警告 (今の :74-78。GIT-04) | W0〜W5 のどれか |

- **W2 で中身を確かめない理由**。未 commit の変更・前の試行の commit が残っていても再利用する。今の W1 (既存の branch を base 無視で使う)
  と同じ方針で、「同じ task の branch = 同じ task の作業」と読む。前の試行を捨てたいなら、Director が reset の前に worktree を片付ける
  (`worktree_gc.py` の隔離か手作業)。消す判断を pull に持たせない (memory `destruction-needs-provenance-not-classification`)。
- **W3・W4 を自動で直さない理由**。どちらも「その path に誰かの作業がある」可能性を否定できない。登録の付け替え・dir の削除は破壊的な
  操作なので、出口は Director の手作業にする。
- **title を変えると path と branch が変わる**。`task_slug` が title 由来だから (plan.sh:3491)。title を変えた task を再 pull すると、
  旧 branch の commit を見ずに新しい branch を作る (W0)。今もそうで、01b では変えない (§10 の backlog)。
- stdout は今どおり path 1 行だけ。再利用したかどうかは stderr に `crewvia_create_worktree: reusing registered worktree <path> (<branch>)`
  の 1 行で出す。**呼び出し元の契約 (stdout = path) を変えない**。`scripts/test_handoff_path.sh:67` が stdout を path として読んでいる。

### 1.4 null の経路を本番で 0 にする

| # | G1 の後 |
|---|---|
| N1 | 変えない (範囲外。意図どおり) |
| N2 | **B (needs_director・exit 1・JSON なし)**。理由は `scripts/git-helpers.sh が無いので worktree を作れません`。テスト fixture の側を直す (下) |
| N3 | W2 なら再利用して path を返す。W3・W4 なら B (needs_director・exit 1・JSON なし) |
| N4 | B |
| N5 | B (起きないが、同じ出口に入れる) |
| N6 | rc=0 で stdout が空、または path が dir でないとき B に入れる。**`worktree_path` に空文字を出さない** |
| N7 | B に入れる (`die` で in_progress のまま止めない)。耐久性だけの失敗 (`_committed_durability_failure` plan.sh:2635) は今どおり警告して続行する (01a S5 の規則。memory `committed-but-not-durable-must-finish`) |
| N8 | 01c の範囲 (pull の冪等化)。G1 では JSON が出ないので、Worker は主 checkout で作業を始めない (§1.6)。card は in_progress のまま残り、出口は Director の `update --reset` (今と同じ) |

**N2 を失敗にする理由** (Codex review 1 巡目 P1 で改めた)。

- helper が無いときに成功 JSON + `worktree_path: null` を返すと、Worker は cd せず主 checkout に残る。GIT-05 が塞ぐ動作そのもの。
- 「本番では git で追跡されているから無いのは壊れたときだけ」は根拠にならない。`git ls-files --error-unmatch` は index の検査で、
  作業ツリーにファイルがあることを保証しない (誤って消した・checkout が途中で止まった・権限で読めない)。
  **壊れたときに安全側に倒れること**がこの出口の仕事。
- plan.sh は「本番か・テストか」を判定しない。helper が無ければ、どこで動いていても B。

**テスト fixture の直し方**。今の fixture は helper の「不在」を隔離の継ぎ目にしている。

- `tests/fixture_tree.sh:15` と `tests/fixture_tree.py:38` は、意図して git-helpers.sh を写さない。
- `scripts/test_kai_review.sh:160-168` は「置くとテストの外側に worktree を作る」と書いている。
  本物の helper は `git rev-parse --git-common-dir` (git-helpers.sh:12-20) で root を決めるので、fixture が本物の repo の中にあると、
  worktree は本物の repo の `.claude/worktrees` にできる。
- `copy_plan_tree` を使うテストは 37 ファイルある (`grep -rl 'copy_plan_tree\|fixture_tree' tests scripts`)。
  pull の JSON の `worktree_path` が null であることを assert しているテストは 0 件 (`grep` で確認。G1 で全 suite を流して再確認する)。

G1 はこの継ぎ目を **「不在」から「stub」へ** 置き換える。本番の出口は緩めない。

1. `tests/fixtures/git-helpers-stub.sh` を足す。`crewvia_create_worktree <mission> <task> <slug>` だけを持ち、git を呼ばない。
   自分の位置 (`BASH_SOURCE`) から fixture の root を決め、`<fixture root>/.claude/worktrees/<mission>/<task>-<slug>` を `mkdir -p` して
   その絶対パスを stdout に 1 行出す。fixture の外には書けない (root を git に聞かないので、本物の repo に届く経路が無い)。
2. `copy_plan_tree` (sh / py の両方) が、この stub を `<dest>/scripts/git-helpers.sh` として写す。本物の helper は写さない。
   stub の 1 行目に印 (`# crewvia test stub: git-helpers`) を置き、`tests/test_fixture_tree_is_the_only_copier.py` に
   「隔離コピーの git-helpers.sh は stub だけ」を足す。
3. 本物の git の動作を見るテスト (G1 の W0〜W7・`scripts/test_handoff_path.sh`) は、使い捨ての clone の中に本物の helper を自分で置く (今と同じ)。
4. helper の不在そのものを確かめるテストを 1 本足す。stub を消した fixture で pull → exit 1・stdout 空・card が needs_director・assignment なし。

env のスイッチで継ぎ目を作り直すことはしない (不変条件 5)。stub は「ファイルの中身」であって env ではない。
「`scripts/git-helpers.sh` が git で追跡されている」の CI テストは足してよいが、**安全の根拠には使わない** (上の理由)。

### 1.5 記録

| 何を | どこに | 理由 |
|---|---|---|
| 失敗の遷移 (in_progress → needs_director) | 監査ログ。今の `with_lock` が `op=pull` (SUBCOMMAND。plan.sh:1901) で 1 行出す。`from=in_progress to=needs_director` で、成功の pull (`to=in_progress`) と区別できる | 新しい op 名を作らない。理由の本文は監査ログに出さない (state-store.md §4 の規則) |
| 失敗の理由・分類 | card の `needs_director_reason` と本文の `## Needs-Director 詳細` | Director が読むのは card |
| git の stderr (警告を含む) | **成功時も** pull の stderr にそのまま流す。今は失敗時しか出していない (plan.sh:3523-3527)。fetch 失敗 (W6)・local main fallback (W7)・再利用 (W2) が黙って消えている | 古い base で branch を切ったことを後から追えない |
| Director への通知 | 新しく作らない。needs_director の状態ベースの通知 (dispatcher、1 回だけ) に乗る | 通知の経路を増やさない |

01a の backlog 1 (失敗した操作は行を出さない・`result` は常に `ok`) は、この設計では塞がない。B は「失敗した操作」ではなく、
**needs_director への成功した遷移**として記録される。拒否 (exit 1/2/3) の行は 01c に送る。

### 1.6 01a S4 の回復 (R-1〜R-4) との関係

worktree の作成はロックの外。落ちる点ごとに、次のロック取得の回復と食い違わないことを確かめる。

| 落ちる点 | 正本 (card) | projection | 次のロックで | 出口 |
|---|---|---|---|---|
| 1 つ目のロックの中 | 01a §2.2 の表のとおり | 同左 | 同左 | 同左 |
| ロックの外 (Taskvia 同期・worktree 作成・`.crewvia-env`) で死ぬ | `in_progress`・worker=A・G | 枠と `.identity` あり (整合) | 何もしない (食い違いが無い) | N8。Director の `update --reset`。半端な worktree が残っていれば、次の pull で W2 (登録済みで branch 一致) か W4/W5 になる |
| 2 つ目のロックで card を needs_director にした後、assignment 撤去の前 | `needs_director` | 枠が残る | **R-2** が消す (`needs_director` は R-2 の対象。state-store.md §2.3) | 今の `needs-director` が途中で落ちたときと同じ |
| 2 つ目のロックの CAS が外れた | 他者が書いた状態 | 他者の状態 | 回復は他者の状態を正本として扱う | この pull は何も書かない |

- B は**正本 (card) を先に書き、projection (assignment) を後で消す**。done の D3 → D4 (scripts/CLAUDE.md「回復」) と同じ向き。
  逆順にすると「in_progress なのに枠が無い」が生まれ、R-1 が枠を作り直してしまう。
- 2 つ目のロックの冒頭で `recover_before` を呼ぶのは、ロックを取る全コマンドと同じ規則に揃えるため。回復は拒否を足さない (01a §2.5)。

### 1.7 G1 の変更範囲 (Resolver より前に入る)

- `scripts/git-helpers.sh`: §1.3 の W2〜W5 の判定と、stderr の再利用行。branch / path / base の式は**今のまま** (G3 で Resolver に移す)。
- `scripts/plan.sh` `cmd_pull`:
  - §1.2 の 2 つ目のロック。
  - `cmd_needs_director` と共有する遷移関数。
  - N2・N6・N7 を B に入れる。
  - 成功時に git-helpers の stderr を流す。
- `tests/fixtures/git-helpers-stub.sh` と `copy_plan_tree` (sh / py) の変更、fixture の構造テスト (§1.4)。
  **plan.sh の変更と同じ PR に入れる**。別の PR にすると、間の commit で 37 ファイルのテストが needs_director に倒れる。
- `hooks/pre-tool-use.sh:205-207` のコメントを事実に合わせる (「pull は worktree を返すか、失敗で exit 1 して JSON を出さない」)。
- `agents/worker.md`:
  - pull が exit 1 のときの手当て。cwd で作業を始めない。`plan` の stderr を Director に見せる。待つ。
  - JSON の `worktree_path` が null になるのは `target_dir` の task だけ、と書く。
  - 01a の backlog 5 (exit 3 の対処) も同じ段落で 1 行足す。
- 構造ガードは足さない (G3 の範囲)。テストは §9。

---

## 2. Policy の schema (GIT-01 / GIT-02)

### 2.1 形

mission.yaml のトップレベルに `git:` を置く。1 段の mapping で、`lib_task_cards.parse_yaml` (lib_task_cards.py:161) が読める形にする。

```yaml
git:
  mode: direct
  base_branch: main
  pr_base: main
  task_branch_pattern: "task/{mission_slug}/{task_id}-{task_slug}"
  worktree_root: .claude/worktrees
```

| 欄 | 既定 (欄が無いとき) | 受け付ける値 | 拒否 |
|---|---|---|---|
| `mode` | `direct` | `direct` だけ | それ以外は `unsupported_mode` で停止。`integration` も同じ (原案 GIT-02) |
| `base_branch` | `main` | branch 名 (§2.3) | 空・不正な文字 |
| `pr_base` | `main` | branch 名 (§2.3) | 同上 |
| `task_branch_pattern` | `task/{mission_slug}/{task_id}-{task_slug}` | 置換子は `{mission_slug}` `{task_id}` `{task_slug}` だけ。**`{mission_slug}` と `{task_id}` を必ず含む**。置換後が §2.3 を満たす | 未知の置換子 (`{agent}` 等)・必須の置換子が無い |
| `worktree_root` | `.claude/worktrees` | **既定値だけ** (下の理由) | それ以外は `unsupported_value` |

- **`git:` が無い mission (今ある全部) は、上の既定値になる** (GIT-01)。既定値から作る branch と path は、git-helpers.sh:62・:65 と
  バイト単位で同じでなければならない (G2 の単体テストで固定)。
- **`task_branch_pattern` に `{mission_slug}` と `{task_id}` を必須にする理由**:
  - task ごとに branch が 1 本、を pattern の側で保証する。
  - `{agent}` (Agent 単位の branch。原案 §14-10) も、試行ごとの branch (§14-11) も書けない。
  - task_id はファイル名から来るので一意 (不変条件 2)。
- **`worktree_root` を既定値に固定する理由**。`.claude/worktrees` は Resolver の外の 3 か所が**自分で**知っている。
  - `hooks/pre-tool-use.sh:245` (編集ガードの除外)
  - `hooks/lib_main_repo_git_guard.py:185` (主 repo の git ガードの除外)
  - `scripts/worktree_gc.py:324・:682・:754` (片付けの根)

  別の値を許すと、hook が自分の worktree への編集を拒否し、gc が worktree を見落とす。3 か所を Resolver 経由にする
  (hook は tool 呼び出しのたびに mission を読むことになる) のは 01b の範囲を超える。だから欄は schema に置いて
  **既定値以外を拒否**する。広げるのは 3 か所を寄せる PR と同時にする。「未実装は黙って fallback せず停止」と同じ扱い。
- `base_branch` と `pr_base` に別の値を書けるのは G3 以降。G3 の cutover を確認するまで、Director は mission.yaml に `git:` を
  書かない (§7)。G3 より前の plan.sh は `git:` を未知のキーとして黙って読み飛ばす (parse_yaml は未知のキーを拒否しない) ので、
  書いても効かない。

### 2.2 検証の規則 (fail closed)

| 入力 | 動作 | 理由 |
|---|---|---|
| `git:` キーが無い | 既定値 | 既存互換 |
| `git:` キーがあって値が mapping でない (`git: null`・`git:` だけ・スカラー・リスト) | **拒否** (`malformed`) | parse_yaml は `git:` の下の行が 4 字下げだと**黙って読み飛ばし**、値を `None` にする (lib_task_cards.py:178-182 の「Deeply nested / orphaned indented line — skip silently」・:211-213)。`None` を「欄なし」に倒すと、`mode: integration` が黙って direct になる。`deliverable_required` で踏んだ「キーはあるが値が空」と同じ族 (lint_plan.py:480-484) |
| `git:` の下の字下げ行の数と、読めた欄の数が合わない | **拒否** (`malformed`) | 上と同じ読み飛ばしが、欄の一部だけに起きる形 (`  mode: direct` の次に 4 字下げの `pr_base`) を拾う。Resolver は mission.yaml の生の文字列も受け取って数える |
| 未知の欄 (`pr-base`・`baseBranch` 等) | **拒否** (`unknown_key`) | 綴り間違いを黙って既定値にしない |
| 値が文字列でない (`_scalar` が int / bool / None にした) | 拒否 (`type`) | `pr_base: 123` を `"123"` に読み替えない |
| 空文字・前後の空白 | 拒否 | 空の branch 名 (原案 GIT-02) |
| 制御文字 (`\x00-\x1f`・`\x7f`) | 拒否 | 原案 GIT-02 |
| 絶対パス・`..` の成分・`~` で始まる (worktree_root) | 拒否 | 原案 GIT-02。そもそも既定値以外を拒否するが、規則は先に書いておく (広げるときに要る) |
| mission.yaml が読めない (`Unreadable`) | **拒否**。既定値に倒さない | 不変条件 1 (読めない ≠ 無い)。ENOENT (mission が無い) は今の `load_mission` (plan.sh:725-733) と同じく呼び出し元のエラー |

拒否はすべて `GitPolicyError(code, field, detail)` (§3) で、pull はこれを §1.2 の B に入れる。
欄の値は理由の文言に入れてよいが、mission.yaml の他の欄は出さない。

### 2.3 branch 名の規則

git の `check-ref-format` を**写さない**。より狭い許可集合を決めて、その中だけを通す。
狭い集合が git の規則の部分集合であることは、**書いた規則を本物の `git check-ref-format --branch` に通して確かめる** (下の手順)。
「部分集合のはず」と推論で済ませない (1 巡目の規則は `release.`・`-release`・`task/demo/t001-work.` を通していたが、git はすべて拒否する)。

規則 (すべて満たすものだけを通す):

- 成分は `/` で区切る。先頭・末尾の `/` と、連続した `/` を含まない。全体で 200 文字以内。
- 各成分は `[A-Za-z0-9][A-Za-z0-9._-]*`。**英数字で始まる** (`.`・`-`・`_` で始めない。全体の先頭の `-` もこれで落ちる)。
- 各成分は `.` で終わらず、`.lock` で終わらない (全体の末尾の `.` もこれで落ちる)。
- `..` を含まない。
- 全体が `HEAD` でない。最初の成分が `refs` でも `origin` (`REMOTE`) でもない (git は通すが、`refs/heads/x`・`origin/main` を
  branch 名に書くと base の解決 (`origin/<base_branch>`) と読み違える。狭める側なので部分集合は崩れない)。
- 置換に入る値も同じ規則で検査し、置換後の全体も検査する。今の値はすべて許可集合に入る。
  - `{task_slug}` は `_slugify` で `[a-z0-9-]`、40 文字以内、末尾の `-` を落とす (plan.sh:3482-3487)。空なら task_id。
  - `{task_id}` は `tNNN`。
  - `{mission_slug}` は日付 + kebab。

境界例 (`git check-ref-format --branch` の結果は git 2.43.0 で実測):

| 名前 | git | この規則 | 落とす規則 |
|---|---|---|---|
| `release.` | 拒否 | 拒否 | 成分が `.` で終わる |
| `-release` | 拒否 | 拒否 | 英数字で始まらない |
| `task/demo/t001-work.` | 拒否 | 拒否 | 成分が `.` で終わる |
| `a/b.lock`・`a.lock/b` | 拒否 | 拒否 | `.lock` で終わる成分 |
| `a/.b` | 拒否 | 拒否 | 英数字で始まらない |
| `a..b`・`a//b`・`/a`・`a/` | 拒否 | 拒否 | `..`・`/` の規則 |
| `a@{b` | 拒否 | 拒否 | `@` は文字集合に無い |
| `HEAD` | 拒否 | 拒否 | `HEAD` |
| `a/-b`・`_a`・`a/_b` | 通す | 拒否 | 英数字で始まらない (狭める側) |
| `@`・`a@b` | 通す | 拒否 | 文字集合 (狭める側) |
| `origin/main`・`refs/heads/x` | 通す | 拒否 | 最初の成分 (狭める側) |
| `a./b` | 通す | 拒否 | 成分が `.` で終わる (狭める側) |
| `main`・`develop`・`release/2026.10`・`task/20261001-x/t001-y` | 通す | 通す | |

**部分集合の確かめ方 (G2 / t008 の受入条件)**:

1. 上の表の全行と、規則の各条項の境界を突く合成例 (各条項につき「1 文字足す・引く」形) を単体テストのパラメタに置く。
2. 加えて、文字集合 `[A-Za-z0-9._/@{}~^:?*\[\\ -]` と制御文字から長さ 1〜6 の文字列を固定 seed で数千件生成する。
3. 規則が**通した**ものは、すべて `git check-ref-format --branch` も rc=0 であることを assert する
   (Resolver は subprocess を呼ばないが、テストは git を呼んでよい)。1 件でも外れたら赤。
4. 既定の pattern で今の active / archive の全 task の branch を作り、全部が規則を通り、git も通すことを assert する (既存の名前を拒否しない側の確認)。
5. 赤の実証: 規則から「英数字で始まる」を外すと 3 が赤になることを PR 説明に載せる。

### 2.4 読み口と lint

- **読むのは Resolver だけ**。`load_git_policy(slug)` は mission.yaml を `lib_task_cards.read_regular_text_or_unreadable` で読み、
  `parse_yaml` で解く (不変条件 1。plan.sh の `load_mission` と同じ読み手)。
- plan.sh / git-helpers.sh / lint は欄を自分で読まない (原案 §14-7 の二重実装の禁止)。
- **lint (`lint_plan.py lint_mission` :793)** は 2 つのことをする。
  1. Resolver の `policy_from_text()` を呼び、`GitPolicyError` を FAIL にする。lint が `hooks/lib_skill_perms.check_permission()` を
     そのまま呼んでいるのと同じ作法 (lint_plan.py の「判定を書き写さない」の段)。
  2. lint はもう 1 つ、本物の YAML パーサの読み口 (`_load_yaml_document` lint_plan.py:369) を持っている。これで `git:` の subtree も
     読み、**Resolver の読みと食い違えば FAIL** にする。parse_yaml の黙った読み飛ばしを、2 つの読み手の突き合わせで拾う
     (§2.2 の行数検査と二重の網)。
- `save_mission` (plan.sh:736) は `git:` を今の `dump_yaml` で書き戻す。mapping は `_dump_kv` の dict の枝、`{` を含む値は
  `_NEEDS_QUOTE` で引用符付きになる (lib_state_store.py:534-537・:547)。**G2 の単体テストに「`git:` 付きの mission.yaml を
  `write_mission` で書き戻してもバイトが変わらない」を入れる** (原案 §14-17 の unknown field の削除の禁止)。

---

## 3. Resolver の API (GIT-03 / G2 / t008)

モジュール: `scripts/lib_git_policy.py`。

- **判断だけ**を持ち、git も gh も呼ばない (subprocess なし)。
- 観測 (`git show-ref` / `git worktree list`) と副作用 (fetch / worktree add) は呼び出し元が持つ。
- 例外は 1 つ、CLI の層が観測を 1 つだけする (下)。

```python
DEFAULT_MODE = "direct"
DEFAULT_BASE_BRANCH = "main"
DEFAULT_PR_BASE = "main"
DEFAULT_TASK_BRANCH_PATTERN = "task/{mission_slug}/{task_id}-{task_slug}"
DEFAULT_WORKTREE_ROOT = ".claude/worktrees"
REMOTE = "origin"            # remote 名は policy にしない (§4: CI・skill-permissions・sync が origin 前提)

@dataclass(frozen=True)
class GitPolicy:
    mode: str
    base_branch: str
    pr_base: str
    task_branch_pattern: str
    worktree_root: str
    source: str              # "default" | "mission"

class GitPolicyError(Exception):  # .code ∈ {malformed, unknown_key, type, invalid_value,
    ...                           #           unsupported_mode, unsupported_value, unreadable}

def policy_from_text(text: str, source: str) -> GitPolicy           # 純関数。lint と load の共通の芯
def load_git_policy(slug: str, *, queue_dir: str) -> GitPolicy      # read_regular_text_or_unreadable → policy_from_text
def task_branch(policy, *, mission_slug, task_id, task_slug) -> str
def task_worktree_path(policy, *, repo_root, mission_slug, task_id, task_slug) -> str   # 絶対パス。repo_root の外に出ないことを検査
def task_base(policy, *, remote_tracking_exists: bool) -> TaskBase  # TaskBase(ref="origin/main", fallback=False) / ("main", True)
def pr_base(policy) -> str
```

- 原案の `get_task_base(policy, repository_state)` は、`repository_state` を `remote_tracking_exists` の 1 つの bool にした。
  今の判断が使っている観測は `refs/remotes/origin/<base_branch>` があるかどうかだけ (git-helpers.sh:75)。
  受け取る観測を必要な分だけにすると、テストで観測を偽装しやすい。
- **CLI** (`python3 scripts/lib_git_policy.py <verb> ...`。bash の呼び出し元向け。出力は 1 行の JSON):

  | verb | 引数 | 出力 |
  |---|---|---|
  | `resolve-task` | `--queue <dir> --mission <slug> --task <tid> --task-slug <s> --repo-root <dir>` | `{"branch", "worktree_path", "base_remote": "origin/main", "base_local": "main", "pr_base"}` |
  | `pr-base` | `--queue <dir> --mission <slug>` | `{"pr_base"}` |

  - 拒否は exit 2 で、stderr に `code` と `detail` を出す。
  - `remote_tracking_exists` の観測は CLI でもしない。両方の候補 (`base_remote` / `base_local`) を返し、選ぶのは呼び出し元の
    `git show-ref` (今の :75 の位置)。選ぶ規則 (remote があれば remote) は `task_base()` の docstring と単体テストで固定する。
    bash 側の 1 行の `if` が規則のコピーになるので、構造ガード (§6) はこの 1 か所だけを理由付きで許可する。
- **fetch の失敗 (GIT-04)**: task の base は**今どおり警告して続行**する (W6)。改訂案 §4-R4 の「どちらに倒すか 1 つ決める」への答え:
  - task branch の base が少し古いことの害は小さい。PR は GitHub 上で base と突き合わされ、CI もそこで走る。
    止めると、ネットワークが落ちている間は 1 つも pull できない。
  - `sync-main-checkout.sh` の fetch 失敗が致命 (:100-102) なのは、別の判断として正しい。あのスクリプトの仕事は
    「主 checkout を最新にした」と言うことで、fetch できないのに成功を返すと嘘になる。
  - だから 2 つを 1 つの規則に揃えない。sync は Resolver の対象外 (§4)。
- **bash からの呼び方 (G3)**: `crewvia_create_worktree` は 3 引数の署名を保つ (`test_handoff_path.sh:67` と plan.sh:3499 が呼ぶ)。
  関数の中で `resolve-task` を 1 回呼び、branch / path / base の候補を受け取る。:62・:65・:74-78 のリテラルを消す。
  §1.3 の判定はそのまま bash に残る。
- plan.sh は Python なので CLI を通さず `import lib_git_policy` する (lib は普通に import する。scripts/CLAUDE.md「書き込みの入口」の注意)。
- **`plan.sh pr-base` (G3)**: エージェントが PR base を取る唯一の入口 (§5)。読むだけで、queue を書かない (ロックも取らない)。
  task の決め方で 2 つの形がある。どちらも、task が決まった後の規則 (下の「共通」) は同じ。
  - **自分の task (引数なし)**: 自分の PR を作る Worker と、自分の task の diff を取る QA Worker 向け。
    - `AGENT_NAME` の assignment (`<mission>:<task>`。plan.sh:3082 と同じ読み口) から task を決める。
    - task の card が `status == in_progress` かつ `worker == AGENT_NAME` であることを確かめる。
      assignment と card が食い違ったとき、黙って別の task の base を返さないため。
  - **名指し (`--mission <slug> --task <tid>`。2 つとも必須)**: 他人の task の PR を扱う Director と review の Worker 向け
    (§4.2 の stacked PR の 2 行)。Codex review 2 巡目 P2-1 で足した。
    - `AGENT_NAME`・assignment・`status`・`worker` を見ない (所有者の検査をしない)。Director には assignment が無く、
      review の Worker の assignment は review の task を指すので、引数なしの形は使えない。
    - 片方だけ渡したら exit 1 (引数なしの形に黙って倒さない)。
    - card は `lib_task_cards` の入口で読む (不変条件 1)。読めない・無い (archive 済みを含む) なら exit 1。
    - 所有者を見なくてよい理由: 読み取り専用で、出力は branch 名 1 行だけ。どの task かは呼び出し元が名指しするので、
      引数なしの形が防いでいる「assignment と card の食い違い」は起きない。名指しの元 (PR 本文の `task:` 行) は §4.2 に書く。
  - **共通** (task が決まった後):
    - card に `target_dir` があれば `lib_git_policy.DEFAULT_PR_BASE` (`main`) を返す。mission の `git:` は見ない (範囲外。今の挙動を保つ。
      この既定値を使う場所は plan.sh のこの分岐 1 か所だけで、リテラルの `"main"` は書かない。§0・§6)。
    - それ以外は `pr_base(load_git_policy(slug))`。policy の検証 (§2.2) は 2 つの形で同じ。
    - stdout は branch 名 1 行だけ。**決められなければ exit 1・stdout 空** (`AGENT_NAME` が空・assignment が無い / 読めない /
      形が違う・card が合わない・名指しの引数が片方だけ・card が読めない・`GitPolicyError`)。理由は stderr。exit 2 は idle の意味なので使わない。
  - **`--diff-ref`** (どちらの形にも付けられる。QA の diff 用。Codex review 2 巡目 P2-2 で足した): branch 名の代わりに diff の base の ref を 1 行出す。
    - card に `target_dir` がある → `DEFAULT_PR_BASE` そのもの (`main`。**local の ref**)。今の QA の文言 `git diff main...HEAD` と同じ ref で、
      fetch も ref の検査もしない (§0 の「今の挙動を保つ」)。TARGET_DIR の checkout には `origin/main` が無いことがあり、
      target_dir の task では pull が fetch しない (plan.sh:3496 で helper を飛ばす) ので、`origin/` を返すと今通る diff が落ちる。
    - それ以外 → `f"{REMOTE}/{pr_base}"` (`origin/main` など)。ref を取ってくるのは呼び出し側の文書の手順 (§4.2) で、plan.sh は git を呼ばない。
    - 2 つを分けるのは card の `target_dir` で、env (`TARGET_DIR`) ではない (§5 と同じ置き場所)。
- **G2 は呼び出し元ゼロ**で merge する (R2)。G2 の時点で `grep -rn lib_git_policy scripts hooks` に出るのは lib 自身とテストだけ。

---

## 4. Git の判断の全一覧 (main 48ca12e。G3 / G4 の作業表)

列の意味:
- **寄せる** — 判断を Resolver の出力に置き換える (段を書く)。
- **寄せない** — 理由つきで今のまま。構造ガードでは allowlist に載る。

### 4.1 コード

| 場所 | 決めていること | 扱い | 理由 / 段 |
|---|---|---|---|
| `scripts/git-helpers.sh:62` | task branch 名 | **寄せる (G3)** | Resolver の `task_branch` |
| `scripts/git-helpers.sh:65` | worktree path | **寄せる (G3)** | `task_worktree_path` |
| `scripts/git-helpers.sh:67-70` | path がある時の扱い | G1 で W2〜W4 に置き換える | 観測なので bash に残る (§1.3) |
| `scripts/git-helpers.sh:72` | fetch の失敗を許す | 寄せない (動作として残す) | GIT-04。fetch は副作用で Resolver の外 (§3) |
| `scripts/git-helpers.sh:74-78` | base = `origin/main`、無ければ `main` | **寄せる (G3)** | 候補は `resolve-task`、選ぶ 1 行だけ残す (§3) |
| `scripts/git-helpers.sh:82-86` | 既存の branch は base 無視で再利用 | 寄せない (動作として残す) | GIT-04 の現状維持。判断ではなく観測に従う分岐 |
| `scripts/git-helpers.sh:106` | remove の path (同じ式) | **寄せる (G3)** | 呼び出し元ゼロだが、式のコピーなので Resolver から取る |
| `scripts/git-helpers.sh:117-135` `crewvia_create_pr` (`--base main` :131) | PR base | **寄せる (G3)** | 呼び出し元ゼロ。消さずに `pr-base` を使う。消す案は API を変えるので範囲外 |
| `scripts/plan.sh:3482-3491` `_slugify` | branch / path の成分 | 寄せない | task_slug は task の属性で policy ではない。pattern の `{task_slug}` に入る値として Resolver が検査する (§2.3) |
| `scripts/plan.sh:3495-3527` | worktree を作るか (`target_dir` / git-helpers の有無)・失敗の扱い | G1 で §1.2 / §1.4 | `target_dir` で分ける部分は範囲外の境界なので残す |
| `scripts/plan.sh:3511-3515` `.crewvia-env` | Worker に渡す値 | **変えない**。PR base は env で渡さない (§5) | |
| (新規) `scripts/plan.sh pr-base` | Worker 向けの PR base | **G3 で足す** (§3・§5) | |
| `scripts/sync-main-checkout.sh:99-154` | 主 checkout を `origin/main` に ff | **寄せない** | 本番 crewvia を更新する手順で、task の policy ではない。crewvia の本番 branch は mission ごとに変わらない |
| `scripts/lib_daemon_watch.py:393` `fetch_origin(branch="main")`・`:410` `commits_behind(ref="origin/main")`・`:426` `changed_files_vs` | 主 checkout の drift | **寄せない** | 同上 (dispatcher.sh:3048-3130 `check_main_checkout_drift` が使う) |
| `scripts/kai-review.sh:307-313` diff base (`fetch origin main` → `...HEAD`) | review の diff の base | **寄せる (G3)**: `lib_git_policy.py pr-base --mission "$MISSION_SLUG"` の値を fetch する。**取れなければ `main` に倒さず**、今の fetch 失敗 (:309-311) と同じ `fail_needs_director` で止める | kai-review は mission を知っている (:82・:130-140 で pull の前に解決して保持)。PR の実 base (`gh pr view --json baseRefName`) を使う案は、stacked PR のレビューの意味を変えるので範囲外 (§10) |
| `scripts/kai-review.sh:290-293` review 用 worktree (`mktemp -d`・detached) | 一時 worktree の path | 寄せない | task の worktree ではない。使い捨てで、PR head を detached で見るだけ |
| `scripts/worktree_gc.py:324・:682・:754` `.claude/worktrees` | 片付けの根 | **G3 で `lib_git_policy.DEFAULT_WORKTREE_ROOT` を import** | 値を 1 か所に置く。worktree_root は既定値に固定なので、定数の共有で足りる (§2.1) |
| `scripts/worktree_gc.py:163` `.quarantine` | 隔離先 | 寄せない | gc 自身の規則 |
| `hooks/pre-tool-use.sh:245`・`hooks/lib_main_repo_git_guard.py:185` `.claude/worktrees` | 編集ガード・git ガードの除外 | **寄せない (G3 は理由つきで allowlist)** | hook は tool 呼び出しのたびに走る。worktree_root を既定値に固定している (§2.1) 間は値が一致する。広げるときに寄せる |
| `config/skill-permissions.yaml:49-50` `git push origin main*` / `master*` の deny | 保護 branch | **寄せない** | 安全側の deny で、policy が何であっても main への push は止める。`base_branch` を別の値にした mission の保護は範囲外 (§10) |
| `.github/workflows/ci.yml:5・:7` `branches: [main]` | CI の対象 | 寄せない | リポジトリの設定。mission ごとに変えない |
| `scripts/start.sh:403-409` `WORK_DIR` | Worker の起動場所 | 寄せない | 起動時点では task が無い。cwd の切り替えは pull の JSON (G1) |
| `scripts/start.sh:948` kickoff 文言 | worktree への cd の指示 | G1 で文言を確認 (exit 1 の手当て) | |
| `scripts/dispatcher.sh` | branch / worktree を作らない | 対象外 | |
| `scripts/lint_plan.py:524-528` `_PUSH_TOOL_SIG` (`git push origin task-branch`) | push の権限を試す signature | 寄せない | 権限の検査で、branch を決めていない |

### 4.2 エージェント向けの文書 (G4 / t016)

| 場所 | 書いてあること | 扱い |
|---|---|---|
| `agents/worker.md:584`・`:922` | `gh pr create ... --base main` | **書き換える** → `PR_BASE="$(plan pr-base)" \|\| exit 1` の後に `--base "$PR_BASE"` (§5) |
| `agents/worker.md:937-945` | review の Worker の stacked PR の判定「base が main / master 以外」・`gh pr edit {子PR} --base main` の提案 | **書き換える** → 名指しの形 `plan pr-base --mission <M> --task <T>` (§3)。`<M>/<T>` は対象 PR の本文の `task: <mission>/<tid>` 行 (worker.md:582・:920 が書く) から取る。判定は `gh pr view --json baseRefName` とその値の比較、提案文の `--base` もその値 |
| `agents/worker.md:148-152`・`:865-879` | worktree path と branch の形 | **文言を変える**: 「既定では」と添え、決めるのは pull で、JSON の `worktree_path` と `git branch --show-current` を見る、と書く。形の説明は残す |
| `agents/worker.md:294-301` | `worktree_path` が空なら cd しない | G1 で「空になるのは target_dir の task だけ」を書く |
| `agents/director.md:884-900` | branch / worktree の命名 | 同上 (既定値として書き、mission.yaml の `git:` で変わると足す。§2 の G3 以降の注意も) |
| `agents/director.md:921-935` | stacked PR の `gh pr edit --base main` | **書き換える** → 名指しの形 `PR_BASE="$(plan pr-base --mission <M> --task <T>)" \|\| exit 1` の後に `gh pr edit {子PR} --base "$PR_BASE"`。`<M>/<T>` は**子 PR** の本文の `task:` 行 |
| `agents/director.md:962-1002` | 主 checkout の同期 | 寄せない (§4.1 sync と同じ) |
| `agents/director.md:1156-1163` | `git log origin/task/...` | 寄せない (調査の例) |
| `agents/worker-codex.md:122-125` | 「origin/main との diff」 | **書き換える** → 「mission の PR base (`lib_git_policy.py pr-base`) との diff」(kai-review.sh の G3 の変更に合わせる) |
| `skills/crewvia-qa/SKILL.md:17`・`:148` | `git diff main...HEAD` | **書き換える** → 下の「QA の diff の手順」。crewvia の task は `origin/<pr_base>` を fetch して確かめてから diff、TARGET_DIR の task は今と同じ `main...HEAD` |
| `skills/crewvia-plan-review/SKILL.md:127-129` | PR head の checkout / push | 寄せない (head は PR の属性) |
| `agents/verifier.md:64` | push の禁止 | 対象外 |
| `knowledge/*.md` の `origin/main` | 戻し方 (`git merge --ff-only origin/main`)・経緯・実測 | **書き換えない**。主 checkout の同期 (寄せない側) か、記録。構造ガードの対象外 (§6) |

**QA の diff の手順** (`skills/crewvia-qa/SKILL.md:17`・`:148` の置き換え。Codex review 2 巡目 P2-2):

```bash
DIFF_REF="$(plan pr-base --diff-ref)" || { echo "diff の base を決められない。Director に報告して待つ" >&2; exit 1; }
case "$DIFF_REF" in
  origin/*)   # crewvia 本体の task。pull の fetch は base_branch しか取らないので、PR base をここで取る
    # 明示の src:dst で取る。素の `git fetch origin <branch>` は refspec が絞られた clone (--single-branch 等) では
    # FETCH_HEAD しか更新せず、古い origin/<branch> を読んでしまう
    git fetch origin "+refs/heads/${DIFF_REF#origin/}:refs/remotes/${DIFF_REF}" \
      && git rev-parse --verify --quiet "${DIFF_REF}^{commit}" >/dev/null \
      || { echo "${DIFF_REF} を取れない。Director に報告して待つ" >&2; exit 1; } ;;
esac          # それ以外 (TARGET_DIR の task は local の main) は今と同じく何もしない
git diff "${DIFF_REF}...HEAD" --name-only
```

**fetch は明示の src:dst で** (Codex review PR #267 2 巡目 P2-1): 素の `git fetch origin <branch>` は、設定された fetch refspec がその branch を写すときだけ
`refs/remotes/origin/<branch>` を更新する。`--single-branch` の clone (TARGET_DIR のリポジトリでありうる) では FETCH_HEAD しか更新されず、続く rev-parse が
(a) 取れた branch を「無い」と拒否するか、(b) **古い tracking ref を受け入れて違う diff をレビューする**。手順は
`git fetch origin "+refs/heads/<b>:refs/remotes/origin/<b>"` で取る。crewvia 本体の task の 3 つの居場所 (worktree・主 checkout・TARGET_DIR) のうち、
worktree と主 checkout は ref を共有する。TARGET_DIR の task は `main` で fetch しない (local の ref だけを見る)。テストは
`test_diff_base_fetch_reaches_the_remote_tip_in_a_clone_whose_fetch_refspec_is_narrowed` (QA・verifier × ref が無い・古い × 2 cwd)。

- `origin/*` で分けるのは plan.sh の出力で、env ではない (§3 `--diff-ref`・§5)。TARGET_DIR の task の値は `main` で、
  今の文言とバイトまで同じ diff になる (fetch しない・ref を検査しない)。
- crewvia の task で fetch をここでする理由: pull の fetch (git-helpers.sh:72) は `base_branch` だけを取る。`pr_base` が
  `base_branch` と違う mission では `refs/remotes/origin/<pr_base>` が無いか古い。fetch の失敗は止める
  (kai-review.sh:309-311 と同じ向き。QA の diff の範囲が間違うと、見るべきファイルを見落とす。task の base の GIT-04 とは別の判断。§3)。
- local の `main` を使わない理由は 1 巡目と同じ (主 checkout と ref を共有していて古くなる。kai-review.sh:296-306)。

**実行者と前提** (Codex review 2 巡目の族の掃除。「書き換える」行と、新しい手順を呼ぶ行の全部):

前提の値の出どころ:
- `plan` コマンドは start.sh:388・:868 が PATH に入れる (Director・Worker の両方。TARGET_DIR の Worker も crewvia の `scripts/bin`)。
- `AGENT_NAME` は start.sh:292・:786 で起動 env に入る。
- assignment と card は pull が書く。

| 行 | 誰が | どこで (cwd) | 新しい手順の前提 (env・ref・所有者) | 満たされるか | 満たされないとき |
|---|---|---|---|---|---|
| worker.md:584・:922 PR 作成 | 実装の Worker (crewvia の task) | crewvia の worktree。cwd が主 checkout に戻った shell も | `AGENT_NAME`・自分の assignment・card が in_progress で worker が自分。ref は使わない (`--base` は名前を GitHub に渡すだけ) | 満たす。pull の直後から done まで assignment と card は自分のもの。cwd を読まないので主 checkout でも同じ値 (§5 の ③) | exit 1 → PR を作らず `plan needs-director` (§5) |
| 同上 | 実装の Worker (TARGET_DIR の task) | TARGET_DIR の checkout | 同上。ref は使わない | 満たす。card の `target_dir` で `main` が返る = 今の `--base main` と同じ | 同上。TARGET_DIR の Worker が今は通る PR 作成で止まるのは assignment が無い / 合わないときだけで、そのときの `main` は黙った推測 (§5) |
| worker.md:937-945 stacked PR の判定 | review の Worker (Seo。crewvia / TARGET_DIR) | 自分の review task の worktree か TARGET_DIR | 名指しの形: 対象 PR の本文の `task:` 行・その card が読めること。所有者は見ない。ref は使わない (`baseRefName` との文字列比較) | 満たす。Worker の PR 作成の手順 (worker.md:582・:920) が `task:` 行を必ず書く。mission は merge 前なので archive されていない | `task:` 行が無い (人が作った PR など)・card が読めない → exit 1。**main と比べて stacked かどうかを決めない**。「PR base を決められない」を Director に報告し、merge の提案を保留する |
| director.md:921-935 stacked PR の base 付け替え | Director | 主 checkout | 名指しの形: **子 PR** の本文の `task:` 行・card。`AGENT_NAME`・assignment は無くてよい。ref は使わない | 満たす。stacked の付け替えは親の merge の前で、子の mission は active | exit 1 → `gh pr edit` を実行せず、親の merge も保留する (付け替えずに親を merge すると子が自動 close される)。base は手で決めない。ユーザーに判断を仰ぐ |
| worker-codex.md:122-125 (kai-review.sh の G3) | Kai-codex (kai-review.sh) | 主 checkout (`WORK_DIR` = `CREWVIA_REPO_ROOT`。kai-review.sh:269) | `lib_git_policy.py pr-base --mission "$MISSION_SLUG"` (CLI。plan pr-base ではないので所有者を見ない)。mission は pull 前に解決済み (:82・:130-140)。ref は都度 fetch (:309) | crewvia の PR は満たす。TARGET_DIR の PR は今も kai-review の対象外 (crewvia の repo で PR を fetch する作り。変えない) | §4.1 の kai-review 行: `fail_needs_director` |
| crewvia-qa SKILL.md:17・:148 QA の diff | QA の Worker (crewvia の task) | crewvia の worktree | `AGENT_NAME`・自分の QA task の assignment と card (引数なしの形)。ref は `origin/<pr_base>` を手順の中で fetch して確かめる | 満たす。crewvia の repo には `origin` がある。`HEAD` 側は cwd に依る (cwd が主 checkout に戻ると主 checkout の HEAD になる) のは今と同じで、範囲外 (worker.md の「毎回 cd」の規則で扱う) | plan が exit 1・fetch / 検査の失敗 → diff を取らずに止まり Director に報告。`main` に倒さない |
| 同上 | QA の Worker (TARGET_DIR の task) | TARGET_DIR の checkout | `AGENT_NAME`・自分の assignment と card。ref は local の `main` (今と同じ)。`origin` も fetch も要らない | 満たす。返る値は `main` で、手順は fetch も検査もしない | plan が exit 1 のときだけ止まる (今は通る。assignment が無い / 合わないときで、そのときは何の task を QA しているか確かめられていない)。`main` が無い checkout で diff が失敗するのは今と同じ |
| 文言だけの行 (worker.md:148-152・:865-879・:294-301・director.md:884-900) | 読む人全員 | — | コマンドが無いので前提も無い | — | — |
| 寄せない・対象外の行 | — | — | 今の手順のまま | — | — |

QA の Worker が**自分の task 以外の PR**の diff を取る手順は、今の SKILL.md に無い (QA の task はその mission の PR を見る)。
足すときは名指しの形に `--diff-ref` を付ける。

---

## 5. PR base をエージェントに渡す方法 (G3 / G4)

1 巡目の案 (`.crewvia-env` に `CREWVIA_PR_BASE` を書き、文書は `${CREWVIA_PR_BASE:-main}`) は捨てた (Codex review 1 巡目 P2)。
env が無い理由は 3 つある: ① TARGET_DIR の Worker ② G3 前の `.crewvia-env` ③ cwd が主 checkout に戻った shell。
`:-main` は 3 つを区別できない。③ は cutover 後も起きる (Bash の cwd は主 checkout に戻る。memory
`bash-cwd-resets-to-main-checkout-in-worktree-tasks`) ので、`pr_base: develop` の mission で PR 作成と QA の diff が黙って `main` を使う。
「cutover 前は custom の policy が無い」は ② の言い訳にしかならず、③ には効かない。

| 決定 | 内容 |
|---|---|
| 渡し方 | **env では渡さない**。PR base が要るコードブロックは、その都度 `plan pr-base` (§3) で Resolver から取る。`.crewvia-env` には足さない。`CREWVIA_BASE_BRANCH` も出さない (Worker が base を使う場面は無い。branch は pull が作る) |
| 区別の置き場所 | ① と「crewvia 本体の task で情報が欠けた」の区別は、**env の有無ではなく card の `target_dir`** で plan.sh がする。① は `main` (今の挙動。既定値は plan.sh の 1 か所だけ)。crewvia 本体の task は Resolver の値で、取れなければ exit 1 |
| cwd に依らない理由 | `plan pr-base` は `AGENT_NAME` (start.sh:292・:786 で Worker の起動 env に入る。Bash の呼び出しごとに消えない) と assignment から task を決める。cwd も `.crewvia-env` も読まない。③ でも正しい値が出る |
| 他人の task の PR | Director と review の Worker は**名指しの形** `plan pr-base --mission <M> --task <T>` (§3) を使う。`<M>/<T>` は PR 本文の `task:` 行から取る。所有者は見ない。env も cwd も読まないのは同じ。誰がどの形を使うかは §4.2 の「実行者と前提」の表 |
| QA の diff | `plan pr-base --diff-ref` (§3) の ref を使う。crewvia の task は `origin/<pr_base>` を手順の中で fetch して確かめ、TARGET_DIR の task は今と同じ local の `main` (§4.2「QA の diff の手順」) |
| 文書の書き方 | `PR_BASE="$(plan pr-base)" \|\| { echo "PR base を決められない。Director に報告して待つ" >&2; exit 1; }` → `gh pr create ... --base "$PR_BASE"`。**既定値 (`:-main`) を文書に書かない** |
| 止まるとき | exit 1 は「PR を作らずに止まる」。Worker は `plan needs-director <id> "<stderr>"` で Director に渡す (worker.md の pull exit 1 の手当てと同じ段落)。止まるのは「assignment が無い / 合わない」と「mission.yaml の `git:` が壊れている」のときで、どちらも黙って `main` にすると PR の行き先を間違える |
| 書き換える範囲 | §4.2 の「書き換える」行だけ。knowledge/ は対象外 |
| G4 の QA (t022) | 書き換えた全コードブロックを実際に評価する。`gh` は stub にして、`--base` に渡った値を記録する。PR 作成の shell は 4 つ: (1) worktree の cwd・custom `pr_base: develop` の隔離 mission → `develop` (2) **同じ task で cwd を主 checkout に移した shell** → `develop` (1 巡目の案ではここが `main` になる。赤の実証にする) (3) TARGET_DIR の Worker → `main` (4) assignment を消した shell → exit 1 で `gh` が呼ばれない。**Director が実行する場合** (Codex review 2 巡目 P2-1): (5) `AGENT_NAME` も assignment も無い shell (cwd は主 checkout) で director.md の stacked PR の手順を評価し、子 PR 本文の `task:` 行の task (`pr_base: develop`) → `gh pr edit --base develop`。同じ shell で引数なしの形は exit 1 (名指しが要ることの対照) (6) review の Worker の shell (自分の review task の assignment あり) で worker.md の stacked PR の判定が、自分の task ではなく対象 PR の task の値 (`develop`) と比べる (7) `task:` 行の無い PR・片方だけの引数・archive 済みの task → exit 1 で `gh pr edit` が呼ばれない。**QA の diff** (P2-2): (8) crewvia の task・`pr_base: develop`・`origin/develop` がまだ無い clone → 手順が fetch して `origin/develop...HEAD` (9) TARGET_DIR の task・**`origin` の remote が無く local `main` だけある** checkout → `main...HEAD` が今と同じ出力で通る (赤の実証: `--diff-ref` を常に `origin/` にした欠陥版で落ちる) (10) crewvia の task で fetch が失敗する (remote を壊した clone) → diff を取らず exit 1 |

---

## 6. 構造ガード (改訂案 §4-R6。G3 / t012)

「Resolver の外に branch / base / worktree root の判断が増えたら CI が赤」。

- 置き場所: `tests/test_git_decisions_go_through_policy.py`。
- 形は 01a の `tests/test_queue_writes_go_through_the_store.py` と同じ (state-store.md §6)。

| 項目 | 決定 |
|---|---|
| 向き | **allowlist**。表は `(ファイル, 関数) → (件数, 理由)`。鍵に断片の文字列を使わない (memory `write-guard-allowlist-key-is-function-and-count`) |
| 対象 (コード) | glob で決める: `scripts/*.py`・`scripts/*.sh`・`scripts/bin/*`・`hooks/*.sh`・`hooks/*.py`・トップの `crewvia`・`crewvia-stop`。除外は理由つきで列挙する (テスト・`lib_git_policy.py` 自身) |
| 対象 (文書) | `agents/*.md`・`skills/*/SKILL.md` の **fenced code block の中だけ**。`knowledge/` と本文の地の文は対象外。地の文まで見ると、ガードを説明する文がガードに掛かる (memory `red-proof-for-a-text-pattern-guard-trips-itself`)。knowledge/ は主 checkout の同期の手順と記録が大半を占める (§4.2) |
| Python で拾う形 | AST の文字列定数 (`ast.Constant` と `JoinedStr` の各片) で、`origin/main`・`refs/remotes/origin/main`・`refs/heads/main`・`.claude/worktrees` (と `'.claude', 'worktrees'` の連続した 2 定数)・`task/` で始まり `{` を含むもの、を含むもの。**関数の既定値** (`ref: str = "origin/main"` lib_daemon_watch.py:410 の形) と、**`"main"` に完全一致する定数** (`branch="main"` :393 の形) も拾う。docstring (関数・モジュールの先頭の `Expr`) は除く |
| bash で拾う形 | 01a の字句分割器 `tests/queue_write_scan.py` (t035 で、コメント中の `<<X` で残りを読み飛ばす盲点を直した版) で、コメントと heredoc の本文を分ける。コードの行で `origin/main`・`--base[ =]+main\b`・`\bmain\.\.\.`・`refs/(heads\|remotes/origin)/main`・`\.claude/worktrees`・`task/\$` を拾う。heredoc の本文が Python (`<<'PYEOF'`) なら、Python の規則で全ブロックを見る |
| 実際の呼び出し形で陽性対照 | 本物のコードから切り出した形を合成ソースに入れ、各形を拾うことをパラメタライズで固定する (memory `structural-guard-must-match-real-call-shape`): `local base="origin/main"` (git-helpers.sh:74)・複数行の `gh pr create \` の末尾の `  --base main` (git-helpers.sh:131)・`"main:${BASE_FETCH_LOCAL_REF}"` (kai-review.sh:309 — `main:` の形)・`def fetch_origin(repo_root, *, remote: str = "origin", branch: str = "main",` (lib_daemon_watch.py:393)・`os.path.join(self.repo, '.claude', 'worktrees')` (worktree_gc.py:324)・`"${_GUARD_REPO_REAL}"/.claude/worktrees/*)` (pre-tool-use.sh:245 — case パターン)・文書の `git diff main...HEAD --name-only`。さらに `# <<EOF` を含むコメントの**後**にあるリテラルも拾うこと (t035 の盲点の再発防止) |
| 初期の allowlist | §4.1 の「寄せない」行: sync-main-checkout.sh・lib_daemon_watch.py・dispatcher.sh `check_main_checkout_drift`・hooks の 2 か所・kai-review.sh の mktemp の行・git-helpers.sh の base を選ぶ 1 行 (§3)。§4.2 の「寄せない」行の code block |
| 件数と空虚な PASS | (1) 走査したファイル数・code block 数・拾った件数を出し、**下限を assert する**。下限は G3 が実測した値に置く。(2) allowlist の死んだ行を落とすテスト。(3) worktree で走らせても対象が 0 件にならない |
| 件数の可視化 | 01a backlog 2 (成功したテストの print が CI ログに出ない) をここで一緒に直す。`tests/conftest.py` の `pytest_terminal_summary` に、2 つのガード (書き込み・Git) の件数を出す。成功しても CI ログに残る |
| 赤の実証 | G3 の PR 説明に 2 つの実行結果を載せる (memory `regression-test-must-prove-red`): `git-helpers.sh` に `--base main` を 1 行戻すと赤、`worker.md` の code block に `--base main` を戻すと赤 |

---

## 7. cutover と rollback (R2)

| PR | 本番で変わること | merge 前 | merge 後に Director が本番で確かめること | 戻し方 |
|---|---|---|---|---|
| G1 (t004) | worktree を作れない pull が exit 1 + needs_director になる (今は成功・主 checkout)。登録済みで branch が一致する path は再利用する。再 pull で `.crewvia-env` が書き直される。成功時も git の警告が stderr に出る | **ユーザー承認** (t007) | **実際の Worker の pull で worktree と `.crewvia-env` ができる** (通常の割り当て 1 件。JSON の `worktree_path` が非 null・dir がある・`.crewvia-env` を source でき 3 変数が出る・`git -C <wt> branch --show-current` が task branch)。再利用の経路を 1 件観察する (`update --reset` で戻した task の再 pull。observation 用 mission は `init --inactive`。memory `disposable-mission-init-exposes-to-dispatcher-immediately`)。監査ログに `op=pull to=needs_director` が**出ていない** (出ていれば 1 件ずつ理由を読む) | PR revert → `scripts/sync-main-checkout.sh`。G1 は新しい status も欄も書かない (`needs_director` と `needs_director_reason` は既存のもの)。戻しても旧コードがそのまま読める。needs_director になった card は Director が今の出口で戻す |
| G2 (t008) | **なし** (呼び出し元ゼロ) | 通常 merge | `grep -rn lib_git_policy scripts hooks` が lib 自身とテストだけ | revert |
| G3 (t012) | branch / path / base の式が Resolver から来る (既定値では同じバイト)。`plan.sh pr-base` が増える。kai-review の diff base が `pr-base` 経由 (既定値では `main`)。lint が `git:` を検査する。CI に構造ガード | **ユーザー承認** (t015) | 実際の Worker の pull で、作られた branch 名と path が G3 前の式の値と同じ (同じ mission の G3 前の worktree と並べる)。その Worker の assignment で `plan pr-base` が `main` を返し、cwd を主 checkout に移しても同じ。Director の shell で名指しの形 (`--mission <M> --task <T>`) が `main` を返す。次の codex-review が通常どおり diff を取る (kai-review のログの `Computing diff`)。active mission 全部の `plan.sh lint` が rc=0 (`git:` を書いた mission は 0 件のはず) | revert → sync-main-checkout。**G4 が入っていれば先に G4 を revert する** (G4 の文書は `plan pr-base` を呼ぶので、G3 だけ戻すと PR を作るたびに exit 1 で止まる。止まる側に倒れるので PR の行き先は間違えない)。**`git:` を書いた mission があるなら revert の前に消す** (旧 plan.sh は黙って無視するので、custom の base が効かなくなる。§2.1) |
| G4 (t016) | エージェント向け文書の `--base` と diff base が `plan pr-base` の値になる (既定値では同じ `main` / `origin/main`)。取れなければ PR を作らず止まる | **ユーザー承認** (t018) | 次に PR を作った Worker の PR の base が `main` (`gh pr view --json baseRefName`)。QA Worker の diff が `origin/main...HEAD` で取れている (TARGET_DIR の QA があれば `main...HEAD`)。stacked PR があれば Director の付け替えが名指しの形で通る | revert。文書なので restart は不要。**動いている Worker のセッションには、起動時に読み込んだ版が残る** (次の起動から入れ替わる) |

共通:
- **merge 後に主 checkout を ff するまで、本番は旧コードのまま** (memory `main-checkout-lags-after-pr-merge`)。Director の確認は、
  `git -C <主 checkout> log -1` が merge commit であることから始める。
- G1 と G3 が触るのは plan.sh / git-helpers.sh / kai-review.sh / worktree_gc.py / lint_plan.py で、どれもデーモンではない。
  plan.sh は呼び出しごとに新しいプロセスになる。kai-review は spawn ごとに読む。
  dispatcher が import するもの (lib_daemon_watch 等) は触らない (§4.1 で寄せない)。**デーモンの restart は要らない**。
  ただし G3 で dispatcher.sh / watchdog.py が lib_git_policy を import するように変えるなら、`DAEMON_RESTART_FILES` に足して
  sync-main-checkout の restart 判定に乗せる (01a backlog 10 と同じ注意)。
- **custom の `git:` を本番の mission に書くのは、G3 の本番確認 (t019) の後**。それまでは既定値の互換だけを観察する。
- env の停止スイッチは付けない (不変条件 5)。戻すときは常に revert。

---

## 8. 禁止事項・不変条件・01a の規則との整合 (確認表)

| 原案 §14 / 不変条件 / 01a | この設計 |
|---|---|
| §14-1 主 checkout での実装 | 全 PR は worktree で作る。本番確認 (t019) は通常運用の観察と読み取りだけ |
| §14-2 稼働中の queue へのテスト書き込み | G1 のテストは `CREWVIA_QUEUE` を付け替えた隔離 queue と、使い捨ての git repo (clone) の上で行う。本番の `.claude/worktrees` に作らない (§9) |
| §14-3・4 hot reload / 自動 cutover | merge + ユーザー承認 + sync-main-checkout (§7)。デーモンの restart は無し |
| §14-6 Dispatcher に遷移の authority | dispatcher は書かないまま。needs_director は pull が書く |
| §14-7 同じ規則の二重実装 | branch / path / base の式は lib_git_policy の 1 か所。lint も Resolver を呼ぶ。needs_director の遷移は cmd_needs_director と共有する。コピーは構造ガードで落とす (§6) |
| §14-10・11 Agent 単位 / 試行ごとの branch | pattern に `{mission_slug}` と `{task_id}` を必須にし、`{agent}` を置換子に持たない (§2.1) |
| §14-12 Git 状態から Task 状態を推測して確定 | しない。W2 の再利用は「同じ task の branch」を見るだけで、card は書かない。B の needs_director は**pull が自分で起こした失敗**の記録で、git の状態から完了・失敗を推測していない |
| §14-13 worktree の失敗で主 checkout に fallback | G1 で塞ぐ (§1.4)。残る null は N1 (target_dir。原案 GIT-05 の例外) だけ。helper が無い (N2) も B に入れる |
| §14-15 lock 内の network / subprocess | worktree 作成・fetch はロックの外のまま。2 つ目のロックは card の読み直しと書き込みだけ |
| §14-16 silent 修復 / silent fallback | 未知の mode・未知の欄・読めない mission.yaml・既定値以外の worktree_root を拒否する (§2.2)。fetch の失敗と local main への fallback は GIT-04 で**残す**動作だが、成功時も stderr に出す (§1.5) |
| §14-17 unknown field の削除 | `git:` は `dump_yaml` で往復してバイトが変わらないことをテストで固定する (§2.4) |
| §14-20 実 remote への push / PR | テストは `origin` を一時 bare repo に向ける。`gh` は stub |
| 不変条件 1 (読み取りは lib_task_cards) | Resolver は `read_regular_text_or_unreadable` + `parse_yaml`。`Unreadable` は拒否 |
| 不変条件 2 (識別子はファイル名) | `{task_id}` には card のファイル名から来る id を入れる (pull の `meta['id']` は `normalize_card` がファイル名と照合済み) |
| 不変条件 3 (依存は lib_dep_rules) | 触らない。B は `failed` を書かないので、依存の保留も起きない |
| 不変条件 4 (デーモンの再起動) | restart 不要 (§7)。必要になれば sync-main-checkout 経由 |
| 不変条件 5 (env の停止スイッチなし) | 付けない。テストの隔離は env ではなく、fixture が写す stub の helper (§1.4) |
| 不変条件 6・7 | 触らない |
| 01a: plan.sh は `with_lock` の中だけで queue を書く | B の書き込みは 2 つ目の `with_lock` の中 |
| 01a: ロック取得の直後に `recover_before` | B の 2 つ目のロックも呼ぶ (§1.2) |
| 01a: 正本を先に書き、projection を後で消す | B は card → assignment の順 (§1.6) |
| 01a: 「済んだが耐久性だけ失敗」は続行 | `.crewvia-env` の耐久性だけの失敗は警告して続行。それ以外は B (§1.4 N7) |
| 01a: 監査ログに本文・理由を出さない | 理由は card にだけ書く (§1.5) |

---

## 9. テスト観点 (QA task への申し送り)

- **G1 (t005)**:
  - 使い捨ての git repo (bare の `origin` + clone) と隔離 queue で、§1.3 の W0〜W7 を 1 行ずつ作る。
    - W2 で `worktree_path` が同じ path になり、`.crewvia-env` が書き直される (mtime と中身)。
    - W3・W4・W5 で exit 1・stdout が空・card が needs_director・assignment なし。
    - W6・W7 で成功し、stderr に警告がある。
  - N6 (stub の git-helpers が rc=0 で stdout を空にする) と N7 (`.crewvia-env` の親を書けなくする) が B になる。
  - **無限ループにならない**: W4 の状態のまま dispatcher を 1 サイクル回し、同じ task が送られない
    (memory `qa-real-dispatcher-cycle-harness-and-flake` の harness)。
  - 2 つ目のロックの CAS: worktree 作成の間に `update --reset` を差し込んで、pull が何も書かない。
  - §1.6 の「needs_director を書いた後・枠の撤去の前」で落とし、次のロックで R-2 が枠を消す。
  - 欠陥版 (B を元の WARNING に戻す) で、主 checkout に残る形が赤になる。
  - `copy_plan_tree` を使う既存の 37 ファイルが stub の helper で緑のまま。fixture の root の外に dir が 1 つもできていない (本物の repo の `git worktree list` が前後で同じ)。
  - stub を消した fixture の pull が B (N2)。
- **G2 (t009)**:
  - 原案 §10.4 の各行を単体テストにする。
  - 既定値の branch / path が git-helpers.sh の式と同じ (G2 の時点の main の式と照合)。
  - §2.2 の拒否の各行 (4 字下げ・未知の欄・型・空・制御文字・`..`・絶対パス・`integration`・`Unreadable`)。
  - §2.3 の境界表の全行と、`git check-ref-format --branch` との部分集合の確かめ (§2.3 の手順 1〜5)。
  - `dump_yaml` で往復してもバイトが変わらない。
  - 呼び出し元がゼロ。
- **G3 (t013)**:
  - 既存の mission (`git:` なし) で、G3 の前と後の branch と path がバイト単位で一致する。
  - custom の `base_branch` / `pr_base` を書いた隔離 mission で、task branch の base と `plan pr-base` の値に反映される。
  - `plan pr-base` の拒否: `AGENT_NAME` 空・assignment なし・形が違う・card の worker が別人・card が in_progress でない・`git:` が壊れている → exit 1・stdout 空。`target_dir` の task は mission の `pr_base` に関わらず `main`。
  - 名指しの形 (`--mission --task`): `AGENT_NAME` 空・assignment なし・card が done / pending / 別の worker でも値を返す。片方だけの引数・card が無い / 読めない・`git:` が壊れている → exit 1。policy の拒否は引数なしの形と同じ集合 (同じ関数を通る)。
  - `--diff-ref`: `target_dir` の task → `main`、それ以外 → `origin/<pr_base>`。2 つの形の両方で。
  - kai-review: `pr-base` が拒否される mission で `fail_needs_director` になり、`main` の diff を取らない。
  - 構造ガードの陽性対照・件数の下限・赤の実証・死んだ allowlist 行。
  - lint が parse_yaml と本物の YAML パーサの食い違いを FAIL にする。
- **G4 (t022)**: §5 の (1)〜(10) の shell (PR 作成 4・Director と review の名指し 3・QA の diff 3)。書き換えていない決め打ちが文書に残っていない (構造ガードの文書側が緑で、件数が 0 でない)。

---

## 10. 範囲外・backlog (01b の完了を止めない)

1. **title を変えると task branch が変わる** (§1.3)。task_slug を pull ごとに title から作り直さず、card に固定する案がある。
   card の欄を足すので、01c の Execution の議論と一緒に扱う。
2. **pull の冪等化** (N8: pull が途中で死ぬと、同じ Worker は同じ task を取り直せない)。01c。
3. **stacked PR の review の diff base**。kai-review は G3 で `pr_base` を使う。しかし stacked PR の実 base は親の branch なので、
   diff に親の変更が混ざる (今と同じ)。PR の `baseRefName` を使うかどうかは、review の意味を決める話なので別に扱う。
4. **`base_branch` を `main` 以外にした mission の保護** (`config/skill-permissions.yaml` の deny は main / master だけ)。
   custom の base を本番で使い始める前に決める。
5. **worktree_root を既定値以外に広げる**: hooks の 2 か所と worktree_gc を Resolver 経由にしてから。
6. **fetch のタイムアウト**: git-helpers.sh:72 の `git fetch origin` に上限が無い。認証のプロンプトで止まると pull が戻らない
   (ロックの外なので他は止まらない)。`GIT_TERMINAL_PROMPT=0` と上限を付けるかを、実測してから決める。
7. **TARGET_DIR の task の branch / base**: 原案どおり後続。

---

## 11. 情報が取れないときの既定値の一覧 (族の掃除。Codex review 1 巡目)

1 巡目の P1 (helper が無い → 成功 + null) と P2 (env が無い → `main`) は同じ族で、
「情報が取れないときに既定値 (`main` / null / 成功) に倒す」。設計全体からこの形を全部拾い、次のどちらかに分ける。

- **(a) 保つ** — 今の挙動を保つ既定値として正しい。理由を書く。
- **(b) 止める** — 停止・exit 1・needs_director にする。

拾い方: 本文の「fallback」「既定」「倒す」「続行」「null」「`:-`」と、§1.1 の N 表・§1.3 の W 表・§2.2 の表を 1 行ずつ見た。

| # | 場所 | 取れない情報 | 倒し先 | 判定 | 理由 |
|---|---|---|---|---|---|
| D1 | pull・N1 (§1.4) | (取れないのではなく) card に `target_dir` がある | `worktree_path: null` | (a) | 情報は取れている (card の欄)。原案 GIT-05 の例外で範囲外。Worker は TARGET_DIR の checkout で作業する |
| D2 | pull・N2 (§1.4) | `scripts/git-helpers.sh` | 成功 + null | **(b) B** | 1 巡目 P1。null は Worker を主 checkout に残す。テストの隔離は stub に移す |
| D3 | pull・N3〜N5 (§1.3 W3〜W5) | worktree を作れた / 使えるか | 成功 + null (今) | **(b) B** | 主 checkout に残る |
| D4 | pull・N6 | helper の stdout (path) | `worktree_path: ""` | **(b) B** | 空文字は Worker に null と同じに読まれる |
| D5 | pull・N7 | `.crewvia-env` を書けたか | `die` で in_progress のまま | **(b) B** | 誰も片付けない card を残さない |
| D6 | pull・N7 の耐久性だけの失敗 | 親 dir の fsync | 警告して続行 | (a) | 内容は書けている。01a S5 の規則 (`committed-but-not-durable-must-finish`)。止めると再試行でも直らない半端が残る |
| D7 | §1.3 の path の正規化 | `realpath` | 「一致しない」 | (b) 側 | 一致しない → W4/W5 → B。再利用 (W2) の側に倒さない |
| D8 | §1.3 W6 | `git fetch origin` の結果 | 警告して手元の `origin/<base>` で続行 | (a) | GIT-04。base が少し古い害は小さい (PR は GitHub 上で base と突き合わされ、CI もそこで走る)。止めるとネットワーク断の間 1 件も pull できない。警告は成功時も stderr に出す (§1.5) |
| D9 | §1.3 W7 | `refs/remotes/origin/<base_branch>` | local `<base_branch>` に fallback して警告 | (a) | GIT-04 の現状維持。local も無ければ W5 → B。custom の `base_branch` でも同じ規則 (どちらも無い = B) |
| D10 | §1.3 W1 | 既存 branch の base | base を無視して既存の branch を使う | (a) | GIT-04 の現状維持。「同じ task の branch = 同じ task の作業」。再 pull で作業を捨てない |
| D11 | pull で `agent` が空 (§1.2) | 呼び出し元の名前 | `worker` 空のまま CAS | (a) | 今の pull の挙動。撤去する枠が無いだけで、needs_director の遷移は同じ |
| D12 | `_slugify` (plan.sh:3482-3487) | title から slug を作れない (ASCII が無い) | task_id | (a) | 決定的で一意 (不変条件 2)。branch 名の規則 (§2.3) も通る |
| D13 | mission.yaml に `git:` キーが無い (§2.2) | policy | 既定値 (`main` 等) | (a) | 「書いていない」は明示の状態で、今ある全 mission の形 (GIT-01)。読めないとは区別する (D14・D15) |
| D14 | `git:` があるが mapping でない・字下げで読み飛ばされた・未知の欄・型 (§2.2) | policy | (今の parse_yaml なら `None` → 既定値) | **(b) 拒否** | `mode: integration` が黙って direct になる |
| D15 | mission.yaml が `Unreadable` (§2.2) | policy | — | **(b) 拒否** | 不変条件 1 |
| D16 | lint の本物の YAML パーサ (§2.4) | PyYAML | — | **(b) FAIL** | `_load_yaml_document` は PyYAML が無いと「読めない」を返す (lint_plan.py:369 の docstring)。簡易パーサに fallback しない |
| D17 | `plan pr-base` で card に `target_dir` (§3・§5) | (取れている) | `DEFAULT_PR_BASE` (`main`) | (a) | 範囲外の task の今の挙動。区別は card の欄で、env の有無ではない |
| D18 | `plan pr-base` で `AGENT_NAME`・assignment・card が取れない / 合わない (§3) | どの task か | — | **(b) exit 1** | 1 巡目 P2。黙って `main` にすると custom `pr_base` の mission で PR の行き先を間違える |
| D19 | Worker 文書の PR 作成・stacked PR・QA の diff (§4.2・§5) | PR base | (1 巡目案は `:-main`) | **(b) 止める** | D18 に従う。文書に既定値を書かない |
| D20 | kai-review の diff base (§4.1) | mission の `pr_base` | (1 巡目案は書いていない) | **(b) `fail_needs_director`** | 今の fetch 失敗 (kai-review.sh:309-311) と同じ出口。`main` の diff でレビューすると、違う base の PR を「差分が多い / 少ない」まま通す |
| D21 | `worktree_root` (§2.1) | 既定値以外の値 | — | **(b) 拒否** (`unsupported_value`) | hooks と gc が既定値を自分で知っているので、別の値を通すと編集ガードと片付けが壊れる |
| D22 | `mode` (§2.1) | `direct` 以外 | — | **(b) 拒否** (`unsupported_mode`) | 未実装を黙って direct に倒さない |
| D23 | pull が途中で死ぬ (N8) | — | card が in_progress のまま | (保留) | 01c (pull の冪等化)。JSON が出ないので Worker は主 checkout で作業を始めない。出口は Director の `update --reset` |
| D24 | `plan pr-base` の名指しの形で、片方だけの引数・card が無い / 読めない (§3。2 巡目 P2-1) | どの task か | — | **(b) exit 1** | 引数なしの形に倒すと、Director の shell では assignment が無いので結局 exit 1、review の Worker では**自分の review task** の値が黙って返る |
| D25 | stacked PR の手順で、PR 本文に `task:` 行が無い (§4.2) | 子 PR の task | (今は決め打ちの `main`) | **(b) 止める** | `gh pr edit` も stacked の判定もせず、Director が / ユーザーに判断を仰ぐ。`main` と比べると custom `pr_base` の mission で「stacked でない」を「stacked」と誤る |
| D26 | QA の diff で card に `target_dir` (§3 `--diff-ref`。2 巡目 P2-2) | (取れている) | local の `main` (今の文言) | (a) | 範囲外の task の今の挙動。TARGET_DIR の checkout に `origin/main` があるとは限らず、pull も fetch しない |
| D27 | QA の diff で `origin/<pr_base>` の fetch / 検査が失敗 (§4.2) | 新しい PR base | (local の `main` に倒す案は採らない) | **(b) 止める** | diff の範囲を間違えると見るべきファイルを見落とす。kai-review (D20) と同じ向き。task の base の D8 とは別の判断 |

### 11.1 Git の規則を自前で書いた箇所と、本物の判定との突き合わせ

自前の規則は「本物より狭い」ことを推論で済ませず、本物に通して確かめる (§2.3 の 1 巡目の誤りの再発防止)。

| 自前の規則 | 本物の判定 | 突き合わせの手順 | 段 |
|---|---|---|---|
| branch 名 (§2.3) | `git check-ref-format --branch <name>` | §2.3 の手順 1〜5 (境界表・生成した入力・既存 task 全部・赤の実証) | G2 (t008) の受入条件 |
| `{task_slug}` (`_slugify`) | 同上 (成分として) | `_slugify` に記号・非 ASCII・長い title・`-` だけの title を入れ、出力を `x/<slug>` の形で `git check-ref-format --branch` に通す | G2 |
| `{mission_slug}` | 同上 (成分として) | `init` は `--mission` の slug を検査しない (plan.sh:2737 は存在の確認だけ)。だから規則の外の slug の mission は作れる。その mission の task は Resolver が置換後に §2.3 で拒否し、pull は B (needs_director) になる。黙って別の名前に直さない。テストは記号・空白を含む slug の隔離 mission で pull が B になること。今の active / archive の全 mission の slug を規則に通す (2026-10-01 時点で全件が `[A-Za-z0-9][A-Za-z0-9._-]*` に入ることを確認済み) | G2・G3 |
| worktree path (`task_worktree_path`。repo_root の外に出ない) | `os.path.realpath` + `os.path.commonpath` と、実際に作った後の `git worktree list --porcelain -z` の path | 単体テストで `..`・symlink を含む repo_root・末尾 `/` の有無を入れて、realpath 後に repo_root の下にあることを確かめる。G1 の W0 のテストで、Resolver が出した path と `git worktree list` の path が realpath で一致することを確かめる | G2・G3 |
| 「登録済みで branch が一致」(§1.3 W2) | `git worktree list --porcelain -z` | 自前で `.git/worktrees/*` を読まない。判定に使うのは porcelain の出力だけ。G1 のテストで W2・W3 (detached / 別 branch)・prunable を実際の git で作る | G1 (t004) |
| base の選択 (`origin/<base>` があれば remote) | `git show-ref --verify refs/remotes/origin/<base>` | 自前の判定はしない。観測は git に任せ、選ぶ 1 行だけを bash に残す (§3) | G3 |

---

## 12. G1 (t004) の実装記録と戻し方

§1 の設計どおりに実装した。設計との差分だけを書く。

- 実装: `scripts/git-helpers.sh` の `crewvia_create_worktree` (W2 再利用・W3/W4/W5 失敗。失敗は stderr の最後の行に `W<n>:` を出す。
  stdout は path 1 行のまま) と `scripts/plan.sh` の `_pull_worktree_failed()` / `transition_to_needs_director()`
  (`needs-director` コマンドと同じ本体を共有)。失敗は 2 つ目のロックで compare-and-set (status=in_progress・同じ worker・
  この pull が書いた `started_at`) してから書く。外れたら何も書かず exit 1。
- テスト: `tests/test_pull_worktree_failure_is_not_success.py` (使い捨ての bare origin + clone と本物の helper。W0・W2・W3・W4・W5 の (a) (b) (c)・
  W6・N2・N6・N7・CAS・再配布なし・`target_dir`)。隔離 fixture は helper の「不在」ではなく stub
  (`tests/fixtures/git-helpers-stub.sh`) を写す (§1.4)。
- 族の掃除 (同じ「worktree を作れなかったのに成功」を扱う場所):

  | 場所 | 処置 |
  |---|---|
  | `plan.sh pull` の worktree 作成 (N2〜N7) | 直した (B) |
  | `kai-review.sh` の `plan.sh pull --task` (codex-review も同じ pull を通り worktree を作る) | 不処置。pull が exit 1 なら今も `plan pull failed — aborting review` で止まる。card は needs_director になるので dispatcher は再 spawn しない |
  | `hooks/pre-tool-use.sh` の編集ガードのコメント | 事実に合わせて直した (「worktree を返すか exit 1」) |
  | `agents/worker.md` の pull の手順・exit code 表 | 直した (exit 1 で cwd のまま作業しない・`worktree_path` が null になるのは `target_dir` の task だけ) |
  | `scripts/start.sh` の kickoff 文言 (`worktree_path` が含まれる場合は cd) | 不処置。TARGET_DIR の Worker は null を受ける (範囲外)。crewvia 本体の Worker は exit 1 なら JSON を受けない |
  | `scripts/test_handoff_path.sh` | 不処置。本物の helper の stdout が path であることだけを使う (契約は不変) |
  | `crewvia_remove_worktree` | 不処置 (呼び出し元なし。§0) |

- **戻し方**: PR revert → `scripts/sync-main-checkout.sh`。G1 は新しい status も欄も書かない
  (`needs_director` と `needs_director_reason` は既存)。戻しても旧コードがそのまま読める。needs_director になった card は
  Director が今の出口 (`plan.sh update <id> --status pending --reset`) で戻す。

---

## 13. G2 (t008) の実績と G3 への引き継ぎ

- 実装: `scripts/lib_git_policy.py`（§3 の API。`GitPolicy` / `TaskBase` / `GitPolicyError` / `MissionNotFound` / `policy_from_text` / `load_git_policy` / `task_branch` / `task_worktree_path` / `task_base` / `pr_base` / `resolve_task` / `branch_name_problem` と CLI の `resolve-task` / `pr-base`）。テスト `tests/test_git_policy_resolver.py`、変異の実証 `tests/red_proof_git_policy_resolver.py`。**呼び出し元は 0**（`test_git_policy_has_no_callers_yet`。G3 の PR が `ALLOWED_CALLERS` に足す）。
- 設計からの差分（G3 は次の形を前提にする）:
  - `{mission_slug}` `{task_id}` `{task_slug}` に入る値は**それぞれ 1 成分**（`/` を含まない）で、`{task_id}` は `tNNN`。`mission_slug` が `/` を含むのは設計 §2.3 の「置換に入る値も同じ規則」より厳しい側で、path の成分にもなる値だから。
  - `git:` の検査は `parse_yaml` の読み飛ばしを 3 つで拾う: (1) 値が mapping でない (2) 字下げ行の数と読めた欄の数の不一致（4 字下げ・空行・字下げコメント・重複キー） (3) トップレベルの `git:` が 2 個（先の `git:` が空だと (2) が合ってしまうため）。
  - `mission.yaml` が**無い**（ENOENT）は `MissionNotFound`（`GitPolicyError` の子。`code` は `unreadable`）。呼び出し元が今の `load_mission` と同じエラーに写せるように分けた。
  - 既定値の worktree path は `repo_root` を正規化せずに連結する（git-helpers.sh は git が返した root をそのまま使うのでバイトが同じ）。`repo_root` の外へ出ない検査だけは realpath（symlink で外を指す `.claude/worktrees` を拒否）。
- 互換性の確かめ方: 本物の `git-helpers.sh` を使い捨ての bare origin + clone で実行し、plan.sh から取り出した `_slugify` と Resolver に同じ入力（title 36 通り + mission slug 23 通り = 59 通り）を与えて branch・path がバイト単位で一致することを assert する。git-helpers が作れない入力は Resolver も拒否し、設計 §2.3 で狭めた入力（`_x`・`x.`）だけが「git は作れるが Resolver は拒否」になる。
- **戻し方**: PR revert → `scripts/sync-main-checkout.sh`。G2 は呼び出し元ゼロで、queue・registry・card・mission を 1 バイトも書かず、デーモンの restart も要らない。revert 後に `grep -rn lib_git_policy scripts hooks` が 0 件になる。
- **Codex review 2 巡目 (t025)**: (P2-1) 0 桁目でない `git` キー (字下げ・タブ・入れ子・リスト項目・引用符つき) は `parse_yaml` が黙って読み飛ばし「git: が無い」と区別できなかった。`policy_from_text` は既定値に倒す前に `_stray_git_key_line` で拾い `malformed` にする。「`git` という語が mission.yaml にあるのに既定値」になる入力は 0 (テスト `test_no_input_has_a_git_key_somewhere_and_the_default_policy`)。(P2-2) 解析エラーの理由は `parse_yaml` の例外の全文 (問題の行の中身を含む) ではなく**行番号だけ**にし、例外は連鎖させない (`__cause__` / `__context__` が None)。Resolver から出る文字列 (例外・CLI の stderr) に mission の他の欄・行の中身が出ないことを、秘密文字列を仕込んだテストで全拒否例 × 5 通りの置き方で確かめる。
- **Codex review 3 巡目 (t026。この PR の最後の fix)**:
  - (P2-2) 迷子の `git` キーを**形で列挙して塞ぐ方式をやめた**。flow 形式 `{git: {mode: integration}}` は 1・2 巡目の列挙のどれにも当たらず default の direct を返した。`policy_from_text` は `_unparsed_line` で「その行を除いて `parse_yaml` し直した結果が同じ行 (= 結果に寄与していない行。飛ばされた行・上書きされた重複キー)」が 1 行でもあれば `malformed` で停止する（形を見ず `parse_yaml` 自身に聞くので、列挙に無い形も族ごと閉じる。飛ばされた行が 1 つでもあれば少なくとも 1 つは検出される）。これで §13 先の「(2) 字下げ行の数と欄の数の不一致」「(3) トップレベル `git:` が 2 個」は `_unparsed_line` に吸収された（`git:` 2 個の全組み合わせで `_unparsed_line` が先に拾うことを確認して `heads != 1` は外した）。`_stray_git_key_line` は `review:` の下の `- git: x` のように parse_yaml が**読んで残す**形のための副の網として残す。今ある 67 本の mission.yaml（queue と archive）は `_unparsed_line` に 1 本も掛からない（実測）。
  - (P2-1) `task_branch_pattern` は置換子の直後に区切りを必須にした（`_check_pattern_boundaries`）: 次の文字は末尾か `/`、`{task_id}` だけは `-` も可（`tNNN` は `-` を含まない）。`{mission_slug}-` `{task_slug}-` は slug 自身が `-` を含むので境界にならず拒否。mission `demo` の t100 (slug `0fix`) と t1000 (slug `fix`) が `task/demo/t1000fix` で衝突する pattern は設定の段階で止まる。既定の `task/{mission_slug}/{task_id}-{task_slug}` は通る。
  - worktree path の同族の衝突: path は pattern に依らず `<worktree_root>/<mission_slug>/<task_id>-<task_slug>` で、`mission_slug` は 1 成分 (自分の dir)、`task_id` は `-` を含まない `tNNN` なので `(mission, task_id, slug) → path` は単射（表: `t100`+`0fix` → `t100-0fix`、`t1000`+`fix` → `t1000-fix`）。総当たりテスト `test_every_accepted_pattern_maps_distinct_tasks_to_distinct_branches_and_paths` が 3 pattern × 150 組で branch と path の両方の単射を assert する。

---

## 14. G3 (t012) の実績・申し送りへの回答・戻し方

§4 の「寄せる (G3)」の行を全部寄せた。cutover (ユーザー承認の PR)。env の停止スイッチは付けていない。

### 14.1 実装

| 場所 | 変更 |
|---|---|
| `scripts/lib_git_policy.py` | CLI に `--lines` (値だけを 1 行ずつ。bash が `read` で読む)・拒否時の stderr に mission.yaml の**場所**を追加 (行の中身は出さない) |
| `scripts/git-helpers.sh` | `crewvia_create_worktree` / `crewvia_remove_worktree` が `resolve-task --lines` を 1 回呼ぶ。branch・path の式 (旧 :105・:108・:174)・base の `origin/main` / `main` のリテラル (旧 :133-136) を消した。base を**選ぶ**1 行 (remote-tracking があれば remote、無ければ local に倒して警告) は bash に残るが、名前は Resolver の候補 (`base_remote` / `base_local`) を使うのでリテラルは無い。`crewvia_create_pr` は `pr-base` を `--base` に渡す (署名は `<mission_slug> <branch> <title> <body>` に**変えた** — 呼び出し元ゼロで、mission が分からないと PR base を決められないため。取れなければ push も PR 作成もしない)。`_crewvia_worktree_lookup` は `git worktree list --porcelain -z` を **NUL のまま**読む (旧: NUL を改行に直して読んでいたので、改行を含む path の別の worktree が `worktree <期待する path>` の行を偽造できた。G1 の Codex (t006) からの持ち越し) |
| `scripts/plan.sh` | `import lib_git_policy` (`_GIT_POLICY`)。pull の失敗分類に **P1** (Resolver の拒否) を追加し、理由に直し方を書く。helper を呼ぶときに `CREWVIA_QUEUE` を渡す。`plan.sh pr-base` を追加 (§3・§5。読み取り専用・ロックなし)。使い方の誤りは `pull` と同じく exit 1 (`pr-base` は呼び出し元が `|| exit 1` と書くので、exit 2 = idle と混ざらない) |
| `scripts/kai-review.sh` | diff base を `lib_git_policy.py pr-base` から得る。**決められなければ `fail_needs_director`** (mission が分からない・`git:` が壊れている・fetch の失敗)。`main` に倒さない (D20) |
| `scripts/worktree_gc.py` | 片付けの根を `lib_git_policy.DEFAULT_WORKTREE_ROOT` から (3 か所) |
| `scripts/lint_plan.py` | `check_git_policy`: Resolver の `policy_from_text` を呼び、さらに本物の YAML パーサの読みと突き合わせて**食い違えば FAIL**。PyYAML が無ければ FAIL (簡易パーサに倒さない。D16)。tasks が 0 件の mission でも検査する |
| `tests/test_git_decisions_go_through_policy.py` + `tests/git_decision_scan.py` | 構造ガード (§6)。`tests/guard_report.py` + `conftest.py` の `pytest_terminal_summary` で、**成功しても検査件数が CI ログに出る** (01a backlog 2。書き込み側のガードにも適用) |
| `tests/test_git_policy_resolver.py` | G2 の「呼び出し元ゼロ」テストを外し、`test_git_policy_callers_are_exactly_the_cutover_set` に。互換性テストは**凍結した G3 前の helper** (`tests/fixtures/git-helpers-pre-g3.sh`) と G3 後の helper を同じ 59 通りの入力で走らせ、branch・path のバイト一致を見る |
| `tests/test_git_policy_pull_and_pr_base_cutover.py` | 挙動 (38 件)。`tests/red_proof_git_policy_cutover.py` が赤の実証 |
| `scripts/test_handoff_path.sh` / `scripts/test_kai_review.sh` | 前者は一時 queue に mission を置き task id を `tNNN` に直した。後者は diff base の 3 件 (既定 / custom `pr_base` / 決められない) を追加 |

### 14.2 設計 (§5) と task カード本文の食い違い — 設計に従った

task カード (t012) の「やること」には「`.crewvia-env` に設計どおりの変数（`CREWVIA_PR_BASE` ほか）を出す」とあるが、**設計 §5 は
その案を Codex review 1 巡目 P2 で捨てている** (env が無い 3 つの場合 — TARGET_DIR の Worker・G3 前の `.crewvia-env`・cwd が主 checkout に
戻った shell — を `:-main` が区別できない)。`.crewvia-env` は**今までと同じ 3 行のまま**で、PR base は `plan.sh pr-base` で取る。
受入条件の「`.crewvia-env` は追加の行だけが違う」は、追加の行が 0 行で満たされる (テスト `test_default_pull_cuts_from_origin_main_and_env_file_has_no_extra_lines`)。

### 14.3 申し送り (Director / G2 のレビュー t011) への回答

**1. mission.yaml の無関係な字下げミス 1 行で、その mission の全 task の pull が止まる件。**

- 止まる理由: Resolver は `parse_yaml` が読み飛ばした行を fail closed で拒否する (§2.2。`mode: integration` が黙って direct になるのを防ぐため。
  読み飛ばされた行が git の宣言かどうかは `git:` が無い mission では判別できない)。**本番の mission.yaml 67 本 (queue/missions と queue/archive) を Resolver に通した結果は
  67 本とも通る (拒否 0・読めない 0・`git:` を書いた mission 0)。lint (本物の YAML パーサとの突き合わせ) も 0 件**
  (`policy_from_text` + `lint_plan.check_git_policy` を 67 本に走らせた。読み取りだけ)。
- 出口 (pull): **exit 1・stdout 空・card を `needs_director`・assignment なし・worktree なし**。pending に戻さない (戻すと dispatcher が同じ task を配り続ける。§1.2)。
  理由 (`needs_director_reason`) は先頭に `(P1)` と `<欄>: <N> 行目が…`、全文 (本文の `## Needs-Director 詳細` と stderr) に mission.yaml の**場所**と**直し方**
  (`plan.sh lint --mission <slug>` で同じ検査が通る → 直したら Director が `plan.sh update <id> --status pending --reset --mission <slug>`)。
  **mission.yaml の行の中身は理由にも stderr にも出さない** (行番号だけ。G2 の P2-2)。同じ mission の他の task も、pull されるたびに同じ理由で `needs_director` になる (1 回ずつ Director に通知される)。
- 事前の出口 (lint): `plan.sh lint <mission>` が同じ入力で FAIL にする。Director は `git:` を書いた / mission.yaml を手で直した後に lint を打つ。
- 出口が閉じていないことのテスト: 直して reset すれば同じ task が取れる (`test_after_fixing_the_file_a_reset_task_pulls_normally`)。
- 運用上の注意: pull の `needs_director` が連発するのは「mission.yaml が壊れた」ときだけ。通知を受けたら mission.yaml を見る。

**2. `load_git_policy` は `queue/missions/` だけを見る — archive 済み mission の扱い。** 設計 (§3) は「card が読めない・無い (archive 済みを含む) なら exit 1」と
書いていたので、それに従った。

| 場面 | 扱い | 理由 |
|---|---|---|
| pull | 対象外 | pull は `queue/missions/` の active な mission の task だけを探す (今も同じ)。archive 済み mission の task は pull されない |
| `plan.sh pr-base` (引数なし・名指し) | **exit 1・stdout 空**。stderr に「退避済み (archive)。pr-base は active な mission だけを見ます」 | PR を作る・stacked PR を付け替える・review するのは merge 前で、mission は active のはず。archive 後の PR の base が要る場面は、plan.sh の管轄外 (Director が `gh pr view --json baseRefName` で見る)。黙って `main` に倒さない (D18) |
| `kai-review.sh` | `lib_git_policy.py pr-base` が `MissionNotFound` で拒否 → `fail_needs_director` | review は merge 前 (mission は active) |
| `lint` | archive 済みは対象外 (今までどおり) | |

archive 済み mission の policy も読めるようにする案は、読み口 (`queue/archive/<slug>/mission.yaml`) を Resolver が 2 か所持つことになるので、
必要になるまで足さない (§10 の backlog)。

### 14.4 設計になかったこと

- **task id は `tNNN`** (`TASK_ID_RE`) の形でないと Resolver が拒否する。旧 helper は任意の id を通した。本番の id は `next_task_id` から作られ常に `tNNN`。
  それ以外を使っていたのは `scripts/test_handoff_path.sh` (`tselftest-<pid>`) だけで、直した。
- §4.2 の表に無かった行を構造ガードの走査が見つけた: **`agents/verifier.md` の code block の `git diff main...HEAD`**。G4 (t016) の「書き換える」行に足す
  (今は allowlist の G4 の理由で載っている)。
- 検出器の誤検出を 1 つ直した: lint のメッセージ `task/{tid}: ...` を branch の pattern と読んでいた (`task/<成分>/<成分>` の形に絞った)。

### 14.5 族の掃除 (同じ「Git の判断のリテラル」を扱う場所)

構造ガードの走査 (コード 58 ファイル・文書 7 本の code block 132 個) の結果。G3 前の木 (`bd4485a`) に同じ検出器を当てると **36 件 / 19 キー**、G3 後は **22 件 / 12 キー**
(14 件を寄せた)。

| 場所 | G3 前 | 処置 |
|---|---|---|
| `scripts/git-helpers.sh` | 8 件 (branch・path ×2・base ×4・`--base main`) | **寄せた** (0 件) |
| `scripts/kai-review.sh` | 3 件 (`main:` の fetch・`origin/main...HEAD` の表示) | **寄せた** (0 件) |
| `scripts/worktree_gc.py` | 3 件 (`'.claude', 'worktrees'`) | **寄せた** (`DEFAULT_WORKTREE_ROOT`。0 件) |
| `scripts/plan.sh` / `scripts/lint_plan.py` | 0 件 | リテラルを足していない (`pr-base` は Resolver の定数を使う) |
| `scripts/lib_daemon_watch.py` ×3・`scripts/dispatcher.sh` ×1・`scripts/sync-main-checkout.sh` ×6 | 10 件 | **寄せない** (主 checkout の追従。§4.1。allowlist に理由つき) |
| `hooks/pre-tool-use.sh` ×1・`hooks/lib_main_repo_git_guard.py` ×1 | 2 件 | **寄せない** (worktree_root は既定値に固定。§2.1・§10-5) |
| `agents/*.md`・`skills/*/SKILL.md` の code block | 10 件 | **G4 (t016) が書き換える**。allowlist に載せ、G4 で外す (死んだ行で赤になるので外し忘れない) |
| `knowledge/*.md`・本文の地の文 | 対象外 | 戻し方・経緯・実測の記録 (§6) |

### 14.6 戻し方 (R2)

- **PR revert → `scripts/sync-main-checkout.sh`**。G3 は queue・registry・card・mission を 1 バイトも書き換えず、デーモンの restart も要らない
  (plan.sh は呼び出しごとに新しいプロセス、kai-review は spawn ごとに読む)。
- **G4 が入っているなら先に G4 を revert する** (G4 の文書は `plan pr-base` を呼ぶので、G3 だけ戻すと PR を作るたびに exit 1 で止まる。止まる側に倒れるので PR の行き先は間違えない)。
- **`git:` を書いた mission があるなら revert の前に消す** (旧 plan.sh は黙って無視するので、custom の base が効かなくなる)。G3 の本番確認 (t019) の後までは書かない (§7)。
- revert した後に `needs_director` (P1) になっていた card は、Director が今の出口 (`plan.sh update <id> --status pending --reset`) で戻す。

### 14.7 本番で変わること (Result の転記元)

- branch 名・worktree path・base は Resolver から来る (**policy 未指定の mission は G3 前とバイト単位で同じ**。59 通りの互換テスト)。`.crewvia-env` は 3 行のまま。
- `plan.sh pr-base` が増える (読み取り専用)。kai-review の diff base が `pr-base` 経由 (既定値では `main`)。lint が `git:` を検査する。
- mission.yaml に字下げミスがあると、その mission の pull は `needs_director` (P1) で止まる (本番 67 本は 0 件)。
- 構造ガードと CI ログの件数表示が増える。

---

## 15. G4 (t016) の実績・戻し方

§4.2 の「書き換える」行を全部書き換えた。cutover (ユーザー承認の PR)。**文書だけの変更**で、コード・queue・registry・デーモンは 1 バイトも変えていない。
env の停止スイッチは付けていない。

### 15.1 task カード本文と設計 (§5) の食い違い — 設計に従った

task カード (t016) の題と本文は「`.crewvia-env` の PR base 参照 (`CREWVIA_PR_BASE`)」に書き換える、とあるが、**設計 §5 はその案を Codex review 1 巡目 P2 で捨てている**
(G3 の §14.2 と同じ食い違い)。文書は env を読まず、その都度 `plan pr-base` を呼ぶ。`.crewvia-env` は 3 行のまま。
カードの「env が無いときの既定値を設計どおりに書く」は、設計では「**既定値を文書に書かない**。取れなければ止まる」(§5・D18・D19) になる。
既定値 `main` を持つ場所は plan.sh の `target_dir` の task の 1 か所だけ (TARGET_DIR の Worker に env が無いこと自体は、card の `target_dir` で plan.sh が区別する)。

### 15.2 書き換えた箇所の全一覧 (§4.2 との突き合わせ。漏れ 0)

| 場所 (G4 後の行は `git diff origin/main` で確認) | 前 | 後 | §4.2 の行 |
|---|---|---|---|
| `agents/worker.md` PR 作成 (Step 1) | `--base main` | `PR_BASE="$(plan pr-base)" \|\| {…exit 1;}` → `--base "$PR_BASE"`。止まったら PR を作らず `plan needs-director` と地の文に追記 | `:584` |
| `agents/worker.md` Git コミットルール「作業完了時の手順」 | `--base main` | 同上 | `:922` |
| `agents/worker.md` stacked PR の判定 | 「base が `main` / `master` 以外」「`gh pr edit --base main`」の提案 | 対象 PR 本文の `task:` 行 → `plan pr-base --mission <M> --task <T>` の値と `baseRefName` を比べる。取れなければ「PR base を決められない」を報告して merge の提案を保留 (main と比べない)。提案文の `--base` も同じ値 | `:937-945` |
| `agents/worker.md` worktree 命名 ×2 (作業スコープ・Git コミットルール) | 形を断定 | 「既定の形」と添え、決めるのは pull (JSON の `worktree_path` と `git branch --show-current`) | `:148-152`・`:865-879` |
| `agents/worker.md` `worktree_path` が空 | (G1 で書き換え済み) | 変更なし | `:294-301` |
| `agents/director.md` stacked PR の付け替え | `gh pr edit {子PR} --base main` | **子 PR** 本文の `task:` 行 → `PR_BASE="$(plan pr-base --mission … --task …)" \|\| {…exit 1;}` → `--base "$PR_BASE"`。exit 1 なら `gh pr edit` も親の merge も保留してユーザーに判断を仰ぐ。「`main` から切る」→「PR base から切る」 | `:921-935` |
| `agents/director.md` branch / worktree の命名 | 断定 | 既定の形で、`git:` で変わりうる | `:884-900` |
| `agents/worker-codex.md` | 「origin/main との diff」 | 「mission の PR base (`lib_git_policy.py pr-base --mission <slug>`。決められなければ needs-director) との diff」 | `:122-125` |
| `skills/crewvia-qa/SKILL.md` Step 1・Step 6 | `git diff main...HEAD --name-only` ×2 | §4.2「QA の diff の手順」(`plan pr-base --diff-ref` → `origin/*` なら fetch して検査 → diff)。Step 6 は `"${DIFF_REF:?…}"` (空のまま打つと HEAD...HEAD の**空の diff が黙って通る**のを止める) | `:17`・`:148` |
| `agents/verifier.md` Step 2 | `git diff main...HEAD`・`git log main..HEAD` | 名指しの形 `plan pr-base --diff-ref --mission <slug> --task <task_id>` (Verifier は実装者の assignment も `AGENT_NAME` も持たない) → QA と同じ fetch・検査 → diff / log。取れなければ `needs_human_review` | **表に無かった行** (§14.4。G3 の走査が発見)。`git log main..HEAD` は 2 ドットで、G3 の検出器 (`main...` だけ) は拾えていなかった |
| `agents/director.md` の `git log origin/task/...` (code block) | — | **書き換えない** (調査の例。task branch の remote の見方で、base ではない) | `:1156-1163` |
| `director.md` の主 checkout 同期 (`origin/main`) | — | 書き換えない | `:962-1002` |
| `skills/crewvia-plan-review/SKILL.md` | — | 書き換えない (head は PR の属性) | `:127-129` |
| `knowledge/*.md` の `origin/main` | — | 書き換えない (戻し方・記録) | — |

`target_dir` の task の指示は変えていない (`plan pr-base` が card の `target_dir` を見て `main` を返す。`--diff-ref` は local の `main`)。

### 15.3 構造ガードの拡張 (G3 の QA t013 からの追加)

G3 の検出器は `main` のリテラルしか拾わなかった (`--base develop`・`origin/develop` は赤にならない)。G4 で**任意のリテラル**に広げた:

| 形 | 前 | 後 |
|---|---|---|
| `origin/<x>` | `origin/main` | 英字で始まる語なら何でも (`origin/develop`・`origin/release/1.2`)。Python の定数にも同じ |
| `--base <x>` | `--base main` | `--base develop`・`--base=release/1.2`・`--base "develop"` |
| `<x>...HEAD` | `main...` | `develop...HEAD`・**`main..HEAD` (2 ドット。verifier.md がこれで、G3 は拾えていなかった)** |
| 通す形 | — | `"$PR_BASE"`・`"${DIFF_REF}...HEAD"`・`origin/*)`・`${DIFF_REF#origin/}`・`origin/<pr_base>` (変数・glob・プレースホルダ。literal は英字で始まる語だけ) |

走査: コード 58 ファイル・文書 7 本の code block 133 個 (G3 は 132)。拾った件数は **22 → 16** (文書の書き換えで 7 件減 — director 1・verifier 1・worker-codex 1・worker 2・crewvia-qa 2。広げた形で**増えたのは 1 件**: director.md の `git log origin/task/…` — 上の表の調査の例。allowlist に理由つき)。
文書の allowlist の残りは `.claude/worktrees/…` の**既定の形の説明**だけ (director 1・worker 2。決めるのは pull と本文に書いてある)。`R_G4` の行 (verifier・worker-codex・crewvia-qa、worker の `--base main` ×2、director の `--base main`) は全部外した (死んだ行で赤になるため)。
陽性対照: 本物のファイルに `--base develop`・`origin/develop`・`develop...HEAD`・`main..HEAD` を 1 行足すと赤 (テスト 8 件を足した。`test_adding_a_literal_to_a_real_file_turns_the_guard_red` は 7 → 15 件)。陰性対照: env・変数・glob の形 9 件が緑。

### 15.4 テスト

- `tests/test_agent_docs_take_pr_base_from_plan_pr_base.py` (31 件): 文書の code block を**そのまま取り出して**実際に評価する。使い捨ての clone + 隔離 queue + stub の `gh` (`gh pr create` は打たない)。§5 の (1)〜(10) を全部:
  PR 作成 4 (worktree の cwd で `develop`・**同じ task で cwd を主 checkout に移して `develop`**・TARGET_DIR は `main`・assignment 無しは exit 1 で `gh pr create` が呼ばれない) /
  stacked 判定・付け替え (AGENT_NAME も assignment も無い Director の shell で子 PR の task の値・対象 PR の task と比べる・`task:` 行なし / 存在しない mission / 空 / 退避済み → exit 1 で `gh pr edit` が呼ばれない) /
  diff (`origin/develop` がまだ無い clone で fetch して diff・TARGET_DIR で `origin` の remote が無くても `main...HEAD`・fetch 失敗で diff を出さず exit 1・verifier の名指しの形) / Step 6 の空の DIFF_REF。
- 赤の実証 `tests/red_proof_agent_docs_pr_base.py` (約 6 分): 7 つの欠陥 (D1 env 既定値 `${CREWVIA_PR_BASE:-main}`・D2 `--base main`・D3 常に `origin/`・D4 失敗時の止めを外す・D5 stacked 判定を main と比べる・D6 verifier を `main...HEAD`・D7 fetch 失敗の握りつぶし) を注入した複製で、**全部が狙ったテスト名の FAILED** (collection error 0)。ベースラインは 94 件緑。
- **気づき**: 文書の snippet 抽出の開始行を欠陥注入で消える文言 (`plan pr-base`) にしていたとき、D1〜D3 は「開始行が見つからない」で赤になっていた (意味のある赤ではない)。開始を `^PR_BASE=` / `^DIFF_REF=` に緩めて、**挙動の違い**で赤になることを確かめた。

### 15.5 設計 §4.2 の記述の訂正

§4.2 の「crewvia の task で fetch をここでする理由: pull の fetch (git-helpers.sh:72) は `base_branch` だけを取る」は**実測と違う**: pull は `git fetch origin` (refspec 指定なし) で、通常の clone では**全 branch の remote-tracking を更新する**。
QA の手順の fetch は、それでも残す (pull の後に PR base の branch が増えた・shallow / 限定 refspec の clone・fetch が失敗したときに止める、の 3 つで要る)。ただし「`origin/<pr_base>` が無い clone」は pull の直後には普通は起きない。テストは pull の後で remote-tracking ref を消して作った。

### 15.6 戻し方 (R2)

- **PR revert → `scripts/sync-main-checkout.sh`**。文書だけなので restart は要らない。構造ガードも文書と一緒に戻る (テストと検出器の変更を含む)。
- **動いている Worker のセッションには、起動時に読み込んだ版が残る** (次の起動から入れ替わる)。revert しても、すでに起動した Worker は `plan pr-base` を呼び続ける。G3 が入っていれば動く (G3 の戻しは G4 の戻しより後)。
- **順序は G4 → G3** (§14.6)。G3 だけを戻すと、G4 の文書を持つ Worker が PR を作るたびに exit 1 で止まる (止まる側に倒れる。PR の行き先は間違えない)。

### 15.7 本番で変わること (Result の転記元)

- 次に PR を作る Worker / 付け替える Director / QA・Verifier の diff が `plan pr-base` の値を使う (既定値では `main` / `origin/main` で同じ)。取れなければ PR を作らず・diff を取らず止まる。
- 本番確認 (t018 の承認後): 次に PR を作った Worker の PR の base が `main` (`gh pr view --json baseRefName`)・QA Worker の diff が `origin/main...HEAD` で取れている。

---

## 16. 01b の Cutover / Rollback の実績と 01c への引き継ぎ (t019 の本番確認・t020)

01a の `knowledge/state-store.md` §10 と同じ形。出典は t019 (本番確認) の Result と、各 review / QA / Codex task の Result。
観察時の head: origin/main = 主 checkout HEAD = `3411012` (G4 #267 の merge commit)。G1 = `0b0fe90`・G3 = `7fb0c77`・G4 = `3411012` がすべて祖先。
main の CI run 36842952557 (3411012) は 6 job すべて success、pytest 4234 passed / 2 skipped。

### 16.1 各 cutover で本番に起きたこと (観察済み)

| PR | merge | 本番で実際に変わったこと | 戻し方 | 実際に戻したか |
|---|---|---|---|---|
| G1 #264 | 0b0fe90 (2026-10-01 12:16 JST) | worktree を作れない pull が **exit 1・stdout 空・`needs_director`** になった (観察用 mission で実機確認。path に別 dir を置く 1 形 = W4)。主 checkout は HEAD・branch とも不変、assignment は残らない。登録済みで branch 一致の path は再利用 (W2。`reusing registered worktree`・path / HEAD 同一・作業ファイル保持)。再 pull で `.crewvia-env` が 3 行に書き直された。監査ログには `pull in_progress -> needs_director` が出る (G1 前は exit 0 + `worktree_path: null` + in_progress で、Worker が主 checkout に残った) | PR revert → `scripts/sync-main-checkout.sh`。新 status・新欄なし。needs_director の card は `update --status pending --reset` | 戻していない |
| G2 #265 | bd4485a | なし (呼び出し元ゼロ)。G3 で呼び出し元ができた | revert | 戻していない |
| G3 #266 | 7fb0c77 (16:17 JST) | branch 名・worktree path・base が Resolver 由来。**既定値で G3 前とバイトが同じ** (本番の pull の branch / path は t016 までと同形、base = `origin/main`)。`.crewvia-env` は 3 行のまま (§14.2)。`plan.sh pr-base` が増え、worktree / 主 checkout / cwd が無関係な場所 / 名指しのどれでも `main`。kai-review の diff base が `pr-base` 経由 (G3 後に Kai が review を完了)。lint が `git:` を検査 (本 mission 29 task で rc=0)。`git:` を書いた mission は 0 件。CI に構造ガード | revert → sync。**G4 が入っていれば先に G4 を revert**。`git:` を書いた mission があれば revert の前に消す | 戻していない |
| G4 #267 | 3411012 (18:28 JST) | agents / skills の `--base` と diff base が `plan pr-base` 経由 (`agents/worker.md` に 6 か所)。構造ガードが任意リテラルを拾う形に広がった (hits 22 → 16)。CI ログに検査件数が出る (`git-decisions: code_files=58 doc_files=7 code_blocks=133 hits=16 allowlisted=16 unlisted=0` / `queue-writes: files=62 write_sites=188`) = 01a backlog 2 は実機で解消 | revert (文書なので restart 不要。動いている Worker のセッションには起動時の版が残る) | 戻していない |

共通:
- **戻した cutover は 0 回**。デーモンの restart は G1〜G4 で一度も要らなかった。dispatcher (2026-10-01 09:07 JST 起動) と watchdog が読むコードの最後の変更は c90ca6d (S4・08:56 JST) で、G1〜G4 が daemon 側で触ったのは `lib_git_policy.py` だけ。`grep lib_git_policy scripts/dispatcher.sh scripts/watchdog.py scripts/lib_daemon_watch.py scripts/sync-main-checkout.sh` は 0 件 = daemon は G1〜G4 の差分を import しない (§7 の「restart は要らない」が実測で成り立った)。plan.sh は呼び出しごとに新しい python で、probe の stderr に G1 の文言 (新版にしか無い行) が出ていることで新版を確認した。
- env の停止スイッチは付けていない (不変条件 5)。
- **G4 後の PR の base (`gh pr view --json baseRefName` が `main`) は t019 の時点で未観察**だった (G4 後に作られた PR がまだ無かった)。この記録の PR (t020) が最初の G4 後の PR なので、その `baseRefName` で確かめる (結果は t020 の Result)。
- 本番の観察のしかた: 失敗の仕掛けは「観察用 mission (`init --inactive`) の task の worktree path に別 dir を置く」1 形だけ。共有の `.claude/worktrees/` の権限・`.git` の lock・`git config` は触らない。後片付けは `update --reset` → `git worktree remove --force` → `git branch -D` → 置いた dir → mission dir の順。

### 16.2 QA の「本番の不変」の基準 (Director 判断。G3 の QA t013)

稼働中の mission があると、QA の前後で本番の `queue/` `registry/` のハッシュは**一致しない**。今後の QA の「本番の不変」は次を基準にする:
**主 checkout の git 状態 (HEAD・status・`worktree list` の自分の分) が不変** + **自分の task 以外の差分は他 task の動きと説明できる**。
t019 もこの形で報告した (`state.yaml` は前後で同一・`git branch` 差 0・`worktree list` の差は他セッションの scratchpad の worktree が消えた 1 件だけ)。

### 16.3 backlog (族ごと。どれも 01b の完了を止めない)

**A. worktree 作成 (GIT-05) まわり — G1 の review t007**
1. 予約後・worktree 判定前の例外 (bash 起動失敗・signal) で、card が in_progress + 枠が残り worktree が無い。exit 非 0 で JSON も出ないので成功扱いにはならない。後片付けは watchdog / Director。
2. codex-review (kai-review.sh) も worktree を使わないのに同じ pull を通り、worktree を作れないと review を abort して `needs_director` (止まる側。§12 の族の掃除で不処置にした行)。
3. path が symlink で登録済み・自分の branch でも「W3: … not <branch>」の文面で失敗する (止まる側だが文面が誤解を招く)。
4. QA の「本物の helper での配り直し無し 3 形」のハーネスが PR に入っていない (PR の redispatch テストは N2 だけ。QA の scratchpad の `qa_redispatch.py`)。Codex 指摘: porcelain の NUL 区切り (P2)。

**B. Resolver / pull — G3 の review t015・QA t013**
5. **mission.yaml が無い mission の pull が `needs_director` になる** (G3 前は成功)。理由の文の「`plan.sh lint --mission` で同じ検査が通る」はこの場合合っていない (lint は mission.yaml が無いと通す)。本番の active な mission は全部 mission.yaml を持つ。
6. `kai-review.sh --dry-run` で mission を解決できないと exit 1 (以前は警告で続行)。**未実走**。
7. **G4 が入るまで custom の `git:` を書かない**としていたが、G4 は入った (3411012)。§7 の「custom の `git:` を本番の mission に書くのは G3 の本番確認 (t019) の後」も満たした。ただし下の 12 (引用符つきの直書き) が決まるまでは、書くなら構造ガードの穴を承知の上で。
8. merge の前に main の CI が `scripts/test_*.sh` の flake で赤 → 再実行で緑 (01a t024 の backlog 12 と同じ族。秒精度の時刻と mtime の競合という**未確認の推測**)。

**C. 文書・構造ガード — G4 の Codex t017 2 巡目・review t018**
9. 構造ガードの `<literal>..HEAD` パターンが**引用符で囲んだ直書き** (`git diff "develop...HEAD"`) を拾わない。パターンを足して塞ぐ形は穴が尽きない (§13 の迷子の `git` キーと同じ型。memory `structural-guard-beats-site-patches`)。**文書の code block を shell として解析する方式に変えるか**を判断する。
10. `agents/worker.md` の stacked 判定で `gh pr view … baseRefName` が失敗しても止まらず、空と期待値を比べて誤って「stacked PR」と報告する (`|| exit 1` と空の検査が要る)。
11. `skills/crewvia-qa/SKILL.md:20` と §4.2 のコメント「pull の fetch は `base_branch` しか取らない」は §15.5 の訂正前のまま。
12. `--single-branch` の段落が「TARGET_DIR の task は fetch しない」と食い違って読める (当たるのは crewvia 本体の clone)。

**D. 監査ログ (01a backlog 1 の続き)**
13. 拒否 (exit 1/2/3) の行は出ない・`actor` が `unknown` の穴は 01b でも**直していない**。G1 の拒否は `pull ... -> needs_director` の成功遷移として出る一方、idle (exit 2) と `already in_progress` の拒否は行にならない。呼び出し元の照合は 01c。

**E. 01a の backlog のうち 01b で動きがあったもの**
- 01a backlog 2 (構造ガードの件数が CI ログに出ない) は G3 / G4 で解消し、本番の CI ログで確認した (§16.1 の G4 行)。
- 01a backlog 1・3〜12 は 01b で触っていない。

### 16.4 01c (Execution ID + Task Controller) への引き継ぎ

01b が 01c に渡す前提と、Execution ID が Git Policy と接する場所:

1. **1 task = 1 branch = 1 worktree**。branch pattern は `{mission_slug}` と `{task_id}` (と `{task_slug}`) だけで、agent も attempt も無い。Execution ID を attempt ごとに分けるなら、pattern に `{attempt}` を足す案と、足さず 1 task = 1 branch のまま retry で再利用 (W2) する案がある。**今は後者** (§3 の W2 が本番で働いている)。足す場合、§13 の境界規則 (置換子の直後に区切り) と path の単射の総当たりテストを通す。
2. **再 pull の再利用 (W2) は「同じ task の再取得」を前提にする**。01c が pull の冪等化 (N8) で新しい Execution を作るなら、W2 の「登録済み・branch 一致なら再利用」と「新しい attempt は新しい worktree」がぶつかる。
3. **pull の冪等化 (N8)**: pull が途中で死ぬと同じ Worker は同じ task を取り直せない。出口は Director の `update --reset` のまま (t019 の観察でも `--reset` が出口として働いた)。**01c の最初の話題**。§10 の 1 (title を変えると branch が変わる。task_slug を card に固定する案) も同じ議論に載せる。
4. **`.crewvia-env` に `CREWVIA_EXECUTION_ID` を足すとき、必須にしない**。G3 の「env では PR base を渡さない」(§5) と同じ理由で、env が無い shell (古い worktree・Director・TARGET_DIR) がある。正本は card、env は便宜。
5. **G1 の CAS** (「pull 自身が作った予約」を `worker` / `started_at` で確かめる) は 01c の呼び出し元照合の代わりではない。Execution ID が入ったらそちらで置き換える。
6. 01a から続く: Execution ID の置き場所 (card の frontmatter が正本・`identity` の JSON は projection。`state-store.md` §10.3)・監査ログの `execution_id` 欄 (全行 null で予約済み)・呼び出し元の照合・遷移の幅を狭める PR・上の 13。
7. §10 の backlog (3 stacked PR の review diff base・4 `base_branch` を `main` 以外にした mission の保護・5 worktree_root の拡張・6 fetch のタイムアウト・7 TARGET_DIR の branch / base) は**まだ未着手**。custom の `git:` を本番で使い始める前に 4 を決める。

---

## 17. 改訂案: target_dir の task にも Worker 用の worktree を作る (20261209 t003。設計だけ・コードは変えない)

### 17.1 背景と実害 (2 つ)

01b は target_dir の task を範囲外にし (§0)、`plan.sh pull` は worktree を作らず `worktree_path: null` を返す (plan.sh:4774 の `if not task_target_dir`)。
Worker は TARGET_DIR (他 repo の**主 checkout**) で直接 branch を切って作業する (worker.md:191-)。12-08 / 12-09 の pw-elni で次の 2 つが起きた。

| # | 事故 | 根 |
|---|---|---|
| A | 並べた Worker が同じ作業ツリーを取り合い、主 checkout の branch が切り替わり、毎朝の cron (main 前提) が止まった | 主 checkout が Worker の作業場になっている |
| B | 12-09 08:30、`tools/collect/daily.sh` が `git status --porcelain` で「未コミットの変更あり」と判定して PR を作らず止まった | **起動だけで** target repo の作業ツリーに `.claude/crewvia-worker-<名前>.json` と `.claude/settings.local.json` が残る (§17.9) |

A は worktree 化で、B は「Worker の起動が target repo に何も書かない」ことで直す。**B は worktree 化だけでは直らない** (起動は pull より前で、cwd は主 checkout。§17.9)。
B は 1 本目の実装 PR (§17.11 の PR-1) で先に直す。

### 17.2 決定の一覧 (推奨 = 太字。不明点は選択肢)

| 項目 | 推奨 | 他の選択肢と捨てた理由 |
|---|---|---|
| 置き場所 | **target repo の中 `<target repo root>/.claude/worktrees/<mission>/<tNNN>-<task_slug>`** (crewvia 本体と同じ式。`worktree_root` の既定値。Resolver の `task_worktree_path` に `repo_root=<target repo root>` を渡す) | (b) target の親 (`../`): Worker の書き込み許可・他の dir を汚す。(c) crewvia の `.claude/worktrees/_targets/<repo>/…`: git の common dir は target 側なので gc・ロックの根が割れ、Claude が worktree の上位に crewvia の `.claude/` を拾う疑いがある (未実測)。 |
| worktree と `.crewvia-env` が untracked に見えない | **target repo の `$(git rev-parse --git-common-dir)/info/exclude` に `/.claude/worktrees/` と `/.crewvia-env` の 2 行を足す** (pull の helper がロックの中で、無ければ足す。追記だけ・既存の行は触らない・書けなければ worktree を作らず T4 で失敗。common dir の `info/exclude` は全 worktree に効く。`.crewvia-env` は worktree の root に書かれ (§17.3)、crewvia 本体では `.gitignore:34` が守っているが target repo には無いので、これが無いと `git add -A` で target の PR に混入する) | target の `.gitignore` を書き換えるのは tracked ファイルの変更で、まさに B と同じ事故。`info/exclude` は repo の外に出ない (git status に出ない・commit されない)。**これが無いと worktree 自体が B を起こす**。 |
| base | **`origin/<target repo の既定 branch>`**。既定 branch は (1) `git symbolic-ref --short refs/remotes/origin/HEAD` (**ローカルのキャッシュ**。remote 側で既定 branch を rename すると古いままになりうるが、存在しない `origin/<x>` は fetch / `show-ref` で T1 になるので fail-closed は保たれる = 許容。直すのは人が `git remote set-head origin -a`) → (2) 無ければ `git ls-remote --symref origin HEAD` (timeout 付き) → (3) どちらも取れなければ**失敗 (T1。`main` に倒さない)** | 全 repo を `main` と決め打ちするのが今の D17 / D26 の「黙った推測」。mission.yaml の `git:` の `base_branch` / `pr_base` は crewvia 本体の repo の値なので **target の task には使わない** (§17.4)。 |
| fetch | **する** (`crewvia_wt_git` で target repo に `fetch origin <既定 branch>`。上限付き (§10 の 6)。失敗しても `origin/<既定>` が既にあれば警告して続行、無ければ T1) | remote-tracking が**無い**ときは本体のように local へ倒さず T1 (target は repo ごとに事情が違う。倒す向きは人が選ぶ) |
| branch 名 | **`lib_git_policy.task_branch` をそのまま使う** (mission の `task_branch_pattern`。既定 `task/{mission}/{task_id}-{task_slug}`) | target 側の流儀に合わせる案は repo ごとの設定が要る。今は不要 (後続) |
| PR base | **pull が決めた既定 branch を execution の record の `git.pr_base` に記録し、`plan pr-base` はそれを返す** (§17.5。card ではない) | 毎回 `gh repo view` で取る案は PR 作成のたびに網が要る |
| 主 checkout が dirty / 既定 branch 以外 | **断らない** (worktree は主 checkout の作業ツリーに触れない)。主 checkout は**一切変えない** (checkout / reset / pull しない) | 主 checkout を ff する案は A の再発 (§17.7) |
| 戻し方 | §17.12 | |

### 17.3 pull の形 (plan.sh:4774 と git-helpers.sh)

- `plan.sh:4774` の `if not task_target_dir:` の分岐を外し、target_dir の task も同じ helper を呼ぶ。helper に **repo の引数**を足す: `crewvia_create_worktree <mission> <task> <slug> [<repo_root>]` (省略 = 今の `_crewvia_repo_root`。git-helpers.sh:27-35・:184 は cwd 基準なので、`cwd=REPO_ROOT` で呼ぶ plan.sh:4783 の `subprocess.run` を target の task では `cwd=<target_dir>` にする)。helper 内の `crewvia_wt_git . …` (:141・:215・:231・:236・:266・:275) の `.` は cwd = 対象 repo のまま動く。
- **helper の target モード**: `crewvia_create_worktree` は第 4 引数 `<repo_root>` があるときだけ target モード (Resolver に `--repo-root` と、観測した `--target-base` を渡す)。省略なら今の本体用の動き (`--target-base` を渡さない = mission の `git:`)。target モードの検査の**順序**: (1) T2 (`git -C <target_dir> rev-parse --show-toplevel` が target_dir と一致・`.git` が dir) → (2) 既定 branch の観測 (T1) → (3) その後で初めて `_crewvia_repo_root` 等の common dir 解決。T2 を `_crewvia_repo_root` より前に置く理由: target_dir が linked worktree だと `dirname(common dir)` で**主 repo に黙って化ける** (git-helpers.sh:27-35)。
- **`target_dir` が git repo の主 checkout でない** (サブディレクトリ・linked worktree・bare・git でない) ときは、`git rev-parse --show-toplevel` が target_dir と一致しなければ T2 で失敗 (card は needs_director。主 checkout に黙って倒さない = GIT-05 と同じ)。
- 失敗の分類は既存の W2〜W5・P1・N2・N6・N7 に **T1 (base を決められない)・T2 (target が主 checkout でない)・T3 (target の branch が既に別の worktree で使用中。W5 の細分)・T4 (info/exclude を書けない)** を足す。出口は §1.2 と同じ (`_pull_worktree_failed` → needs_director)。**「null を成功で返す」経路 (N1) は無くなる**。
- **helper の出力と plan.sh への受け渡し** (今の stdout は worktree の path 1 行だけ。plan.sh は `subprocess.run` の stdout を path として使う): target モードでは **2 行** (1 行目 = worktree の path、2 行目 = 観測した既定 branch) を出す。本体モードは 1 行のまま (呼び出し元の互換)。plan.sh はその 2 行目を `_pull_git_context` に渡し、**execution の record の `git.pr_base`** に書く (`pr_base` は `IMMUTABLE_FIELDS` の `git` 欄 = lib_execution の record。**card ではない**)。target では `_pull_git_context` が Resolver の `pr_base(policy)` を使わず、この値を使う。2 行目が無い・空・`branch_name_problem` を通らないときは T1。
- **W2 (既存の worktree の再利用)** は今 fetch・観測より前に return する (git-helpers.sh の W2 分岐)。target モードの W2 は **既定 branch の観測 (1)(2) だけやり直して 2 行目を出す** (fetch はしない・worktree は触らない)。再 pull でも新しい試行の record に `git.pr_base` が入る。観測できなければ T1 (前の試行の record を黙って引き継がない = 古い値を成功で返さない)。
- `.crewvia-env` (plan.sh:4798-4807) は target の worktree にも書く (§17.2 の `info/exclude` で ignore される)。`CREWVIA_MISSION_SLUG` が target_dir の task で未設定だった理由 (worker.md:863 の注) は消えるが、**Worker の手順は変えない** (pull の JSON の `.mission` を使う運用のまま。env を前提にしない)。
- `worktree_path` は `lib_git_policy.task_worktree_path` が `repo_root` の外に出ないことを realpath で検査する (今のまま・target repo に対しても効く)。
- 不変条件の更新: 「`worktree_path` が null になるのは target_dir の task だけ」(§1.7・worker.md:330・hooks/pre-tool-use.sh のコメント) → 「**null になる成功の pull は無い**」。

### 17.4 Resolver (lib_git_policy.py) の変更

- `resolve-task` に **target の形**を足す: `--repo-root <target root> --target-base <既定 branch>`。出力の `branch` / `worktree_path` は同じ式、`base_remote` = `origin/<--target-base>`・`base_local` = `<--target-base>`・`pr_base` = `<--target-base>` (mission の `base_branch` / `pr_base` を**読まない**)。`--target-base` は `branch_name_problem` を通す (外から来る値)。
- 既定 branch を**決める**のは Resolver ではなく helper (観測 = git。§3 の「Resolver は git を呼ばない」を守る)。
- `mission.yaml` の `git:` の `mode` 等の検査は target の task でも通す (P1 の分類もそのまま)。`DEFAULT_PR_BASE` の使い道は「record が無い・`git.worktree` が null の旧 task」(§17.5) だけに残る。
- **構造ガード**: `ALLOWED_CALLERS` (tests/test_git_policy_resolver.py:926) は**変えない** (呼び出し元のファイルは増えない)。`tests/test_git_decisions_go_through_policy.py` の allowlist は、plan.sh:3632 の `main` の行を「record が無い・`git.worktree` が null の旧 task の既定」に直す。cutover (ユーザー承認の PR) は PR-2 の 1 回。

### 17.5 PR base・`plan pr-base`・QA の diff ref (§3・§5 との整合)

今は target_dir の card → `main` (local) (plan.sh:3632。`--diff-ref` も `main`。D17 / D26)。

- 記録先は **execution の record の `git` 欄** (`git.pr_base` / `git.worktree` / `git.branch` / `git.head_at_start`。lib_task_controller.start_execution が試行の開始時に 1 回書く。`IMMUTABLE_FIELDS`)。card には書かない。pull の `_pull_git_context` (plan.sh:4222) が target では §17.3 の helper の 2 行目を `git.pr_base` に入れる。
- **`plan pr-base` の読み口** (plan.sh:3571 `cmd_pr_base`): `target_dir` の分岐 (plan.sh:3632 の `print(DEFAULT_PR_BASE)`) を次に置き換える。card の `current_execution_id` が指す**今の試行**の record を `lib_execution` の読み口で読む (引数なし = 自分の task・`--mission --task` = 他人の task のどちらも同じ。`--mission --task` は最新の試行 = review の Worker は実装 task の最後の試行の base を見る)。**新旧を分ける印は `git.worktree` が null か** (`git` 欄が有るか無いかではない)。record の `git` 欄は `lib_execution.empty_git()` (lib_execution.py:355) で**常に 5 キー** (`branch` / `base` / `pr_base` / `worktree` / `head_at_start`) が入り、worktree 無しで走った旧 target task の record も全部 null の 5 キーを持つ (実物: `queue/archive/20261208-pw-elni-remaining-gaps/executions/` の 5 件)。「`git` 欄が無い」で旧 task を判定すると誰も (b) に当たらず全部 (c) に落ち、旧 task の pr-base が全部 exit 1 になる (§17.12 の「旧 task は D17 のまま」が破れる)。(a) record が読めて `git.worktree` が**非 null**・`git.pr_base` が `branch_name_problem` を通る → それを返す。(b) record が**無い**、または `git.worktree` が **null** (= worktree 無しで走った旧 task。`pr_base` も null) → 今どおり `DEFAULT_PR_BASE` (D17)。(c) record が**読めない**、または `git.worktree` が**非 null** なのに `pr_base` が null・空・`branch_name_problem` を通らない → **exit 1・stdout 空** (`main` に倒さない。worktree を作った task の base が取れないのは異常で、黙って `main` にすると PR を誤った base に出す)。読み取り専用・ロックなしは変えない。
- `--diff-ref` (判定は `plan pr-base` と同じ (a)(b)(c)): `git.worktree` が**非 null** の record なら `origin/<git.pr_base>` ((c) の異常は exit 1) (pull が fetch 済みなので「TARGET_DIR に `origin/` があるとは限らない」(D26) は消える)。record が無い・`git.worktree` が null の旧 task は今どおり local の `main`。
- review / QA の「branch を切り替えない」は**変更なし**: review は PR の head を detached の一時 worktree で見る (kai-review.sh:290-293)。target repo の task でもこの一時 worktree は **target repo の common dir** に作る必要がある → **kai-review.sh は確定している**: `WORK_DIR="${CREWVIA_REPO_ROOT:-$REPO_ROOT}"` (kai-review.sh:435)・`fetch refs/pull/N/head` (:451)・`worktree add` (:458)・base の fetch (:498) は全部 crewvia 側の repo で、`PR_BASE_BRANCH` は mission の pr-base (:492)。target の PR には **repo も base も合わない** (worktree 化と関係ない既存の穴)。PR-2 で **repo (card の `target_dir` / `pr_repo`) と base (`plan pr-base` = 上の record の値) の両方**を target のものに切り替える。ロックは `crewvia_wt_git` で target repo を指すので、**同じ repo の pull と review は同じロックで直列になる** (§17.8)。

### 17.6 Worker の手順・TARGET_DIR の記録・hook (worker.md / lib_worker_target / pre-tool-use.sh)

| 場所 | 今 | 変更 |
|---|---|---|
| worker.md:84・159・191-230・330・374-394・647 | target_dir は worktree 無し・TARGET_DIR で直接作業 | 「`worktree_path` に cd してから作業」に統一。TARGET_DIR は「この Worker の起動先 = 担当 repo の主 checkout (編集しない)」と書く。cwd の照合 (worker.md:381-391) は `worktree_path` との比較に |
| 作業スコープの制約 (worker.md:209-) | target project 内のみ編集 | 「**自分の worktree 内のみ**。主 checkout (TARGET_DIR) への Edit / Write は禁止」を足す。crewvia 本体は触らない (今のまま) |
| `lib_worker_target.py` (TARGET_DIR の記録) | Worker の**起動先**を記録・dispatcher の割り当てに使う (task の target_dir との一致) | **変更なし**。起動先は主 checkout のまま。worktree は task ごとに別なので記録の意味は変わらない |
| `hooks/pre-tool-use.sh:252-` 編集ガード (TARGET_DIR 未設定の Worker だけが対象。条件 `[ -z "${TARGET_DIR:-}" ]`) | target の Worker は**対象外** | target 用の**もう 1 本**を足す: `TARGET_DIR` が設定済み ∧ TASK_ID 解決済みのとき、Edit / Write / MultiEdit / NotebookEdit の対象が `TARGET_DIR` 配下で `TARGET_DIR/.claude/worktrees/` の外なら拒否 (事故 A の最終防波堤)。「パスだけで判定・cwd は見ない」は既存と同じ。Bash 側 `hooks/lib_main_repo_git_guard.py` (主リポジトリへの checkout 等) の anchor に `TARGET_DIR` を足す案は誤爆の評価が要るので **PR-3** |
| hooks/pre-tool-use.sh の前提コメント (:227-) | 「TARGET_DIR 未設定なら pull は worktree を返す」 | 「**どの Worker も pull は worktree を返す**」に |
| `scripts/start.sh` の kickoff (:1094) | `--target-dir` を渡して pull | 変更なし |

### 17.7 target repo が dirty / 主 checkout が既定 branch 以外のとき

- worktree は主 checkout の HEAD・作業ツリー・index に**依存しない** (`worktree add -b <branch> <path> origin/<既定>`)。dirty でも別 branch でも作れる。
- **主 checkout を同期しない**: `sync-main-checkout.sh` は crewvia 本体用。target repo の主 checkout を ff する機能は**作らない** (pw-elni の cron が自分の手順で pull する前提を壊さない)。
- 主 checkout がたまたま同じ branch (`task/<m>/<t>-…`) を checkout 中なら `git worktree add` が拒否する (T3)。出口は needs_director (Director が主 checkout を戻す)。
- 同名の branch が remote にだけあるとき: 今 (本体) と同じく**ローカルに branch が無ければ base から切る** (remote の同名は見ない)。再 pull は W2 で再利用。

### 17.8 片付け・gc・退役・checkpoint・ロック

| 対象 | 今 | 変更 |
|---|---|---|
| `worktree_gc.py` (:324・:682・:754 `.claude/worktrees`・:931 `--repo` 既定 `.`・:641-643 `R_IN_USE_TARGET`) | `--repo` の worktree を見る。TARGET_DIR (主 checkout) が worktree の**中**なら使用中 (`_within(target, wt_real)`)。target の主 checkout は worktree の外なので影響しない | `--repo <target repo>` だけでは動かない: queue が `<target>/queue` になり (:950)、state.yaml が無いので全部 keep (安全側だが何も片付かない)。**`--repo <target repo> --queue "$CREWVIA_QUEUE"` (または同じ env) を併記**すれば、mission が active かの判定 (`load_active_missions`) が crewvia の queue を見る。**変更は「どの repo を見るか」を運用に載せること**だけ (worker.md・knowledge/worktree-gc.md に追記。自動化は後続) |
| `lib_retirement.py` + `lib_checkpoint.py:855` (record の `git.worktree` を読む) | 本体の task の worktree を checkpoint する | target の task も `git.worktree` が記録されるので**そのまま対象になる** (変更なし。秘密の除外・redaction も同じ)。target repo の作業内容が `registry/checkpoints/` (gitignored・0700) に残る点を worker.md に書く |
| `crewvia_wt_git` (`lib_worktree_lock.sh`) | `<git common dir>/crewvia-worktree.lock`。repo 単位 | **変更なし**。target repo の common dir に別のロックができる (本体とは別 repo なので干渉しない)。書けなければ exit 99 → W5 |
| `plan.sh done` の worktree の後始末 | worktree は残す (GC に任せる) | 変更なし |
| target repo の `.claude/worktrees/` が untracked に見える | — | `info/exclude` で見えない (§17.2)。PR-2 の QA に必須項目 2 つ: 「pw-elni の隔離 clone で pull した後、**主 checkout と worktree の両方**で `git status --porcelain` が空」(worktree 側は `.crewvia-env` が出ないことの確認) |

### 17.9 Worker の**起動**が target repo に書くもの (事故 B)

start.sh は pull より前に TARGET_DIR を cwd にして claude を起動する (WORK_DIR = TARGET_DIR。start.sh:488-496)。そのとき次を **target の主 checkout** に書く:

| # | 書くもの | start.sh | 後始末 | git status |
|---|---|---|---|---|
| S1 | `$WORK_DIR/.claude/` の mkdir | :577-578 | 無し | 中身次第 |
| S2 | `.claude/crewvia-worker-<名前>.json` (crewvia の hook の絶対パス) | 書く :577-590・`--settings` で渡す :779-780・:953 | `plan.sh done` が消す (plan.sh:5761-5768)。SIGKILL・退役・needs-director 止まりなど **done に至らない Worker では残る** (start.sh:581 は同名の次の起動で消すだけ。手動は `scripts/cleanup-target-dir.sh`) | **untracked で出る** (どの repo の .gitignore にも無い) |
| S3 | `.claude/settings.local.json` の `systemPrompt` (~38KB のプロンプト) | :963-985 (コメントは「.gitignore されている」と書くが、**他 repo では保証が無い**。ignore されるのは Claude Code の慣習に従う repo だけ) | **消さない** (cleanup-target-dir.sh も触らない) | ignore されていない repo では untracked で出る (pw-elni で残った) |

**決定**: 起動は target repo の作業ツリー (主 checkout も worktree も) に**何も書かない**。置き場所は crewvia 側の `registry/workers/<名前>/` (gitignored: .gitignore:38。target_dir.json・model.json と同じ置き場)。

- S2 → `registry/workers/<名前>/claude-settings.json` に書く。`--settings` は任意のパスを取る (start.sh:779・953 のパスだけ差し替え)。`mkdir -p "$WORK_DIR/.claude"` (S1) は**やめる**。plan.sh:5761-5768 の削除は「旧版が残したものを消す」互換として残す (target 側に在れば消す・無ければ何もしない)。
- S3 → `systemPrompt` を同じ crewvia 側の settings ファイルに入れて `--settings` で渡す。**実測が要る**: `systemPrompt` が `--settings` のファイルで効くか (今は `settings.local.json` でだけ使っている)。効かなければ `claude --append-system-prompt-file <path>` (この環境の `claude --help` に `--system-prompt[-file]` / `--append-system-prompt[-file]` がある) に切り替える。**どちらも実測前に採用しない**。実測は PR-1 の最初の作業で、systemPrompt が届かないなら起動を止める (黙って無しで起動しない)。インラインモード (start.sh:1230 の `PROMPT_FLAG`) は既に引数渡しで target に書かない。
- crewvia 本体の Worker (WORK_DIR = REPO_ROOT) は変えない (S3 は本体の gitignored な settings.local.json で問題ない = 差分を小さく)。切り替えるのは target の Worker だけ。
- Claude Code 自身が target の `.claude/` に書くもの (権限の「常に許可」で `settings.local.json` 等) は crewvia の管理外。**起動直後の cwd は主 checkout** なので、kickoff が `cd <worktree_path>` するまでは主 checkout で動く。この間の書き込みの有無は PR-1 の QA で観察する。
- **trust (lib_trust.py)**: trust は起動時の cwd (主 checkout) で検査済み。worktree の dir が未信頼として対話ダイアログを出すかは**未確認** (`~/.claude.json` は project 単位)。PR-1 の最初の実測項目。止まるなら、worktree は信頼済みの親の配下に置く / 起動 cwd を変えない、のどちらかを選び直す (§17.2 の置き場所の再検討)。

**既に残った `.claude/` の扱い**:
1. 検出: `scripts/cleanup-target-dir.sh <TARGET_DIR>` に `--list` (dry-run・**既定**) を足す。**これは既存の使い方の挙動変更**: 今は `<TARGET_DIR> [<名前>]` が即削除 (scripts/cleanup-target-dir.sh:10-13)。PR-1 の作業に、このスクリプトのヘッダ・`knowledge/` と worker.md の呼び出し例・呼び出し元の洗い出し (`grep -rn cleanup-target-dir`) と、削除したいときは `--apply` を付ける旨の更新を入れる。列挙の対象:(a) `.claude/crewvia-worker-*.json` (b) `.claude/settings.local.json` で **`systemPrompt` だけを持つもの** (他のキーがあれば**触らない**・`systemPrompt` が crewvia のプロンプトの先頭固定文で始まるか確かめる) を列挙する。
2. 削除は `--apply` の明示 + その repo に生きた Worker が居ない (`registry/workers/*/target_dir.json` が指す + プロセスの cwd) ときだけ。(b) は tracked でないこと (`git ls-files --error-unmatch` が失敗) も確かめ、空になった `.claude/` は `rmdir` (空でなければ残す)。**他 repo への書き込みなので Director がユーザーの了承を得て実行する** (Worker が勝手に実行しない)。
3. pw-elni の今の残り: Director が `cleanup-target-dir.sh /home/tkadmin/workspace/pw-elni --list` で確認してから、了承の後に `--apply` (PR-1 の merge 前は手で同じ 2 種類だけを消す)。pw-elni 側の `daily.sh` を未追跡の `.claude/` で止めないようにする修正は **pw-elni の task** (crewvia の範囲外。別 card)。
4. 再発防止: PR-1 の QA に「target repo の隔離 clone で `start.sh worker` を起動 → `git status --porcelain` が空」を必須項目に入れる。

### 17.10 各項目と今の実装の変更箇所・構造ガードの要否 (まとめ)

| 項目 | 変える場所 (今) | 構造ガード |
|---|---|---|
| 置き場所・base・branch | git-helpers.sh:173-243 (repo 引数・既定 branch の観測・info/exclude)・plan.sh:4774・:4783 (`cwd`)・lib_git_policy.py (`--target-base`) | `test_git_decisions_go_through_policy.py` の allowlist を更新。`ALLOWED_CALLERS` は不変 |
| PR base・diff ref | plan.sh:3632 (今の試行の record の `git.pr_base` を読む。§17.5 の (a)(b)(c))・plan.sh:4222 (helper の 2 行目を record に記録)・kai-review.sh:435-498 (repo と base を target に) | 「record に記録が無ければ `main`」の 1 か所に (§11 の D17 / D26 を書き換え)。「record が無い or `git.worktree` が null → `main`」「`git.worktree` 非 null で `pr_base` 空・不正 or record が読めない → exit 1」 |
| 失敗の分類 | plan.sh `_pull_worktree_failed` (T1〜T4) | worker.md の exit code 表・§1.1 の経路表 |
| Worker の手順 | worker.md (§17.6) | 文書側の構造ガード (agents の fenced code block の `main` 検査) |
| hook | pre-tool-use.sh:252- の隣 (target 版) | 既存の編集ガードのテストを複製 (`TARGET_DIR` あり・主 checkout 配下を拒否・worktree 配下は許可・cwd 無視) |
| 起動の書き込み | start.sh:577-590・779-780・953・963-985 | `tests/start-sh-*.bats`: target 起動後の `git status --porcelain` が空 (隔離 repo)・settings の置き場が registry |
| gc / checkpoint | 運用の引数 (§17.8)。コードは変えない | — |

### 17.11 実装 PR の分け方 (提案: 3 本)

| PR | 中身 | 理由 |
|---|---|---|
| PR-1 | **起動が target に書かない** (§17.9: S1〜S3 を registry へ・cleanup-target-dir.sh の `--list` / `--apply`・実測 2 件 (`systemPrompt` の経路・worktree の trust)) | 事故 B を**先に**止める。worktree 化と独立で戻しが小さい。cron が毎朝止まる実害なので先に出す |
| PR-2 | **target の task に worktree** (§17.3〜§17.5・§17.7・§17.8: helper の repo 引数と 2 行出力・W2 での既定 branch の再観測・info/exclude (2 行)・Resolver の `--target-base`・pr-base・diff ref・kai-review の repo・worker.md・T1〜T4・テスト。**テストに 2 件**: ① 全キー null の `git` 欄の record (worktree 無しで走った旧 task) → `pr-base` / `--diff-ref` が `main` を返す ② `git.worktree` は非 null で `git.pr_base` が null (と、空・不正な値・record が読めない) → exit 1・stdout 空)。cutover | 1 つの不変条件 (「null の成功は無い」) を 1 PR で変える。分けると「worktree は作るが pr-base は main」の中間状態ができ、PR を `main` に出す事故になる |
| PR-3 | **主 checkout を守る hook** (§17.6 の target 版の編集ガード・`lib_main_repo_git_guard.py` の anchor 追加) | 最終防波堤。PR-2 の後に独立して入る (誤爆の評価が要る) |

順序は PR-1 → PR-2 → PR-3。PR-2 は PR-1 を前提にする (起動が書き続ける間は、worktree を作っても主 checkout が起動のたびに dirty のまま)。

### 17.12 戻し方・cutover の注意

- PR-2 の revert → `scripts/sync-main-checkout.sh`。record の `git.pr_base` に target の既定 branch が残っても、旧コードは target の task に `main` を返し (その欄を読まない)、worktree は残るだけ (gc の対象)。**revert 前に worktree で作業中の target の Worker は先に完了させる** (旧コードの Worker 手順は TARGET_DIR を cwd にする)。`info/exclude` の 2 行 (`/.claude/worktrees/` と `/.crewvia-env`) は残してよい。
- PR-1 の revert: 旧版が S2 / S3 を target に書き直す。registry 側の `claude-settings.json` は残ってよい。
- **Worker の入れ替え**: 起動済みの Worker は旧版の worker.md を持つ。PR-2 の merge 後に target の task を pull した旧 Worker は `worktree_path` が非 null で返るのに旧手順で TARGET_DIR を使う。cutover は「target の task が走っていない時」に行い、merge 後に target 用の Worker を**起動し直す**。

### 17.13 決定済み (ユーザー決定 12-09)・残る未決

決定 (PR-1 の task で確定。旧「未決」の 1〜3):

1. 置き場所 (§17.2): **target repo の `.claude/worktrees/`** に決定。
2. base の remote-tracking が無いとき (§17.2): **T1 で止める**に決定 (local へ倒さない)。
3. PR の分け方 (§17.11): **3 本 (PR-1 を先に)** に決定。

残る (どちらも別 task):

4. pw-elni に残った `.claude/` の削除 (§17.9-3) と、pw-elni の `daily.sh` の修正は pw-elni 側の別 task。他 repo への書き込みなので了承が要る。
5. 実測が要る 2 件 → §17.14 に結果。

### 17.14 PR-1 の実績 (20261209 t001): 起動が target に何も書かない

**実測 (claude 2.1.340。使い捨ての dir・合言葉 `ZEBRA42` を system prompt に入れて「合言葉は?」と聞く `claude -p`)**

| 経路 | 結果 |
|---|---|
| `--settings <file>` の `{"systemPrompt": "..."}` | **届かない** (`UNKNOWN`) |
| cwd の `.claude/settings.local.json` の `systemPrompt` | **届かない** (「見つからない」)。`systemPrompt` は claude の settings のキーではない。旧 start.sh は mux モードの target の Worker にこれで prompt を渡しているつもりだった |
| `--append-system-prompt-file <path>` | **届く** (`ZEBRA42`)。36KB の prompt でも届く |

→ S3 は `--append-system-prompt-file` に決定 (§17.9 の「効かなければ切り替え」の側)。**mux モードの target の Worker は、旧 start.sh では system prompt が実際には届いていなかった可能性が高い** (本物の Worker の画面での確認は未実施。この PR 以降は届く)。

**worktree の trust ダイアログ**: 新しい実測は**していない** (対話の画面が要る)。`lib_trust.py` が記録している既存の実測 (信頼済みの祖先の配下ではダイアログが出ない) からは、target の主 checkout が信頼済みなら、その中の `.claude/worktrees/…` も出ないと推定できる。**推定であって実測ではない**。PR-2 の QA で、worktree を cwd にした `claude` の起動で確かめる (必須項目)。

**変更**

- `scripts/start.sh` (target の Worker だけ。crewvia 本体の Worker は変えない):
  - S1/S2: `mkdir "$WORK_DIR/.claude"` をやめ、hook の settings を `registry/workers/<名前>/claude-settings.json` に書く (`--settings`)。旧版が target に残した `crewvia-worker-<名前>.json` は在れば消す (互換)。
  - S3: prompt を `registry/workers/<名前>/system-prompt.md` に書き `--append-system-prompt-file` で渡す。書けなければ起動しない (exit 1。prompt 無しで黙って起動しない)。
  - インラインモードは今まで通り引数渡し (target には書かない) で、settings の置き場所だけ上と同じ。
- `scripts/cleanup-target-dir.sh`: **既定を `--list` (列挙だけ) に変更** (以前は引数だけで即削除)。`--apply` で削除。対象は (a) `crewvia-worker-*.json` (b) `systemPrompt` だけを持ち「# Worker Identity」で始まる `settings.local.json` (他のキーがあれば触らない・git で tracked なら触らない)。`--apply` は生きた Worker (registry の `target_dir.json` + `lib_worker_target alive`、cwd が repo 配下の claude プロセス) が居る・観測できないときは断る。削除後に `.claude/` が空なら rmdir。呼び出し元は人 (Director がユーザーの了承を得て実行) と `agents/director.md` の記述だけ。`plan.sh done` の旧ファイル削除は互換として残す。
- テスト: `tests/start-sh-target-dir-writes-nothing.bats` (使い捨ての git repo を target に start.sh worker を起動し、`git status --porcelain --ignored` が空・`.claude/` 無し・registry 側に 2 ファイル・起動コマンドが registry のパスを渡す・旧ファイルの撤去)・`tests/target-dir-settings-revert.bats` (cleanup の `--list` / `--apply`)。**赤の確認**: 修正前の start.sh では 3 件とも落ちた。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。旧版が target に書き直すだけ。registry 側のファイルは残ってよい。


### 17.15 PR-2 の実績 (20261209 t003): target の task にも Worker 用の worktree

**変更 (§17.3〜§17.8 のとおり)**

- `scripts/git-helpers.sh`: `crewvia_create_worktree <mission> <task> <slug> [<repo_root>]`。第 4 引数があるときだけ target モード。順序は T2 (`_crewvia_target_preflight`: `--show-toplevel` が target_dir と一致・`.git` が dir) → T1 (`_crewvia_target_default_branch`: origin の既定 branch を指すローカルの ref → 無ければ `ls-remote --symref` (timeout 30。`GIT_TERMINAL_PROMPT=0`)・branch 名は Resolver の許可集合) → Resolver (`--target-base`) → T4 (`_crewvia_target_exclude`: common dir の `info/exclude` に 2 行・追記だけ・worktree ロックと同じ lock ファイルで直列) → W2 (既存 worktree の再利用。既定 branch の観測だけやり直し・fetch しない) → fetch (既定 branch だけ・`http.lowSpeedTime=60`・失敗しても remote-tracking があれば続行) → remote-tracking が無ければ T1 (local へ倒さない) → T3 (branch が別の worktree で使用中) → `worktree add`。stdout は **2 行** (path・既定 branch)。本体モード (第 4 引数なし) は 1 行のまま。
- `scripts/lib_git_policy.py`: `resolve-task --target-base <b>` (base_remote / base_local / pr_base が全部 `<b>`・mission の `git:` の base は読まないが `git:` の検査は通す)。`target-constants` (helper が git に渡す ref 名・`info/exclude` の 2 行。helper は branch / ref / worktree root の文字列を自前で持たない = 構造ガードの allowlist は増やしていない)。
- `scripts/plan.sh`: pull は target の task も helper を呼ぶ (`cwd=<target_dir>`・第 4 引数)。`target_dir` が存在する絶対パスの dir でなければ T2。2 行目が無い・空・許可集合外なら T1。2 行目は `_pull_git_context(target_base=)` で record の `git.pr_base` に入る。`plan pr-base` は §17.5 の (a)(b)(c) (`_target_pr_base_from_record`。読むのは `lib_state_store.read_execution_record` で Controller の呼び出し元は増えていない)。`--diff-ref` は (a) なら `origin/<pr_base>`・(b) は local の `main`・(c) は exit 1。
- `scripts/kai-review.sh`: card の `target_dir` / `pr_repo` を読み、`WORK_DIR` (PR の fetch・一時 worktree・base の fetch) と `gh pr view` (`--repo` か cwd) を target に、PR base を `plan.sh pr-base` に切り替える。card が読めない・target_dir が無ければ従来どおり crewvia 本体。
- `agents/worker.md`・`hooks/pre-tool-use.sh` のコメント: 「null の成功は無い」「主 checkout は編集しない」。

**テスト**: `tests/test_git_policy_pull_and_pr_base_cutover.py` に target の pull (worktree が target の中にできる・主 checkout と worktree の両方で `git status` が空・`info/exclude` が増えない・P1 / N2 / T1 / T2)・§17.11 の 2 件 (① 全キー null の `git` 欄 → `pr-base` / `--diff-ref` は main ② `git.worktree` 非 null で `pr_base` が null・空・不正・record が読めない → exit 1・stdout 空) を足した。旧仕様 (target は worktree なし・常に main) の 3 件は新仕様に書き換えた。**赤の確認**: `plan pr-base` が record を読まず常に main を返す欠陥を入れると、新しい 7 件が落ちる。

**trust**: `lib_trust.py check` は信頼済み repo の配下の worktree を通す (祖先の記録で判定)。対話の `claude` を worktree で起動したダイアログの有無は**この PR では実測していない** (対話の画面が要る)。

**cutover / 戻し方**: §17.12 のとおり。merge は target の task が走っていない時に行い、merge 後に target 用の Worker を起動し直す。

### 17.16 PR-3 の実績 (20261209 t005): 主 checkout を守る hook

**変更**

- `hooks/pre-tool-use.sh`: (1) target の編集ガード (新): `TARGET_DIR` 設定済み ∧ TASK_ID 解決済みの Worker の Edit / Write / MultiEdit / NotebookEdit が `realpath -m` で `TARGET_DIR` 配下かつ `TARGET_DIR/.claude/worktrees/` の外なら deny。パスだけで判定 (cwd は見ない)・`..` は正規化してから照合。(2) Bash の git ガード: `TARGET_DIR` 設定済みなら `lib_main_repo_git_guard.py` に `--target-dir <realpath>` を足して呼ぶ (anchor に target の絶対パス・`$TARGET_DIR` / `${TARGET_DIR}` を追加。`.claude/worktrees` への参照は従来どおり対象外)。
- `hooks/lib_main_repo_git_guard.py`: `--target-dir` (値が無ければ rc 2 = hook は fail-closed)。target の絶対パスは「後ろが名前の続きでない」ときだけ参照 (`/repo` に対する `/repo-other` を誤爆させない)。旧い引数形は不変。
- テスト: `scripts/test_worktree_edit_guard.sh` Test 12〜15・`scripts/test_main_repo_git_guard.sh` Test 20〜28。構造ガードの allowlist (`hooks/pre-tool-use.sh` の `.claude/worktrees` リテラル 1 → 2)。**赤の確認**: 旧 hook / 旧 lib に戻すと新しい 11 件が落ちる (cp の退避から戻した)。

**誤爆の評価**

| 場面 | 結果 | 理由 |
|---|---|---|
| target の worktree 内の Edit / Write・`cd <worktree> && git checkout -b / commit`・`git -C $TARGET_DIR/.claude/worktrees/… commit` | 通る | `.claude/worktrees/` は除外 |
| target 主 checkout の `git status / log / fetch` | 通る | 破壊的動詞だけを見る |
| `cd $TARGET_DIR && git checkout/switch/commit/reset…`・主 checkout の Edit / Write | **拒否** (狙い) | 事故 A |
| crewvia の queue/ registry/ への書き込み・`/tmp` | 通る | TARGET_DIR の外 |
| Director | 通る | role チェックで先に exit |
| TASK_ID 未解決 (対話デバッグ) | 通る | 対象外 |
| TARGET_DIR に `.git` ディレクトリが無い・`/` | 効かない側 | 主 checkout と確認できない (t014 と同じ判断) |
| `plan.sh done "…cd $TARGET_DIR && git checkout…"` のように説明文に書いた引用 | 通る | クォートをマスク |
| `/repo` に対する `/repo-other` | 通る | 名前の続きは参照にしない |
| `plan.sh pull` の worktree 作成 (`git -C target worktree add`) | 影響なし | plan.sh の中の git で、Worker の Bash コマンドではない (hook は見ない) |
| target の task の Worker が `$CREWVIA_REPO_ROOT` に対して破壊的 git | **新たに拒否** | 以前は TARGET_DIR 設定で crewvia 側の検査ごと対象外。同じ python で crewvia の anchor も照合する (本体の事故 A 型を target Worker からも防ぐ) |

**既知の限界** (§17.16 の時点。**§17.17 で更新**: 二重引用符の `"$TARGET_DIR"`・相対パス `cd ..`・cwd が主 checkout のままの素の git は止まるようになった。残る限界は §17.17.5): 変数への代入経由は検出できない。一次防御は worker.md の手順。戻し方: PR revert → `scripts/sync-main-checkout.sh` (hook は呼び出しのたびに読まれるので restart 不要)。

### 17.17 PR-3 の P3 の解消 (20261209-git-guard-cwd t001): 作業ディレクトリ (`.cwd`) を見る git ガード

**背景**: §17.16 のレビュー (P3-1・P3-2) で出た 3 点。(a) cwd が主 checkout のまま打つ素の `git checkout -b x`（先頭に cd も -C も無い）は文字列に参照が無いので見逃す。start.sh は claude を `TARGET_DIR` を cwd にして起動するので、事故 A がいちばん起きやすい形はこれ。(b) `cd "$TARGET_DIR" && git checkout -b x`（二重引用符）は `mask_quotes` が中身を消すので見逃す。(c) `cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit`（主 checkout を経由して worktree に入る正当な形）を誤爆する。P3-3（主 checkout での `git pull` は破壊的動詞の対象外）は今回も対象外のまま（記録だけ）。

**17.17.1 設計**

- hook (`pre-tool-use.sh`) は入力 JSON の `.cwd` を `jq` で取り、あれば `lib_main_repo_git_guard.py --cwd <abs>` に渡す（無い・空なら付けない。hook プロセスの `$(pwd)` は使わない）。`--cwd` に値が無ければ rc 2（hook は fail-closed）。
- lib は `evaluate_by_cwd()` を追加した。コマンドを引用符・ヒアドキュメント・`( )` を意識した語に割り（`$VAR` / `${VAR}` は `TARGET_DIR` / `CREWVIA_REPO_ROOT` / `CREWVIA_REPO` だけ展開。二重引用符の中も展開）、`cd` / `pushd` / `git -C` / `--git-dir` / `--work-tree` で「その git が走るディレクトリ」を追う。破壊的な git（`DESTRUCTIVE_VERB_RE` と同じ動詞の集合: checkout / switch / reset / merge / rebase / commit / clean / stash / `branch -D` / `worktree add`）の実効ディレクトリ（realpath）が anchor（crewvia の主 checkout・`--target-dir` があればその主 checkout）の配下で、かつ `<anchor>/.claude/worktrees/` の外なら DENY。（§17.20 で更新: 「外」= その位置から上にたどって最初の `.git` が `gitdir:` のファイルで `<anchor>/.claude/worktrees/` の下にあるときだけ。パスの文字列では決めない）
- 結果は 3 値: **DENY**（確定）/ **OK**（破壊的な git が全部解決でき、どれも主 checkout の外。文字列判定の誤爆を上書きして OK にする）/ **UNCERTAIN**（従来の文字列判定の答えをそのまま使う）。
- UNCERTAIN になる条件: 破壊的 git の実効ディレクトリが決まらない（`.cwd` が無く cd も無い・cd の行き先が知らない変数 / コマンド置換 / `cd -`）・引用符が閉じない・コマンド置換の中に `git` がある。§17.18 から、破壊的な git が全部解決できても、コマンド全体が許可リストの素直な形でなければ UNCERTAIN（`sudo git` / `xargs git` / `git${IFS}checkout` 等）。「git かどうか」は語の basename で見る（`git` そのもの、または `/` を含み basename が `git` の語 = `/usr/bin/git` / `./git`）。（#468 は先頭の語の数と全体の数の一致も見ていたが、§17.18 で許可リストに置き換えて消した。Test 30b の `cd $TARGET_DIR && /usr/bin/git checkout -b x` は評価器が git として追って DENY）。

**17.17.2 解決できないときの向き（決定）**: **文字列判定に倒す = 今までと同じ答え**。誤爆の評価: UNCERTAIN を DENY にすると `cd "$(git rev-parse --show-toplevel)" && git commit`（worktree での正当な作業）まで止まり、Worker が一切作業できなくなる（§17.6 の最重要の誤爆）。OK に倒しても、新たに増える見逃しは「cd の行き先を変数・置換で隠す」形だけで、それは文字列判定が元から見逃していた形（今回の改善で悪化はしない）。事故 A は意図せず起きるものなので、素の形（cwd が主 checkout・相対 cd・引用符）を確実に止めるほうを優先した。

**17.17.3 `.cwd` が無い・空のとき（決定）**: 文字列判定と、絶対パス・知っている変数での cd/-C の追跡だけ（cwd を起点にできないので、cd の無い素の git は UNCERTAIN → 文字列判定 → OK）。理由: `.cwd` が無い入力は Claude Code 側の異常で、そこで全部拒否すると Worker が止まる。

**17.17.4 判定表（`scripts/test_main_repo_git_guard.sh` Test 29〜38。T = TARGET_DIR・W = T/.claude/worktrees/m/t）**

| 場面 | 結果 | 理由 |
|---|---|---|
| cwd=T で `git checkout -b x` / `commit` / `switch main` / `stash` | DENY | 事故 A（素の形） |
| cwd=crewvia の主 checkout（TARGET_DIR なし）で `git checkout -b x` | DENY | 同上 |
| cwd=W で `cd "$TARGET_DIR" && git checkout -b x` | DENY | P3-1a（二重引用符でも展開） |
| cwd=W で `cd ../../.. && git commit` / `git -C ../../../ commit` | DENY | 相対パスを cwd 基準で解決 |
| cwd=W（または crewvia の worktree）で `git checkout -b x` / `commit` / `merge origin/main` | OK | worktree の中 |
| cwd=T で `git status` / `log` / `fetch` / `diff` / `./scripts/plan.sh …` | OK | 破壊的動詞だけを見る |
| cwd=T で `cd .claude/worktrees/m/t && git commit` | OK | P3-2（worktree へ入ってから） |
| cwd=W で `cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit` | OK | P3-2（最後の行き先で判定） |
| `(cd "$TARGET_DIR" && git status); git commit`（cwd=W） | OK | `( )` の cd は外へ漏らさない |
| cwd=T で `plan.sh done … <<'X'` の本文に `git checkout -b x` | OK | ヒアドキュメント本文・引用は語に割らない |
| cwd=/tmp 等 anchor の外 | OK | 主 checkout の外 |
| `.cwd` 無し・空で `cd $TARGET_DIR && git checkout -b x` | DENY | 文字列判定が残っている |
| cwd=W で `cd "$(git rev-parse --show-toplevel)" && git commit` / `cd $UNKNOWN && git commit` | OK | UNCERTAIN → 文字列判定（参照が無い） |
| Director・TASK_ID 未解決 | 対象外 | hook の入口で先に抜ける（今までどおり） |
| anchor に `.git` ディレクトリが無い | 効かない側 | t014 と同じ判断 |

**17.17.5 既知の限界（残るもの。§17.18 の許可リストで `git${IFS}checkout` 系の退行、§17.19 で cd の効き方と動詞の集合の食い違い (#468 からの穴) を閉じた）**: 評価器が OK を確定させるのは §17.18 の素直な形で、かつ §17.19 の 2 条件 (cd が確実に効いた・文字列判定が破壊的とみなす git を全部確かめた) を満たすときだけで、それ以外は文字列判定 (26e95a0 と同じ答え) に倒れる。だから残る見逃しは文字列判定が元から見逃していた形だけ: 変数に代入してから使う形（`R=$X; cd $R && git …`）・引用符でつないだ git（`"g"it`）・glob（`g?t`）・変数経由（`$G`）・前の Bash 呼び出しで書いたスクリプトの実行・`cd` の行き先のコマンド置換・`.cwd` が前の Bash 呼び出しの cd を反映しない場合（下の注）。（`.claude/worktrees` の中の worktree の root でない場所 (中間ディレクトリ・消した後の残り・`W/..`) を「外」とみなしていた F-1 は §17.20 で閉じた。）一次防御は worker.md の手順（`worktree_path` で作業）のまま。

**17.17.6 `.cwd` の実測について（注意）**: Claude Code の PreToolUse の入力 JSON の共通欄に `cwd` がある（公式の hook 仕様）。ただし「前の Bash 呼び出しの `cd` を反映するか」の**実測は、この実装の Worker 環境では取れなかった**（hook の stdin を写すための入れ子の `claude -p` が auto mode に拒否された）。反映しない（セッション起動時の cwd のまま）場合、worktree に cd 済みの Worker の素の `git commit` が **誤拒否**される（cwd=主 checkout に見えるため）。**merge 前に人が 1 回実測すること**: 一時 settings の `PreToolUse` で stdin を `tee` する hook を足し、`pwd` → `cd sub` → `pwd` の 3 回の Bash 呼び出しで `.cwd` が `sub` に変わることを確かめる。変わらなければこの PR は merge せず、`--cwd` を渡す行（`_MRG_CWD_ARGS`）だけ外せば従来の挙動に戻る（lib は cwd 無しで今までどおり）。

**17.17.7 戻し方**: PR revert → `scripts/sync-main-checkout.sh`（hook は呼び出しのたびに読まれるので restart 不要）。cwd だけ止めるなら hook の `_MRG_CWD_ARGS` を空にする（lib は `--cwd` 無しで §17.16 と同じ文字列判定 + 絶対パス / 知っている変数の cd 追跡）。

### 17.18 cwd 評価器の OK は「素直な形」のときだけ (許可リスト方式。20261209-git-guard-cwd-ifs t001)

**退行**: §17.17 (#468) の評価器は語を空白で割るので、cwd=W で `cd $TARGET_DIR && git${IFS}checkout -b x` の `git${IFS}checkout` が 1 語になり git として数えられない (handled=0 == all=0)。そのため OK を確定させ、文字列判定の DENY (26e95a0 では DENY) を上書きしていた。

**数える方式をやめた経緯**: 最初の 2 版 (33ffb5f / 8bba848) は「引用符の外の git の出現数 == 評価器が解釈した git の数」で OK を決めた。t002 の 2 回目のレビューで、書き方の数だけ穴が出た。`git''${IFS}checkout` (引用の跡が境界の判定で語の文字になり数え漏れる)、`"git" status; … && git${IFS}checkout` (解釈できた引用の git 1 つ分を、解釈できない git が埋めて合計が相殺する)、`cat <<EOF > x.sh` の後に `./x.sh` (シェルの語の拒否一覧から漏れる)。ユーザー決定 (12-09) で、許可する形を列挙してそれ以外を全部ダメにする方式に変えた。

**不変条件**: 評価器の OK が文字列判定の DENY を上書きしてよいのは、コマンド全体が `_is_plain` の許可リストの形のときだけ。素直でなければ UNCERTAIN (= #468 前と同じ文字列判定の答え)。git の数は数えない。DENY の判定 (実効ディレクトリの追跡) は #468 と同じで、素直かどうかに関わらず確定する。だから答えは常に「#468 の答え」か「文字列判定 (= 26e95a0) の答え」のどちらかになる。#468 で OK だった形が DENY に変わるのは、26e95a0 でも DENY だった形に限られる (構造上そうなる。総当たりでも確かめた)。

**素直な形の定義** (`hooks/lib_main_repo_git_guard.py` の `_plain_segments` / `_plain_segment`):
- 区切り: `&&` `||` `;` `|` 改行 だけ。`&` 単独 (背景実行)・`(` `)` (サブシェル)・`{ }`・`#` (コメント) は素直でない。
- 語は次の 2 種類だけ。(a) 裸の語: 安全な文字 `A-Za-z0-9 _ . / : = @ % + , ~ ^ -` だけで書いた語。先頭にだけ既知の変数 (`$TARGET_DIR` / `${CREWVIA_REPO_ROOT}` 等。値が空でない) を置ける。(b) 1 つの引用だけで出来た語: `'…'`、または中に `$` `` ` `` `\` を含まない `"…"`。`git commit -m "fix git checkout handling"` は素直。語の中の `$` `` ` `` `\` `{` `}` `*` `?` `[` `]` `!` や、語にくっついた引用 (`git''` / `"git"x` / `''git` / `-m"x"`) は素直でない。
- segment の先頭は次のどれか。
  - `cd`: `-P` / `-L` と、裸の行き先 1 つ (`cd -` は不可)。
  - git: `git`、または `/usr/bin/git` のような絶対パス。サブコマンドの前に置けるのは `-C <裸の語>` と `--no-pager` / `-P` / `--no-optional-locks` だけ (`-c` は不可。`-c alias.co=checkout co` は別名で動詞を隠せる)。サブコマンドは裸の英小文字。
  - 副作用の無い読み取りコマンド: `cat` `ls` `pwd` `echo` `printf` `head` `tail` `wc` `grep` `rg` `diff` `stat` `file` `realpath` `basename` `dirname` `true` `sort` `uniq`。
  - plan.sh (`…scripts/plan.sh`)。
  - これ以外 (`env` / `xargs` / `eval` / `sh -c` / 管理者権限の前置き / `nice` / `timeout` / `find -exec` / `command` / `exec` / `time` / `./x.sh` / `X=1` の前置き …) は全部素直でない。
- ヒアドキュメント: plan.sh の `--result-file -` に渡すときだけ (説明文の受け手。#468 Test 34)。区切り語を引用しない形 (本文が展開される) なら、本文に `$` `` ` `` `\` が無いこと。here-string (`<<<`) は素直でない。
- リダイレクト: `N>&M` と `>/dev/null` (`2>` / `>>` / `&>`) だけ。ファイルへの書き出しと `<` は素直でない。
- 33ffb5f / 8bba848 の数える仕組み (`_GIT_TOKEN_RE` / `_SHELL_LIKE` / `bare` / `heredoc_bodies`) と #468 の `handled_git != all_git` は消した。判定の系統は許可リスト 1 つだけ。tokenizer が here-string の `<<<` を heredoc と誤読していた不具合の修正は残した。

**旧 26e95a0 / #468 f5c4a48 / 8bba848 / 許可リスト の比較** (D = DENY・O = OK。前置きは `cd $TARGET_DIR && `。cwd=W / T / 無し の 3 通りとも同じ。sudo は管理者権限の前置き):

| 入力 | 旧 | #468 | 8bba848 | 許可リスト |
|---|---|---|---|---|
| `git${IFS}checkout -b x` / `sudo git${IFS}…` / `bash <<EOF` (本文 `git checkout -b x`) と t001 の 2 回目の表で旧=D だった行 | D | O | D | D |
| P1-a: `git''${IFS}checkout` / `git""${IFS}…` / `git''$IFS checkout` / `git""$'\x20'checkout` / `env git''${IFS}…` / `xargs git""${IFS}…` / `(git''${IFS}…)` / `find . -exec git''${IFS}… \;` / `{git'',checkout,-b,x}` / `''git${IFS}…` | D | O | **O** | D |
| P1-b: `"git" status; …git${IFS}checkout` / `git'' status; …` / `/usr/bin/"git" log; …` / `"git" status; … env git${IFS}…` | D | O | **O** | D |
| P2: `cat <<EOF > x.sh` (本文 `git checkout -b x`) の後に `./x.sh` / `tee x.sh <<EOF` の後に `chmod +x x.sh && ./x.sh` | D | O | **O** | D |
| 別名: `git -c alias.co=checkout co -b x` | D | O | **O** | D |
| `g?t checkout` / `"g"it${IFS}…` | O | O | O | O (旧も見逃し・退行ではない) |
| `cd $TARGET_DIR && cd .claude/worktrees/m/t && git commit` | D | O | O | O (P3-2 の意図した解消) |
| `./scripts/plan.sh done … --result-file - <<'X'` (本文に `cd $TARGET_DIR && git checkout -b x`) | D | O | O | O (#468 Test 34 の意図した解消) |
| cwd=W で `git commit -m "fix git checkout handling"` / `/usr/bin/git commit` / `git'' commit` / `cat notes/git.md && git status` | O | O | O | O |

**総当たり** (lib を importlib で 4 つ並べ、`decide()` に同じ入力を流した): 前置き 4 (`cd $TARGET_DIR &&` / `cd "$TARGET_DIR" &&` / `cd $TARGET_DIR;` / `cd $TARGET_DIR` + 改行) × 包み 31 (なし・管理者権限 2 形・env・nice・timeout・eval・xargs・`echo x |` xargs・command・exec・nohup・time・`x=1`・`if … then`・`( )`・`bash -c`・`sh -c`・find -exec・`!`・`{ }`・引用で書いた git を前に 1 つ足す 3 形 (`"git" status;` / `git'' status;` / `/usr/bin/"git" log;`)・builtin・watch・strace・doas・chronic・unbuffer) × git の書き方 17 (`git` / `/usr/bin/git` / `\git` / `g\it` / `git''` / `git""` / `''git` / `""git` / `'git'` / `"git"` / `g''it` / `{git,}` / `g?t` / `g[i]t` / `$'git'` / `${G:-git}` / `git{,}`) × 区切り 12 (空白 / `${IFS}` / `$IFS` / `$'\x20'` / `$'\t'` / タブ / `\ ` / `${IFS:0:1}` / `''${IFS}` / `""$IFS` / ` '' ` / `\` 改行) × 動詞 7 に、ファイルに書いて `./x.sh` で実行する形・`bash <<EOF`・`cat <<EOF | sh`・`bash <<<`・plan.sh のヒアドキュメントの中のコマンド置換・`git -c` 別名を加え、cwd 3 通りで 514,326 通り。「旧=DENY かつ許可リスト=OK」は意図した 2 形 (× cwd 3) だけ。「#468=OK かつ許可リスト=DENY かつ旧=OK」は 0 件。

**誤爆の側**: #468 (f5c4a48) で OK だった worktree の作業 (`scripts/test_main_repo_git_guard.sh` の OK の行・Test 29〜38・30b・39d と、`git log --grep git`・コメント・`git'' commit`・`"git" commit`・`git log 2>&1 | tail -5` 等) を #468 と許可リストに並べ、cwd 3 通りで「OK → DENY」に変わった形は 0 件。

**テスト**: `scripts/test_main_repo_git_guard.sh` Test 39e (P1-a / P1-b / P2 / `''git` / `command git${IFS}` / `git -c` 別名 / plan.sh のヒアドキュメントの中の置換。それぞれ cwd 3 通り) と Test 39f (誤爆しない形)。赤の確認: lib を 8bba848 の版に入れ替えると 186 passed / 51 failed。

**17.18.1 既知の限界**: (#469 の時点では「素直な形なら評価器の追跡は正しい」という前提が `||`・パイプ・失敗する cd と、動詞の集合の食い違いで崩れていた。§17.19 で閉じた。) 許可リストは評価器の OK を絞るだけで、文字列判定が元から見逃す形 (`g?t` / `"g"it` / `G=git; $G` / 変数への代入経由 / 前の Bash 呼び出しで書いたスクリプトの実行) は 26e95a0 と同じく見逃す (退行ではない)。素直でない worktree の作業 (`env git commit` 等) は文字列判定に倒れる。参照 (`cd $TARGET_DIR` 等) が文字列に無ければ今までどおり OK。（「主 checkout の外」の判定がパスの文字列だった F-1 は §17.20。）

### 17.19 cwd 評価器: cd が効いたかの確認と「破壊的」の集合を文字列判定に揃える (20261209-git-guard-cwd-ifs t003)

**穴** (#469 のレビュー P1-1 / P1-2。どちらも #468 から。旧 26e95a0 = DENY・#468 / #469 = OK):
- P1-1: 評価器は segment の cd がすべて今のシェルで効いたとして追っていた。`cd $TARGET_DIR || cd .claude/worktrees/m/t && git checkout -b x`・`cd $TARGET_DIR && cd .claude/worktrees/nonexistent; git checkout -b x`・`cd $TARGET_DIR && cd .claude/worktrees/m/t | cat; git checkout -b x`・`cd $TARGET_DIR && grep -q nomatch README.md && cd .claude/worktrees/m/t; git checkout -b x` のように、実際は主 checkout で git が動く形が OK になった。
- P1-2: 評価器の「破壊的」(`_is_destructive`) は文字列判定 (`DESTRUCTIVE_VERB_RE`。動詞の語が git の後ろのどこかにあれば当たる) より狭く、`git pull --rebase` / `git pull --no-rebase` / `git checkout-index` / `git revert --no-commit` / `git cherry-pick --no-commit` を追わずに OK を出していた。

**不変条件 (実装)**:
1. **cd が確実に効いた** (`_cd_surely_effective`。`_is_plain` の最後に呼ぶ): 素直な形の segment に cd があれば、(a) 最後の git より前に `||` を置かない、(b) 最初の cd から最後の git までの区切りは `&&` だけ、(c) cd はパイプのどちら側にも置かない。満たさなければ素直でない = UNCERTAIN (文字列判定)。cd の行き先が無ければ `&&` で後続が止まるので、存在は確かめない。最後の git の後ろ (`… && git commit || echo fail` / `| tail -5`) は問わない。
2. **集合の食い違いは UNCERTAIN** (`evaluate_by_cwd`): segment の語を全部 (引用の中身も・展開後も) つないだ文字列に `DESTRUCTIVE_VERB_RE` を当てる (文字列判定の集合を含む、より広い集合。手で書き写さず同じ正規表現から導く)。それに当たるのに `_is_destructive` に当たらない git (git 以外の先頭の segment も) が、主 checkout か決まらない場所で動くなら UNCERTAIN。評価器が DENY を足すことはない (文字列判定に参照が無ければ今までどおり OK)。だから誤爆は増えない。
3. 許可リスト (§17.18)・fail-closed・env の停止スイッチ無しはそのまま。

**総当たり** (旧 26e95a0 / #469 80d0945 / 新 lib を importlib で並べ `decide()` に流した。前置き 43 (`||`・`;`・改行・パイプの中の cd・存在しない cd・cd の後の失敗しうる grep / true・`git status ||` の前置き・`git -C` …) × 包み 7 × 動詞 28 (pull --rebase / --no-rebase / -r・checkout-index・revert・cherry-pick・am・apply・restore・rm・引用の中の reset …) + 個別 14 形、cwd 3 通りで 23,730 通り):
- 「#469 = DENY かつ新 = OK」0 件。「#469 = OK かつ新 = DENY かつ旧 = OK」(誤爆) 0 件。「#469 = OK かつ新 = DENY」4,971 件はすべて旧 = DENY (閉じた穴)。
- 「旧 = DENY かつ新 = OK」は意図した 2 形とその変種だけ: `cd $TARGET_DIR && [git log && / grep … &&] cd .claude/worktrees/m/t && git …` (`&&` だけでつないで worktree に入る P3-2。存在しない行き先なら git は動かない) と plan.sh の `--result-file -` のヒアドキュメント。ほかに `cd $TARGET_DIR.bak && git …` (別ディレクトリ。旧の誤爆が直ったもの。§17.18 のレビューで確認済み)。

**テスト**: `scripts/test_main_repo_git_guard.sh` Test 39g (P1-1 の 9 形)・39h (P1-2 の 6 形)。どちらも cwd 3 通りで DENY。39i (worktree の日常の形・#468 で意図した形が OK のまま)。赤の確認: lib を 80d0945 に入れ替えると 249 passed / 45 failed (39g・39h の 15 形 × cwd 3)。

**残るもの**: cd の相対の行き先は `CDPATH` を考えない (既存)。(素の `git pull` は #477 で閉じた = 下の 17.19.1。)


**17.19.1 `pull` を破壊的の集合に入れた (#477)**: 主 checkout (cwd=T / T/scripts) の素の `git pull` / `--rebase` / `--ff-only` / `origin main` 付きは merge・rebase・HEAD と作業ツリーの移動を起こすので、`checkout` 等と同じ集合 (評価器の `_DESTRUCTIVE_SUBCOMMANDS` と文字列判定の `DESTRUCTIVE_VERB_RE`。包含 (§17.19) は両方に足して保つ) に `pull` を足した。主 checkout 出発は §17.22 で DENY、linked worktree の cwd (W / W/scripts)・`cd W && git pull` は今までどおり OK。`git fetch` は集合に入れない (HEAD・作業ツリーを動かさない) ので OK のまま。主 checkout の更新は Director の `scripts/sync-main-checkout.sh` (中は `git fetch origin main` + `git merge --ff-only origin/main`。pull ではない・Bash 1 呼び出しとして呼ぶので中の git は hook を通らない)。手順書で主 checkout の `git pull` を書く箇所 (`knowledge/dispatcher-restart-after-merge.md` の「1. main に fix を pull」の手順・`machine-local-config.md` の手順) は Director / 人間向けで、Director は role で bypass。Worker 向けではない。

### 17.20 cwd 評価器: worktree の中かどうかを `.git` ファイルで決める (F-1。20261209-git-guard-worktree-root t001)

**穴** (#469 のレビュー F-1。旧 26e95a0 = DENY・#469 / #470 (e61bbb3) = OK): `_in_main_checkout` は anchor の `.claude/worktrees` の下を全部「主 checkout の外」とみなしていた。しかし worktree の root でない場所 (`.claude/worktrees` そのもの・`.claude/worktrees/<mission>`・worktree を消した後に残ったディレクトリ) では git は親をたどって主 checkout を見つける。`cd $TARGET_DIR && cd .claude/worktrees/m/t/.. && git checkout -b x`・`cd $TARGET_DIR && cd .claude/worktrees/m/gone && git checkout -b x` (gone は `.git` の無い残り)・`cd $TARGET_DIR && git -C .claude/worktrees checkout -b x`・`cd $TARGET_DIR && cd .claude/worktrees/m/t && cd -P .. && git checkout -b x` が OK になった。cwd がそういう場所のときの素の git も同じ。

**実装**:
1. **判定は `_is_linked_worktree_under(rp, anchor)` の 1 か所** (`_in_main_checkout` だけが呼ぶ): rp が `<anchor>/.claude/worktrees/` の下のディレクトリで、そこから上へたどって最初に見つかる `.git` が「`gitdir: ` で始まる通常ファイル」(symlink は不可) で、それを持つディレクトリが `<anchor>/.claude/worktrees/` の下 (それ自体は含まない) にあるときだけ「外 (= linked worktree の中)」。それ以外の anchor の配下は全部主 checkout。パスの文字列 (`.claude/worktrees/` で始まるか) だけで外とみなす判定は残していない。worktree の下のサブディレクトリ (W/scripts) も上にたどって W の `.git` に当たるので外。
2. **走査は anchor の手前で打ち切る** (anchor の `.git` は主 checkout のもの。ファイルシステムの root までは行かない)。1 回の判定で `lstat` は深さ分 (通常 2〜4 回) と `.git` の先頭 8 バイトの読み 1 回。
3. **言えないときは主 checkout (= DENY の側)。UNCERTAIN にしない**。理由 (誤爆の側の比較): UNCERTAIN は文字列判定に倒れるが、この穴の形は cwd が中間ディレクトリのときの素の git や `cd .claude/worktrees/m/gone && git …` のように**文字列に参照が無い**ので、文字列判定は OK を返す = 穴が残る。DENY にしたときの誤爆は「その位置で git が linked worktree を使わない」場合だけで、それは定義から主 checkout で動く (本物の事故) か、位置が存在しなくて git / cd が失敗する (実害なし) かのどちらか。`.claude/worktrees` の下に置いた入れ子の clone (`.git` がディレクトリ) も主 checkout 扱いになるが、crewvia はそこに clone を置かない。
4. **存在しない cd の行き先** (評価器の cd の追跡。t001 差し戻し 1 で改めた): 行き先がフック時点で無くても**位置はそこに移す**。「cd は失敗するから元の位置のまま」とはみなさない: 同じコマンドの前の段が実行時に行き先を作れば cd は成功し、後ろの git はそこで動く。許可リストの形のまま作れる (`git worktree add` / `git clone` / `git init` / `git submodule add` は途中のディレクトリを作る)。d2acdcc は据え置きにしていたので、cwd=W の `git worktree add -b nb ../../../../newdir/w2 && cd ../../../../newdir && git checkout -b y` (実地では T/.git を使う) が OK だった (e61bbb3 = DENY からの退行)。無い場所は `_is_linked_worktree_under` がディレクトリでないので「言えない」= anchor の配下なら主 checkout (DENY)。`git -C <無い>` も同じ。代償 (誤爆): (a) 行き先が無く `&&` で後ろの git が動かない形 (実害なし。cwd=W からの `cd .claude/worktrees/m/t && git commit` も W の中に無い行き先なのでここに入る。Test 39b の期待を deny に移した)、(b) `cd <無い>; git …` (`;` なので cd が失敗すると git は元の W で動く。**cwd が W / W/scripts の場合に限った説明**で 128 件。cwd が主 checkout T の `cd <無い>; git …` は §17.22 で別に DENY。評価器は cd の成否を知らず、位置は常に移った先 (行き先) にする。行き先がフック時点で無い anchor の配下の場所は「worktree だと言えない」= 主 checkout なので DENY。元の位置 (W) で動く場合は考えない。§17.21 で言い回しを実装に合わせた)、(c) 前の段が W の下に作ったディレクトリ (`git worktree add newsub/w2 && cd newsub && git …` 等。実地では W で動く) と、`git clone` / `git init` が作った別の repo そのもの。(c) を OK にする「一番近い既存の祖先で決める」規則は採らなかった: 前の段の checkout が作る tracked な symlink (`link -> ../../..`) を通る位置を W の中と誤認するため。
5. fail-closed・env の停止スイッチ無し・許可リスト (§17.18)・§17.19 の 2 条件はそのまま。F-2 (symlink と `..`) は範囲外。素の `git pull` は #477 で範囲に入れた (下の 17.19.1)。

**総当たり** (旧 26e95a0 / e61bbb3 / d2acdcc / 新 lib を importlib で並べ、`git worktree add` で作った本物の linked worktree・`.git` の無い残り・中間ディレクトリを持つ fixture で `decide()` に流した。前置き 207 (F-1 の 4 形・`..` の数・`-P` / `-L`・`git -C` の中間 / 残り / `..`・存在しない行き先の `&&` / `;`・日常の形・#468 の意図した形、差し戻し 1 で足した「前の段で行き先を作る」168: `git worktree add` (`-b` あり / なし / `--detach`)・`git clone` (行き先の下 / 行き先そのもの)・`git init` (同)・`git submodule add` × 行き先 7 (相対で T の直下・$TARGET_DIR の直下・`.claude/worktrees/m` の下・中間・W の下) × `cd` / `cd -P` / `git -C`) × git の書き方 4 × 動詞 13 + 個別 7 形、cwd 7 通り (W / W/scripts / `.claude/worktrees` / `<mission>` / 残り / T / 無し) で 58,198 通り):
- 「e61bbb3 = DENY かつ新 = OK」**0 件** (作る前置きを含む)。
- 「旧 = DENY かつ新 = OK」734 件は意図した 2 形とその変種 (`cd $TARGET_DIR && [git log &&] cd .claude/worktrees/m/t && git …` と plan.sh の `--result-file -` のヒアドキュメント)、`cd $TARGET_DIR.bak && git …` (§17.19 と同じ)、と `git worktree add $TARGET_DIR/newdir/w2 && cd $TARGET_DIR/newdir && git <読み取り>` (旧の文字列判定が `$TARGET_DIR` と `worktree add` の同居で DENY にしていた読み取り。e61bbb3 も OK) だけ。
- 作る前置きは前置きごとに新しい fixture を作り、前置き + 読み取りの `git rev-parse --absolute-git-dir` を実際に動かして後ろの git が使う git dir を確かめた (破壊的な動詞は実行しない): 新 = OK で破壊的 git が実際に主 checkout で動くのは `git pull --rebase` の 495 件だけ (e61bbb3 / 旧も OK。下の P3-3 と同じ)。e61bbb3 = OK・新 = DENY で git が主 checkout で動く (閉じた穴) 5,904 件。誤爆 (e61bbb3 = OK・新 = DENY で git が主 checkout で動かない) 8,982 件の内訳は git が動かない 5,094 / 新しく作った別の repo で動く 2,304 / W で動く 1,584 で、どれも上の 4. の (a)〜(c)。
- 作る前置き以外の部分 (d2acdcc からの差分) は 4. の (a) / (b) だけ。前回の実地確認 (d2acdcc の時点): 「e61bbb3 = OK かつ新 = DENY かつ旧 = OK」2,054 件のうち git が linked worktree で動くもの 0 件・動かない 688 件・残りは閉じた穴。今回これに (b) の 128 件 (W で動く) と (a) の分 (動かない) が加わった。

**テスト**: `scripts/test_main_repo_git_guard.sh` の fixture を本物の git repo + `git worktree add` の linked worktree にした (`_mk_git_repo` / `_mk_worktree`。gc.auto=0 / maintenance.auto=false)。Test 39j (F-1 の 4 形と変種 9 形 × cwd 3・cwd が中間 / 残りの素の git 3・cwd=W からの `..` 4・差し戻し 1 の「前の段で行き先を作る」5 形 (`git worktree add` の相対 / `$TARGET_DIR`・`reset --hard`・`git -C`・`git clone`)) は DENY、39k (W と W/scripts での日常の形・#468 の意図した形・cwd=T からの worktree への cd / `-C`・crewvia 本体の worktree) は OK。赤の確認: lib を e61bbb3 に入れ替えると 322 passed / 35 failed (39j の F-1 の 34 件と、意図して deny に移した Test 39b の 1 件)。d2acdcc に入れ替えると 352 passed / 5 failed (作る形の 4 件 (`git -C` の形は d2acdcc でも DENY) と Test 39b の 1 件)。`tests/test_git_decisions_go_through_policy.py` の許可リストの行は `_in_main_checkout` → `_is_linked_worktree_under` に移した (`.claude/worktrees` の文字列を持つ関数が変わったため)。

**残るもの**: F-2 (symlink と `..` の扱い: 評価器は realpath で追うので `cd -L` の論理パスとずれうる)。

### 17.21 cwd 評価器: 主 checkout の git dir を結び付ける git を破壊的に扱う (P3-c。20261209-git-guard-separate-git-dir t001)

**穴** (#471 のレビュー P3-c。旧 26e95a0 / e61bbb3 / #471 (619999b) のすべてが OK。Yuki が fixture で実地確認: 主 checkout T の HEAD が main → y に変わった): cwd=W (`T/.claude/worktrees/m/t`) で `git init --separate-git-dir=../../../../.git scripts && cd scripts && git checkout -b y`。`git init` は `scripts/.git` を「`gitdir: T/.git`」として**実行時に**作る (相対の `--separate-git-dir` は cwd 基準。fixture で確認)。フック時点で `W/scripts` の上にあるのは W の `.git` ファイルなので、評価器は「linked worktree の中」と判定して OK を出していた。文字列判定にも参照が無いので OK。`git -C scripts` の形・anchor の外の行き先 (`--separate-git-dir=$TARGET_DIR/.git /tmp/x && cd /tmp/x && …`) でも同じ。許可リストの動詞だけで、事前の準備なしに作れる。

**洗い出し** (fixture で実際に動かして確かめた。破壊的な動詞は実行していない):

| 形 | git が実際にすること | 扱い |
|---|---|---|
| **`--separate-git-dir` (= あり / なし・省略形 `--sep=` 等・どの位置でも) を伴う `git init` / `git clone` 全部** (#472 差し戻し 2・ユーザー決定) | 行き先に `.git` があれば再初期化して git dir を移し `.git` をファイルに置き換える (主 checkout / その linked worktree なら T/.git が動く)。無ければ `<dir>/.git` を `gitdir: <値>` で作る (値が主 checkout の git dir なら `<dir>` で動く git は主 checkout の HEAD・index を使う) | **常に DENY** (行き先・cwd・前の段・値に関係なく。理由: 前の段が実行時に作る `.git` はフック時点で見えない。`git worktree add --detach $S/nw && git init --separate-git-dir=$S/gd $S/nw` で T/.git が `gitdir: $S/gd` に置き換わった (Yuki の実地)。行き先の状態で決める方式 (差し戻し 1) は、`.git` を作る動詞 (worktree add / clone / init / submodule …) と cd / `-C` の組み合わせで漏れ続ける。anchor が無い (`.cwd` 無し) ときも文字列判定 `string_binds_git_dir` が参照の有無に関わらず DENY = 同じ答え) |
| `git clone --separate-git-dir[=]<anchor の .git> …` | 既存の空でない git dir は git が断る (fatal) | DENY (上の行に含まれる) |
| `git init --bare <anchor の .git>` / `cd <anchor> && git init --bare` | 主 checkout の `core.bare=true` を書く (主 checkout が bare 扱いになる) | DENY (行き先が anchor そのもの・その git dir のときの `git init` は全部) |
| `cd <anchor> && git init --separate-git-dir=<どこでも>` | 既存の repo の再初期化で anchor の `.git` を移し、`.git` をファイルに置き換える | DENY (`--separate-git-dir` の行) |
| **linked worktree からの再初期化**: cwd=W で `git init --separate-git-dir=<どこでも>` / `… ../newgd .`、cwd=W/scripts で `… <x> ..`、cwd=W で `git -C scripts init --separate-git-dir=<x> ..` (#472 差し戻し 1 P1) と、**前の段が行き先に `.git` を作る形** (`git worktree add --detach $S/nw && [cd $S/nw &&] git init --separate-git-dir=$S/gd [$S/nw]`。差し戻し 2 P1) | 行き先 W の `.git` ファイル → commondir の主 checkout の git dir を `<x>` へ移し、**T/.git が `gitdir: <x>` のファイルに置き換わる** (Yuki の実地) | DENY (`--separate-git-dir` の行。差し戻し 1 の「行き先の真下の `.git` を見る」`_existing_dotgit_binds_main` は差し戻し 2 で消した) |
| `git --separate-git-dir=<x> init` (sub の前に置く。git は未知のオプションで断る) | 何もしない | 評価器は UNCERTAIN → 文字列判定で DENY (§17.19 の包含関係を保つため) |
| cwd=W の素の `git init` / `git init --bare` (`--separate-git-dir` 無し) | 再初期化だが T を変えない (Yuki 確認) | OK のまま |
| `git --git-dir=<anchor の .git> --work-tree=<x> init` | 主 checkout の `core.worktree=<x>` を書く | DENY |
| `git --git-dir=<anchor の .git> worktree …` / `… config <core.worktree / core.bare>` | 主 checkout の worktree の登録 / config を変える | DENY |
| `git --git-dir=<anchor の .git> --work-tree=<外> checkout y` | repo は主 checkout (HEAD が動く)。旧評価器は位置を work-tree にしていたので OK だった | DENY (破壊的な動詞の位置に repo と work-tree の両方を見る) |
| `cd <anchor> && git --work-tree=<外> checkout y` | repo は cwd から探される = 主 checkout | DENY (同上) |
| `git config core.worktree <x>` / `core.bare true` / `--unset core.worktree` を主 checkout・**その linked worktree** から | linked worktree の config は主 checkout の `.git/config` と共通。W から打っても T の `core.worktree` が変わる | DENY (読み取り `--get` / `--list` / `get` / `list` は除く。#472 差し戻し 1 P3-2: 書き込みの語 (`--unset[-all]` / `--add` / `--replace-all` / `set` / `unset` …) が無く、位置引数の key の後ろに値が無い形 (`git config core.bare` / `--show-origin core.worktree` / `--type=bool core.bare` / `--local core.bare`) も読み取り = 除く。`--worktree` / `--local` でも値があれば DENY) |
| `git config --file <anchor の .git>/… core.*` | 同上 | DENY |
| 前の呼び出しで作られた `gitdir: <anchor の .git>` の `.git` ファイルの下 (`W/scripts` 等) での破壊的 git | 主 checkout の HEAD・index | DENY (`_is_linked_worktree_under` が `.git` ファイルの指し先も見る) |
| `env git init --separate-git-dir=… ` 等の包み | 行き先を追えない | 文字列判定で DENY (下の 3.) |

**入れなかったもの**:
- `GIT_DIR=<anchor の .git> git …` の前置き: 許可リスト (§17.18) の外 (代入の前置きは素直でない)。評価器は `GIT_DIR` を見れば UNCERTAIN で、答えは従来の文字列判定 (参照が無ければ OK = この PR の前と同じ)。
- `git submodule add` / `absorbgitdirs`: submodule の git dir は共通の git dir の `modules/` の下で、主 checkout の HEAD・index・config の結び付きは変えない。
- `git worktree repair` / `move`: 主 checkout の `.git` はディレクトリで壊れない (repair の対象にならない)。`git worktree remove ; cd` は P3-d (範囲外)。
- `-c core.worktree=<x>` (その 1 回の git の中だけ): config を書かない。動詞が破壊的なら位置の規則で決まる。
- 主 checkout の git dir の外に置いた linked worktree の管理ディレクトリ (`commondir` が主 checkout を指す偽物): 作るにはファイルの書き込み (許可リストの外) が要る。

**実装** (`hooks/lib_main_repo_git_guard.py`):
1. **`_binds_main_git_dir(call, anchors)`** が DENY / UNCERTAIN / None を返し (`--separate-git-dir` 付きの init / clone は値を解決せず常に DENY。差し戻し 2)、評価器は git が先頭の segment ごとに破壊的かどうかの判定より**先に**呼ぶ (DENY は確定・UNCERTAIN は文字列判定へ)。「主 checkout の git dir か」は `_is_main_git_dir` (`<anchor>/.git` の realpath とその中。`.git` が `gitdir:` のファイルなら指し先も) の 1 か所。行き先の相対パスは `-C` を当てた後の位置 (`_GitCall.base`) 基準 (git と同じ)。値が展開できない・cwd が無くて相対なら UNCERTAIN。結び付ける先が主 checkout の git dir でない (独立の repo) なら None = 今の答えのまま (主 checkout の中で作っても)。
2. **`_git_effective_dir` は `_GitCall` を返す**: 破壊的な動詞の位置は `places` = repo (`--git-dir` があればその持ち主、無ければ `-C` 後の位置) と work-tree (指定されたとき) の両方。#472 差し戻し 1 (P3-1): 決まらない位置は `None` の要素として残し、**決まった位置が 1 つでも主 checkout なら DENY**、決まらない位置があって主 checkout が無ければ UNCERTAIN (`.cwd` 無しの `git --work-tree="$TARGET_DIR" checkout -b y` は repo が決まらなくても work-tree が主 checkout = DENY。b176432 は places 全体を None にして UNCERTAIN → 文字列判定 (引用で参照が消え OK) だった)。`-C` が決まらなければ後ろの相対パスも決まらない (古い位置を基準にしない)。
3. **文字列判定にも「結び付け」を足した** (`string_binds_git_dir`: segment に git があり、`--separate-git-dir` の前方一致 (4 文字以上。`--set-upstream` は当たらない) か、`config` + `core.worktree` / `core.bare` で読み取りの語が無い)。評価器が行き先を決められないとき (.cwd 無しの相対・包み `env git …`・展開) にだけ効き、参照の有無に関わらず DENY。§17.19 の「文字列判定の集合を含む」関係: git が先頭の segment では評価器自身が同じ語を `_binds_main_git_dir` で行き先まで確かめる (git は init / clone 以外に `--separate-git-dir` を受け付けず、config の判定は同じ語) ので食い違いの印に足さない。git でない先頭の segment に当たれば UNCERTAIN (= 文字列判定の DENY)。
4. **`_is_linked_worktree_under` (「worktree の中か」の 1 か所のまま)** は `.git` ファイルの指し先も読む: 主 checkout の git dir そのもの、またはその中の `worktrees/<名前>` 以外を指していれば False (= 主 checkout)。読めなければ False。主 checkout の git dir の外 (独立の repo) を指すなら今までどおり True。2 回に分けた形 (前の呼び出しで `git init --separate-git-dir` だけ、次の呼び出しで `cd scripts && git checkout`) を閉じる。
5. fail-closed・env の停止スイッチ無し・許可リスト (§17.18)・§17.19 の 2 条件はそのまま。Worker の日常の形 (#471 の Test 39k・review の作法の `git worktree add --detach <scratchpad> && cd … && git log`) は OK のまま。

**総当たり** (旧 26e95a0 / #471 の merge 後の main (619999b) / 新 lib を importlib で並べ、本物の linked worktree を持つ fixture で `decide()` に流した。前置き 308 (`--separate-git-dir` の書き方 4 (`=` あり / なし / `--sep=` / `--separate-git=`) × 行き先 9 (W 基準 / W/scripts 基準の相対・`$TARGET_DIR/.git`・`${TARGET_DIR}/.git`・絶対・独立の `/tmp/zz.git`・`../zz.git`・`$TARGET_DIR`・絶対の T) × 形 6 (init の行き先あり / なし / 外・`git -C scripts init`・clone・`env` の包み) と、行き先 9 × 8 形 (`init --bare` / `init <r>` / `--git-dir=<r>` と init / checkout / worktree add / config・`config --file`・`-C <r> status`)、日常の形と個別 20) × 後ろ 6 (無し・`&& cd scripts && git checkout -b y`・`&& git -C scripts checkout -b y`・scratchpad の worktree で `git log`・`git commit`・`git status`) × cwd 4 (W / W/scripts / T / 無し) = 7,392 通り):
- 「main = DENY かつ新 = OK」**0 件**。
- 「main = OK かつ新 = DENY」3,489 件 (前の段の形で 261 種) を全部分類した: A. `env` の包みの `--separate-git-dir` 36 種 / B. `--separate-git-dir` が主 checkout の git dir を指す (と、cwd が無く相対で決められない) 180 種 / C. `git init` の行き先が主 checkout・その git dir 16 種 / D. `--git-dir=<主 checkout の git dir>` と init / worktree / config / checkout 17 種 / E. config の core.worktree / core.bare の書き込み 11 種 / F. `--work-tree` だけ外へ (repo は主 checkout) 1 種。日常の形 (`git commit` / `push -u` / `push --set-upstream` / `fetch && merge` / `checkout -b` / `worktree add --detach <scratchpad> && cd && git log` / `git init /tmp/x` / `git clone . /tmp/c` / `config user.name` / `config --get`) は 1 件も入っていない。誤爆として残るのは cwd が無いときの「独立の repo への相対 `--separate-git-dir`」(文字列判定。hook は常に .cwd を渡す) と `env` の包みだけ。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 40 (上の形とその変種: 相対 (W / W/scripts / 無しで指す深さを変える)・`$TARGET_DIR` / `${TARGET_DIR}` / 絶対・`=` あり / なし・`--sep=`・`git -C`・clone・`init --bare`・`--git-dir` と init / checkout / worktree / config・`config --file`・`env` の包み × cwd W / W/scripts / T / 無し、W / W/scripts / T からの config の書き込み、cwd=T の `git init` / `git init --bare`、`gitdir: <TARGET_DIR>/.git` の `.git` ファイルの下の破壊的 git) は DENY、Test 40b (独立の repo を作る init / clone・`config --get` / `user.name`・`push -u` / `--set-upstream`・scratchpad への `worktree add --detach && cd && git log`・plan.sh の `--result-file -` のヒアドキュメントの説明文・主 checkout の git dir でない `--separate-git-dir`) は OK。hook は何も実行しない (fixture の HEAD が main のまま・`scripts/.git` が作られない) ことも確かめる。赤の確認: lib を #471 の merge 後 (619999b) に入れ替えると 88 件落ちる (全部 Test 40)。

**残るもの**: P3-d (`git worktree remove ; cd`)。`GIT_DIR=` の前置き (許可リストの外・文字列判定の答えのまま)。

#### 17.21.1 差し戻し 1 (#472 の t002 レビュー・head b176432)

- **P1**: linked worktree の中での `git init --separate-git-dir=<どこでも>` が主 checkout の git dir を移す (上の表の「linked worktree からの再初期化」)。原因は init の行き先の検査が「anchor そのもの・主 checkout の git dir」だけで W を見ていなかったこと。`_existing_dotgit_binds_main` を足し、`--separate-git-dir` 付きの init でだけ行き先の真下の `.git` を見る (「worktree の中か」の判定 `_is_linked_worktree_under` とは別の問い = 「この `.git` を移すと主 checkout の git dir が動くか」。系統は増やしていない)。
- **CI の赤** (Test 40 の fixture 検査): `rev-parse --abbrev-ref HEAD` が文字列 `main` であることを見ていた。CI の git は `init.defaultBranch` が未設定で branch 名が `master`。手元で `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=init.defaultBranch GIT_CONFIG_VALUE_0=master` を付けて 479 passed / 1 failed を再現 → テスト前に `symbolic-ref HEAD` と commit を記録して比べる形に直し、同じ条件で緑。他に branch 名の仮定は無い。
- **P3-1** / **P3-2**: 上の実装 2. と表の config の行。文字列判定 (`string_binds_git_dir`) の config も評価器と同じ `_config_writes_binding_key` で読み取りを除く (§17.19 の包含関係は「同じ集合」で保つ)。
- **総当たり** (旧 26e95a0 / 619999b / 新 lib。fixture は本物の主 checkout T・linked worktree 2 つ・`scripts/` 付き。前置き 72 (P1 / P3-1 / P3-2 の形・日常の形・#471 の形) × 後ろ 6 × cwd 4 = 1,728 通り): 「619999b = DENY かつ新 = OK」**0 件** (26e95a0 比でも 0 件)。「619999b = OK かつ新 = DENY」459 件はすべて §17.21 の表の結び付けの形 (P1 の再初期化・`--separate-git-dir` が主 checkout の git dir・`init` の行き先が主 checkout・`--git-dir=<主 checkout>`・config の書き込み・cwd=T の `--work-tree=<外>`・`env` の包み) と、cwd 無しで行き先が相対の init / clone の文字列判定。日常の形 (status / log / commit / push -u / fetch && merge / scratchpad への worktree add --detach && cd && log / init /tmp/x / clone . /tmp/c / config user.name / config --get・key だけの読み取り) は 3 版とも OK。
- **赤の確認**: lib を b176432 に入れ替えると Test 41〜43 が 32 件落ちる (cp 退避 → 戻して cmp で一致)。

#### 17.21.2 差し戻し 2 (#472 の t002 の 2 回目のレビュー・head 2657ac6。最後の周)

- **P1**: 前の段が行き先に `.git` を作ってから `init --separate-git-dir` で主 checkout の git dir を移す (cwd=W の `git worktree add --detach $S/nw && git init --separate-git-dir=$S/gd $S/nw` / `… && cd $S/nw && git init --separate-git-dir=$S/gd`。Yuki の実地で T/.git が `gitdir: $S/gd` に置き換わった)。原因は `_existing_dotgit_binds_main` がフック時点の行き先の `.git` を見ていたこと。
- **方式を変えた (ユーザー決定)**: `--separate-git-dir` を伴う `git init` / `git clone` は**常に拒否**。行き先の状態で決める方式は、`.git` を作る動詞と cd / `-C` の組み合わせで漏れ続けるため。`_existing_dotgit_binds_main` と init の分岐の `has_sep` を消した (判定の系統は減った)。値・行き先・cwd を解決しない (展開できない値 `"$X"` も DENY)。文字列判定 `string_binds_git_dir` は元から「git のある segment に `--separate-git-dir` の前方一致」で参照の有無に関わらず DENY だったので、anchor が無い場合 (`.cwd` 無し) も同じ答え。§17.19 の「含む」関係: git が先頭で sub が init / clone / config 以外の segment (`git --separate-git-dir=x init` 等) に文字列判定の結び付けが当たれば評価器は UNCERTAIN (= 文字列判定の DENY)。
- **誤爆として受け入れたもの**: 独立の新しい repo を作る `git init --separate-git-dir=<scratchpad>/x.git <scratchpad>/x` (差し戻し 1 までは OK)。Worker の日常の形には無い。
- **変えなかったもの**: `--git-dir` / `GIT_DIR` / `core.worktree` / `core.bare` / `--work-tree` の答え (差し戻し 1 のまま)。素の `git init` / `git init --bare` / `git clone <url> <dir>` は OK のまま。
- **総当たり** (旧 26e95a0 / 619999b / 2657ac6 / 新 lib。fixture は本物の主 checkout T・その linked worktree W・`scripts/`。前置き 236 (`--separate-git-dir` の書き方 4 × 値 6 (絶対の scratchpad・相対・`$TARGET_DIR/.git`・主 checkout の git dir への相対・独立の `/tmp/zz.git`) × 形 9 (init の行き先なし / 絶対 / `.`・`git -C scripts init`・clone・P1 の 2 形・`git init` で作った行き先・`env` の包み) と日常の形と結び付けの形 20) × 後ろ 4 × cwd 4 = 3,776 通り): 「619999b = DENY かつ新 = OK」**0 件** (26e95a0 比・2657ac6 比でも 0 件)。「619999b = OK かつ新 = DENY」の (cwd, 前置き) 822 組は `--separate-git-dir` の形 816 と、差し戻し 1 までに意図して DENY にした形 (`config core.worktree <x>` の 4 組・cwd=T の `git init` / `git init --bare`) 6。「2657ac6 = OK かつ新 = DENY」368 組は全部 `--separate-git-dir` の形。日常の形 (status / log / commit / push -u / `--set-upstream` / fetch && merge / checkout -b / scratchpad への worktree add --detach && cd && log / init `<dir>` / init --bare `<dir>` / clone . `<dir>` / config user.name / config --get / key だけの読み取り / `log --grep=separate-git-dir`) は W / W/scripts で 1 件も DENY にならない。
- **テスト**: Test 44 (P1 の 2 形と変種 (`git -C` / clone / init で作った行き先) × cwd W / W/scripts・書き方の変種 (= あり / なし・`--separate-git=`・位置・相対 / 絶対・clone・展開できない値・sub の前) × cwd W / T / 無しは DENY、日常の形は OK)。Test 40b / 41 の「独立の repo への `--separate-git-dir` は OK」を DENY に移した。`init.defaultBranch=master` でも 629 passed。赤の確認: lib を 2657ac6 に入れ替えると 40 件落ちる (cp 退避 → 戻して cmp で一致)。

#### 17.21.3 包み + 引用の中の結び付けの語 (#472 レビューの P2。20261210-git-guard-wrapped-quoted t001)

- **穴**: cwd=W で `env git init "--separate-git-dir=$S/gd" .` / `nice git …` / `env git clone '--separate-git-dir' …` / `env git config "core.worktree" /x` が OK だった。評価器は包みで UNCERTAIN を返し、`_decide_by_string` は結び付けの検査を `mask_quotes` 後の文字列に当てるので、引用の中の語が消えていた。
- **方式**: 結び付けの語の検査だけ、引用符・バックスラッシュを**剥がした**文字列にも当てる (`string_binds_git_dir_unquoted`)。判定の系統は増やさない (評価器が答えを出せず文字列判定に来たときだけ。DESTRUCTIVE_VERB_RE と参照の検査の引用の扱いは変えない)。対象は (a) git の前に代入以外の語がある segment (包み: env / nice / command / exec / time / timeout / nohup / sudo / VAR= + env …) は segment 全体を `string_binds_git_dir` に、(b) git が先頭の segment は sub より前の `-` の語だけ (`git "--separate-git-dir=x" init`)。sub より後ろの語は引数の値なので見ない。
- **誤爆を避けるもの**: git が先頭の `git commit -m "… --separate-git-dir …"` / `git log --grep=separate-git-dir` は評価器の答え (OK) のまま。包みの先の本物の head が `echo` / `printf` / `grep` 等の文字を出すだけの語 (`_TEXT_ONLY_HEADS`) の segment は見ない。**受け入れた誤爆**: 包み + 値として出る形 (`env git commit -m "… core.worktree …"`) は DENY。
- **やらなかったもの (#472 P3 の展開・alias の値)**: `X=--separate-git-dir; git init $X=…` / `$(echo …)` / バッククォート / `${IFS}` / `git -c 'alias.i=init --separate-git-dir=…' i`。「init / clone の segment に展開できない語があれば DENY」は `git init "$DIR"` `git clone "$URL" "$DEST"` など日常の形を誤爆させるのでやらない。残る。
- **総当たり** (1334cda / 新 lib。包み 12 × 本体 19 × 引用 3 × cwd 4 (無し・W・W/scripts・主 checkout) = 2,736 通り): 「1334cda = DENY かつ新 = OK」**0 件**。「1334cda = OK かつ新 = DENY」は全部、包み (env / env -i / nice / timeout / sudo / VAR=1 env 等) + 引用付き init・clone の `--separate-git-dir`、包み + 引用付き config の core.worktree / core.bare、包み + `commit -m "… --separate-git-dir …"` (受け入れた誤爆)。日常の形 (status / log / push / config user.name / config --get / init・clone に語なし / scratchpad への worktree add --detach && cd && log / 先頭 git の commit -m に語 / echo "git init --separate-git-dir=x") は 1334cda と同じ。
- **テスト**: scripts/test_main_repo_git_guard.sh の Test 45。赤は 1334cda の lib に入れ替えて 227 件落ちることで確認 (cp 退避 → 戻して cmp)。

#### 17.21.4 文字列判定・heredoc・source の読み方をシェルに揃える (#473 / #474 のレビューで出た小さな穴。20261210-git-guard-string-judgement-fixes t001)

不変条件は「評価器と文字列判定が同じ正規化後の文字列を見る・読めないものは DENY の側・判定の系統を増やさない」。**1〜7 の番号は task の番号**。

1. **heredoc の本文の読み方 (#474 P2)**: `cd W && git commit -m "$(cat <<'XX'` / `msg` / `XX` / `cd ../../../.. && git checkout -b y` / `XX` / `)"` を、シェルは最初の `XX` でヒアドキュメントを閉じ、残りを置換の中のコマンドとして動かす。`_RULE_SAFE_SUBST_RE` の本文は `(?:.*?\n)??` (re.S) で最初の区切り語の行で止まらなかった。本文を「区切り語の行 (`<<-` ならタブを除く) でない行の並び」(`(?:(?!区切り語\n)[^\n]*\n)*`) にし、**最初の区切り語の行の後が空白と `)` だけでなければ安全な置換でない** (= `substs` に数えて規則の OK を出さない)。`_tokenize` の heredoc (`pending_heredocs`) は元から「最初に `line == delim` になる行で終わる」読み方で、同じ規則。正しい `$(cat <<'EOF' … EOF)` の commit は OK のまま。
2. **source `.crewvia-env` の条件 (#474 P3)**: `after_cd` は cd のたびに戻るので、`cd W && git checkout HEAD -- .crewvia-env && cd . && source .crewvia-env && …` が通った (git が .crewvia-env を書き換えた後を source する)。`_rule_chain_ok` に `file_writer_seen` を足し、**先頭から source までに git / gh / plan.sh の段が 1 つでもあれば断る** (cd では戻さない。task は「最初の cd から」と書いたが、`git -C W checkout HEAD -- .crewvia-env && cd W && source …` も同じ穴なので先頭からにした = 厳しい側)。日常の `cd W && source .crewvia-env && git …` は OK のまま。
3. **評価器が UNCERTAIN のときの git が先頭の segment (§17.21 の穴)**: cwd=W で `git init "--separate-git-dir=T/.git" <s>/n; echo $(git log -1)` / `git config 'core.bare' true; echo $(git log -1)` が OK だった。置換があると評価器は早く UNCERTAIN を返し、`string_binds_git_dir_unquoted` は「先頭が git の segment は評価器が見た」とみなして sub より前の語しか見なかった。`_decide_by_string` は評価器が OK を言わなかったときだけ来るので、**先頭が git の segment でも、`init` / `clone` / `config` の語があれば segment 全体を `string_binds_git_dir` に当てる**。sub が他 (commit・log …) の segment は引数の値なので見ない (評価器が OK を出す形は来ない = 答えは変わらない)。許容した誤爆: 置換があって評価器が決められず、`git commit -m "init --separate-git-dir"` のように `init` の語と結び付けの語が両方ある commit。
4. **包みの option の値を命令と読んだ (#473 P3-b / #474 r3)**: `env -u cat git init "--separate-git-dir=…" .` は `cat` を本物の命令と読み、説明文の受け手として飛ばしていた。**`_WRAPPER_OPTS`** に包みごとの (値を取る短い option・値を取る長い option・値を取らない option) を置き、`_wrapper_real_head` が option とその値を飛ばした本物の命令を返す (`-uNAME` / `--unset=NAME` の付けた形も。`timeout` の最初の位置引数 (時間) も)。**表に無い option は読めない = 説明文の受け手とみなさない = 結び付けの語を検査する (DENY の側)**。表は `_WRAPPER_WORDS` の全部の包み (env / nice / command / builtin / exec / time / timeout / nohup / sudo / xargs / ionice) を持ち、Test 48 が集合の一致を確かめる。逆に `env -u FOO echo "git init --separate-git-dir=x"` のように値を飛ばした先が説明文の受け手なら見ない (DENY → OK の 300 件はこの形と gh だけ)。
5. **ANSI-C / ロケールの引用 (#473 P3-d)**: `strip_quote_chars` が `$'…'` / `$"…"` の `$` を残していたので `$'--separate-git-dir=x'` の語が `$--separate-git-dir=x` になり見えなかった。`$` を引用符の前なら剥がす。**やらないもの**: `$'\\x67it'` のように escape で語 (`git` / オプション名) を作る形 (展開できない値と同じ扱い。§17.21.3 の「やらなかったもの」)。
6. **行継続 (#473 P3-a)**: `env git init \<改行> --separate-git-dir=x .` は文字列判定が改行で segment に割る (`_SEGMENT_SPLIT_RE`・`DESTRUCTIVE_VERB_RE` の `[^|;&\n]*`) ので語が別の segment に離れた。`join_line_continuations` は「バックスラッシュ + 改行」を取り除いた形を作る (シングルクォートの中は文字のまま・`\\` の直後の改行は継続でない)。**ただしシェルは、コメントの中 (`git status # x \` の次の行は命令として走る) と、引用された区切り語のヒアドキュメントの本文 (`<<'XX'` の本文の `msg \` の次の行が `XX` なら、そこで本文が閉じる) では取り除かない**。attempt 1 は `decide` の最初で結合した形だけを判定したので、`git status # x \` + 改行 + `git checkout -b y` (cwd=T) が 1 行のコメントに飲まれて OK になった (main = DENY からの退行・差し戻し 1 の 1・2)。**`decide` は結合しない形と結合した形の両方を同じ判定 (`_decide_one` = 評価器 + §17.22 + 文字列判定) に通し、どちらかが DENY なら DENY** にした。読み方を新しく作らない (コメント・heredoc の文脈を見分ける走査を足さない)・fail-closed。結合しない形の答えは継続を扱う前 (f0f4961) と同じ読み方なので、この合成で main = DENY → OK になる形は無い。評価器 (`_tokenize`) と文字列判定は、それぞれの回で同じ文字列を見る。
7. **gh の `--body` の誤爆 (#473 P3-c・任意)**: **やらない**。attempt 1 は `gh` を `_TEXT_ONLY_HEADS` (文字列判定の `string_binds_git_dir_unquoted` と §17.22 の `_may_run_destructive_git` が共有する集合) に足したが、gh は `gh alias set --shell NAME '…'` / `gh alias set NAME '!…'` で引数の文字列をシェルで実行できる (awk の `system()` と同じく説明文の受け手ではない)。cwd=W で `gh alias set --shell zz 'git init --separate-git-dir=T/.git <s>/n' && gh zz`・cwd=T で `gh alias set --shell zz 'git checkout -b y' && gh zz` が OK になった (main = DENY からの退行・差し戻し 1 の 4)。集合から外して元に戻した (両方の検出が同じ集合を見るので両方戻る)。`gh pr create --body "git init --separate-git-dir=x"` の誤爆は `--body-file` で避けられるので許容する。**範囲外で見つけたもの**: `gh alias set zz '!git init --separate-git-dir=T/.git n' && gh zz` は main (f0f4961) でも OK (`!git` が git の語に見えない)。この PR の前からの穴で、退行ではない。

**総当たり** (差し戻し 1 の後に流し直した。f0f4961 (main) / 97f90e9 (attempt 1) / 新 lib を importlib で並べ、本物の linked worktree と `.crewvia-env` を持つ使い捨ての fixture で `decide` を呼ぶ。命令 7,707 通り × cwd 5 (T / T/scripts / W / W/scripts / 無し) = 38,535 判定。軸: heredoc (前置き 3 × 引用 3 × `<<` / `<<-` × 本文 5 (`\` で終わる行・途中の `\` 改行を含む) × 後ろ 5 × 区切り語の 2 回目) / コメント + 行継続 (`# x \`・`#\`・`# it's \`・`# x \\` 等 × 前置き 4 × 後ろ 7) / 行継続 (前置き 5 × 本体 8 × 位置全部) / 包みの option (包み 31 × 本体 11) / `$'…'` `$"…"` / source `.crewvia-env` (段 13 種の 2〜4 個の並び) / gh (alias set --shell・`!`・pr create --body 等 12) / 日常の形 16):
- 「main = DENY かつ新 = OK」**36 判定**: 全部、値を飛ばした先の本物の命令が説明文の受け手 (`env -u FOO echo …` / `env -C . printf …` / `timeout -s KILL 5 echo …`)。意図した変更 (4)。gh の分 (attempt 1 の 7) は無くなった。
- 「main = OK かつ新 = DENY」を全部分類した: heredoc 304 (240 は最初の区切り語の行の後にコマンドがある形 = 1。**64 は受け入れた誤爆**: cwd=T で `cd W && git commit -m "$(cat <<'XX'` / `msg \` / `XX` / `)" && git checkout -b y` のように、引用された区切り語の本文の**最後の行が `\` で終わる** commit の後ろに git が続く形。結合した形では `msg XX` がつながって本文が閉じず、評価器が決められないので §17.22 が DENY にする。cwd=W では OK のまま) / 包みの option 276 (option の値を命令と読んでいた形・読めない option) / `$'…'` 178 (`$'…'` `$"…"` と、cwd=無しの `git config 'core.bare' true` = 3) / 行継続 86 (全部、継続で離れていた結び付けの語) / source 36 (全部、source の前に git / gh / plan.sh の段がある) / コメント 5 (cwd=無しの `true # it's \` + 改行 + `git config core.bare true`。コメントの中の `'` を main は引用の始まりと読んで次の行を見落としていた = 正しい DENY)。
- 97f90e9 との比較 (「97f90e9 = OK かつ新 = DENY」): コメント 330 (差し戻し 1 の 1)・heredoc 96 (全部、引用 heredoc の本文に `\` 改行がある形 = 差し戻し 1 の 2)・gh 36 (差し戻し 1 の 4)。「97f90e9 = DENY かつ新 = OK」は 0。
- **日常の形 (status / log / push の継続 / 本文に `\` がある heredoc の commit / `cd W && source .crewvia-env && git …` / plan.sh done の `--result-file -` / scratchpad への worktree add --detach / `git status # note` 等) は 3 版とも同じ答え (変化 0 件)**。
- **受け入れた誤爆 (#475 P3-2)**: cwd=T で plan.sh done の引用 heredoc (`--result-file - <<'EOF'`) の本文の**最後の行が `\` で終わり**、本文に破壊的な git の語がある形も DENY (結合した形では本文が閉じず、評価器が決められないので §17.22 が DENY にする)。Result の最後の行を `\` で終わらせない。cwd=W では OK のまま。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 48 (1〜7 の形と変種 × cwd W / W/scripts / T / T/scripts / 無し。差し戻し 1 のコメント・引用 heredoc の `\`・gh alias set --shell / `!` の形。日常の形が OK のまま)。赤は f0f4961 の lib・97f90e9 の lib (差し戻し 1 の形で 15 件) に入れ替えて落ちること (cp 退避 → 戻して cmp)。`init.defaultBranch=master`・`env -u CREWVIA_REPO_ROOT` でも緑。

**範囲外で見つけたもの**: cwd=W で `cd W && git commit -m "$(cat <<'XX' … XX` の後ろ (置換の中) に `cd ../../../.. && git checkout -b y` がある形 (1 の形を cwd=W から) は、文字列判定の「主 checkout への参照が無い」で OK のまま (出発点が主 checkout でないとき §17.22 は効かず、相対の `cd` は文字列判定が追わない。置換の中の相対 cd は 1 の前から存在する穴で、1 の修正で cwd=T の答えだけが DENY になった)。置換の中の相対 `cd` を評価器が追う案は別 task。(→ §17.23 で閉じた)

### 17.22 cwd 評価器: 出発点が主 checkout の破壊的 git は、評価器が OK を言い切れなければ DENY (P3-d。20261210-git-guard-cd-target-removed t001)

- **穴**: cwd=T (主 checkout) で `git worktree remove --force W; cd W; git checkout -b y`。前の段が cd の行き先を消す (フック時点では W は在る = 評価器は W を worktree と読む)。`;` があるので §17.18 の許可リストの形にならず UNCERTAIN → 文字列判定 (参照が無ければ OK)。実行時は cd が失敗し、git が T で動いて主 checkout の HEAD が動く。
- **経緯**: 最初の版 (14922ea) と差し戻し 1 (22ad7df) は「cd の後の区切りが `&&` だけでない」形を数えて塞いだ (`_cd_may_fail_before_git`)。2 回目のレビューで、評価器が `start_main` / `cd_risk` を計算する**前に** UNCERTAIN を返す経路 (`GIT_DIR=` 等の前置き・コマンド置換の中の git・読めない) と包み (`env` / `nice` / `timeout` / `bash -c` / `eval` …) が漏れていた (`…; cd W; git checkout -b "$(git rev-parse --short HEAD)"`・`…; cd W; GIT_DIR=.git git checkout -b y`・cwd=T の `env git checkout -b y`)。形ごとに塞ぐ方式では漏れ続けるので、**ユーザーが方式を決定**: 主 checkout 出発の破壊的 git は評価器が OK を言い切れなければ DENY。
- **規則** (`decide` の 1 か所。`evaluate_by_cwd` の答えが UNCERTAIN のときの最後の段): (1) 出発点が主 checkout (`_starts_in_main_checkout` = `.cwd` が絶対パスで `_in_main_checkout`。「worktree の中か」は `_is_linked_worktree_under` の 1 か所のまま)、(2) 破壊的な git がありうる (`_may_run_destructive_git`)、(3) 評価器を `rule_view=True` で呼び直しても OK にならない —— の 3 つが揃えば DENY。揃わなければ今までどおり文字列判定。だから答えは DENY の側にしか動かず、出発点が主 checkout でない (W / W/scripts / `.cwd` 無し) 答えは 1d2bfb9 と同じ。§17.22 の旧実装 (`start_main` / `cd_risk` / `_cd_may_fail_before_git`) は消した (`;` の後ろの git は `_cd_surely_effective` が素直な形にしない → UNCERTAIN → この規則で DENY になるので、別の系統は要らない)。fail-closed・env スイッチ無し。
- **破壊的な git がありうるか** (`_may_run_destructive_git`。語は評価器と同じ `_tokenize` で読む。集合は §17.19 の `DESTRUCTIVE_VERB_RE` と評価器の `_is_destructive`):
  - 読めない (引用符の未閉じ等) か、segment の先頭の語が決まらない (`G=git; $G checkout -b y`) → ありうる。
  - 先頭が git: `_is_destructive` か、サブコマンドまでの語 (`git -c alias.co=checkout co -b y`) が `DESTRUCTIVE_VERB_RE` に当たるか、サブコマンドの語とそれより前の語 (値を取るオプションの値) に決まらない語がある (`git $SUB -b y`・`git "$SUB"`・`git ${SUB}`・`S=checkout; git $S`・`git ch$X`・`git -C . $SUB`・`git -c $K co`。差し戻し 3 の 2。先頭の語が決まらない `$G checkout` と同じ理由)。サブコマンドより後ろの語は引数の値なので見ない (`git log --grep=checkout`・`git commit -m "…"`。§17.21.3 の `string_binds_git_dir_unquoted` と同じ扱い)。置換を含む segment だけは語を全部見る。
  - 先頭が説明文の受け手 (`_TEXT_ONLY_HEADS` から引数の文字列を実行できる `_EXEC_CAPABLE_TEXT_HEADS` = awk (`system()`)・sed (`e`)・rg (`--pre`)・ugrep (`--filter`)・man (`-P`)・less (`!`) を除いたもの、と `plan.sh`): 出力をパイプに流さず・ファイルに書かず・置換を含まなければ見ない (`plan.sh done … "git checkout は禁止"`・`echo "git checkout"`)。除いた 6 つは包みと同じ扱い (差し戻し 3 の 1)。`_TEXT_ONLY_HEADS` そのもの (§17.21.3 の文字列判定が使う) は変えていない。
  - それ以外の先頭 (包み・`bash -c` / `sh -c` / `eval` / `xargs` …): git の語が 1 つでもあれば (境界に `- . _` を含めない。Test 39d) ありうる。包みの中の git は行き先も動詞も追えない。
  - シェルに渡るヒアドキュメントの本文は `_tokenize` が読み飛ばすので、ヒアドキュメントがあれば元の文字列にも `DESTRUCTIVE_VERB_RE` を当てる。
- **rule_view と規則の門 `_rule_chain_ok`** (規則の (3) だけで使う。答えそのものには使わない。差し戻し 3 で作り直した): 評価器の追跡 (破壊的な git は全部 linked worktree の中・主 checkout か決まらない位置なら DENY / UNCERTAIN) はそのまま。最後の OK の門だけが §17.18 の `_is_plain` から `_rule_chain_ok` に替わり、GIT_* と置換の早い UNCERTAIN を通らない (門が断る)。門は**評価器と同じ `_tokenize` の語と、tokenize が同じ読み方で拾った事実** (`_Parsed.substs` / `heredoc_unsafe` / `redir_words`) だけを見る (別の読み方を作らない)。差し戻し 2 の rule_view (`_plain_segments` の置換の語・引用 1 つの語の読み替え) は消した (tokenize は `"cd"` も `cd` と読むので要らない)。
  - **置換**: `_RULE_SAFE_SUBST_RE` に当たる置換だけを許す。(a) 読み取りだけの git の置換 (`$(git rev-parse|describe|merge-base|rev-list <裸の語>…)` とバッククォート。`-c` / `-C` 不可)、(b) 区切り語を引用した cat のヒアドキュメント `$(cat <<'EOF'` … `EOF` `)` (Claude Code の既定の commit の書き方。区切り語の行の後は空白と `)` だけ)。tokenize がこれを丸ごと 1 つの決まらない語の一部として読む (引用の中か外かはシェルと同じ読み方で決まる。`'$(cat <<'EOF'…'` のように単引用の中にあるものは置換ではなく、中の `; git checkout` は段として見える)。それ以外の置換が 1 つでもあれば門は断る。
  - **ヒアドキュメント**: 区切り語が引用されていれば本文は見ない (`git commit -F - <<'EOF'`。`<<\EOF` も引用。tokenize の区切り語の読みを直した: 以前は `\EOF` を区切り語にして本文がコマンドの最後まで続いていた)。引用されていない本文に `$` `` ` `` `\` があるか、本文が終わらなければ断る。
  - **リダイレクト**: 引用の外の `<` `>` を含む語は `N>&M` と `>/dev/null` (`2>` `&>` `>>`) だけ。ファイルへの書き出し (`echo x > .git`) は断る。サブシェル `( )`・`{ }`・`&` (背景) は断る。
  - **cwd を動かさない段** (cd から破壊的な git まで `&&` だけでつながる間に置ける段。各段の前置きの代入は名前が `_RULE_BAD_ASSIGN_RE` (GIT_* / CDPATH / PATH / HOME / PWD / OLDPWD / IFS / ENV / BASH_ENV / SHELLOPTS / BASHOPTS / PROMPT_COMMAND / BASH_FUNC_* / LD_*) でないものだけ。値は問わない):
    | 段 | 許す条件 | cwd を動かさない根拠 |
    |---|---|---|
    | `cd <決まった行き先>` | `-P` / `-L` と行き先 1 つ。`-`・変数・置換は不可 | 位置は評価器が追う (cd そのもの) |
    | `export NAME[=値]…` / `NAME=値` だけ | 名前が上の表に無い | 変数を置くだけ。git の対象・cd の行き先を変える名前は断る |
    | `source .crewvia-env` / `. .crewvia-env` | 引数がちょうど `.crewvia-env`・前置きの代入なし・cd の直後 (間に代入・export・読み取りコマンドしか無い)・**先頭から source までに git / gh / plan.sh の段が 1 つも無い (cd では戻さない。20261210-git-guard-string-judgement-fixes t001)**・その位置が主 checkout でない・ファイルが `export CREWVIA_<名前>=<shlex.quote の値>` の行だけ (`_crewvia_env_only_exports`。symlink・通常ファイルでない・4KB 超・読めない は断る) | plan.sh pull が `shlex.quote` で書く export 3 行だけのファイル (scripts/plan.sh の `env_text`)。中身はフックのたびに読んで確かめるので、書き方が変わる・誰かが書き換えると門が断る (DENY の側)。任意のファイルは cd しうるので許さない。cd の直後に限るのは、間の git / plan.sh がファイルを作り直しうるから。git / gh / plan.sh の段を 1 つでも通ったら (間に `cd .` を挟んでも) 断る: `cd W && git checkout HEAD -- .crewvia-env && cd . && source .crewvia-env` はファイルを git が書き換えた後を読む |
    | git (`git` か絶対パス) | サブコマンドより前は `-C <決まった語>` と `--no-pager` / `-P` / `--no-optional-locks` だけ、サブコマンドは決まった英小文字の語。引数は問わない (`commit -m "$(cat <<'EOF'…)"`・`checkout -b "task/$X"`・`-F -`) | git はシェルの cwd を動かさない。場所を変える語 (`-C` / `--git-dir` / `--work-tree`) の値が決まらなければ評価器の追跡が UNCERTAIN・`-c` は門が断る。引数の変数・置換は動く場所を変えない |
    | `gh` | 引数は問わない (置換は上で断り済み) | gh はシェルの cwd を動かさない |
    | 読み取りコマンド (`_PLAIN_READONLY`) / `plan.sh` | §17.18 と同じ | 同上 |
    それ以外の先頭 (包み・`bash -c`・`eval`・`pushd`・`awk`・`rm` …) は断る。
  - **cd が確実に効く**: §17.19 の `_cd_surely_effective` をそのまま使う (gh と plan.sh は git と同じに数える): 最初の cd から最後の git / gh / plan.sh まで `&&` だけ・その前に `||` が無い・cd がパイプに無い。だから `cd W; git commit`・`cd W && source .crewvia-env; git commit` は DENY のまま。
- **DENY になったもの** (cwd=T / T/scripts。Test 46・Test 47): §17.22 の旧版で DENY にした変種 (行き先を `git worktree remove` / `rm -r` / `mv` / `git worktree move` で消す・動かす、行き先が無い、相対パスの原形、`pushd`・`"cd"`・`c\d`・`\pushd`、区切り `;` / 改行 / `||` / `|` / `&`) に加えて、差し戻し 2 の P2 の 2 形 (`…; cd W; git checkout -b "$(git rev-parse --short HEAD)"` とバッククォート・`…; cd W; GIT_DIR=.git git checkout -b y`)、包み × 破壊的 git (`env` / `nice` / `timeout 5` / `command` / `exec` / `bash -c` / `sh -c` / `eval` / `xargs git`)、`GIT_DIR=.git git checkout -b y`、`git -c alias.co=checkout co -b y`、`$G checkout`、`cd W && (true) && git commit` (nit。サブシェルは素直でない)。
- **許容した誤爆** (cwd=T): 包みの中の読み取りだけの git (`env git status`・`bash -c 'git log'`)、`cd W; git commit` のように `;` で worktree に入る形、`cd W && env git commit` のように包みを使う形。どれも Worker の日常 (出発点 W) では起きない。
- **変えないもの**: 出発点 W / W/scripts / `.cwd` 無しの答え。出発点 T の読み取りだけの git (`git status` / `git log --grep=checkout` / `git fetch origin && git log -1` / `git status; git log -1; git diff`)。出発点 T の `&&` だけで worktree に入る形 (`cd W && git commit` / `cd W && git add . && git commit -m m && git push` / `cd "W" && git checkout -b y`)。出発点 T の説明文 (`plan.sh done … "git checkout -b x"`・`echo "git checkout"`)。
- **差し戻し 3 (attempt 4) で変えたもの** (cwd=T / T/scripts。Test 47 の追加分): DENY に (1) 文字列を実行できる受け手 `awk 'BEGIN{system("git checkout -b y")}'`・`sed -n '1e git checkout -b y' f`・`rg --pre '…git…'`・`ugrep --filter='*:git …'`、(2) サブコマンドが決まらない `git $SUB -b y` (と `"$SUB"` / `${SUB}` / `S=checkout; git $S` / `git ch$X` / `git -C . $SUB` / `git -c $K co`)。OK に戻した (1d2bfb9 と同じ): `cd W && source .crewvia-env && git add -A && git commit -m m && git push`・`cd W && . .crewvia-env && git commit -m m`・`cd W && git commit -m "$(cat <<'EOF' … EOF)"`・`cd W && git commit -F - <<'EOF' … EOF`・`cd W && export X=1 && git commit -m m`・`cd W && git checkout -b "task/$CREWVIA_TASK_ID"`・`cd W && gh pr create --title t --body "…git…"` (相対 / 絶対の W・`cd scripts &&` を挟む・`&&` の数の変種も)。DENY のまま: 場所を変える語の置換・変数 (`cd "$(…)"`・`pushd`・`cd -`・`--git-dir=$(…)`・`GIT_DIR=$(…)`・`-C "$(…)"`)・`;` でつなぐ・`source <他のファイル>`・cd の直後でない source・`.crewvia-env` が export の行だけでない / 無い・`export GIT_DIR=` / `CDPATH=`・書き出し・展開されるヒアドキュメント・置換の中の破壊的 git。
- **許容した誤爆 (差し戻し 3 で増えたもの)**: cwd=T の `cd W && git commit -m m > /dev/null` (空白で離した `>`。§17.18 と同じ)・区切り語を引用しないヒアドキュメントで本文に `$` がある commit・cd の直後でない `source .crewvia-env`・commit の後の `> file`。cwd=T で cd 先が linked worktree でない (W/scripts/scripts のように無い・T/scripts) 形の gh / heredoc commit も DENY (§17.20.4)。
- **範囲外** (次の mission): W の `.git` を消す・動かす形 (`rm W/.git && cd W && …`・cwd=W の `rm .git; git checkout …`。→ §17.23 で閉じた)。ANSI-C の引用 (`$'\x67it'`) で git の名前を作る形。
- **総当たり** (差し戻し 2。1d2bfb9 / 新 lib を importlib で並べ、本物の linked worktree を持つ使い捨ての fixture で decide を呼ぶ): (1) 差し戻し 1 と同じ次元 (前置き 8 × cd の語 10 × 行き先 5 × 区切り 8 × git 12 (`env git commit` と `GIT_DIR=.git git checkout` を足した) × 後ろ 3 + cd 無し 36 = 115,236 コマンド) と (2) 包み 10 × 前置き 18 × git 16 + 個別 15 = 2,753 コマンド、それぞれ × cwd 5 (T・T/scripts・W・W/scripts・無し)。どちらも「1d2bfb9 = DENY かつ新 = OK」**0 件**・W / W/scripts / 無しは**全件同じ**。「1d2bfb9 = OK かつ新 = DENY」は (1) で T 84,728 件・T/scripts 72,744 件。全部が 包み (`env`) / `GIT_DIR=` の前置き・前置き `test -d … ||` / `echo x |`・cd の後が `&&` でない区切り・`&& (…)` のサブシェル・後ろの `|| git reset --hard`・cd の語が素直でない (`builtin cd` / `command cd` / `c\d` / `pushd` 系)・T/scripts からの相対 (worktree でない)・前の段が許可リストに無い命令 (`rm` / `mv`)・`git worktree add` そのものが T で動く (置換のせいで 1d2bfb9 は評価器を外れていた) のどれか (説明の付かないものは 0 件)。読み取りだけの git だけの形と、`&&` だけで worktree に入る形は入っていない。新 lib が出発点 T / T/scripts で OK を返し、かつ破壊的な git がありうる (`_may_run_destructive_git`) 形は、全部 git の前の cd との間が `&&` だけ (cd が失敗すれば git は動かない)。
- **総当たり (差し戻し 3)**: 1d2bfb9 / 9d7433e / 新 lib を importlib で並べ、本物の linked worktree と `.crewvia-env` を持つ使い捨ての fixture で decide を呼ぶ。W の書き方 3 (絶対・相対・引用) × 入り方 4 (`cd W` / `cd W/scripts` / `cd W && cd scripts` / 無し) × 間の段 18 (`source .crewvia-env` / `. .crewvia-env` / `export X=1` / `X=1` / `export X=1 && source .crewvia-env` / git の読み取り / `git add -A` / `gh pr view` / `source other.sh` / `pushd .` / `cd -` / `export GIT_DIR=.git` / `git worktree remove` / `rm -r` …) × 区切り 2 × 最後の段 23 (heredoc の commit 2 種・引用の中の変数の枝名・gh pr create・awk / sed・`git $SUB` / `git ch$X`・包み・置換 …) × 区切り 4 = 30,659 コマンド × cwd 5。「1d2bfb9 = DENY かつ新 = OK」**0 件**・W / W/scripts / 無しは**全件同じ**。「1d2bfb9 = OK かつ新 = DENY」は T 20,198 件・T/scripts 19,000 件で、全部が 最後の段が包み・決まらない・実行する受け手・置換 / 間の段が cwd を動かしうる・source が別のファイル・GIT_* / cd の後が `&&` でない区切り / cd が無く T で動く / T/scripts からの相対 / `.crewvia-env` の無い W/scripts での source / cd 先が linked worktree でない (無い W/scripts/scripts・T/scripts) のどれか。`&&` だけで worktree に入り間が cwd を動かさない段だけの形と、読み取りだけの git は入っていない。9d7433e と比べて新たに DENY になったのは awk / sed / `git $SUB` / `git ch$X` を含む形だけ。
- **テスト**: scripts/test_main_repo_git_guard.sh の Test 46 (旧版の変種) と Test 47 (差し戻し 2・3)。赤は 22ad7df の lib で Test 47 が落ちること (差し戻し 2)・9d7433e の lib で差し戻し 3 の追加分 58 件が落ちること (cp 退避 → 戻して cmp) で確認。

### 17.23 worktree 出発で主 checkout へ戻る形・anchor の下の `.git` を壊す形 (20261210-git-guard-from-worktree t001)

#### 17.23.1 穴 (b4110c4 = main で OK だったもの)

- **A. `.git` を消す・動かす・作り直す**: cwd=T の `rm W/.git && cd W && git checkout -b y`・`mv W/.git W/g && …`・`git worktree remove --force W && mkdir -p W && cd W && git checkout -b y`・`rm W/.git && git -C W checkout -b y`、cwd=W の `rm .git; git checkout -b y`・`rm .git && git checkout -b y`。W が worktree でなくなると git は上にたどって T の `.git` を使う。評価器はフック時点の W を見て worktree と判断し、`rm` / `mv` / `mkdir` が入ると許可リストの形でなく UNCERTAIN → 文字列判定は参照が無いので OK だった。
- **B. cwd=W からの相対で主 checkout に戻る置換・包み**: `git commit -m "$(cat <<'XX' / msg / XX / cd ../../../.. && git checkout -b y / XX / )"`・`echo $(cd ../../../.. && git checkout -b y)`・`X=$(git -C ../../../.. checkout -b y)`。置換があると評価器は早く UNCERTAIN を返し、文字列判定は T の絶対パスが無いので OK だった。
- **C. 説明文の受け手の出力をシェルが実行する (#475 P3-1)**: `echo "git init --separate-git-dir=T/.git n" | sh`・`printf … | bash`・`echo … > f && sh f`・`tee f <<<… && bash f`・`sed -n '1e git init …' f`・`awk 'BEGIN{system("git init …")}'`・`echo $(git init …)`。

#### 17.23.2 規則 (DENY を足すだけ。env の停止スイッチ無し)

読み方は評価器と同じ `_tokenize` の語。`_tokenize` は §17.23 のために事実を 2 つ足して拾う (読み方は変えない): `<<<` の直後の語 (`_Parsed.herestrings`) と、読み飛ばしたヒアドキュメントの本文 (`_Parsed.heredocs`。宣言した segment の位置ごと)。位置の追い方は評価器と**同じ関数**: 命令の位置は `_seg_head_index`、cd / pushd / popd は `_cd_step` (どちらも評価器から切り出し、評価器と `_walk_segments` が呼ぶ)、`( )` は stack。「worktree の中か」は `_is_linked_worktree_under` の 1 か所。

1. **A (`_dotgit_clobbered`。出発点・後ろの git の有無を問わない)**: anchor の `.git`、`<anchor>/.claude/worktrees` の下 (深さ 3 まで) にある `.git`、その中を、次の命令が対象にするなら DENY。`rm` / `unlink` / `rmdir` / `shred` / `mv` (全部の引数。**`.git` を含む上位のディレクトリそのもの** = `rm -r W`・`mv W W2` も `W/.git` を消す・動かすので DENY)、`truncate` / `mkdir` / `tee` (引数)、`cp` / `ln` / `install` (行き先 = 最後の引数・`-t`)、`dd of=`、`> >> >|` のリダイレクトの行き先、`find` の `-delete`、または `-exec` / `-execdir` / `-ok` / `-okdir` が**消す・書く命令・シェル・インタプリタ** (`rm` / `mv` / `cp` / `sh` / `python3` / `xargs` / 決まらない命令・`{}` 自体) を動かすとき (起点が `.git` を含む上位で、`-name` 等の指定が無いか `.git` に当たるとき。`find . -name '*.pyc' -delete`・`find . -type f -exec grep -l foo {} +`・`-exec ls -l {} \;` は OK)、`bash -c` / `eval` の中身 (入れ子 3 まで)。**同じコマンドの代入** (`D=.git && rm $D`・`export D=…`) は `_local_known` で追ってから判定する。`.git` の語は `.git` そのもの・`.` で始まる glob (`.g*` `.*` `.gi?`)・波括弧。**`.gitignore` / `.github` / `.git-blame-ignore-revs` / `.gitkeep` は対象外**。解決できない語 (`"$X/.git"`) は要素に `.git` があれば DENY。`git worktree remove / move` の対象を覚え、**消した場所の上で** 後ろの破壊的 git が動く形 (`remove W && mkdir -p W && cd W && git checkout -b y`) も DENY (別の worktree を消して自分の W で commit する日常の形は OK のまま)。
2. **B/C (`_departure_deny`。出発点が linked worktree (`_starts_in_linked_worktree`) で評価器が UNCERTAIN のときだけ)**:
   - **同じコマンドの代入を追う** (`_local_known`。値の決まる `X=…` / `export X=…` / `declare X=…` だけ・2 巡): 追った known で評価器が DENY を返すなら DENY (`X=../../../.. && cd $X && git checkout -b y`)。評価器の OK の門には渡さない (DENY を足すだけ)。
   - 先頭の `cd "$(git rev-parse --show-toplevel)"` は、出発点から上にたどった最初の `.git` ファイルの場所 (= その worktree の root) に置き換えてから判定する (`_resolve_leading_toplevel`。`cd "$(git rev-parse --show-toplevel)" && git commit -m "$(cat <<'EOF' …)"` を誤爆させない)。
   - 置換 (`$( )`・バッククォート。入れ子 3 まで) の中身を、その位置の作業ディレクトリで評価器に通す。DENY なら DENY。決まらなくても、主 checkout へ戻りうる語と破壊的 git があれば DENY (置換の中の行き先の決まらない cd も戻りうる語)。**置換の中身は `_tokenize` が読んだ語から取り、`_tokenize` が丸ごと 1 つの語として読んだ規則の置換 (`_RULE_SAFE_SUBST_RE` = 読み取りだけの git・引用された区切り語の cat ヒアドキュメント) は中身を見ない** (引用された本文は展開されない。本文の `1)` で置換が閉じたと読まない)。
   - 主 checkout へ戻る語 (`_may_return_to_main`): 評価器が追えない segment (包み `env` / `nice` / `timeout` … ・`GIT_*=` の前置き・置換を含む git) に破壊的 git (`DESTRUCTIVE_VERB_RE`) があり、その位置が主 checkout か決まらない、または `-C` / `--git-dir` / `--work-tree` / `GIT_DIR=` 等の行き先が主 checkout か決まらないなら DENY。**export / 代入だけの segment で設定した `GIT_DIR` / `GIT_WORK_TREE` / `GIT_COMMON_DIR` / `GIT_INDEX_FILE`** は後ろの破壊的 git 全部に効くので、行き先を設定した位置と git の位置の両方で見る。**cd / pushd の行き先が git dir を問い合わせる置換** (`$(git rev-parse --git-common-dir|--git-dir|--absolute-git-dir)`・`$(git worktree list …)`) は主 checkout へ戻るとみなし、後ろに破壊的 git があれば DENY (後ろが `git status` だけなら OK)。説明文の受け手 (`echo "git checkout …"` 等。パイプ・書き込み・置換なし) は `_inert_text_segment` (§17.22 の `_may_run_destructive_git` と共有する 1 か所) で飛ばす。素の `cd` と素の git の `-C` 等は評価器が追うのでここでは見ない。
   - **行き先の決まらない削除** (`rm $X`・`mv "$X" y`・`truncate`。`_unresolved_destroy`) と破壊的 git が同じコマンドにあれば DENY (W の `.git` を消して上の主 checkout で動きうる)。
   - 文字列を実行する経路 (`_string_exec_danger`): パイプで `sh` / `bash` 等の標準入力に渡る文字列 (連なるパイプの全部・その segment に付いたヒアドキュメントの本文)・**シェルの here-string の語とヒアドキュメントの本文** (`bash <<< "…"`・`bash <<'E'`。本文は評価器にも通す)・同じコマンドで書いた (リダイレクト・tee。**書いた segment のヒアドキュメントの本文・here-string も含む**) ファイルを `sh f` / `source f` で実行・`sed` の `e`・`awk` の `system()` / `|&`・`python -c` 等の結び付けの語・`bash -c` / `eval` の中身 (全体をもう一度この規則に通す) に、結び付けの語か破壊的 git があれば DENY。結び付けの語は §17.21 の `string_binds_git_dir` で決める (`_text_danger`。config の読み取りの除外も同じ。awk の `system("git …")` のように語が記号でつながる形は記号を空白にしてから当てる)。
3. **結び付け・破壊的・説明文の受け手の集合は既存のものを使う**: 結び付けは §17.21 (`string_binds_git_dir`)、破壊的は §17.19 (`DESTRUCTIVE_VERB_RE` / `_is_destructive`)、説明文の受け手は `_TEXT_ONLY_HEADS` / `_EXEC_CAPABLE_TEXT_HEADS` (`_inert_text_segment`)。**§17.23 で新設した集合**: `_SHELL_HEADS` (sh / bash / zsh / dash / ksh / eval / source / .)・`_INTERPRETER_HEADS`・`_WT_DESTROY_ALL` / `_WT_DESTROY_DEST` / `_WT_ANCESTOR_CMDS` / `_WT_UNRESOLVED_DESTROY` (.git を壊しうる命令)・`_GIT_ENV_NAMES`・`_DECLARE_HEADS`・`_GIT_DIR_PROBE_RE`・`_LEADING_TOPLEVEL_CD_RE` (先頭の `cd "$(git rev-parse --show-toplevel)"` を worktree の root に置き換える。#483 の文書のずれ)・`_READONLY_GIT_SUBST_RE` (#482。下の §17.23.6)。

#### 17.23.3 総当たり (b4110c4 の lib / 新 lib を importlib で並べ、scratch の fixture の主 checkout T と本物の linked worktree W = T/.claude/worktrees/m/t001-slug で `decide`)

差し戻し 1 の後: 前置き 26 (日常の `cd scripts` / `cd ..` / `source .crewvia-env` / `env` / `rm .gitignore` / `mv .git-blame-ignore-revs` / `rm -f .github/x` / `find . -name "*.pyc" -delete` / `echo > .gitkeep` / `find -exec grep` / `find -exec ls` / `D=scripts/x.txt && rm $D` / `X=scripts && cd $X` / `cd "$(git rev-parse --show-toplevel)"`・`.git` を消す形 (`rm .git` / `rm W/.git` / `D=.git && rm $D`)・`cd ../../../..`・`export GIT_DIR=../../../../.git` / `export GIT_DIR=.git`・`X=../../../.. && cd $X`・`cd "$(git rev-parse --git-common-dir)/.."`・`cd $UNK`・`rm -f $UNK`・worktree 作り直し) × 命令 26 (日常の git・heredoc の commit 3 種 (本文の `1)` / `A)` / git の語と `\`)・plan.sh done の heredoc (本文に `1)` と git の語)・`grep <<< "git …"`・`export GIT_DIR; git status`・`bash -c`・`env git -C`・置換・パイプで sh・here-string で bash・heredoc で書いたファイルを bash・`find -exec rm`・`rm .git`・`export GIT_DIR && git checkout`) × cwd 4 (T / T/scripts / W / W/scripts) = 2,704 判定:

- 「b4110c4 = DENY かつ新 = OK」**0 件**。
- 「b4110c4 = OK かつ新 = DENY」673 件を全部分類した: **A の前置き 192**・**A の命令 80** (`find -exec rm` / `rm .git`)・**B の命令 125** (`bash -c` / `env git -C` / 置換 / `export GIT_DIR && checkout`)・**C の命令 96** (パイプ / here-string / heredoc のファイル)・**B の前置き 164** (`rm -f $UNK` 34・`export GIT_DIR` 30・`cd common-dir` 30・`X=../../../.. && cd $X` 28・`cd $UNK` 22・`cd ../../../..` 20)・**存在しない `W/scripts/scripts` への cd 12** (`cd scripts` / `X=scripts && cd $X` を W/scripts から。§17.20.4 と同じ「worktree だと言えない」)・**W の root から `cd ..` で W の外に出てから包み / 置換の git 4** (W の外は T の中なので git は T で動く)。説明の付かないものは 0。
- **日常の形は OK のまま (変化 0)**: status / log / diff / add && commit / heredoc の commit (本文の `1)` `A)`・git の語・`\`) / push / fetch && merge / checkout -b / `cd scripts && …` / `cd .. && …` (W/scripts から) / `env git commit` / scratchpad への worktree add --detach && cd && log / plan.sh done の heredoc (本文に git の語・`rm .git`・`1)`) / `echo "git checkout -b x"` / `echo $(git rev-parse HEAD)` / `grep <<< "git …"` / `rm .gitignore` / `find -exec grep|ls` / `D=scripts/x.txt && rm $D` / `cd "$(git rev-parse --show-toplevel)" && <heredoc の commit・echo>` / `cd "$(git rev-parse --git-common-dir)/.." && git status` / cwd=T の `cd W && source .crewvia-env && git add -A && git commit && git push`。

#### 17.23.4 受け入れた誤爆・限界

- **誤爆**: `rm -r .` / `find . -type f -delete` を W で動かす形 (W の `.git` ファイルを消すので DENY が正しい)・`rm .git/index.lock` を主 checkout で (T/.git の中。ロックの掃除は人が手でやる)・cwd=W の `cd .. && <包み / 置換の中の git>` (W の外に出ている)・**cwd=W の行き先の決まらない削除と破壊的 git の組** (`rm -f "$TMP/x" && git commit`。決まらない語は W の `.git` でありうる。代入を同じコマンドに書けば追う)・`bash scripts/x.sh` は見ない (ファイルの中身は読まない)。
- **限界 (A)**: `git worktree remove "$X"` のように対象が決まらない形は照合しない・`sed -i` / `perl -i` で `.git` ファイルを書き換える形・`python3 -c` / `perl -e` がファイルを消す形 (結び付けの語だけ見る)・`rsync --delete`・前の Bash 呼び出しで書いたスクリプトの中身 (同じコマンドで書いた分だけ見る)・`cp -t . x/.git` (行き先 `.` の下に `.git` を作る)・`echo .git | xargs rm`・`xargs rm <<< .git`・`busybox rm .git`・`rm -- "$(printf .git)"`。
- **限界 (B/C)**: 行き先の決まらない cd のうち、同じコマンドの代入でも git dir の問い合わせでもないもの (`for d in ../../../..; do cd $d && git checkout -b y; done`・外から来た変数の `cd $X`。素の `cd $UNKNOWN && git commit` は既存の期待どおり OK)・書いたファイルを `./f` で直接実行 (`chmod +x` の後)・`sh <(…)`・`trap '…' EXIT`・`G=git; $G -C …`。一次防御は worker.md の手順 (`worktree_path` で作業)。
- **#475 P3-2 (docs)**: §17.21.4-6 の「受け入れた誤爆」に、cwd=T で plan.sh done の引用 heredoc の本文の最後の行が `\` で終わり、本文に破壊的な git の語がある形も DENY (最後の行を `\` で終わらせない) を足した。

#### 17.23.6 #482: 規則の置換と読み取りだけの git の置換を数えない (20261210-git-guard-issue-482 t001)

ec3d0f9 (§17.23) の誤爆 2 件を直した。**DENY を減らす側の変更なので、答えが変わる形を総当たりで分類した**。

1. **`_may_return_to_main` の bare の判定 (`_git_substs_are_data`)**: 素の git segment の置換は、次の 3 つが全部成り立つときだけ「評価器が追えない segment」に数えない。(i) サブコマンドまでの語が `git <サブコマンド>` だけ (-C / --git-dir / --work-tree / -c が無い)、(ii) 置換がサブコマンドより後ろの引数の値で、`_RULE_SAFE_SUBST_RE` (引用された区切り語の cat ヒアドキュメント・読み取りだけの git 4 つ) か `_READONLY_GIT_SUBST_RE` (rev-parse / describe / merge-base / rev-list / log / show / diff / status / ls-files / ls-tree / name-rev / cat-file / shortlog。語は裸の語だけ・`--output` を含むものは数える) だけ、(iii) git の動く位置が主 checkout でない (決まらない = 素の `cd $UNKNOWN && git commit` と同じ OK)。これで `cd "$UNK" && git commit -m "$(cat <<'EOF' …)"`・`cd "$WT" && source .crewvia-env && git add -A && git commit -m "$(cat <<'EOF' …)" && git push`・`cd "$X" && git commit -m "$(git log -1 --format=%s)"` が OK。読み取りだけの git の置換の中身は `_nested_deny` が別に評価する (中で主 checkout へ戻れば DENY)。**引用された区切り語の cat ヒアドキュメントの本文は引数の値 (データ) なので `_nested_deny` も読み飛ばす** (本文が命令になる位置は §17.23.7 が見る)。**(i)(iii) が要る理由**: 置換があると評価器は UNCERTAIN を返し位置も -C も追わない。置換の有無だけで skip すると `cd ../../../.. && git commit -m "$(git log -1)"`・`git -C ../../../.. commit -m "$(git log -1)"` が OK になる (総当たりで見つけて塞いだ)。#481 の形 (bash -c / eval の中身・命令の位置の cat 置換) は bare の git でないので変わらない。
2. **`_may_run_destructive_git(…, readonly_substs_ok=True)` (`_departure_deny` からだけ)**: 説明文の受け手 (echo 等) の segment が持つ置換が、読み取りだけの git の置換だけなら破壊的 git に数えない。`rm -f "$TMPF" && echo $(git rev-parse HEAD)` が OK。**§17.22 (出発点が主 checkout) と置換の中の判定には効かせない** (b4110c4 で DENY の形を OK にしない)。`rm -f "$X" && git commit` (§17.23.4 の受け入れた誤爆) は変わらない。`eval $(git log …)` のように出力を実行する先頭は説明文の受け手でないので DENY のまま。

**総当たり** (b4110c4 / ec3d0f9 / 新 lib を importlib で並べ、前置き 16 × 命令 約 45 × cwd 4 (T / T/scripts / W / W/scripts) の `decide`): 「b4110c4 = DENY かつ新 = OK」**0 件**・「ec3d0f9 = OK かつ新 = DENY」0 件・「ec3d0f9 = DENY かつ新 = OK」80 件は全部 1・2 の形か、素の `cd $UNKNOWN && git commit` と同じ「位置が決まらない」の類 (`cd "$UNK" && cd ../../../.. && git commit -m "$(cat <<'EOF' …)"` は置換なしの `-m x` でも ec3d0f9・b4110c4 とも OK)。**ec3d0f9 でも OK だった既知の穴** (この task の範囲外): `bash -c "$(cat <<'EOF' … git checkout … EOF)"`・`eval "$(cat <<'EOF' …)"` (引用された cat の出力を実行する形)・`git -c alias.x="$(cat <<'EOF' …)" x`・`git "$(git log …)" -b y`。(→ 前 2 つと rebase --exec 等は §17.23.7 で閉じた)

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 50 (1・2 の形と変種を cwd=W / W/scripts で OK・同類の DENY を cwd=W/scripts で DENY のまま)。赤は ec3d0f9 の lib に入れ替えて OK 側が落ちること (cp 退避 → 戻して cmp)。

#### 17.23.7 #480 #481: 問い合わせ経由の戻り・書いたファイルと cat 置換の実行・git の exec 系の値 (20261210-git-guard-issue-480-481 t001)

997bbcc (§17.23.6) で cwd=W (linked worktree) から OK だった形を DENY にした。**DENY を足すだけ**で、OK にする側の変更は無い (下の総当たり)。判定の系統は増やしていない: 位置の追い方は `_seg_head_index` / `_cd_step` / `_walk_segments`、worktree の中かは `_is_linked_worktree_under`、結び付けは `string_binds_git_dir`、破壊的は `DESTRUCTIVE_VERB_RE`。env の停止スイッチ無し。

**#480 (git dir の問い合わせ・show-toplevel 経由で主 checkout へ戻る)** — `_may_return_to_main` / `_departure_deny`:

1. 問い合わせの cd の後の位置は「主 checkout か決まらない」のまま (`probed`)。後ろの相対の cd (`cd ..` / `cd scripts` / 決まらない cd) では解かない。印を下ろすのは **絶対パスで決まる cd** (`$` を含まない `/…`) が来たときだけ。`cd "$(git rev-parse --git-common-dir)" && cd .. && git checkout -b y` は DENY・`… && cd /abs/W && git commit` は OK。後ろが読み取りだけの git (`git status`) なら今までどおり OK (破壊的 git が後ろにあるときだけ DENY)。
2. 値が問い合わせの置換の変数 (`X=$(git rev-parse --git-common-dir)`・`Y=$X` の伝播) を cd / pushd の行き先、または git の `-C` / `--git-dir` / `--work-tree` の値に使ったら、問い合わせの cd と同じ扱い (`_word_probes` / `_probe_in_git_target`)。
3. show-toplevel の cd (`_LEADING_TOPLEVEL_CD_RE`) は後ろに path が続く形 (`"$(git rev-parse --show-toplevel)/../../../.."`) も読む。置き換えた形 (root の絶対パス + path) は**評価器に通し、DENY なら DENY** (`cd "$(…--show-toplevel)" && cd ../../../.. && git checkout -b y` も、置き換えると `cd 'W' && cd ../../../..` で評価器が追える)。**path が続く形の置き換えは DENY を足す判定にだけ使い、以降の判定の command は元のまま** (`cd "$(…--show-toplevel)/scripts" && bash -c "git commit -m x"` が b4110c4 の DENY から OK に変わるのを避けた。総当たりで見つけた)。`cd "$(git rev-parse --show-toplevel)" && git add -A && git commit …` は OK のまま。

**#481 (書いたファイル・heredoc の置換をシェルが実行する)** — `_string_exec_danger`:

4. パイプの前段が同じコマンドで書いたファイル (`cat f | bash`・`cat f | tee g | sh`)・`bash < f` / `sh <f` の `f` は、書いた側の文字列 (`written`) を実行経路の中身として見る (`_text_danger`。`bash f` と同じ判定)。`< f` はファイル名の引数ではなく実行するファイルの指定として読む。書いていないファイル・中身に破壊的 git も結び付けも無いファイル (`hello`) は OK のまま。
5. 規則の置換 (引用された区切り語の cat ヒアドキュメント) を読み飛ばしてよいのは**出力がデータになる位置だけ**。`bash -c` / `sh -c` / `eval` の中身・命令の位置 (`$(cat <<'EOF' … EOF)` が先頭の語) では `_expand_rule_substs` で本文に置き換えた文字列を中身として見る (`_departure_deny(force)`。命令の位置は `payload_danger`)。`git commit -m "$(cat <<'EOF' …)"`・`plan.sh done … <<'EOF'` の本文は今までどおりデータ (OK)。
6. **git が引数をシェルで実行するサブコマンド・オプションの値** (`_git_exec_values`): `rebase -x / --exec / --exec=`・`bisect run`・`submodule foreach`・`filter-branch` の `--*-filter` / `--setup`・`-c alias.*=!…`。値 (cat ヒアドキュメントの置換は本文に展開) を bash -c の中身と同じ `_departure_deny(force)` に通し、評価器で DENY (主 checkout へ戻る・結び付ける) なら DENY (`_exec_value_danger`)。`bisect run` / `submodule foreach` は語をつないだ文字列と各語の両方を値として見る (git は語を空白でつないでシェルに渡す。引用で 1 語に書く形も同じ)。値の位置が決まらないとき (`cd "$UNK" && git rebase --exec …`) は出発点 (cwd) から評価する (決まらない位置から相対の cd は解かない = 出発点の側へ倒す)。**この検査は評価器が OK を言う形 (`git rebase --exec "cd ../../../.. && …"` は評価器からは W の中の git 1 つ) でも通るよう、`_decide_one` の OK の前に `_exec_values_deny` を置いた** (出発点が linked worktree のときだけ)。`git rebase --exec "make test" HEAD~3`・`--exec "cd scripts && pytest"`・`--exec "git commit --amend --no-edit"` (W の中で済む値) は OK のまま。

**総当たり** (997bbcc の lib / 新 lib を importlib で並べ、前置き 19 × 命令 42 × cwd 2 (W / W/scripts) = 1596 通りの `decide`。前置きは cd 無し・`cd "$UNK"`・show-toplevel の cd (path 付き・`cd ..` 付き)・git-common-dir の cd (`..` / `scripts` / 絶対パス)・変数経由・`source .crewvia-env`。命令は日常の commit (素・heredoc の本文に `cd ../../../..` の語)・checkout・`-C`・rebase --exec の日常の値と危険な値 (素の文字列・cat 置換)・bisect / submodule / filter-branch / alias・bash -c / eval の cat 置換・書いたファイル 3 種・plan.sh done の heredoc): 「997bbcc = DENY かつ新 = OK」**0 件**・「997bbcc = OK かつ新 = DENY」485 件の分類:

- 前置きが**問い合わせの cd の後の相対の cd** / path 付きの show-toplevel の cd (`…/..`・`…/../../../..`) / `cd "$(…--show-toplevel)" && cd ../../../..` で、後ろが破壊的 git (commit / checkout / rebase --exec の日常の値を含む): 上の 1〜3 の意図した DENY (位置が決まらない・主 checkout)。日常の形がここに入るのは前置きがこの形のときだけ。
- 後ろが 4〜6 の危険な形 (rebase --exec / bisect / submodule / filter-branch / alias の `cd ../../../..`・bash -c / eval / 命令の位置の cat 置換・書いたファイルを bash に流す形): 意図した DENY。
- `cat > f <<'EOF'` の本文に `git commit -m x` があり `cat f | bash`: `bash f` と同じ判定 (書いたファイルを実行する経路の中身に破壊的 git。§17.23.4 の「受け入れた誤爆」の延長)。
- 日常の形 (cwd=W / W/scripts の heredoc の commit・`cd "$UNK" && git commit -m "$(cat <<'EOF' …)"`・`rebase --exec "make test"` / `"cd scripts && pytest"` / `"git commit --amend --no-edit"`・`cd "$(git rev-parse --show-toplevel)" && git add -A && git commit`・`cd "$(git rev-parse --git-common-dir)/.." && git status`・`plan.sh done … --result-file - <<'EOF'`・hello を書いて `cat f | bash`・`bash -c "git commit -m x"`) は 997bbcc と同じ OK。

**限界 (§17.23.4 に追記)**: rebase --exec 等の値が、引用の素の文字列でなく変数・外から来る置換 (`--exec "$CMD"`・`--exec "$(foo)"`) のときは値を見ない (決まらない値。cwd=W で `rebase --exec` に変数を渡す形は一次防御の worker.md の手順に任せる)。`git config alias.x '!…'` で別の呼び出しに書いた alias・`core.sshCommand` / `core.pager` / `core.editor` / hook 経由の実行・`git bisect run` の script がファイルの形 (`bash f`) のときはファイルの中身まで見ない (同じコマンドで書いた分は `written`)。show-toplevel の置き換えは先頭の cd だけ (途中の `cd "$(git rev-parse --show-toplevel)/.."` は、問い合わせの cd ではないので `cd ..` と同じ「W の外に出ている」扱い = §17.23.4 の誤爆と同じ)。**§17.23.2 の `_WT_DESTROY_*` に rsync / tar -x / unzip / インタプリタの -c が無い**ことは #483 で別に扱う (この task は閉じない)。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 51 (1〜6 の形と変種 32 を cwd=W / W/scripts で DENY・日常の形 25 を OK)。赤は 997bbcc の lib に入れ替えて DENY 側 64 件が落ちること (cp 退避 → 戻して cmp)。

#### 17.23.5 差し戻し 1 (t002 のレビュー: P2 6 件・P3 4 件) で直したこと

1. 誤爆: heredoc の commit の本文の `1)` / `A)` で置換が閉じたと読んでいた → 置換の中身は `_tokenize` の語から取り、規則の置換 (引用された区切り語の cat ヒアドキュメント) は中身を見ない。
2. 誤爆: `find -exec grep|ls` → `-exec` 系は消す・書く命令・シェルのときだけ数える (`_find_exec_destroys`)。
3. 穴: `export GIT_DIR=../../../../.git; git checkout -b y` → export / 代入だけの segment の `GIT_*` を後ろの破壊的 git に効かせる。
4. 穴: `D=.git && rm $D && git checkout -b y` → 同じコマンドの代入を追う (`_local_known`)・決まらない語の削除 + 破壊的 git は DENY。cwd=W/scripts の `D=.git && rm $D` は `W/scripts/.git` が無く rm が失敗して `&&` が止まるので OK のまま (W/scripts からの実害の形 `D=../.git` は DENY)。
5. 穴: 決まらない cd → (a) git dir を問い合わせる置換の cd / pushd は主 checkout へ戻るとみなす、(b) 同じコマンドの代入を追う、(c) 残りは §17.23.4 に限界として明記。`cd "$(git rev-parse --show-toplevel)"` は worktree の root に置き換えて OK のまま。
6. 穴: `bash <<< "…"`・heredoc で書いたファイルの実行 → `_tokenize` が here-string の語と heredoc の本文を拾い、実行経路の中身として見る。
7. 判定の系統 (P3-9): `_text_danger` の結び付けの語は §17.21 の `string_binds_git_dir`・説明文の受け手は `_inert_text_segment` (§17.22 と共有)・位置の追い方は評価器と同じ `_seg_head_index` / `_cd_step`。新設の集合は 17.23.2-3 に「新設」と書いた。
8. P3-7 / P3-8 は §17.23.4 に限界として明記。P3-10 (`git -C … -c alias.x=checkout x`) は main と同じ (範囲外)。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 49 (A・B・C の形と変種 × cwd W / W/scripts / T / T/scripts。差し戻し 1 の 1・2 を OK・3〜6 を DENY。日常の形が OK のまま)。赤は b4110c4 / be37f0e の lib に入れ替えて落ちること (cp 退避 → 戻して cmp)。

### 17.24 alias の値・代入した変数・escape・未知のサブコマンド・subtree (#478 #479 #489。20261210-git-guard-alias-expansion t001)

#### 17.24.1 穴 (d2994b8 = main で OK だったもの。fixture の本物の linked worktree で確認)
- #478 (cwd=W): 代入で結び付けの語を作る形 (`X=--separate-git-dir` の後に `$X=R/.git` を渡す・2 つの変数をつなぐ・`env` で包む)・`-c` の alias の値に `init --separate-git-dir=…` を書く形・alias の値を cat ヒアドキュメントの置換で渡す形・`gh alias set zz '!git init --separate-git-dir=…'` で alias を作ってから呼ぶ形・`$'\x2d-separate-git-dir=…'` の escape で語を作る形・サブコマンドを置換で作る形。
- #479 (cwd=W): `-C` で主 checkout へ戻る相対パス + `-c alias.x=checkout` + `x -b y`。
- #489 (cwd=T): 設定済みの alias (`git up`・`git co -b x`・同じコマンドで `git config alias.up pull` してから `git up`)・`git subtree pull|merge …`。

#### 17.24.2 実装 (判定の系統は増やしていない: worktree の中か = `_is_linked_worktree_under`・破壊的の集合 = §17.19・結び付け = `string_binds_git_dir`・代入の追跡 = `_local_known`)
1. **alias の展開** (`_git_effective_dir(words, cur, aliases)` → `_expand_alias`): 同じ呼び出しの `-c alias.<名前>=<値>` と、同じコマンドの `git config alias.<名前> <値>` (`_config_aliases`) から alias を引き、展開後のサブコマンド・引数を `call.xsub` / `xrest_words` に置く (`sub` / `rest_words` は変えない。呼び出し側が語の数で pre を割るため)。入れ子は 5 段まで。値の先頭の語がサブコマンド。cat ヒアドキュメントの置換は本文に置き換えてから読む。値が決まらない・global option 始まり・`!` の shell の中身が破壊的がありうる (`_shell_value_may_destroy`。5. を参照) なら `alias_danger`。評価器の `_binds_main_git_dir` と破壊的の判定は展開後 (`xsub`) を見る。
2. **「破壊的がありうる」は `_call_destructive` の 1 か所** (評価器と §17.22 の `_may_run_destructive_git` が共有): alias_danger・サブコマンドの語が決まらない・**git 本体に無い名前** (`_GIT_BUILTIN_SUBS`。alias は組み込みを上書きできないので、無い名前は設定済みの alias か外部コマンドの可能性)・§17.19 の集合 (`_is_destructive`)。主 checkout (cwd=T / `-C` / cd で到達) で動く・動きうる位置でだけ効く。cwd=W に留まる未知のサブコマンドは今までどおり OK (W で動くだけ)。主 checkout へ戻る語 (`-C <主 checkout>`・cd) と組になれば DENY。
3. **subtree** (§17.19 の集合に足した。`_is_destructive` と `DESTRUCTIVE_VERB_RE` の両方): `subtree pull|merge|add` と `subtree split --rejoin`。`subtree split` / `push` / `diff` は入れない。verb はオプションと値 (`-P` / `--prefix` / `-m` / `--message` / `--onto` / `-b` / `--branch` / `--annotate`) を飛ばした最初の位置引数で決める (`_subtree_verb`。git-subtree は `rev-parse --parseopt` でオプションを並べ替えるので `git subtree -P a pull o m` も有効。差し戻し 1 の P2-3)。
4. **`_alias_deny`** (`_decide_one`): 置換があると評価器は早く UNCERTAIN を返す ので、語だけを `_walk_segments` で追い、alias を使う git (xsub != sub) が結び付ける・主 checkout で破壊的がありうるなら DENY を足す (包み `env git …` も)。DENY を足すだけ。
5. **alias の定義も見る**: `git config alias.<名前> <値>` の値が結び付ける git なら定義の時点で DENY (`_binds_main_git_dir` の config)。shell の値 (`gh alias set <名前> '!…'` / `--shell`・`git config alias.<名前> '!…'`・`git -c alias.<名前>='!…'`。3 つの形を `_alias_def_payloads` で同じに集める。差し戻し 1 の P2-1) は実行経路の中身として見る (`_alias_defs_deny`): 結び付けの語は常に DENY・出発点が主 checkout なら中身が破壊的がありうる (`_shell_value_may_destroy`)・出発点が linked worktree なら中身を出発点からのコマンドとして `_departure_deny` に通し主 checkout へ戻る形 (`-C <主 checkout>`・cd・その中の未知のサブコマンドも評価器の `_call_destructive` で数える) で DENY。定義の時点で見るので、同じコマンドで呼ぶ形も後で別のコマンドで呼ぶ形も同じ答え。`_shell_value_may_destroy` は shell の値を読む 1 か所 (差し戻し 1 の P2-2): `_text_danger` か、§17.22 の `_may_run_destructive_git` (= 中の git に `_call_destructive`: 未知のサブコマンド・変数や置換で決まらない語・先頭が決まらない `$g …`) を同じ値の中の代入 (`g=git; $g …`) を `_local_known` で追った語で当てる。`-c alias.lg='!git log --oneline'` のような非破壊の shell alias は OK。`string_binds_git_dir` は `!git` (alias の値の先頭) も git の語として読む (`_is_git_token`)。
6. **代入と escape**: `_tokenize` が ANSI-C 引用の escape (`\xHH`・`\NNN`・`\uHHHH`・`\UHHHHHHHH`・`\cX`・`\n` 等。`_ansi_c_decode`) を解いた 1 語にする。`_decide_one` は `_local_known` (同じコマンドの代入) で展開した語で評価器を通して DENY なら DENY (DENY を足すだけ。OK の門には渡さない)、評価器が決められなかったとき (`_decide_by_string` の前) は展開した語をつなぎ直した文字列を `string_binds_git_dir_unquoted` に通す (`_expanded_binds`)。
7. env の停止スイッチ無し・fail-closed。

#### 17.24.3 範囲外・限界
- サブコマンドを置換で作る形 (`git "$(git log …)" -b y`) は、cwd=W に留まる形 (`-C` / cd / `GIT_*` が無い) なら OK のまま (置換の出力が 1 語のサブコマンド名になるだけで W の中で動く。引用されない置換の単語分割で結び付けの語に化ける形は追わない)。`-C` / cd で主 checkout へ戻る語や cwd=T と組なら DENY (Test 53)。
- `-c alias.<名前>=<値>` の値に結び付けの語があれば、その alias を使わない呼び出しでも DENY (語の存在で決める・§17.21 と同じ)。
- 設定ファイルに永続化された alias の中身は読まない。未知の名前を主 checkout で動かすことを DENY にして守る (T の日常の読み取り status / log / diff / fetch / show / rev-parse / worktree list / branch --list は git 本体の名前なので OK)。git 本体に無い外部コマンド (`git lfs …` 等) を主 checkout 出発で打つ形は DENY (誤爆。Worker の作業は worktree)。
- #483 の文書のずれ (§17.19 / §17.20 の素の pull の記述・§17.19.1 の行番号・README の主 checkout の pull の手順・§17.19.1 と §17.20 の間の空行) は同じ PR で直した (#483 は閉じない。#483 の残り: `_WT_DESTROY_*` への rsync / tar -x / unzip・docstring のずれ)。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 53 (穴の形と変種 × cwd W / W/scripts・T / T/scripts を DENY、日常の形を OK)。赤は d2994b8 の lib に入れ替えて落ちること (cp 退避 → 戻して cmp)。総当たり (d2994b8 と新 lib を importlib で並べ `decide()` に流した) の分類は PR 本文と task の Result。

### 17.25 書いたファイルの実行・git が値を実行する入口・shell alias の実行のされ方・subtree の省略形 (#487 #491。20261211-git-guard-exec-paths t001)

#### 17.25.1 穴 (dedeb43 = main で OK だったもの。fixture の本物の linked worktree で確認)
- #487 (cwd=W / W/scripts。前段は `cat > f <<'EOF'` / `cd ../../../.. && git <V> -b y` / `EOF`): 次の行が `bash -c "$(cat f)"`・`eval "$(cat f)"`・`bash <<< "$(cat f)"`・`sh -c "$(< f)"`・`bash 0< f` (fd 番号つきの入力リダイレクト)・`xargs -a f -I{} sh -c {}`。git が引数をシェルで実行する入口: `git difftool -y -x "cd … && git <V> -b y"` (`-x` / `--extcmd`)・`git -c core.pager=…` / `pager.*` / `core.editor` / `sequence.editor`。
- #491: `!` の alias を呼ぶ**残りの引数** (T で `git -c alias.x='!git' x <V> -b y`・`'!git --no-pager'`・`'!exec git'`・`'!command git'`・`git config alias.zz '!git' && git zz <V> -b y`・W で `'!git -C T'` + `x <V> -b y`)・alias が**作業ツリーの最上位で実行される**こと (Ws で `'!cd .. && git <V> -b y'`・`'!git -C .. <V> -b y'`)・subtree の長いオプションの**省略形** (T で `--pre a pull`・`--pr a add`・`--mess x -P a merge`・`-P a split --rej`)・**変数で渡した定義** (W で `v='!git -C T <V> -b y'; git config alias.zz "$v" && git zz`)。

#### 17.25.2 実装 (判定の系統は増やしていない。DENY を足すだけで OK にする側の変更は無い)
1. **書いたファイルの実行** (`_string_exec_danger`): 書いたファイル f の中身 (`written`) を見る入口を 1 つに揃えた。`_written_subst_texts(text, cur, written)` が `$(cat f)` / `$(< f)` / バッククォートの同じ形で f が written のものの書いた側を返し、`bash -c` / `sh -c` / `eval` の中身・here-string・命令の位置で `_text_danger` に通す。`N< f` / `N<f` は `_fd_input_file` で `< f` と同じ実行するファイルの指定に読む (`<<` / `<&` は除く)。`xargs -a f` / `-af f` / `--arg-file[=]f` は、xargs がシェルを起動するとき (xargs は包みなので `_seg_command` の先頭は sh になる。segment の語から見る) f を中身として見る。
2. **git が値を実行する入口** (`_git_exec_values`。#481 の `_exec_values_deny` / `_string_exec_danger` が共有。出発点が**主 checkout** のときの読み方は §17.26.2): `difftool -x` / `-yx` / `--extcmd[=]` と、`-c` と同じコマンドの `git config` の `core.pager` / `pager.*` / `core.editor` / `sequence.editor` / `core.sshCommand` / `core.askpass` / `core.fsmonitor` / `diff.external` / `difftool.*.cmd` / `mergetool.*.cmd` / `credential.*helper` の値 (先頭の `!` は外す)。値は評価器に通すだけなので、`core.editor=true` / `vim` / `core.pager=less` / `less -R` / `difftool -x meld` のような日常の値は OK のまま。
3. **shell alias の中身は 1 か所で作る**: `_shell_alias_payload(値, 残りの引数)` = 値 + 引用した残りの引数 (git は `!` の alias に残りの引数を `"$@"` として付け足す)。`_expand_alias` の shell 分岐がこれで `alias_danger` (主 checkout で動く位置) と `call.alias_shell` を決める。決まらない値 (`$` が残る) も `!` なら中身を作る。`_alias_deny` は `call.alias_shell` を**作業ツリーの最上位** (`_worktree_top(call.base)`。W なら W・T/scripts なら T) から `_departure_deny(force)` で評価し、値が引数を転送する形 (`$@` `$1` 関数) は引数だけの git (`git <引数>`) も評価する。位置が決まらなければ cwd 不明で評価する。
4. **定義の値** (`_alias_defs_deny`): 同じコマンドの代入を `_local_known` で追ってから読む (`v='!…'; git config alias.zz "$v"`・`export v=…`・`-c alias.zz="$v"`)。中身は cwd と作業ツリーの最上位の**両方**から評価し、どちらかが DENY なら DENY (git の alias は最上位・gh の alias は cwd で実行される)。決まらない値の定義は、主 checkout 出発なら `alias_danger` で破壊的がありうる (cwd=W で動くだけの形は今までどおり OK)。§17.24.2 の 5. の「出発点からのコマンドとして」は「最上位と cwd の両方から」に読み替える。
5. **subtree の省略形** (`_subtree_parse` が verb・rejoin・読めないか を返す 1 か所。`_is_destructive` が使う): git-subtree は `git rev-parse --parseopt` で読むので、長いオプションは曖昧でない前方一致 (`--pre` = --prefix・`--mess` = --message・`--rej` = --rejoin)・`--no-` 付きの否定形・`-Pa` / `-qPa` の短いオプションの束を読む。値を取るオプション (`-P` `-m` `-b` `--prefix` `--message` `--annotate` `--branch` `--onto`) の値は verb にしない。**verb の後ろのオプションも読む** (`split --rej`)。`--rejoin` (`--no-rejoin` も数える = 破壊的の側) は `split` に加え `push` でも HEAD を動かす (実測)。読めないオプション (未知・曖昧)・verb が `add merge split pull push diff` でない (前方一致の値取りが verb を食った `--p pull --pre a o m` 等。git 自身は unknown command で止まるが読み違えを OK にしない) は「破壊的がありうる」。文字列判定 (`DESTRUCTIVE_VERB_RE`) の `--rejoin` も `--r…` の前方一致に広げ、`push` を足した。

#### 17.25.3 実測 (fixture の中だけ。git 2.43.0)
- `git subtree --pre b pull`・`--pr b add` (HEAD が動く)・`--mess x -P b merge`・`-P a split --rej` (HEAD が動く)・`-qPa split --rejoin` は短縮・束ねた形でも通る (git は省略形を受け付ける)。`-P a split --no-rej` は HEAD が動かない (否定が効く)・`-P a push --rej` は HEAD が動く (rejoin の merge)・`--zz` は usage で rc=129・`--p pull --pre b <repo> m` は prefix が `pull` になり `fatal: unknown command '<repo>'` で何も動かない (旧 dedeb43 はこれも DENY にしていた。新も verb が読めないので DENY)。
- git の `!` の alias は作業ツリーの最上位で `sh -c '<値> "$@"' '<値>' <残りの引数>` として実行される (残りの引数は値の末尾に付く)。

#### 17.25.4 範囲外・限界
- alias の値の中で関数に引数を渡す形 (`!f(){ git "$@"; }; f`) は、引数だけの git を評価して追う。それ以外の複雑な転送 (`$0`・`xargs`・`eval` 経由) は追わない (cwd=W に留まる形は今までどおり OK)。
- 値が決まらない alias (`git config alias.zz "$UNK"`) は、主 checkout 出発でだけ「破壊的がありうる」。cwd=W で動くだけの形は OK のまま (§17.24.3 の未知のサブコマンドと同じ)。 **→ §17.28 (#495 PR-B) で、同じコマンドの中で決まらない形で作った値 (`$(…)`・`` `…` ``・read / mapfile / source の後の変数 …) を渡す定義は cwd=W でも DENY になった** (git が値を実行する入口の決まらない値として。後で別のコマンドで呼ぶ形は今までどおり)。外から来た変数だけの値 (`git config alias.zz "$UNK"`) は差し戻し 1 で main と同じ (cwd=W は OK) に戻した (§17.28.4)。
- `sh -c "echo $(cat f)"` のように書いたファイルの中身が命令でなく引数になる形も、書いた側に破壊的 git があれば DENY (過検出。`bash -c "$(cat f)"` と同じ見方で、置換が 1 語の命令かを分けない)。
- alias の値が `!git log --oneline` のように引数を付け足されて `git log --oneline checkout -b y` になる形は、語の文字列判定が破壊的の語を拾い T 出発では DENY (git 自身は log のパス引数として読む。過検出で実害の無い側)。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 54 (穴の形と変種を cwd W / W/scripts・T / T/scripts で DENY、日常の形を OK)。赤は dedeb43 の lib に入れ替えて落ちること (cp 退避 → 戻して cmp)。総当たり (dedeb43 と新 lib を importlib で並べ `decide()` に流した) の分類は PR 本文と task の Result。

### 17.26 書いたファイルを実行する別の書き方・主 checkout 出発の git の exec 系の値 (#493 P2。20261211-git-guard-issue-493 t001)

#### 17.26.1 穴 (ddb445d = main で OK だったもの。fixture の本物の linked worktree で確認。#493 の P2 の 2 件だけ。P3 は範囲外)
- **P2-1** (cwd=W / W/scripts。前段は `cat > f <<'EOF'` / `cd <UP> && git <V> -b y` / `EOF`): `bash -c "$(cat < f)"`・`"$(head -n 9 f)"`・`"$(cat f; echo)"`・`bash 0<>f`・`exec 3<f; bash <&3`・`bash <(cat f)`・`xargs -I{} sh -c {} < f`・`cat f | xargs -I{} sh -c {}`。
- **P2-2** (cwd=T / T/scripts): `git difftool -x 'git <V> -b y'`・`--extcmd='…'`・`git config core.pager '…' && git log`。`_exec_values_deny` が出発点 W のときしか走らなかった。

#### 17.26.2 実装 (判定の系統は増やしていない。DENY を足すだけで OK にする側の変更は無い)
1. **入力の指定は `_redirect_inputs` の 1 か所**: 語の列から `< f` / `N< f` / `N<f` / `<>f` / `N<>f` (`<>` は読み書きで開く入力の指定。書き込み先の追跡から外した = 追跡が書いた側の文字列を上書きして消していた) / `<&N` (N は同じコマンドで `exec N<f` した fd。`fdmap`。exec は代入の後の最初の語で見る (`_seg_head_index` は skip 語の exec を飛ばすので、それまでは fdmap が一度も書かれず「決まらない fd」の網だけで DENY になっていた)。fd を書かない `exec <f` / `exec < f` / `exec <>f` は fd 0 (差し戻し 1 の P2-b: 後ろで stdin を指定せず (入力の指定・パイプ・`< <( )` が無く) 起動するシェル・xargs は fd 0 の f を入力として読む)。`exec` の無い・決まらない fd は「書いたファイルのどれかが危険なら危険」) を読み、(入力ファイル, 指定でない語, 決まらない fd) を返す。**シェルの stdin と xargs の入力は `seg_stdin` (segment の語全体を `_redirect_inputs` に渡す) の 1 か所で、同じ語の範囲を解く** (差し戻し 1 の P2-a: 以前はシェルの分岐だけ命令の後ろの語 `_operands(args)` を渡していたので、命令の前の `< f bash`・`0<>f bash`・`<&3 bash` を読まなかった)。**`exec` の fd の複製** (差し戻し 2 の 2): exec の分岐は `N<&M` (N 省略は 0。`exec 3<f 0<&3` のように同じ exec の中でも左から) を `fdmap[N] = fdmap[M]` と読む (`exec 3<f; exec 0<&3; bash`・`exec 3<f; exec <&3; bash`・`exec 3<f; exec 4<&3; bash <&4`)。M が決まらない (`<&$fd`・開いていない fd) か、ファイルが解決できない (`exec 3<"$X"`) なら `fdmap[N]` を「決まらない fd」にし、読む側 (`<&N`・stdin を指定しないシェル・xargs の fd 0) は「書いたファイルのどれかが危険なら危険」(fail-closed)。`N<&-` (閉じる) は対応を消さない (消すと前の版の DENY が OK になる。過検出側)。命令を決める語の列は `head_words` (先頭の代入の間にある命令の前のリダイレクトを飛ばす。`_seg_command` は `<` を命令とみなすため。skip 語 `exec` の後ろは exec のリダイレクトなので飛ばさない)。`< <(cat f) bash` は _tokenize が「`<` `<` の segment + 入れ子 + `bash` の segment」に割るので、`<( … )` の書いた側の文字列を後ろの命令の segment へ渡す (`pending_ps`)。シェルの実行するファイルの名前 (`bash script.sh` の script.sh) は今までどおり命令の後ろの語から取る。
2. **置換の中は種類で分けない** (`_written_subst_texts`): `$( … )` / バッククォート / `<( … )` の中の語のどれかが「同じコマンドで書いたファイル」なら、その書いた側の文字列を置換の値とする (cat / `cat <` / head / tail / sed -n / `cat f; echo` を区別しない = 読み取りの種類を列挙しない fail-closed)。`<( … )` は _tokenize が「語 `<` + 入れ子の segment」に割るので `procsubst_texts` が戻して同じ関数に通す。
3. **xargs の入力**: `-a` / `--arg-file` に加え `< f` / `N<f` / `<&N` / パイプの前段 (`cat f |` / `cat < f |` / `<f cat |` / `exec 3<f; <&3 cat |`。`piped_read_paths` は bash の `cat f | bash` と共有) を見る。差し戻し 2 の 1: 前段の入力の指定も `seg_stdin` (前段の segment の語全体。命令の前の `<f` / `0<f` / `<>f` / `<&N` も) で読み、前段のファイル引数は `head_words` の後の命令 (`_seg_command`) の引数から取る (以前は前段の 2 語目以降を `_operands` に渡していたので、先頭の `<f` を命令として落としていた)。前段の決まらない fd (`<&$FD cat | bash`) も決まらない fd として返す。xargs がシェルを起動するときだけ書いた側を中身として見る (`xargs echo < f` は OK のまま)。
4. **出発点が主 checkout のとき** (`_exec_values_deny(from_main=True)`): git が値をシェルで実行する入口の値 (`_git_exec_values`) を alias の値と同じ見方 (`_shell_value_may_destroy` = 破壊的 git の語・結び付け・破壊的がありうる git) で読む (T では値の中の git がそのまま主 checkout で動く)。`difftool -x meld` / `core.pager=less` / `core.editor=true|vim` のような日常の値は OK のまま。

#### 17.26.3 範囲外・限界
- `bash script.sh "$(cat f)"` のように書いたファイルの中身が引数になるだけの形は、bash が `-c` でも `<( )` でもないので見ない。`sh -c "echo $(cat f)"` は §17.25.4 のとおり過検出 (書いた側に破壊的 git があれば DENY)。
- グループ・サブシェルに付けた入力 (`{ bash; } < f`・`(bash) < f`)・`bash /dev/stdin < f`・`bash /dev/fd/3 3<f`・`"$PWD/f"` は差し戻し 1 の範囲外 (別 issue)。**→ §17.27 (#495) で塞いだ** (グループ・`/dev/stdin`・`$PWD`・暗黙の stdin・read / mapfile)。`exec 0<f` はその後の同じコマンドの全部の segment に効くものとして見る (`exec 0<&-` で閉じた後も f とみなす = 過検出側。`exec 0<g` は g に、`exec 0<&3` は fd 3 の対応に置き換える)。
- 置換・`<( )` の入れ子の中の入れ子 (`$(cat $(…))`) は一番外側だけ読む。
- fd 番号が決まらない `<&$fd` (`exec {fd}<f` の fd 変数・変数で渡した番号) は「決まらない fd」= 書いたファイルのどれかが危険なら DENY (`<&-` は閉じるだけなので読まない)。暗黙の stdin を読むコマンドを経由する形 (`exec <f; cat | bash`・`bash -c "$(cat)"`)・read / mapfile のループは差し戻し 2 の範囲外 (別 issue)。
- 環境変数で git に値を実行させる入口 (`GIT_PAGER` / `GIT_EDITOR` / `GIT_SEQUENCE_EDITOR` / `GIT_EXTERNAL_DIFF` / `GIT_SSH_COMMAND` / `GIT_ASKPASS` / `GIT_CONFIG_VALUE_*` / `--config-env`) は `_git_exec_values` の対象外 (#493 P2 の範囲外。P3 として別 issue)。 **→ §17.28 (#495 PR-B) で塞いだ** (env の前置き・export・`GIT_CONFIG_*`・`--config-env`・config の書き方の違い・キーの表)。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 55 (P2-1 の形と変種 (差し戻し 1 の命令の前の入力の指定・exec の fd 0、差し戻し 2 のパイプの前段の命令の前の入力の指定・exec の fd の複製を含む) を cwd W / W/scripts、P2-2 の形を T / T/scripts で DENY、日常の形を OK)。赤は ddb445d の lib に入れ替えて落ちること (cp 退避 → 戻して cmp)。総当たり (ddb445d と新 lib を importlib で並べ `decide()` に流した。置換の中の読み取りコマンド 10 種 × 消費側 5 種・リダイレクト 10 形 × 消費側 6 種・fd・xargs の入力 4 通り・T/Ts/W/Ws の difftool / config の値 10 種 × 12 形) の分類は PR 本文と task の Result。

### 17.27 書いたファイルを実行する残りの形 (#495 PR-A。20261212-git-guard-issue-495 t001)

#### 17.27.1 穴 (0af6c73 = main で OK だったもの。cwd W / W/scripts。f は同じコマンドの前段で書いたファイル)
パイプの前段の入力がプロセス置換 (`< <(cat f) cat | bash`・`cat <(cat f) | bash`)・前段の `<& 3` (空白あり)・出力向きの書き方で複製した fd 0 (`exec 0>&3`)・複合命令のリダイレクト (`{ sh; } 0<f`・`(bash) < f`)・実行するファイルが stdin / fd (`bash /dev/stdin < f`・`bash /dev/fd/3 3<f`)・置換の中のパスが変数 (`"$PWD/f"`)・暗黙の stdin (`exec <f; cat | bash`・`< f bash -c "$(cat)"`)・読み込んだ変数 (`while read l; do eval "$l"; done < f`・`mapfile`)。

#### 17.27.2 不変条件と実装 (DENY を足すだけ (差し戻し 1 で main 比・前の head 比とも DENY → OK 0 件を総当たりで確認)。判定の系統は増やしていない)
1. **「segment の stdin は何か」を決めるのは `_string_exec_danger` の中の `stdin()` の 1 か所**。自分の入力の指定 (命令の前・後ろ・`< <(…)`)・パイプの前段 (`output()`)・囲む複合命令 (全段) のリダイレクト / パイプ・`exec` の fd 0 を、**どれかで置き換えずに全部合わせる** (差し戻し 1。最初の版は前から順に最初に見つかったもので置き換えたため、`cat f | bash < /dev/stdin` (/dev/stdin は前段そのもの) が OK になり、main が前段と自分の入力を合わせて見て DENY にしていた `cat f | bash < g` も OK に縮めた)。シェル・xargs・置換・read が同じ答えを見る。
2. **構造は `_stdin_structure`**: tokens から、パイプの前段 (`feeds`) と、囲む複合命令 (`{ }` `( )` `while` `until` `for` `select` `if` `case`。`outer`) を作る。閉じの語のリダイレクトとパイプは中の全部の segment に効く。`)` の直後の区切りは語の無い segment なので落ちていた → `_Parsed.pop_seps`。`case` の型の `)` は `(` の枠でなければ閉じない (周りの loop の枠を早く閉じない)。閉じのリダイレクトの相対パスは複合命令の最初の segment の位置で解く。
3. **出力 (`output()`)** はコマンドの種類を分けない: 入力のリダイレクト・ファイル引数・置換・stdin の素通しに書いたファイルがあれば、その中身が流れうる (fail-closed)。
4. **実行する側**: シェルの stdin、`/dev/stdin`・`/dev/fd/N`・`/proc/self/fd/N` のファイル引数 (`_dev_fd` / `fd_texts`)、`bash -s` (差し戻し 1: -s は最初の operand より前のシェル自身のオプションにあるときだけ stdin から実行とみなす。`bash f -s` の -s は f への引数で、bash は f を実行する。ファイル引数の判定は -s があっても残す = `bash -s f` は main どおり DENY)、xargs のシェル、置換 (`derived()`: 名指し + stdin を読む形 + fd を読む形)、`read` / `mapfile` / `readarray` / 代入 / `for` で中身を持った変数の参照 (`tainted`。eval・`-c`・命令の位置・here-string)。
5. **fd の複製**は `<&` と `>&` を同じに読む (dup2 は向きを見ない。`_redirect_inputs` は `<& 3`・`0>&3` も読む)。
6. **置換の中のパス**: `$PWD` は cwd で解く。ほかの変数が残れば書いたファイルの全部を中身とする (決まらない fd と同じ)。入力のリダイレクトのパスも同じ。
7. **長いパイプライン**は前段を先頭から順に解いて覚える (再帰を深くしない。最初の版は 1500 段で `RecursionError`)。

#### 17.27.3 範囲外・限界
- 過検出 (fail-closed 側。書いた側に破壊的 git があるときだけ): 自分の入力の指定が前段・複合命令・exec の fd 0 を実際には置き換える形 (`cat f | bash < g`・`< /dev/null`・`0<&-`・`exec <f; bash < g`。main も前段と自分の入力を合わせて見ていたので、前段の分は main でも DENY)・`cat f | read l; eval "$l"` (read はパイプのサブシェル)・`exec <f; echo hi | bash` (前段が stdin を読むかは分けない)・`bash -c "echo $l"` (中身が引数になるだけ)・`exec <f; bash -c "$(date)"`・置換の中に `$PWD` 以外の変数がある形 (`$(cat "$X")`)・`exec 0<&-` で閉じた後。
- 追わないもの: 外の stdin を `-c` の文字列の中のシェルが読む形 (`bash -c bash < f`)・関数呼び出しに付けた入力 (`g() { bash; }; g < f`)・別のファイルへ写してから実行 (`cat f > g; bash g`・`cp`)・`mapfile -C` の callback・`coproc`。
- 時間: パイプラインの段数の 2 乗。400 段で約 1 秒、1500 段で約 10 秒。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 56 (穴の形と変種・差し戻し 1 の自分の入力の指定 × 前段 / 複合命令 / exec と -s の位置の形を W / W/scripts で DENY、日常の形と中身が無害な f を OK、450 段)。赤は 0af6c73 の lib に入れ替えて落ちること (cp 退避 → 戻して cmp。落ちるのは #495 の項目だけ)。総当たり 1 巡目 (8248 件) は main=DENY → 新=OK を 0 件と書いたが誤りだった: 軸に「自分の入力の指定 + パイプの前段」と「ファイルより後ろの -s」が無く、レビューの 2272 件で 84 件の退行 (`cat f | bash < /dev/stdin`・`bash f -s` 等) が出た。差し戻し 1 の後の総当たり (0af6c73・前の head 73e845e・新 lib を importlib で並べた 20528 件: 中身 4 (危険 2 / 安全 2) × cwd W / W/scripts × [stdin の由来 18 (前段・命令の前後・exec の fd 0 と複製の両向き・グループ・サブシェル・while・プロセス置換・前段の /dev/stdin) × 自分の入力の指定 8 (無し・g・/dev/null・/dev/stdin・/dev/fd/0・/proc/self/fd/0・`<&0`・`0<&-`) × 消費側 15 (シェル・-s・xargs・/dev/stdin・source・-c / eval の `$(cat)`・read / mapfile・実行しない cat / head / grep)] + [ファイル引数の形 406 (bash / sh × オプション 13 (-s・-xs・-O 値・-o 値・-- 等) × -s の位置 (ファイルの前 / 後 / 引数の後) × 入力の指定)]): main=DENY → 新=OK は 0 件、73e845e=DENY → 新=OK も 0 件。main=OK → 新=DENY は 4792 件で全部中身が危険な f、うち 2912 件は f を実行する消費側、1880 件は自分の入力の指定が置き換える形 (`< g`・`< /dev/null`・`0<&-`。上の過検出)。中身が無害な f と実行しない消費側 (cat / head / grep) の新 DENY は 0 件。

### 17.28 git が値を実行する入口・subtree -h (#495 PR-B。20261212-git-guard-issue-495 t003)

#### 17.28.1 穴 (6eadc62 = main で OK だったもの。fixture の本物の linked worktree で確認)
- **config の書き方** (T / Ts と W / Ws): `git config set core.pager '…' && git log` (git 2.46 以降の書き方)・`git config --file .git/config core.pager '…'`・`-f`・`--file=`・`set --append`。`_git_exec_values` の config 分岐が「`-` で始まらない語の先頭 2 つ」を key / value としていたので、`set` やオプションの値 (`.git/config`) を key と読んでいた。
- **env の前置き・env 経由** (T / Ts と W / Ws): `GIT_PAGER=` / `GIT_EXTERNAL_DIFF=` / `GIT_SSH_COMMAND=` (T)、`GIT_EDITOR=` / `GIT_PAGER=` / `GIT_SEQUENCE_EDITOR=` / `EDITOR=` / `VISUAL=` … (W。T では他の判定で DENY になっていたものもある)・`export X=…; git …`・`GIT_CONFIG_COUNT` + `GIT_CONFIG_KEY_n` / `GIT_CONFIG_VALUE_n`・`GIT_CONFIG_PARAMETERS`・`--config-env=core.pager=VAR` / `--config-env core.pager=VAR`。
- **表に無いキー** (W / Ws。T では文字列判定で DENY になっていた): `interactive.diffFilter`・`gpg.program`・`gpg.<fmt>.program`・`filter.*.clean / smudge / process`・`diff.*.textconv` / `diff.*.command`・`merge.*.driver`・`core.fsmonitor` 以外の表外キー。
- **alias の値の `$GIT_PREFIX`** (W / Ws): `git -c alias.zz='!cd "$GIT_PREFIX"../../../.. && git <V> -b y' zz` を W/scripts で呼ぶと GIT_PREFIX=`scripts/` で主 checkout へ戻る。評価器は `$GIT_PREFIX` を決まらない語として cd を UNCERTAIN にし、最上位からの評価でも戻りを言えなかった。
- **過検出 (nit)**: `git subtree -h` が T / Ts で DENY (`h` / `help` が `_SUBTREE_SHORT` / `_SUBTREE_LONG` に無く「読めないオプション」)。

#### 17.28.2 実装 (判定の系統は増やしていない。OK にする側の変更は `subtree -h` だけ)
1. **入口は `_git_exec_values(args, env)` の 1 か所**。返り値は (値, 決まるか, env の入口か) の列 (env の入口 = env の名前・`GIT_CONFIG_*`・`--config-env`。5. の T での読み方だけに使う)。`-c key=value`・同じコマンドの `git config` (どの書き方でも)・`--config-env` (2 つの書き方)・env (`_env_exec_values`: `_EXEC_ENV_NAMES`・`GIT_CONFIG_KEY_n` / `GIT_CONFIG_VALUE_n`・`GIT_CONFIG_PARAMETERS`)・既存の rebase -x / bisect run / submodule foreach / filter-branch / difftool -x。設定 1 つ (key, value) の読み方は `_config_pair_exec` の 1 か所 (表のキー・`!` の alias・key が決まらなければ値を見る・決まらない alias の値は `!` でありうるので値を見る)。
2. **env の出どころ** は `_git_env(words, k, cmd_env)`: 同じコマンドの代入だけの segment (`export X=…` / `X=…` / `declare -x`。`_command_env`。git の前か後ろかを問わない = 破壊的がありうる側。既に export された名前は代入だけで子に渡る) に、命令の前置き・`env X=…` の代入 (`_seg_command` が飛ばす語。`_prefix_assigns` の 1 か所) を重ねる。呼び出し元は `_exec_values_deny` (出発点 T / W) と `_string_exec_danger` (W で評価器が決められないとき) の 2 つで、どちらも同じ関数で env を作る。
3. **config の位置引数** は `_config_positionals`: 値を取るオプション (`_CONFIG_VALUE_OPTIONS` = `-f` / `--file` / `--blob` / `--type` / `--default` / `--comment` / `--value`) の値を飛ばし、先頭の `set` を外す。key と value は残りの先頭 2 つ。`--local` / `--worktree` / `--global` / `--add` / `--replace-all` は `-` で始まる語なので位置引数に入らない。
4. **キーの表** `_EXEC_CONFIG_KEYS` (git-config(1) で値をシェルで実行する・コマンドとして起動すると書かれたキー): `core.{pager,editor,sshCommand,askPass,fsmonitor,gitProxy,alternateRefsCommand}`・`sequence.editor`・`pager.*`・`interactive.diffFilter`・`diff.external`・`diff.*.{command,textconv}`・`{difftool,mergetool}.*.{cmd,path}`・`merge.*.driver`・`filter.*.{clean,smudge,process}`・`gpg.program`・`gpg.*.program`・`gpg.ssh.defaultKeyCommand`・`credential.*helper`・`sendemail.[*.]{sendmailCmd,smtpServer,toCmd,ccCmd,headerCmd}`・`{browser,man}.*.{cmd,path}`・`remote.*.{uploadpack,receivepack}`・`trailer.*.{cmd,command}`・`submodule.*.update`・`uploadpack.packObjectsHook`。env の表 `_EXEC_ENV_NAMES`: `GIT_EDITOR`・`GIT_PAGER`・`PAGER`・`GIT_SEQUENCE_EDITOR`・`GIT_EXTERNAL_DIFF`・`GIT_SSH_COMMAND`・`GIT_SSH`・`GIT_ASKPASS`・`SSH_ASKPASS`・`GIT_PROXY_COMMAND`・`EDITOR`・`VISUAL`。
5. **値の読み方は出発点で今までどおり**: T / Ts は `_shell_value_may_destroy` (値の中の git がそのまま主 checkout で動く)、W / Ws は `_exec_value_danger` (主 checkout へ戻る・結び付ける)。**同じコマンドの中で決まらない形で作った値** (`_exec_value_unresolved`: 置換 `$(…)` / `` `…` `` / `<(…)` を含む (引用された cat ヒアドキュメントの置換は本文に置き換えた後で) か、`_command_unresolved_names` の変数を参照する) は、出発点が T でも W でも DENY。**外から来た変数** (このコマンドで定義していない `$EDITOR` / `$PAGER` / `$HOME` / `$KEY`。起動時の環境の値で、Bash の呼び出しをまたいで持ち越せない) を含むだけの値は、それだけを理由に DENY にせず main と同じく上の評価に通す (差し戻し 1)。加えて、外から来た変数を語から外した形 (同じコマンドで代入した名前は書いた値に置き換える) でも同じ評価に通し、どちらかが危険なら DENY (`GIT_PAGER="$X && cd <UP> && git <V> -b y"` の決まった後ろを、先頭の語が決まらないことで見失わない。DENY を足すだけ)。位置・特殊パラメータ (`$1`・`$@`。`set --` / 関数の引数で同じコマンドが決める)・間接参照 (`${!n}`)・nameref (`declare -n`) は追わずに DENY。ただし T / Ts の **env の入口** (main は値を見ていなかった) では、外から来た変数を語から外して (`${NAME:-word}` 等は word を残す。`_inherited_env_text`) `_shell_value_may_destroy` に通す (`GIT_PAGER="$PAGER" git log` の `$PAGER` を「先頭の語が決まらない git」と読まない)。main が見ていた入口 (-c / config / rebase -x …) は素の文字列のまま読む (T の `git -c core.pager="$PAGER" log` は main と同じく DENY)。
   - `_command_unresolved_names(parsed, cwd)` (同じコマンドの中で決まらない形で作られた値を持つ変数): 代入 (`X=…`・export / declare …・命令の前置き・`env` / `env -i` / `X=1 env A=1` / `command env` の引数の代入。前置きと包みの引数は `_git_env` と同じ `_prefix_assigns` で数える = 差し戻し 2) の値が置換を含むかこの集合の変数を参照する (2 段以上の `a=$(…); b="$a"` も追う。外から来た変数だけを参照する `K="$HOME/.ssh/k"` は入れない)・read / mapfile / readarray / printf -v / for / select / getopts が定義しうる名前 (名前の形の語の全部 = 多めに数える。`MAPFILE` / `REPLY` も)・source / `.` / eval があれば「何でもありうる」(plan.sh pull が書く形の `.crewvia-env` (`_crewvia_env_only_exports`) は CREWVIA_* だけを定義する)。位置は問わない (git より後ろの定義も数える = 破壊的がありうる側)。
6. **`$GIT_PREFIX`** (`_git_prefix_known`): git は `!` の alias を最上位で実行し、GIT_PREFIX に呼んだ位置 (最上位からの相対・末尾 `/`) を入れる。`_alias_deny` (呼び出し) と `_alias_defs_deny` (定義) の最上位からの評価で、値の中の `$GIT_PREFIX` をその値で解く。最上位で呼んだとき (空) は `./` で解く (`_expand` は空の値を「決まらない」と読むため。`./"$GIT_PREFIX"../..` は同じ行き先、`"$GIT_PREFIX"/x` は実際には `/x` だが `.//x` と読む = 過検出側)。
7. **filter の git-lfs**: 文字列規則 `DESTRUCTIVE_VERB_RE` は `git-lfs clean` の `git` と `clean` を語として読むので、`filter.*.{clean,smudge,process}` の値が `git-lfs` + 記号の無い語だけ (`git lfs install` が書く既定の値) のときは値として足さない (`_GIT_LFS_FILTER_RE`)。filter の値は main では見ていなかったので OK にする側の変更ではない。共有の文字列規則は変えていない (変えると main で DENY だった `-c core.pager='git-lfs clean'` が OK になる)。
8. **subtree -h** (§17.24 の `_subtree_parse`): `-h` を値を取らない短いオプション、`--help` / `--help-all` (完全一致・値なし) を読めるオプションに数える。verb を伴う形 (`-h pull`・`-h add -P x y`) は verb で今までどおり DENY。前方一致 (`--hel`)・値付き (`--help=x`)・`-hx` は読めないオプションのまま DENY。

#### 17.28.3 実測 (fixture の中だけ。git 2.43.0。値は `echo …` で、`git var GIT_EDITOR` / `GIT_PAGER` で git が読んだ値を見た。GIT_EDITOR 等は unset してから)
- `--config-env=core.editor=P` も `--config-env core.editor=P` (2 語) も P の値を読む。`GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.editor GIT_CONFIG_VALUE_0=…` を読む (VALUE が無ければ `fatal: missing config value GIT_CONFIG_VALUE_0`・exit 128)。`GIT_CONFIG_PARAMETERS="'core.editor'='…'"` を読む。`GIT_EDITOR=…` / `EDITOR=…` を読む。`export GIT_PAGER=…; git var GIT_PAGER` も読む。
- git 2.43 は `git config set core.editor x` を `error: key does not contain a section: set` (exit 2) で断る (2.46 以降は書く)。判定は版に依らず書く側に倒す。
- `!` の alias を W/scripts から呼ぶと `GIT_PREFIX=scripts/`・`PWD` は W (最上位)。W から呼ぶと GIT_PREFIX は空。
- `git subtree -h` は使い方を出して exit 129 (何も書かない)。`--help` は git が `git help subtree` に回す。
- 判定の総当たりは決して実行せず `decide()` だけ。本物の主 checkout では何も実行していない。

#### 17.28.4 範囲外・限界
- **決まらない値の扱い (差し戻し 1 で直した)**: attempt 1 (9d61281) は変数を 1 つでも含む値を全部 DENY にしたので、`GIT_SSH_COMMAND="ssh -i $HOME/.ssh/k" git fetch`・`GIT_PAGER="$PAGER" git log` (T / W)・`git -c core.editor="$EDITOR" commit`・`git rebase -x "pytest -q $F"` (W) 等の日常の形が main=OK → DENY になっていた。今は「同じコマンドの中で決まらない形で作った値」だけを DENY にし、外から来た変数は main と同じ評価に通す (§17.28.2-5)。OK に戻した形は Test 57 の OK 側。残る過検出 (main=OK → 新=DENY・外から来た変数の分): T / Ts で、main が値を見ていなかった config の書き方 (`git config set|--file|-f …`) と表に足したキー (`gpg.program`・`diff.*.textconv`・`filter.*.clean`・`interactive.diffFilter`) の値の先頭が外から来た変数の形 (`git config set core.pager "$PAGER"`)。main が見ていた `git config --global core.pager "$PAGER"` (T で DENY) と同じ読み方を当てた結果 (主 checkout で exec の設定を変数で書く形。日常ではない)。位置・特殊パラメータ (`git rebase -x "pytest $1"`) は W でも DENY (追わない)。
- 過検出 (fail-closed 側): 同じコマンドの中の source / `.` / eval の後は、その後ろの外から来た変数も「何でもありうる」として DENY (`source ./x.sh; GIT_EDITOR="$EDITOR" git commit`。plan.sh pull が書く形の `.crewvia-env` は除く)・read / mapfile / for 等の語のうち名前の形のものは全部定義とみなす・env / config の値に `git-lfs clean` を書いた非 filter のキー (`-c core.pager='git-lfs clean'` は main でも DENY)・最上位で呼んだ alias の `"$GIT_PREFIX"/…` (実際は `/…`)・git より後ろの代入 (`git log; GIT_PAGER='…'`)・`GIT_CONFIG_COUNT` の無い `GIT_CONFIG_KEY_n`。
- `--config-env core.pager=P` (2 語) は、`_git_effective_dir` が `--config-env` を値を取らないオプションと読み `core.pager=P` をサブコマンドにする (T では未知のサブコマンドとして DENY = main と同じ)。読み方を直すと main で DENY だった形が OK になるので変えていない。値は `_git_exec_values` が別に読む。
- 追わないもの: `include.path` / `includeIf` で読み込む設定ファイルの中身・`core.hooksPath` の指すディレクトリ・`GIT_EXEC_PATH` (どれも値がパスで、書いたファイルを経由する)・決まらない値の定義 (`v=$(echo '!…')`・`printf -v`・`read v <<<`) を W で定義して**後で別のコマンドで**呼ぶ形 (§17.25.4 の限界どおり。同じコマンドの定義は決まらない値として DENY)・T / Ts から `cd <W> && git difftool -x '…'` の過検出・`exec 0<f; exec 0<&-; bash` の過検出 (#495 の範囲外の nit)。

**テスト**: `scripts/test_main_repo_git_guard.sh` の Test 57 (1〜3 の形と変種を T / T/scripts、1〜4 を W / W/scripts で DENY、日常の形を OK、`git subtree -h` / `--help` / `-q -h` を OK、動詞を伴う `-h pull` 等は DENY)。赤は 6eadc62 の lib に入れ替えて落ちること (落ちるのは Test 57 の 116 件だけ。cp 退避 → 戻して cmp)。総当たり (6eadc62 と新 lib を importlib で並べた 20076 件: cwd T / Ts / W / Ws × 値 14 (危険 2 = T の形 `git <V> -b y` と W の形 `cd <UP> && git <V> -b y`・日常 10・決まらない 2) × [キー 16 (exec 14 + user.name + `!` の alias) × 入口 17 (-c・config の書き方 12・GIT_CONFIG_COUNT・--config-env 2 形・export + --config-env・GIT_CONFIG_PARAMETERS) + env 10 (exec 9 + LANG) × 入口 6 (前置き・env・export ;・export &&・代入 ;・commit の前置き) + rebase -x / difftool -x] + GIT_PREFIX の alias 50 (書き方 5 × 戻り 5 × 危険 / 日常) × -c / config + subtree 19): main=DENY → 新=OK は 20 件で全部 `subtree -h` とその変種 (T / Ts の `-h`・`--help`・`--help-all`・`-q -h`・`-d -h`・`-h -q`・`-qh`・`-P x -h`・`-h split`・`-h diff`)。main=OK → 新=DENY は 3612 件 (分類は task の Result)。

**差し戻し 1 (attempt 2)**: 総当たりを 6eadc62 (main)・9d61281 (attempt 1)・新 head の 3 つの lib で 19920 件 (cwd 4 × [値 35 (危険 2・日常 6・外から来た変数が先頭 3 / 引数 3・外から来た変数 + 決まった危険 3・同じコマンドの固定の代入 2 / 危険 2・同じコマンドの置換 2・置換 / read / mapfile / source / 2 段 / export の変数 7・位置パラメータ・間接参照・nameref 各 1・外から来た変数を含む代入の危険 2) × (キー 9 × 入口 12 + env 6 × 入口 5 + rebase -x / difftool -x) + subtree 80])。main=DENY → 新=OK は 96 件で全部 `subtree` の help。main=OK → 新=DENY は、決まった危険 (`git <V> -b y` / `cd <UP> && …`。外から来た変数・固定の代入と組み合わせたものも) か、同じコマンドの中で決まらない形で作った値か、上の T / Ts の config の書き方・表のキーの外から来た変数が先頭の形 (246 件) だけ。外から来た変数の日常の値 (先頭・引数) の新 DENY は W / Ws で 0 件・T / Ts の env の入口で 0 件。赤: 6eadc62 の lib では Test 57 の 168 件・9d61281 の lib では Test 57 の 84 件 (OK に戻した形と nameref 等) が落ちる (他は 0)。

**差し戻し 2 (attempt 3)**: `env Q=… git --config-env=<key>=Q` (`env -i`・`X=1 env`・`env A=1 Q=…`・`command env`・2 語の `--config-env`) は、`env` の引数の代入が `_command_unresolved_names` に数えられず、`--config-env` が置き換えた `$Q` を外から来た変数と取り違えて W / Ws で OK になっていた (差し戻し 1 の総当たりの入口に無かった)。命令の前置きと包みの引数の代入を `_prefix_assigns` の 1 か所で数え、`_git_env` と `_command_unresolved_names` の両方がそこから読む (§17.28.2-2・-5)。総当たりは 6eadc62 / 9d61281 / 1f3bf94 / 新 head の 4 lib で 229956 件 (入口に `env` 経由の `--config-env` 7 形を足した): main=DENY → 新=OK は 360 件で全部 `subtree` の help・1f3bf94 → 新 head は 6456 件で全部 OK → DENY (同じコマンドの中で決まらない形で作った値 5784・`cd <UP>` を含む決まった危険 672。T / Ts は `… | while read -r v; do Q="$v" git --config-env=…` の 56 件だけ)。`env Q="$PAGER"` / `env Q="ssh -i $HOME/.ssh/k"` / `env Q=less` は OK のまま。赤: 1f3bf94 の lib では Test 57 の 50 件 (足した `env … --config-env` の形) が落ちる。
