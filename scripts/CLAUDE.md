# scripts/ の作業メモ（このディレクトリで作業するときだけ読み込まれる）

lib ごとの**破ってはいけない契約**の要約。理由・経緯・全経路の棚卸しは `knowledge/file-map.md`
（旧 root CLAUDE.md の各ファイル項）と、そこから張った設計文書にある。

## 読み取りの入口（`lib_task_cards.py` / `lib_daemon_state.py`）

- queue / registry / config のファイルを開くコードは、必ず `lib_task_cards` の入口
  （`read_task_card()` / `read_regular_text()` / `read_regular_text_or_unreadable()`）を通す。
  task カードを読むのは 5 者（plan.sh・dispatcher.sh・watchdog.py・verifier-dispatcher.sh・taskvia-sync.sh）とも
  `list_task_cards()` だけ。フォールバックは持たない（単体コピーの隔離テストでは lib ごと置く）。
- **`Unreadable` 契約**: 読み取りの失敗を `None` / `{}` / `[]` で返さない。`Unreadable` は空の入れ物として
  振る舞わず、`bool()` / `len()` / `in` / `[]` / 反復 / `.get()` がすべて `TypeError` になる。分岐は
  `is_unreadable()` / `is_missing()`（**ENOENT だけが「本当に無い」**。`Path.exists()` は `EACCES` も False に潰す）。
- **空リストは「カードが 1 枚も無い」の意味だけ**。走査に失敗したときは終端でないプレースホルダを 1 件返す
  （`all(status in TERMINAL)` が `[]` に True を返し、未完了の兄弟を残したまま mission が done になる）。
- task の識別子はファイル名。`id` 欄の食い違うカード・通常ファイルでないカードは `[破損]` として保留（例外にしない）。
- 依存欄の検証（`blocked_deps_problem()` / `released_deps_problem()`）は要素を 1 つも落とさない
  （`blocked_by: [null]` を「依存なし」にしない）。
- デーモン側 JSON 状態ストアは `lib_daemon_state.load_json_store(path, check=...)` が唯一の入口。壊れたエントリが
  1 つでもあればストア全体が `Unreadable`。
- 例外は `plan.sh` の `load_state()` 1 つだけ（`knowledge/empty-vs-unobservable.md` §4）。
- `plan.sh done` は、Result に `approved_head:` の形の行があるのに gate の読み口（`result_section` → `lib_ci_status.approved_head`）で承認 head が読めなければ拒否する（exit 3・何も書かない・`error_code=APPROVED_HEAD_NOT_LAST`。形の判定は `lib_ci_status.has_approval_line` / `approved_head` の 1 か所。`tests/test_done_refuses_unreadable_approved_head.py`）。

## 書き込みの入口（`lib_state_store.py`。**plan.sh の queue への書き込みは全部ここを通る**（S3 / t012））

- queue への書き込みの唯一の入口（`knowledge/state-store.md` §3・§4.1）。`atomic_write_text`（tmp → fsync → replace → **親 dir fsync**・
  mode 引き継ぎ）/ `atomic_remove` / `transaction()`（`queue/.lock`・取得後に読み直す・入れ子は即 `NestedTransaction`）/
  `Txn.recover()`（R-1〜R-4。**正本は書かない**。plan.sh が `recover_before()` で呼ぶ = S4 / t016。下の「回復」）/ `diagnose()`（書かない）/
  監査ログ `queue/audit/transitions-YYYYMMDD.jsonl`（1 トランザクション = 1 行。Result・理由・本文は出さない）。
- **plan.sh は `with_lock()` の中の `save_task` / `save_mission` / `save_state` / `publish_assignment` / `retire_assignment` /
  `classify_assignment` だけで queue を書く**（`_txn()` = lib の `Txn` への委譲）。`with_lock` の外で呼ぶと `RuntimeError`。
  plan.sh に直列化（`dump_yaml` 等）・原子的書き込み・assignment の判定のコピーを戻さない
  （`tests/test_state_store_serialization_matches_plan_sh.py` / `tests/test_state_store_callers.py`）。
  lib は**普通に import** する（`_load_scripts_module` は `sys.modules` に載せないので dataclass を持つ lib は読めない）。
- queue の下のディレクトリは `os.makedirs` ではなく `ensure_dir()`（作成 + 作った dir の親を fsync）で作る。新規ファイルの mode は
  `0666 & ~umask`（旧 `open(.., 'w')` と同じ）、既存ファイルの置き換えは元の mode を保つ（`knowledge/state-store.md` §4.2）。
- 書けない・読めないは**例外**（`StoreWriteError` / `StoreReadError` / `LockBusy`）。`None` / `False` / 成功に潰さない。
  plan.sh の `with_lock` が終了コードに写す（`LockBusy` → 4、それ以外 → 1）。assignment 撤去の失敗だけは今までどおり warn して続行。
  監査ログだけは書けなくても遷移を止めず stderr に警告。本文（Result・理由）・env・token は出さない。
- 障害注入は `FAULT_HOOK`（モジュール変数。env スイッチは付けない）。呼び出し元は plan.sh・`lib_registry.py`（workers.yaml の
  原子的書き込み）・`taskvia-sync.sh`（map の `locked_update_json`）だけ（`tests/test_state_store_callers.py` の許可表）。
  dispatcher / hooks / verifier-dispatcher は import しない —— **card を書きたいなら plan.sh の subcommand を呼ぶ**
  （S5 / t020: verifier-dispatcher は `plan.sh verifying`、hooks/pre-compact.sh は `plan.sh snapshot`。どちらもロックの中で
  card を読み直す。ロックの外で card を丸ごと読んで書き戻すと、その間に done が進めた status を巻き戻す）。
- **ロック外の書き込み**の入口も lib: 1 ファイルの原子的な書き込みは `atomic_write_text`（`.crewvia-env`・workers.yaml）、
  専用ロックが要る小さな共有 JSON は `locked_update_json`（taskvia map。キャッシュだけ `on_unreadable='reset'`）、
  mission dir の rename は `durable_rename`（元と先の**両方**の親 dir を fsync。`shutil.move` は通さない）。
- **構造ガード**: lib を通らない queue / registry への書き込みが増えたら CI が赤
  （`tests/test_queue_writes_go_through_the_store.py`。表は `(ファイル, 関数) → (件数, 理由)`）。書き込みを足す・消すときは
  表の件数を直す。通せない理由があるなら理由つきで足す（`knowledge/state-store.md` §6.1）。
- `parse_opts()` は queue の骨組み（`missions/` `archive/`）を作らない。作るのは `with_lock()` の中（ロックを取った後）。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。card・mission・state・assignment は 1 バイトも書き換えていない
  （`knowledge/state-store.md` §4.1）。

## 回復（card = 正本・assignment / `.identity` = projection。S4 / t016）

- **ロックを取った直後・前提検査より前**に plan.sh の `recover_before(cards, agents, add_missions, archive_slugs)` が
  `Txn.recover()` を呼び、card が言っていることに projection を合わせる（R-1 枠を作る / R-2 孤児の枠を消す / R-3 `next_task_id` /
  R-4 退避済みを `active_missions` から外す）。**正本（status / worker / started_at）は書かない**。範囲は名指しの card・その worker の枠・
  **逆引き**（この card を指す枠）・呼び出し元の枠だけ（queue 全体は走査しない）。呼ぶコマンドは
  `knowledge/state-store.md` §2.7 の表。`reap-orphan-assignment` は自身が R-2 なので呼ばない。
- **例外: reopen の未完の intent**（t059）。`recover_before` は projection の回復の後に、範囲の mission の未完の `reopen-intents/` を最後まで実行する（下の「reopen と下流の無効化」）。これは正本（card の status 等）を書くが、Director が決めた操作の続きであって推測した修復ではない。
- **回復は拒否を 1 つも足さない**。表に無い食い違い（`reported:<コード>`）は stderr と監査ログに 1 行出して**書かずに**本体へ進む。
  回復自体の書き込みが失敗しても本体は止めず警告する（止めると出口が消える）。修復・報告の `op=recover` の行は lib が**その場で**
  監査ログに追記する（本体が後で `die` しても残る）。env の停止スイッチは付けない。
- R-2 で消してよい status の集合は `lib_state_store.is_orphan_target(status, worker)` の 1 定義（手放し済み ∪ needs_director ∪
  worker の無い pending）。`reap-orphan-assignment` も同じ関数。blocked / verification_failed 等を足さない（Director が作業中の card に
  `update --status` で付けても Worker は動いており、消すと動いている Worker を殺す経路になる）。
- R-1 は**所有の証拠**（`worker = A` の in_progress の card が missions/ **と archive/** の全体でこの 1 枚だけ）を読んだときだけ書く。
  `plan.sh archive` は status を検査しないので archive/ にも A の card が残りうる。読めない card があれば書かない。
- `plan.sh store-check [--mission <slug>]` は同じ判定を**書かずに**列挙する読み取り専用の入口（ロックなし。2 回連続で出たものだけが本物）。
- done は `D0 拒否 → D1 自分の card に pr_number → D2 依存先へ伝播 → D3 done → D4 枠撤去 → D5 mission done` の順（派生値は正本より前）。
  D0 の 2 つの拒否は exit 3・何も書かない・出口をメッセージに出す。順序を戻すと `tests/test_projection_recovery_on_lock.py` が赤。

## 依存（`lib_dep_rules.py`）

- 「依存が満たされた」の唯一の定義（`card_dependencies()`）。pull・task-graph・status・dispatcher がここだけを読む。
  コピーしない。**`failed` の依存は「保留（HELD）」**で、進める出口は Director の `plan.sh release-dep <id> --mission <slug>` だけ。
- 共有規則に env 停止スイッチを付けない（dispatcher と plan.sh で答えが割れる）。

## Worker のモデルの記録（`lib_worker_model.py`。モデルの段上げ PR-1。設計 `knowledge/model-escalation.md` §4.2）

- `registry/workers/<Name>/model.json`（`model` / `source` / `bound_task` / `written_at`）。書き手は start.sh（CLI `lib_worker_model.py record`）だけ、読み手は plan.sh pull だけ（`recorded_model()`）。
  pull が card の `execution_model`・record の `model`・台帳の `model`（閉じた試行の分）に写す。**記録が無い・読めない・モデルが空なら欄を書かない**（`unknown` を作らない・pull は止めない）。
- `reserve` は前の試行の `execution_model` を消す（持ち越さない）。`execution_model` は `EXECUTION_FIELDS` に**入れない**（欄の無い card が今と同じに読める）。
- **plan.sh は `lib_task_cards` を別に読み込むので `Unreadable` / `is_missing` の isinstance は lib 側とは別のクラス**。「無い / 読めない / 値」の判定は lib の関数に閉じ、plan.sh で `rec['…']` や `is_missing(rec)` を直接使わない。
- PR-1 は割り当てを変えない。戻し方: revert → sync。`model.json`・card の `execution_model`・record の `model`・台帳の `model` は残ってよい（旧コードは読まない）。

### モデルの段上げ PR-2: `model_override` の欄と Worker の束ね（設計 §4.3〜§4.5・§4.8）

- **別名の段は `lib_model.ESCALATION_LADDER` の 1 か所**（`is_alias` / `alias_of` / `escalate` / `effective_model`）。`model_override`（card の欄・別名だけ・`add` は受け付けない）の検査は plan.sh の `update` / lint / store-check / dispatcher / pull が全部これと `lib_worker_model.override_of` を通す。壊れた値は既定モデルに倒さず、dispatcher は割り当てず（Director に `model-override-invalid-<slug>-<tid>` を 1 回）、pull は exit 3、`model-for` は exit 1。
- **割り当ての判定は `lib_worker_model.worker_may_take(record, task_meta, slug)` の 1 関数**（§4.3 の表）。dispatcher は `worker_may_take_task(agent, meta, slug)` の 1 か所で `lib_worker_target` の後に AND（割り当て・退役の `takeable_pending`・`no_worker` の 3 か所が全部ここ。理由は最初に断った 1 つ）。plan.sh pull は `_WORKER_MODEL.worker_may_take_for()`（記録の読み込みごと lib の中。`Unreadable` の isinstance を plan.sh 側でしない）を `--task` の照合（exit 3）・自動の絞り込み・**予約の再開 2 経路（自動の resumable と明示の in_progress が合流する 1 か所。断れば exit 3・何も書かない）**で呼ぶ。dispatcher の断った原因は `worker_take_verdict`（`target` / `model`。ログのキーも `target_skip_` / `model_skip_` に分ける）。**env の停止スイッチは付けない**。
- **退役**（dispatcher）: `_rec_known = _target_known and (is_missing(model.json) or not is_unreadable(model.json))`。model.json が**無い** Worker は override の task を永久に取れないので退役でよい・**読めない**ときは待機（ログのキーは `model_rec_unknown_<Name>`。TARGET_DIR の記録のせいなら従来の `target_only_<Name>`）。task が 1 つも残っていなければ（`has_any` が偽）今どおり退役。
- `plan.sh update --model-override haiku|sonnet|opus|none`（skills に `codex-review` を含む card には別名を付けられない = exit 2。付いてしまっている card は dispatcher が codex-review の分岐の前で保留し `model-override-codex-review-<slug>-<tid>` を 1 回通知。`none` は `model_at_cap_*` も消す）・`plan.sh model-for <tid> --mission <slug>`（読み取り専用・ロックなし・`_INTENT_FREEZE` は allow・決められなければ exit 1 で stdout 空）。status は `model=opus↑`、pull の JSON は別名のときだけ `model_override`。
- start.sh: `CREWVIA_BIND_TASK=<slug>/<tid>`（worker だけ）。モデルは `plan.sh model-for` から（明示 env > card の実効モデル > 既定。env が低いと警告）、`model.json` に `bound_task`・`source: override`、kickoff は `plan pull --task … --mission …`。**model.json を書けなければ束ねの有無に関わらず起動しない**（前任の読める記録が新しい Worker の許可として残らないように。`refusals.log` の `kind=bind-task-record`）。**書く時点は spawn の中**: `mux_spawn … --pre-launch-cmd "<record の shell>"`（`lib_mux.py spawn`。4 backend の `spawn()` が「この名前は空いている（husk は空き）」と決めた後・起動の直前に `_pre_launch_ok()` で呼ぶ。「生きているか」の判定は spawn の 10/11 の 1 か所で、生きた Worker が居れば記録のコマンドは走らず model.json は 1 バイトも変わらない。失敗は exit 12 = 何も起動しない）。spawn が他の理由で失敗したら、この呼び出しが書いた記録（印のファイルがある）だけ消す。退避・復元はしない。2 つの start.sh が同名で同時に走る競合は範囲外（設計 §12）。source は card に `model_override` があれば `override`・無ければ `skill`（`plan.sh model-for --source` の 2 行目）。値が壊れている・card が無い・`model-for` が失敗なら**起動しない**（exit 1・`refusals.log` の `kind=bind-task`）。`CREWVIA_WORKER_MODEL` は束ねた起動コマンドに付けない（人の明示と区別できなくなる）。
- `worker_start_command` は `--fresh` を付けず、貼った時点で `LIVE=$(python3 scripts/lib_worker_target.py alive <registry>)` を観測して `--exclude "$LIVE"`（skills を問わない。定義は `lib_worker_target.alive_workers` 1 か所で dispatcher の `_alive_workers` と共有。観測できなければ exit 1 で何も起動しない。通知時点の名前は埋めない。`--fresh` はプール枯渇で空の名前になる。20261125 t001）で、`AGENT_NAME=$(…) && [ -n "$AGENT_NAME" ] && …` と名前が決まらなければ start.sh を走らせない形。段上げ済みの task なら `CREWVIA_BIND_TASK` + 「モデル: sonnet → opus（段上げ）」。
- 自動の段上げ（reopen・verify-result fail・`retry --escalate-model`）・`model_at_cap_*` の書き手と通知は PR-3（下）。戻し方: revert → sync（束ねた Worker が生きていれば先に退役させる）。card の `model_override` は残ってよい（旧コードは無視）。
- テスト: `tests/test_model_override_pr2.py`（表の総当たり・退役の総当たり・AST・plan.sh）/ `tests/start-sh-model-bind.bats`。赤の実証: `_rec_known` から `_model_known` を外す / `worker_may_take` を「常に取れる」にすると赤になる。

### モデルの段上げ PR-3: 差し戻しで自動に段上げ（設計 §4.1・§4.6・§6）

- **判定の表は `lib_model` の 1 か所**: `want_escalation(command, cause, escalate_model, no_escalate)`（求めているか。reopen は `cause`、verify-result fail は既定で求める、retry は `--escalate-model` のときだけ）→ `decide_escalation(...)`（`escalation_applicable(skills)` = `CASCADE_REVIEW_SKILLS` と交わらない実装 task だけ → 起点 = 閉じた試行の `execution_model` → card の `model_override` → 既定モデル → `escalate()`）。config が**無い**・モデルの値の型が違う（`default_model` は例外にせず `config_unreadable`）ために起点も決められなければ `skipped:config_unreadable`（差し戻しは進める）。**YAML として壊れた config は reopen / retry が段上げより前に `_default_cap_or_refuse` で exit 1・何も書かずに断る**（verify-result fail は進む）。起点が opus なら `at_cap`。コードは `ESC_*`。Controller は `_model_plan` でこれを呼ぶだけ（表を持たない）。
- **`plan.sh reopen --cause quality|mechanical` は必須**（無い・他の値・`--cause mechanical --escalate-model`・`--cause quality --no-escalate` は exit 3・何も書かない。`_cause_exit`）。`cause` は intent 版 2 の `model` 欄・台帳の `cause` に残る。cascade で戻る下流は上げない・`cause` も付けない。
- **card の書き込み**: `model_override` / `model_at_cap_count` / `model_at_cap_execution` は pending と**同じ書き込み**（reopen の根 = `_write_reopen(plan=)`、verify-result fail = `fail_execution(escalate=True)` の `meta_updates`、retry = `reopen_task(escalate_model=)`）。`model_at_cap_count` は at_cap のときだけ +1、`model_at_cap_execution` は数がちょうど 2 になった差し戻しで閉じた試行の ID だけ（3 回目以降は動かない）。台帳: `model_from` / `model_to` / `model_escalation` / `cause`（`model_escalation` は reopen の根では常に、他は declined 以外）。再送の比較に含む（`COMPARED_FIELDS`）。
- **intent 版 2**: `INTENT_VERSION = 2`・書き手は常に v2・`_INTENT_KEYS_BY_VERSION = {1, 2}`（v2 = v1 ∪ `model`。`model` の中の欄も厳密。`type(version) is int` で bool を弾く）。v1（PR-3 前に書かれた未完のもの）は `model` 欄なし = 段上げも `cause` の記録もせずに完了させる。回復は intent の決定を使い、config を読み直さない。旧コードは v2 を `shape` で拒否する → **PR-3 の revert の前に未完の intent を完了させる**（`store-check` の `reopen-intent-incomplete` が 0 になるまで）。
- **dispatcher の `[model-at-cap]`**: `model_at_cap_count >= 2` かつ `model_at_cap_execution` が `ex-<32hex>` の card を、status を問わず `notify_state_once`（キー `model-at-cap-<slug>-<tid>`・fp = その試行 ID）で 1 回。欄が壊れていれば出さない。
- テスト: `tests/test_model_escalation_pr3.py`。戻し方: revert → sync（先に未完の v2 intent を完了）。付いた `model_override` は効き続ける（止めるなら `update --model-override none`）。

## Execution + Task Controller（`lib_execution.py` / `lib_task_controller.py`。01c E1 / t004 で作成。**呼び出し元は plan.sh だけ**: pull（E2 / t008）・done / fail / needs-director / ready-for-verification / verifying / verify-result と `update --close-execution`（E3 / t012））

- `lib_execution.py` = card 1 枚から決まること（`ex-<32 hex>` の形・試行の欄 `EXECUTION_FIELDS`・`attempt_view`（照合・冪等・R-1・
  reserve の手順 0・store-check が呼ぶ**唯一の読み方**）・record の形と card への追従）。`lib_task_controller.py` = 遷移（reserve /
  start / complete / fail / release / reset / mark / abandon_detached / get）。書き込みは全部 `lib_state_store.Txn` の中で、
  card → record → assignment（identity → 本体）の順。**`lib_state_store` が import してよいのは `lib_execution` だけ**（controller を
  import すると循環する）。
- **domain error は `ControllerError.code`（固定コード）が契約**。文字列の解析を契約にしない。メッセージ・監査行・record には
  コード・位置・識別子だけを出し、card の本文・他の欄・Result・入力の行を出さない（secret を仕込んだテストで固定）。
- 呼び出し元は E4（reset / retire）で増える。増やすのは cutover なので、`tests/test_task_controller_has_no_callers_yet.py` の `ALLOWED_MENTIONS` と
  `PLAN_SH_ALLOWED_OPERATIONS`（plan.sh が呼んでよい Controller の操作）を意図して広げる（ユーザー承認が要る PR）。設計は
  `knowledge/execution.md`（§14 が E1・§15 が E2・§16 が E3 の実績と戻し方）。
- **pull（E2）の形**: ロック 1（recover → 再開の判定 → 候補選び → `reserve_task`）→ **準備ロック**（`lib_state_store.acquire_prepare_lock`。task ごと・
  LOCK_NB・取れなければ exit 1 で何も書かない）→ ロック外（Taskvia・worktree・`.crewvia-env`）→ ロック 2（`start_execution`、失敗なら
  `fail_execution(WORKSPACE_CREATE_FAILED)`）→ JSON。**start は JSON を出す前**にコミットする（`reserved` ⇔ JSON はまだ誰にも渡っていない。だから
  同じ Worker の再 pull は `reserved` を新しい試行にせず再開できる。`running` は再開しない）。ロックの順序は 準備ロック → `queue/.lock` → 小さな共有ファイル。
- **start と G1 の CAS は `_pull_cas_ok`（新しい欄 `current_execution_id == X ∧ execution_status == reserved` と、今までの欄 in_progress ∧ worker ∧
  `started_at` の AND）**。新しい欄だけにしない: 旧形式の書き手（rollback 中の旧コード・Director の手編集）は execution の欄を更新しない
  ので、解放済みの予約が `X / reserved` のまま残る。reset の後に Director が card を開き直した形は、今までの欄だけが拒否する。
  **E4b でも外さない**（旧書き手が本番に残っていないことは証明できない。`knowledge/execution.md` §18.3）。
- `.crewvia-env` は 3 行（`CREWVIA_MISSION_SLUG` / `CREWVIA_TASK_ID` / `CREWVIA_TASK_SLUG`）。試行の ID は**書かない**（E5: 再 pull で上書きされる古い値を source して名乗る事故の元）。名乗りは pull の JSON の `execution_id` / `attempt` を `--execution` で渡す。
  `task_slug` は最初の reserve で card に固定（title を変えても branch は変わらない。式は `lib_execution.slugify_title` の 1 か所）。
  Controller の domain error は `[plan.sh] error_code=<CODE>` を stderr の**最後の行**に出す（exit 2 は使わない = idle）。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。新しい欄・record・identity の欄・`.crewvia-env` の 4 行目は残ってよい（旧コードは読まない）。
  reserved のまま残った試行は Director が `update --reset`（`knowledge/execution.md` §15.4）。
- **報告の 6 コマンド（E3）**: `done` / `fail` / `needs-director` / `ready-for-verification` / `verifying` / `verify-result` は名乗り（`--execution <id>` **だけ**。env `CREWVIA_EXECUTION_ID` は読まない = E5 / `knowledge/execution.md` §20.11。非空なら無視した旨を stderr に 1 行。`_execution_caller` がロックの前に決める）を Controller が card の今の試行と照合する。違えば exit 3（`EXECUTION_NOT_CURRENT` / `NOT_FOUND` /
  `ALREADY_TERMINAL`）・遷移の拒否は exit 2（表は `lib_task_status.ACCEPTS_FROM` の 1 か所。done は in_progress だけ・fail は in_progress / needs_director・verify-result は検証待ちだけ）・
  いずれも何も書かず、stderr の**最後の行**は `[plan.sh] error_code=<CODE>`。**空の `--execution ""` は exit 1**（名乗りなしに倒さない）。**E5 PR-2 から、名乗りなしの 6 コマンドは、card が active（reserved / running）の試行を持つとき `EXECUTION_REQUIRED`（exit 3・何も書かない・監査は `refused:EXECUTION_REQUIRED` の 1 行）で拒否される**（`_authorize(require_name=…)`。Director の done / fail / needs-director も同じ）。試行なし・DETACHED・TERMINAL の名乗りなしと、`update` / `retire` / `pull` / G1 の fail は今までどおり通る（Director が `update --reset` で開いた card への done の出口）。照合の拒否 4 つ（`EXECUTION_REQUIRED` / `NOT_CURRENT` / `NOT_FOUND` / `ALREADY_TERMINAL`）は `plan.sh` の `_controller_die` が `UsageExit` で出す = **task-graph を再生成しない**。PR-1 の警告（`UNNAMED_WARNING`）は ACTIVE の名乗りなしが拒否になって出る場面が無くなったので撤去した。pull は stderr に `[plan.sh] 報告には --execution ex-… を付ける (…)` を 1 行足す（stdout の JSON は同じ）。
  ID を名乗った同じ操作の再送は、**中身（done の `--pr` / `--no-pr` / Result・fail の head / handoff・needs-director の reason）が card と同じときだけ**成功（exit 0・何も書かない）。
  違えば exit 3・何も書かない・値は出さない（`_resend_conflict`。`knowledge/execution.md` §16.10。IDEMPOTENT の分岐を足したら比較も足す）。**done / fail は Controller の `dry_run=True` で検査してから**派生値（pr_number の伝播）・証拠の検証に進む。
  `verify-result fail`（< max）は試行を `VERIFICATION_REJECTED` で終え task を pending に戻す（次の pull が新しい試行）。
- **plan.sh から Controller を呼ぶときは `_load_task_for_report` を通す**: 読めない card・語彙に無い status は今までどおり exit 2（Controller は `STATE_INVALID` exit 1 にするので、plan.sh の寛容な読み口で今の答えを保つ）。
  `_controller_die(command, e)` が `ControllerError` を終わり方に写す（固定コード + 識別子だけ）。枠の撤去は Controller が **card の worker の枠**を外し、`_retire_caller_slot` が `AGENT_NAME` の枠の後始末を残す
  （`with_lock` のコールバックの中だけで呼ぶ。`transition_to_needs_director` のような LOCKED_HELPERS からは呼ばない）。
- `plan.sh update <id> --close-execution` は Director 用の「閉じる手段」: DETACHED で active な試行（E2 の間に終わった task に残った running 等）を task に触れず `ABANDONED_OUTSIDE_CONTROLLER` で閉じる。
- 戻し方（E3）: PR revert → sync。**revert 先でも `--execution` が通る互換（commit `e3-execution-flag-compat`・別 PR）を先に merge しておく**（起動済みの Worker・走っている kai-review.sh が付け続ける）。`knowledge/execution.md` §16.4。
- **退役は試行の ID だけで束縛する（E4a で ID を書き始め、E4b で世代を外した）**: `plan.sh retire` は `--execution <ex-…>` 必須（世代 `--started-at` は未知のオプション・空の `--execution ""` は exit 1）。退役 marker / progress の `task_execution_id`（`lib_retirement.read_task_execution_id` が ACTIVE / TERMINAL の試行だけ束縛・legacy / DETACHED は None）が後始末の唯一の証拠で、**ID が無い・`ex-<32hex>` でない・旧形式（`task_started_at` だけ）の marker は kill の前なら `phase=unprovable`、後なら `_cleanup_deferred` で Director へ保留**（世代で後始末しない・queue は何も書かない）。枠の照合（`classify_assignment` / `assignment_execution_verdict`）は identity の `execution_id` だけ: ID の無い identity は「この試行のもの」と言えない（撤去しない）。`identity.started_at` は projection として書き続けるが**比べない**。世代の読み口を戻さない構造ガード: `tests/test_execution_e4b_no_generation_readers.py`・赤の実証 `python3 tests/red_proof_e4b_generation.py`（`knowledge/execution.md` §18）。
## 試行の台帳（`lib_history.py` + `Txn.write_history` + `_finish`。vNext 02 PR-D / t019。設計 `knowledge/vnext-02-attempt-reopen-checkpoint.md` §3.2）

- `queue/missions/<m>/history/tNNN/<seq4>-<kind>-<execution_id>.md`。**1 遷移 = 1 ファイル・上書きも追記もしない**。kind は `end` / `reset` / `retire`
  （`retry` は PR-E、`reopen` は PR-F。名前の形は今から受け付ける）。書くのは **Controller の `_finish` の PROCEED の 1 か所**（`_record_ledger`）で、
  card の書き込みの直前（台帳 → card。card がコミット点）。plan.sh・Controller は直に `open()` せず `Txn.write_history`（既存があれば `AlreadyExists`）。
  試行の無い card（TASK_ONLY）の遷移・`reserve` の手順 0 の abandon は台帳を書かない（`execution_id` が名前に要る）。
- **帰属は card の `result_execution_id`**。`result_replaced=True` で呼ばれた `complete_execution` / `fail_execution`（plan.sh の done / fail。`## Result` 節を実際に
  組み直す呼び出し）だけが更新する。`new_body` の有無から推測しない（verify-result は節を足すだけ）。needs-director は Result 節を置き換えないので渡さない。
  台帳の本文に Result を入れるのは帰属 == 閉じる試行のときだけ（`result: recorded`）。欄が無い card は `result: unattributed`、別の試行のものは `none`。
  Result 節の切り出しは `lib_history.result_section`（plan.sh の `parse_task_body` と同じ読み方。一致は `tests/test_history_ledger_plan_sh.py`）。
- **再送の冪等**: 同定キー (`execution_id`, `kind`, `reopen_count`)。既存を見つけたら `seq4` と `ended_at` を再利用し、card・record の `ended_at` にも同じ値を渡す。
  再利用したときは card の `completed_at`（plan.sh が `now_iso()` で入れた値）も台帳の `ended_at` で上書きする（再送の now を使わない）。
  `reason` は報告の種類ごと（`_ledger_reason`）: needs-director = `needs_director_reason` / fail = `--no-head` の理由 + handoff の有無 / retire = needs_director に倒したときだけ / それ以外は無し。
  1 行に畳んで 200 字で切る。
  比べる欄は `ended_at` 以外全部（`actor` / `worker` / `head` / `pr_number` / `reason` / 本文を含む）。違えば `HISTORY_MISMATCH`、同じキーが 2 つ以上なら `HISTORY_AMBIGUOUS`
  （どちらも exit 3・card を書かない・欄の名前だけ・拒否の行は監査ログ）。出口は「同じ報告を送り直す」だけ（孤児を差し替える手段は無い。§8）。
- 台帳が読めない・書けないと遷移は止まる（`STATE_INVALID` / `StoreWriteError` → exit 1）。**retire だけは閉じる**（食い違いでも。警告 + 監査の `detail=history_unwritten`。
  「退役が止まると誰も窓を閉じない」`knowledge/daemon-authority.md` §5）。done の D1 / D2（pr_number の伝播）は D3 より前に書くため、D3 で台帳の食い違いに当たっても
  それらは残る（同じ値の再書き込みなので再送で収束する。dry_run は最終の Result を知らないので台帳の食い違いまでは見ない）。
- 読み口: `plan.sh history <id> [--mission]`（読み取り専用・壊れたファイルは飛ばさず exit 1）・`pull` の JSON の `previous_attempt`（今の試行以外の最後の台帳の要約。台帳が読めないときは
  欄を省いて stderr に固定コードを出すだけで pull は止めない）・`store-check`（`history_orphan` / `history_duplicate_key` / `history_unobservable` / `history_without_card`。**報告だけ**）。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。`history/` と card の `result_execution_id` は残ってよい（旧コードは読まない・無視する）。

## reopen と下流の無効化（`plan.sh reopen` + `reopen_task(kind='reopen')`。vNext 02 PR-F / t036。設計 §4）

- `plan.sh reopen <id> --reason "<理由>" --branch reuse [--mission] [--cascade none|reviews|all] [--over-cap "<理由>"]`。遷移元は `ACCEPTS_FROM['reopen']`（done / verified / skipped）→ pending、`reopen_count += 1`。`--branch reuse` は必須（省略・他の値は UsageExit）。
  拒否は全部 exit 3・何も書かない: `NOT_REOPENABLE`（pending = 既に完了 / failed 等は retry へ / 試行の記録なし）・`ATTEMPT_ACTIVE`・`ATTEMPT_CAP`・`CASCADE_ACTIVE_DOWNSTREAM`・`CASCADE_SKIPPED_ON_PATH`・`CASCADE_FAILED_ON_PATH`（経路上で他の task の依存になっている failed。t046）・`CASCADE_NO_EXECUTION`・`CASCADE_UNREADABLE_CARDS`（t054）・`MISSION_ARCHIVED`（`_NO_WRITE_REFUSALS`）。未完の intent は `REOPEN_INTENT_INCOMPLETE`（exit 1。下の回復の項）。
- 下流の列挙は `lib_dep_rules.downstream_closure` / `path_closure` / `dependency_path` の 1 か所。`unmet_dependencies` は推移的にしない（cascade の側で経路を閉じる）。対象の skills の置き場は `CASCADE_REVIEW_SKILLS`。
- 書く順: 検査を全部先に → **intent を書く（= 決定のコミット点。`queue/missions/<m>/reopen-intents/<root>-<n>.json`。戻す task の一覧・操作・順序・actor を 1 度だけ決める）** → mission の再活性化 → intent の一覧の順（I から遠い順）に 台帳 → card（実行中は `reset_task(ledger_extra=…)`）→ `released_deps` → **I の card を最後** → **intent を消す（完了）**。実行は `execute_reopen_intent` の 1 か所（最初の実行も回復も同じ）。
- **回復は intent を見る（`recover_before` が呼ぶ `_complete_reopen_intents`。pull を含む queue を書くコマンドがロックの直後に最後まで実行する）**: 『回復は正本を書かない』の**意図した例外**（intent は Director の決定済みの操作の続きで、推測した修復ではない）。**一覧を作り直さない**。各 task は card の今の status で冪等（done / verified → 戻す・実行中 → 試行を閉じる・それ以外 → 済み）。完了できない intent（読めない・壊れている・card が読めない）は `REOPEN_INTENT_INCOMPLETE`（exit 1）で**その mission の pull だけ止める**（`_INTENT_BLOCKED`。他の mission・読み取り専用・他の書き込みコマンドは止めない。壊れた intent は消さない）。同じ `plan.sh reopen` の再実行は intent を完了して成功を報告（違う reason / cascade / over-cap は `HISTORY_MISMATCH`）。`store-check` は未完の intent を `reopen-intent-incomplete` で報告だけ。台帳の `root` / `root_reopen_count` は監査用（回復は読まない）。
- **targets（経路の終点）の定義は `_reopen_targets` の 1 か所**: cascade が選ぶ下流（status を問わない。pending の review も）∪ 実行中の下流（前の実行の台帳の印から数える分岐は t059 で消した。止まった reopen は intent の一覧で完了する）。経路の閉包・拒否・戻す集合・stale_runnable・released_deps の掃除は全部これから導く（status ごとに足し算しない。含めないと中間が done のまま残り、R が古い結果で走る）。総当たり: `tests/test_reopen_targets_matrix.py`。
- **mission に読めない・壊れた card があれば `CASCADE_UNREADABLE_CARDS`**（exit 3・何も書かない・id だけ。`list_tasks()` は壊れた card を依存の無い孤立 node にするので経路が消える。plan.sh が `unreadable=` で渡し、`reopen_task(kind='reopen')` では必須）。`retry` / `store-check` は graph を使わないので影響しない。
- `--cascade none` と、選ばれなかった pending の下流は、古い中間の結果で走りうるものを `ReopenResult.stale_runnable` に出す（警告のみ）。
- **上限の検査は `_over_cap()` の 1 関数**: I・done_set・reset_set のどれもここを通る（集合ごとに書き写さない）。`--over-cap` の理由は戻した task の台帳（`reopen` / `reset`）に残る。
- **mission の再活性化は I の card の前**（`execute_reopen_intent(before_write=)` = intent の後・最初の書き込み。回復も同じ点で戻す）。
- **未完の intent がある mission は書き込みを allowlist で凍結する**（fix 4 / t067。fix 3 / t065 の「依存の形を変える書き込み」を広げた）: `plan.sh` の `_INTENT_FREEZE`（コマンド名 → `allow` / `refuse` / `own`）が唯一の表。`refuse` の `update`（全部の形）/ `add` / `release-dep` / `retry` は `_refuse_write_while_intent_pending`（`recover_before` の後・何かを書く前。exit 3・`UsageExit`・固定コード `REOPEN_INTENT_GRAPH_FROZEN`・出口つき）。通すのは同じ reopen の再実行・retire・Worker の報告・読み取り専用。**サブコマンドを足したら表に載せる**（構造テストが赤）。完了できる intent は回復が先に完了するので、止めるのは完了できなかったものだけ。**二重の網**: `reopen_intent_blockers` は今の mission の全 card のグラフで経路を調べ、一覧に無い done / **実行中**の task が経路にあれば止める。止めた task の出口は Director が card を直接直す。テスト: `tests/test_reopen_intent_graph_frozen.py` / `tests/test_reopen_intent_write_freeze.py`。
- **intent を書く前に、intent が行う書き込みの全部を実行と同じ関数の `dry_run` で通す**（fix 6 / t072）: I・戻す下流は `_write_reopen(dry_run=True)`、試行を閉じる下流は `reset_task(dry_run=True)`（`_finish(check_ledger=True)` が台帳の `HISTORY_MISMATCH` / `AMBIGUOUS` まで見る）。書き込みの種類ごとに検査を足さない。通らなければ intent を書かず exit 3。`check_ledger` は done / fail に付けない（最終の Result を知らない）。テスト: `tests/test_reopen_intent_dry_run_all_writes.py`（各対象に孤児の台帳）。
- **`released_deps` を消す組は intent の `unrelease`**（fix 5 / t069）: 入口が「I から終点への経路上の task（I を含む。status を問わない）」を下流の `released_deps` から消す `[下流, 上流]` の組にして intent に書く。実行も回復もその組を消す（推測し直さない）。経路上の中間が needs_director 等のまま残っても、後で failed になった瞬間に解除が効く窓を作らない。
- **mission dir を動かす経路は退避と `init --force` だけ**（fix 5 / t069）: どちらも `recover_before(intent_missions=[slug])`（active かを問わない）→ `_die_if_intent_stuck_before_move`。`_INTENT_FREEZE` に『通す』行を足すときは、本体が mission dir の移動・置き換え・削除・state.yaml の書き換えを起こさないかを設計 §4.3.1 の棚卸しの表に書く。
- **回復の出力は stderr・打ち直しは拒否規則を当て直す**（fix 2 / t063）: pull の stdout は JSON 1 つだけなので、回復の callback は `_reactivate_done_mission(out=sys.stderr)`。`execute_reopen_intent(resumed=True)` は書く前に `reopen_intent_blockers`（skipped / failed / 決定の後に完了した中間 → `REOPEN_INTENT_INCOMPLETE`・intent は残す・`store-check` の `reopen-intent-blocked`）で入口の規則を当て直す。表は設計 §4.3.1-4。
- `reopen_task` の戻り値は kind で違う（retry = `Execution`・reopen = `ReopenResult`）。共通の書き込みは `_write_reopen`。
- テスト: `tests/test_reopen_targets_matrix.py`（グラフ × 状態 × skills × cascade の総当たり・kill → 回復）・`tests/test_reopen_cascade_plan_sh.py`（3 値・閉包・実行中の下流・skipped の網羅）・`tests/test_reopen_intent_recovery.py`（書き込みの全点で kill → 次のコマンド（reopen / pull / update）の後が kill なしと同じ・pull が先に回復・読めない intent）・`tests/test_dep_rules_closure.py`。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。台帳の `reopen` と card の `reopen_count` は残ってよい。**未完の `reopen-intents/` が残っていれば、revert の前に次の queue を書くコマンドで完了させるか、Director が内容を見て消す**（旧コードは intent を読まない = 止まった cascade が放置される）。

## retry と総試行数の上限（`plan.sh retry` + `reopen_task`。vNext 02 PR-E / t031。設計 §3.3・§3.7）

- `plan.sh retry <id> --reason "<理由>" [--mission] [--over-cap "<理由>"]` → Controller の `reopen_task(kind='retry')`（PR-F が同じ関数に `reopen` を足す）。
  遷移元は `lib_task_status.ACCEPTS_FROM['retry']`（failed / needs_director / needs_human_review / verification_failed）→ pending。順序は 台帳（kind=retry）→ card（コミット点）→ 枠の撤去。
  **試行が active（reserved / running。running のまま残る needs_human_review も。`update --close-execution` は DETACHED しか閉じないのでここでは使えず、出口は `update --status pending --reset` だけ）は `ATTEMPT_ACTIVE`**、遷移元でない status と試行の記録が無い card は `RETRY_NOT_ALLOWED`、
  上限は `ATTEMPT_CAP`。どれも exit 3・何も書かない（`_NO_WRITE_REFUSALS` = `UsageExit`）。理由・`--over-cap` はロックの前に `check_reason` で検査（空・制御文字・501 字以上）。
- 保つ: pr_number・task_slug・execution_count・rework_count・試行の欄。消す: worker / started_at / completed_at と handoff_path / fail_head / fail_head_waiver（**台帳の retry に写してから**）。
  理由は台帳にだけ（監査ログに出さない・secret テスト）。handoff の**ファイルは退避しない**（`previous_attempt.handoff_path` が指す）。
- 上限は card の `max_attempts` → `config/crewvia.yaml` の `attempts.max_total` → 6（`lib_history.max_attempts_of` / `load_default_max_attempts`）。**検査は retry の入口だけ**（`reserve_task` に置かない = execution_count が 6 の card が pull できなくなる）。
  card の `max_attempts` が壊れていたら `STATE_INVALID`（既定値に倒さない）。`max_rework`（3）は別の数。
- `pull` の `previous_attempt` は、結果の台帳（Result 全文）を `history_path` に、retry の台帳から `handoff_path` / `head` / `retry_reason` を補う（`lib_history.previous_attempt`）。
- `store-check` の `history_orphan` は `lib_history.orphan_reason`: 結果の台帳の `end_code` が、その試行の終わり方（今の試行は card・過去は record）と違えば孤児（`<kind>:closed_by=<END_CODE>`）。読み取りだけ。
- `update --reset` は残してある（理由が要らない差し戻し・壊れた card の出口）。テスト: `tests/test_retry_plan_sh.py`。
- **運用規則（誰が何を打つか）は文書側**: 理由が要る差し戻しは Director の `retry`、Codex / QA の指摘の修正は実装 task の `reopen --cascade reviews`、Worker は pull の `previous_attempt` を作業前に読む（`agents/director.md`「差し戻しと指摘の修正」・`agents/worker.md`）。台帳（`history/`）を書くのは Controller の `_finish` / `reopen_task` だけで、Director も Worker もファイルを直接編集しない。`pull` の JSON に `reopen_count` は出ない（Worker は `retry_reason` の有無で見る）。dispatcher の `[needs_director]` の通知文は retry / reopen / `update --reset` の 3 つを案内する（t001 で更新。`ATTEMPT_ACTIVE` の拒否文は `_active_attempt_exit` が DETACHED なら close-execution、持ち主のいる active なら `update --status pending --reset` と出し分ける）。
- **台帳に書く値は読み戻して同じになる**（t034）: 読み手は `splitlines()` で行を割るので、`check_reason` は U+0085 / U+2028 / U+2029 も断り、`lib_history.render` は書く前に `parse` で読み戻して食い違えば `HistoryError('not_roundtrip')`（何も書かない）。理由の畳みは 200 字で切った後に `rstrip`。`orphan_reason` は過去の record を `ex.record_shape_problem` に通し、card の欄は型を見てから集合と照合する（壊れていれば推定を飛ばす）。テスト: `tests/test_ledger_roundtrip_and_broken_records.py`。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。台帳の retry・card の `max_attempts` は残ってよい（旧コードは読まない）。

## checkpoint（`lib_checkpoint.py` + `lib_retirement._checkpoint_stage` + `plan.sh retire --checkpoint` + `checkpoint_gc.py`。vNext 02 PR-G / t039。設計 §5・§5.8）

- 退役の直前（`plan.sh retire` の前）に worktree の状態を `registry/checkpoints/<mission>/<task>/<execution_id>/`（gitignored・0700 / 0600）へ**読むだけ**で保存する。
  `lib_checkpoint.take()` は worktree にも queue にも書かない（git は `--no-optional-locks -c core.fsmonitor=false`・`GIT_*` を落とす・`diff` は `--no-ext-diff --no-textconv`）。
  書きかけは `<ID>.partial` に作り最後に rename。dir の置き換え・上書きはしない（完成済みなら `verify` を通れば再利用）。
- **失敗しても退役を止めない**: 失敗・期限切れ（`daemons.checkpoint_seconds`、既定 20。env なし。0 以下で取らない）・想定外の例外はすべて `--checkpoint none`。通知は notify-once で 1 回（キー `checkpoint_<mission>_<task>`）。
  保存するものが元から無い（`NothingToSave`: record 無し / `git.worktree` が null）は失敗ではなく通知しない。
- **秘密**: ファイル名（パスの全成分）で除外・内容は patch / untracked / pane / status の全部を redaction（`[REDACTED:n]`）→ **その後で** 1MB に切る。**redaction が例外なら、そのファイルは保存しない**。
  **値の長さに上限を置かない**（fix 1）: 印（キー名・prefix）を regex で見つけ、値は区切り（空白・引用符・行末）まで線形に読み進めて丸ごと置き換える。`VALUE_SCAN_LIMIT`（4MB）を超える値は `RedactionError` = そのファイルを保存しない。
  **出力に出るパスはすべて `path_is_secret`**（名前の規則 + 内容と同じ redaction）を通す: untracked/ の保存名・`listed_only`・`binary-files.txt`・`status.txt`（rename は旧パスごと）・`dirty.patch` のヘッダ・meta の branch / worktree。秘密を含む名前は保存も列挙もせず `secret_files_excluded` に数える。
  バイナリ（tracked の差分・untracked とも）の内容は保存しない（`binary-files.txt` に名前・サイズ・blob sha だけ・`binary_restorable: false`）。パターンは入れ子の量指定子を使わない（1MB の 1 行がテストで線形）。
- **複数行の秘密は「全体が見えるか」で決める**（fix 3 / t052）。redaction は渡された文字列しか見ないので、一部だけを渡す経路は BEGIN / END が見えなくなる所で漏れる。経路ごとの規則:
  | 保存物 | 渡すもの | 規則 |
  |---|---|---|
  | `dirty.patch` | hunk（前後 3 行） | 変更のあったファイルを **HEAD 側（`git grep` 1 回）と worktree 側（全体を読む）**で調べ、`PRIVATE KEY-----` の印があるファイルは `:(exclude,literal)` で patch から外す。読めない・8MB 超・通常ファイルでない・symlink の dir は外す側。外した数は meta の `secret_block_files_dropped`（名前・中身は出さない）。件数が `MAX_SCAN_PATHS` / `MAX_BLOCK_PATHS` を超えたら patch ごと保存しない（`withheld`） |
  | `untracked/` | 先頭から 64KB まで | 64KB を超えるファイルは**保存しない**（切り詰めない）ので鍵の途中で切れることが無い。上限以内は全体を redaction |
  | `pane.txt` | 末尾 200 行 | **200 行に切る前の全体**を redaction してから切る。`redact()` は BEGIN より前の END を「鍵の途中から始まる文字列」とみなして先頭から END までを伏せる |
  | `status.txt` / `binary-files.txt` / meta | パス | パスだけ（`path_is_secret`）。複数行の形が無い |
- **git の env は allowlist**（fix 4 / t056）: `_git_env()` は `PATH` / `HOME` / `TMPDIR` / `TZ` だけ引き継ぎ、`GIT_*` は 1 つも引き継がない（denylist にしない。`GIT_LITERAL_PATHSPECS=1` で `:(exclude,literal)` の除外が外れた）。
  **除外は二重の網**: git の pathspec + Python 側（`_drop_block_sections`）で patch の節を落とす。HEAD 側の鍵の印は pathspec を使わず全体を grep して突き合わせる。どちらかを変えたら「pathspec 側だけ壊す」「Python 側だけ壊す」の両方のテストが通ること。
- **index を書かない列挙**（t002）: `git diff` は stat だけずれた (racy-clean な) entry があると `--no-optional-locks` でも index を書き直す (git 2.43 実測)。`diff` 系 3 呼び出し（`_changed_entries` / dirty.patch / numstat）は `_run_git_private_index` で **index の複製**（`rev-parse --git-path index` → 一時 dir に `copy2`。**mtime も写す**。仕組み: git は entry の mtime ≥ index の mtime なら racy として中身を比べる。`copyfile` だと複製の mtime が複製した時刻になり、次の秒に入ると racy 判定が外れて、同じ秒・同サイズの変更を stat だけで見落とす（dirty.patch が 150 回中 3 回欠けた）。`copy2` は ns まで写すので本物と同じ判定。留め金のテストは 2〜3% でしか赤にならないので `copy2` を `copyfile` に簡略化しない）を `GIT_INDEX_FILE` に渡す（この経路だけ env を足す・allowlist は不変）。status / ls-files / grep は本物の index（`--no-optional-locks` + `GIT_OPTIONAL_LOCKS=0` で書かない）。テスト: `test_the_index_is_not_refreshed_for_racy_clean_entries` / `test_same_size_edit_right_after_commit_is_in_the_patch`。
  **残骸の掃除**: take() が途中で SIGKILL / SIGTERM されると `crewvia-ck-index-*` が残る。`take()` の冒頭が `sweep_stale_index_dirs()`（自分の uid・名前が mkdtemp の形・symlink でない dir・mtime が 1 時間より古い。`SafeDir.remove_tree` で消す・失敗は握って進む）を呼ぶ。1 時間 = `checkpoint_seconds`（既定 20 秒）の 180 倍で、生きている複製に届かない。`checkpoint_gc.py` は「削除を呼ばない」AST 固定なのでここへ置かない。テスト: `test_sweep_*`。
- **checkpoints/ 以下は symlink を辿らない**（fix 4 / t056）: `SafeDir`（dir fd。1 段ずつ `O_DIRECTORY | O_NOFOLLOW`）を基点に mkdir / write / rename / remove_tree する。path 文字列の `makedirs` / `open` / `rename` を足さない
  （`O_NOFOLLOW` は最後の成分しか守らない）。symlink があれば `unsafe_path`（`E_PATH`。保存しない・退役は止めない）。`checkpoint_gc` の移動は `move_between` の 1 か所。テスト: `tests/test_checkpoint_git_env_allowlist_and_symlinked_ancestors.py`。
- `take()` は相対の `registry_dir` を絶対パスにしてから作る・返す・再利用する（`verify` は相対を拒否するので、返す path をそのまま `retire --checkpoint` に渡せる）。`checkpoint_gc._taken_at_epoch` は `calendar.timegm`（UTC。`mktime` は夏時間でずれた）。テスト: `tests/test_checkpoint_multiline_secret_abs_path_and_gc_utc.py`。
- **pane は殺す前に撮る**: `lib_retirement._start` が通知の送信前に `mux.capture` で撮ってプロセス内に持ち（`_prekill_panes`）、checkpoint の段が `take(pane_text=, pane_source=)` に渡す。失敗は退役を止めず `meta.json` の `files.pane.source` に理由コードだけ（`before_kill` / `live` / `capture_error` / `capture_empty` / `window_gone`）。
- `plan.sh retire --checkpoint <dir|none>` は**ロックの前**に `lib_checkpoint.verify`（meta.json の `execution_id` と dir 名が自分の試行と一致）。違えば exit 3・何も書かない。台帳の retire の `checkpoint_dir` に入り、`pull` の `previous_attempt.checkpoint_dir` に出る。
  **checkpoint の拒否は専用の固定コード `CHECKPOINT_INVALID`**（stderr の最後の行 `[plan.sh] error_code=…`）。watchdog（`lib_retirement._settle_terminated`）は exit 3 を**コードで読み分ける**: `RETIRE_SETTLED_CODES`（この試行はもう今の試行でない・task が別の状態・別の Worker・触れない = Director に報告済み）だけが marker を消し、`CHECKPOINT_INVALID` は同じ試行の照合のまま `--checkpoint none` でやり直し、**コードの無い・未知の exit 3 は消さず**再試行（`_cleanup_failed`）。retire に exit 3 の理由を足したらコードを付け、集合に入れるか決める（`tests/test_checkpoint_retirement_stage.py::test_every_exit_3_code_is_classified_on_purpose`）。
  台帳の再送の比較（`HISTORY_MISMATCH`）から `checkpoint_dir` は除く（取り直した checkpoint が前と違っても退役を割らない）。
- `checkpoint_gc.py` は `worktree_gc.py` と同じ作法（既定 dry-run・`--apply` は隔離のみ・`--restore`・削除を呼ばない = AST テスト）。対象は「task の card が読めて終端 ∧ 保存から 30 日以上」だけ。
  card が無い・壊れている・終端でない（reopen 後を含む）・読めない・形の違うものは残す。
- registry 側の書き込みは `tests/test_queue_writes_go_through_the_store.py` の表に理由つきで載せた（queue には 1 バイトも書かない）。record は `lib_daemon_state.load_json_store` で読み、`lib_state_store` を import しない。
- テスト: `tests/test_checkpoint_lib.py`（本物の git。内容・上限・バイナリ・秘密・textconv・worktree 不変・期限・verify）/ `test_checkpoint_retirement_stage.py`（退役の段）/ `test_checkpoint_retire_plan_sh.py`（`--checkpoint`・台帳・`previous_attempt`）/ `test_checkpoint_gc.py`。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。`--checkpoint` は任意の option なので戻しても `retire` は動く。`registry/checkpoints/` と台帳の `checkpoint_dir` は残ってよい（旧コードは読まない）。

## Git Policy（`lib_git_policy.py`。01b G2 / t008 で作成、G3 / t012 で呼び出し元を移した）

- task の branch・worktree path・base・PR base を決める唯一の場所（`knowledge/git-policy.md` §2・§3）。**判断だけ**で
  subprocess を持たない（観測 = `git show-ref` / `git worktree list` と副作用 = fetch / worktree add は呼び出し元）。
- mission.yaml の `git:` は**無いときだけ**既定値。あって読めない・未知の mode / 欄・型違い・空・制御文字・
  既定値以外の `worktree_root`・`parse_yaml` が結果に反映しなかった行（4 字下げ・flow 形式・空行やコメントの後ろ・重複キー。
  形は列挙せず「その行を除いて読み直しても結果が同じ行」を `_unparsed_line` が探す）は `GitPolicyError` で停止する。**`Unreadable` を既定値に倒さない**。`git:` を足したら `policy_from_text` を通すこと
  （lint も G3 でこれを呼ぶ。読み口を複製しない）。
- `task_branch_pattern` は置換子の直後に区切り（末尾か `/`。`{task_id}` だけ `-` も可）を必須にする（別の task が同じ branch になる pattern を通さない）。
- branch 名の規則は git より**狭い**（英数字で始まる成分・`.` / `.lock` で終わらない・先頭成分が `refs` / `origin` でない等）。
  規則を変えたら `tests/test_git_policy_resolver.py` の部分集合の検査（本物の `git check-ref-format --branch`）が通ること。
- **G3（t012）で呼び出し元になった**: `git-helpers.sh`（CLI `lib_git_policy.py resolve-task --lines` / `pr-base --lines`。
  `crewvia_create_worktree` / `_remove_worktree` / `_create_pr` が branch・path・base・PR base を**ここから**得る。式のコピーを持たない）・
  `plan.sh`（`_GIT_POLICY`。pull の失敗の分類 **P1** = Resolver の拒否と `plan.sh pr-base`）・`kai-review.sh`（diff base）・
  `worktree_gc.py`（片付けの根 `DEFAULT_WORKTREE_ROOT`）・`lint_plan.py`（`check_git_policy`）。呼び出し元の集合は
  `tests/test_git_policy_resolver.py::test_git_policy_callers_are_exactly_the_cutover_set` の `ALLOWED_CALLERS`
  （増やすのは cutover = ユーザー承認の PR だけ）。env の停止スイッチは付けない。
- **`plan.sh pr-base`** はエージェントが PR base を取る唯一の入口（読み取り専用・ロックなし。`.crewvia-env` には PR base を**出さない**。
  `knowledge/git-policy.md` §5）。引数なし = 自分の assignment の task（card が in_progress・worker が自分）／`--mission --task` =
  他人の task（所有者を見ない）／`--diff-ref` = QA の diff の ref。決められなければ **exit 1・stdout 空**（`main` に倒さない。
  使い方の誤りも exit 1 — exit 2 は idle の意味）。`target_dir` の task は mission の `git:` を見ず `DEFAULT_PR_BASE`。
  退避済み（archive）の mission は見ない（exit 1）。
- **「指定されたか」は presence で見る**（G3 fix 3）: `pr-base` は `--mission` / `--task` の**どちらかが指定されたら**明示の形に
  入り、両方必須・値は `check_*` で検証（`--mission "" --task ""` は exit 1）。assignment への fallback は**どちらも無いときだけ**。
  `if opts.get(...)`・`[[ -n "$x" ]]` で既定値に倒すと、他の PR から取り出した空の識別子が自分の task の base を成功で返す。
  この PR の掃除の結果: `pr-base` の `--mission/--task` だけが該当（修正済み）。`--diff-ref` は bool で空値を取らない・
  `AGENT_NAME` 空は拒否・`target_dir` の空は「無し」という card の既存の意味・git-helpers.sh の `${CREWVIA_QUEUE:-}` は
  plan.sh と同じ env の既定規則（引数ではない）・`crewvia_create_pr` / `crewvia_create_worktree` の必須引数は `-z` で拒否。
- **外から来る名前はパスにする前に検査**（G3 fix 2）: mission slug は `check_mission_slug`・task id は `check_task_id`
  （どちらも `lib_git_policy`）。`plan.sh pr-base`（assignment 由来の値も）・Resolver の CLI・`load_git_policy` が同じ関数を通る。
  **利用者に見えるエラーは `format_policy_error` 1 か所**（`[code] 欄: 詳細 (場所)`）。lint の PyYAML 例外は
  `lint_plan._yaml_error_location`（型名 + 行・列だけ。`str(e)` は出さない）。`e.detail` を自前で並べると
  `tests/test_git_policy_untrusted_names_and_error_text.py` が赤。
- **mission.yaml の無関係な字下げミス 1 行でも pull は止まる**（Resolver が `parse_yaml` の読み飛ばしを fail closed で拒否する）。
  出口: pull は exit 1・JSON なし・card を `needs_director`（理由に `(P1)`・行番号・ファイルの場所・直し方。**行の中身は出さない**）。
  事前には `plan.sh lint --mission <slug>` が同じ検査で FAIL にする。直したら `plan.sh update <id> --status pending --reset`。
- **Resolver の外に branch / base / worktree root のリテラル（`origin/main`・`--base main`・`.claude/worktrees` …）を書かない**:
  `tests/test_git_decisions_go_through_policy.py` が (ファイル, 関数) の allowlist で赤にする（寄せない箇所は理由つき。
  文書は agents/*.md・skills/*/SKILL.md の fenced code block だけ）。**task id は `tNNN` の形**（Resolver はそれ以外を拒否する）。

## worktree ロック（`lib_worktree_lock.sh`。t001）

- repo 単位の flock の**唯一の定義**（`crewvia_wt_git <repo> <git args>`）。`kai-review.sh`（review の spawn）と `git-helpers.sh`（Worker の pull）が source し、worktree add / remove・fetch・update-ref -d・`worktree list` は全部これを通す（ロックの外に素の git を残さない: `tests/test_worktree_lock_shared.py`）。
- ロックは `<git common dir>/crewvia-worktree.lock`（`flock -w 120`）。取れなければ git を実行せず exit 99（fail-closed。git-helpers.sh は W5、kai-review.sh は needs-director）。flock が無い環境は素通り。
- 旧名 `kai-review-worktree.lock` も旧 → 新の固定順で取る（旧コードで起動済みの review と排他するため）。旧コードの review が全部入れ替わったら lib の `LEGACY` の行ごと消してよい。

## status の語彙（`lib_task_status.py`）

- task の status の語彙・終端 / 手放した / 判断待ちの集合・コマンドごとの「受け付ける元の status」
  （`ACCEPTS_FROM`）の**唯一の定義**。データだけ（I/O・import なし）。plan.sh / dispatcher.sh / lint_plan.py /
  taskvia-sync.sh / verifier-dispatcher.sh / lib_dep_rules.py は import して使う。status を 2 つ以上並べた
  リテラルを外に書かない（`tests/test_task_status_single_definition.py` が AST で落とす。足りない集合は
  `lib_task_status` に足す）。
- 拒否は `plan.sh` の `refuse_transition()` 1 か所（exit 2・何も書かない）。S1 は**現状を写す**（狭めるのは 01c）。
  `cancelled` は語彙に無い（書き手が無かった）。手書きされても知らない status = 拒否 / 待つ / 塞ぐ側に倒れる。
  設計・挙動が変わる箇所・戻し方: `knowledge/state-store.md` §1。

## mux（`lib_mux.py`）

- `registry/mux/<name>.json`（spawn 記録）は **kill の認可の唯一の証拠**。消してよいのは mux が
  「その id は無い」と明確に答えた（`error.code == "pane_not_found"`）ときだけ。herdr は失敗を全部
  `{"error"}` で返し server 不達も同じ形なので、それ以外は「観測できなかった」で記録を残す。
  hc（HcBackend）も同じ規則で、`hc <cmd> --json` の `error.kind == "not_found"` だけが消してよい根拠。
  `finished`（終わっているがまだ `hc rm` されていない）・`name_taken`・`usage` 等はどれも「観測できな
  かった」側（`PANE_UNOBSERVED`）——`finished` を `not_found` と同じに読むと、hc は `hc rm` するまで
  terminal を残す（`knowledge/herdr-core-mux-backend.md` §3.0）ため、まだ存在する terminal の記録を
  消してしまう。識別は hc の `address`（spawn 記録の `handle`）で行い、`name` では行わない——hc の
  `name` は同じ文字列の finished terminal が残っている間も次の spawn を拒否しないので、`name` ベース
  の問い合わせは常に最新の（別の）terminal に化けうる。
- 記録を書く `write_pane_record()` と消す `drop_pane_record(expect=<判定した記録>)` は
  `registry/mux/.records.lock` の同じ区間で直列化する。問い合わせは名前でなく**記録の id**を、
  記録の server の世代と同じ接続の上で流す（検証と破壊が別の接続なら別の server でありうる）。
- herdr の `spawn` は同名を直列にする（`registry/mux/.herdr-spawn-<名前>.lock`・取れなければ `SPAWN_UNREADABLE`）。応答が読めなかった tab create の残りを拾うのは、crewvia が tab create を始めた印（`registry/mux/<名前>.tabcreate`・mtime・1 時間で失効）があるときだけ。印が消えるのは pane rename が成功したとき (`_herdr_ok` = error 無し + result あり。新しい create の後・残りの再利用の後。None・エラー応答なら残し、次の spawn が残りとして占有を見て断る)・tab create が明確に失敗したとき (JSON エラー)・tab list が読めて残りが無いまま pre-launch が失敗したとき (読めなければ残す)・失効。印があるのに tab list が読めない回は新しい tab を作らず `SPAWN_UNREADABLE` で断り印を残す。`pane run` の成功は `_herdr_pane_run_ok` で見る (実測 0.9.5: 成功は stdout 空 = `{}` で result が無いので `_herdr_ok` は使えない。error 無しの dict が成功・エラー応答 JSON と None は失敗)。
- デーモンの再起動は `lib_daemon_watch.py restart`。`lib_mux.py kill` / `spawn` を素で叩かない。
- `keys <name> <key>...` は名前付きキー（`up` / `down` / `left` / `right` / `enter` / `escape` / `tab`）だけ。
  `send` はテキストなので選択ダイアログのカーソルは動かない。使う前に `capture` で位置を見る。
- `Mux.spawn()` の `env=` 引数は廃止（env は起動コマンドに `export` として埋める）。

## 通知・記録（dispatcher / watchdog / kai-review）

- 状態ベースの通知（needs_director / failed+handoff / review 拒否 / `[timeout]`）は、状態が変わるまで **1 回だけ**。
  `registry/daemons/notified-state.json`（台帳。fingerprint = 通知内容を決める入力）を `notify_state_once()` が見る。
  台帳が読めない・壊れているときは**再送側**に倒す。書き手は dispatcher と watchdog の 2 人で、書き換えはすべて
  `told_lock()`（`lib_daemon_state.py`）の中。`kind=timeout` は 24 時間 prune されない。
- codex-review の差分 300KB 超の拒否は `registry/daemons/review-refusals/<mission>__<task>.json` に記録し
  （`lib_review_refusal.py` が唯一の定義）、dispatcher は記録がある間 spawn しない。記録が読めない・
  欄の値が不正なら保留。
- Rule 5 (idle-with-task) は、`run_in_background` の shell / Monitor が生きている Worker には送らない。
  「ペインの裏で何かが走っているか」は `lib_pane_process.classify_process_tree()` の 1 か所
  （watchdog の idle 判定と共有）。判定根拠は comm ではなく**祖先の cmdline に Bash tool /
  Monitor の shell snapshot wrapper が現れるか**（t074。本番の `npm exec ...` は process.title
  書き換え + `sh -c "..."` を挟むため comm では MCP を job と誤読していた）。
  **観測できないときは通知する側**、watchdog は殺さない側（判定ごとに向きが違う）。
  job が連続して見え続けている時間が `BACKGROUND_JOB_MAX_SECONDS`（既定 30分）を超えたら
  通知を再開する（起動元だけでは job の中身が進んでいるかは分からない — Ren の `pgrep -f`
  自己一致ループの実例）。それでも黙り続ける裏で止まった job は watchdog の max が拾う。
  この上限タイマー (`<name>.job-since.json`) は「無い」(正常) と「読めない/書けない」
  (異常) を区別し、後者は上限判定を信用せず通常判定に流す（t082。握り潰すと安全弁自体が
  黙る側に壊れる）。cmdline が読めないノードも「消滅」以外は `unknown` に倒す（t082 P1。
  「マーカー無し」に潰すと本物の job が見えなくなり watchdog が誤って terminate しうる）。
  （`knowledge/watchdog-idle-judgment.md` §7-9）。
- **利用枠切れ** (`⚠ Usage limit reached · continuing automatically at 6pm`) は idle でも max でもない
  (C2 / t005)。同定は `lib_usage_limit.detect()` の 1 か所 (dispatcher と watchdog が共有): 行頭の `⚠` +
  直下に入力欄の枠、で**位置と構造に束縛**する (文言の部分一致にしない)。Rule 5 は出さず Director に 1 回・
  リセット後に Worker へ再開を促す 1 回・なお続けば Director へ再通知 1 回。watchdog は免除中 idle で終了せず、
  免除して観測した時間を max から除く。**読めない・同定できない → 利用枠切れではない**、免除は必ず上限つき
  (`excuse_deadline()`)。台帳の slug は `_daemon` (mission slug だと `prune_told()` が捨てる)。
  （`knowledge/watchdog-idle-judgment.md` §10）
- **hard_idle が unknown で止まらない・止まっても Director に届く** (t003 / §11): zombie (state=Z) は木から外す。読めない (EACCES)
  ノードでも BFS を続け、job があれば `executing`。見送り (unknown / executing / awaiting_human / mux_pid_unavailable) が
  `daemons.hard_idle_suppressed_notify_seconds` (既定 600・**env なし**) 続いたら `SuppressedIdleNotifier` が Director に (episode の中で理由ごとに 1 回。§11-13)
  (fp は `<Execution ID>:<理由>@<無音区間の起点>`・解けたら台帳キーを消す。起点が動いたら別の理由のキーも消す。§11-15)。`WARN:` 行は理由が変わった時 + 10 cycle ごと。
  （`knowledge/watchdog-idle-judgment.md` §11-9）
- idle Worker の退役 (dispatcher): 残っている task が無い、または skill は合うが TARGET_DIR が合わず取れない
  task しか無い (`takeable_pending` が空) Worker は no-task と同じく退役させる。TARGET_DIR の記録が
  無い / 読めない Worker だけは合わないと確定できないので待機（C3 / t009。`knowledge/assignment-routing.md`）。
- `sync-main-checkout.sh` は restart した daemon の新しい世代の heartbeat を上限つきで待ってから status を出す。
  上限までに記録されなければ失敗として積む（`lib_daemon_watch.py wait-heartbeat`）。
- 台帳・拒否記録は**消してよい**（無い = 再通知 / 拒否されていない）。通知が届かない・review が動かないときの
  手当てはそのファイルを消すこと（dispatcher の再起動は不要。`knowledge/notify-once.md`「戻し方」）。
- Rule 5 の grace マーカー（`registry/mux/<name>.state.json` / `.job-since.json` / `.usage-limit.json`）は、
  名前の窓が消えて二度と現れなくなると、`.firstseen` と違って誰も消さず永久に凍結されていた
  （割り当て判断には使われない表示専用の値だが、観測事実としては事故の土台だった）。
  `sweep_rule5_state_markers()`（`sweep_spawn_grace_markers()` と同じ「窓の不在」判定・dispatcher 専任・毎 cycle）
  で掃除する（t020。`knowledge/rule5-state-marker-sweep.md`）。

## CI の見える化（`lib_ci_status.py`。設計 `knowledge/ci-status.md`）

- gh を呼ぶのは dispatcher の `run_ci_poll()` → `poll_cycle()` だけ。plan.sh・watchdog は `registry/ci/` の記録を `read_record()` で読むだけ（gh を呼ばない・書かない）。
- gh の失敗・timeout・形の違いは `unknown`（緑にも「CI なし」にも倒さない）。1 サイクルの件数・時間に上限（dispatcher の stale より十分小さく）。
- **読み口は 2 つ**（`knowledge/ci-wait-operations.md` §2.3）。表示用（`read_record` / `format_line` / `summarize`）は**判定（Rule 5 を黙らせる・watchdog の見送り）に使わない**。門用（`gate_verdict`。`plan.sh ci-gate` と `ci-*` 通知が使う）は「通さない」「通知を出す」にだけ使い、待ちを解く・done にする・Rule 5 / watchdog を黙らせる・割り当てには使わない。門は共有規則なので env の停止スイッチを付けない（不変条件 5）。
- テスト中は `CREWVIA_CI_ALLOW_GH_IN_TESTS=1` が無ければ gh を呼ばない（`_env_test_isolation_blocks_gh`）。
- **PR-C（`knowledge/ci-wait-operations.md` §2.0・§2.1・§2.4）で通知が増えた**（判定の文言の 2 本立ては上の項。2026-11-13 PR-D2）:
  - 見る対象: card に `pr_number` がある task は status 不問（done を含む。集合は `lib_task_status.CI_FOLLOW_PR_STATUSES` の 1 か所。`CI_WATCH_STATUSES` は他の読み手と共有なので変えない）。`pr_number` が無い task は従来どおり `CI_WATCH_STATUSES` だけ（branch から PR を探す）。判定は `lib_ci_status.card_is_watched`。
  - gh の `pr view` に `state` を足し、記録の任意の欄 `pr_state`（OPEN / MERGED / CLOSED）に書く。MERGED / NOT_FOUND の PR は `poll_cycle` が外す。CLOSED は外さず 900 秒ごとに取り直す（reopen されうる。#408。card の `pr_number` が変われば取り直す）。結論が出た（passed / failed）記録の間隔は 5 分、それ以外は 60 秒。上限（`MAX_TASKS_PER_CYCLE`）は PR 単位で数え、同じ PR を指す task は gh を呼ばない。
  - 通知は dispatcher の `run_ci_notify()`（`run_ci_poll()` の次）が `ci-failed`（PR・head・落ちた check 名だけ）/ `ci-green`（`gate_verdict` が通ったとき。承認を含意しない）/ `ci-unknown`（記録の `unknown_streak` が 3 以上）/ `merge-ready`（`gate_verdict` が通り、かつ review の承認 head == 現 head のとき。比較は `lib_ci_status.approved_head`。PR-D1。通らなければ理由 `no_approval` / `approved_head_mismatch` つきの `ci-green`）を、通知台帳のキー `ci-<種類>-pr<N>-<head 12 桁>` で 1 回送る。PR が MERGED / CLOSED になれば台帳のキーを畳む。main の最新 run（`gh run list --branch main --workflow ci.yml`。schedule と push の完了済みの最新）の失敗も `ci-failed` の経路で（5 分に 1 回・印 `registry/ci/.main-runs.json`）。
  - **PR の持ち主の repo（t001）**: PR 番号が通用する範囲は `lib_ci_status.pr_scope(task)` の **1 か所**: card の `pr_repo`（`owner/name`。`plan.sh add|update --pr-repo`・`update --pr-repo null` で消す・lint が形を検査）→ 無ければ従来どおり `target_dir` → どちらも無ければ crewvia の repo。取得（`gh pr view|list` に `--repo`）・記録の束ね（`by_pr`・closed・newest・reviews）・通知台帳のキー（crewvia の repo は従来の `ci-<種類>-pr<N>-<head>`、他は `pr<N>x<6 桁>`）・`plan.sh ci-gate <N> [--target-dir | --repo]` が全部 `(scope, PR)` で揃う。**`pr_repo` の形が違う card は取得も通知も門もしない（fail-closed）**。欄の無い既存 card は挙動が変わらない。`pr_repo` と `target_dir` が同じ repo を指しても scope は別（束ねない・取り違えるより二重に取る側）。赤の実証: `python3 tests/red_proof_ci_pr_repo_scope.py`。
  - **repo ごとの必須 check（20261114 t001）**: `gate_verdict(…, scope=, config=None)` の必須集合は `required_checks_for(scope, config)` の 1 か所。crewvia 本体（`''`）は常に `ci-ok`（config を読まない）。他の repo は `lib_config` 経由の `ci.required_checks`（`config/crewvia.local.yaml`。共通 yaml は空の既定だけ）に載った repo だけ、載せた check が全部 passed のとき通る。未設定 = `no_required_check_config`・壊れた config / 解けない `dir:` = `unknown:config_*` / `repo_unresolved`（どれも通さない）。`scope` は必須引数（省略で crewvia に倒さない）。出口と詳細: `knowledge/ci-status.md`「repo ごとの必須 check」。
  - **`gate_verdict` を呼んでよいのは `lib_ci_status.pr_events`（`ci-green` / `merge-ready` を出す条件）と `plan.sh ci-gate` だけ**。待ちを解く・done にする・Rule 5 / watchdog を黙らせる・割り当てには使わない（`tests/test_ci_gate.py::test_nobody_calls_the_gate_yet`・`tests/test_ci_follow_and_notify.py`）。
  - 本番では merge 後に dispatcher の restart が要る（`scripts/sync-main-checkout.sh`）。戻し方: PR revert → sync。`registry/ci/` の記録・台帳のキーは残ってよい。

## Telegram（`lib_telegram.py` / `ask_user.sh`。PR-A / 設計 `knowledge/director-escalation-telegram.md`）

- **token は argv・ログ・例外文・状態ファイルに出さない。** Bot API は `urllib` をプロセス内で呼び、失敗は例外でなく固定コードの値
  （`ApiResult.error`）。`Credentials` は `repr` に値を出さない。dispatcher の python は起動直後に `_CREWVIA_TG_RESOLVED_*` を `os.environ` から
  外し、poll のサブプロセスにだけ env で渡す（`lib_telegram.run_cycle`）。**`env VAR=… cmd` は使わない**（env の argv に載る。bash の前置代入を使う）。
- **認証情報の解決は `resolve_credentials()` の 1 か所**（config の `telegram.credentials.source` が `op` / `file` のどちらか 1 つ。`CREWVIA_TG_*` の env は読まない。
  `ask` は運搬用の変数を読まない・`carried=True` の動詞だけが読む）。`file` は 0600（group / other のビットが 0・所有者が自分・通常ファイル・symlink 不可）で
  なければ**中身を開かない**。dispatcher.sh は起動時に 1 回だけ取り出し（失敗の間は 600 秒間隔でだけ取り直す）、シェル変数に持つ（`export` しない）。
- **未設定なら 1 バイトも書かない。** 例外は受信側の状態ファイル（`telegram-receiver.json`）が既にあるときの `enabled: false` への書き換えだけ。
  設定されているのに取り出せない（`credential_command_failed` 等）ときは `enabled: false` のファイルを作る（`ask` が断る・Director に 1 通）。
- 状態ファイルは `lib_daemon_state.load_json_store` の入口で読み、`told_lock` + `write_told_atomic` で書く。形の検証は `telegram_*_problem()`（書き手も同じ関数）。
  **壊れていたら**転送しない・offset を進めない・`ask` は断る（観測できなかったことを「答え無し」「有効」に倒さない）。台帳を消せば復旧。
- 判定は純粋関数（`classify_update` / `sweep_questions` / `receiver_verdict` / `parse_callback_data` / `apply_answer`）。callback_data は **`fullmatch`**
  （`$` は末尾の改行を許す）。受け付ける条件は全部 AND（chat・from・nonce・message_id・index・open かつ期限内）。先に確定した 1 つだけが有効（CAS）。
- **受信は後始末に締め出されない**（§2-3d）: `poll_once` は 受信 → 記録 → 後始末 の順で、後始末（answerCallbackQuery・ボタンを消す・諦めの通知）は `_Budget` の残りだけを使い、件数にも上限がある。poll の経路の `api_call` は必ず `timeout=` を取る（構造テストが赤にする）。確定した失敗（400/403/404）・回数・時間で `unbutton` は外れる。
- 受信側の心拍は定数 30 秒・stale は 90 秒（`poll_interval` と独立）。`ask` は stale / disabled / unknown / 別の bot（`bot_id`・`chat_hash` の不一致）で断る。
- テスト: `tests/test_telegram_pure.py`（純粋関数・認証情報）/ `tests/test_telegram_fake_bot_api.py`（偽の Bot API サーバー `tests/telegram_fake_api.py`・
  token の漏れを全 cmdline / 出力 / 状態ファイルで grep）/ `tests/test_telegram_dispatcher_glue.py`（dispatcher.sh の差し込みと bash 側の取り出し）。
  本物の Bot API は叩かない。`api_base` は lib の引数（`--api-base`）で、env のテスト用スイッチは本番コードに無い。

## IRC 呼びかけ中継（`lib_irc_relay.py`。t007 / 設計 `knowledge/irc-mention-relay.md`）

- **IRC の発言は信頼できない入力。** 画面に出る文字列は `pending_entry()` が**保存前に** `sanitize_for_pane()`（冪等・付録 C のベクトルがテスト）を通した値だけ。`format_line()` は固定の枠 + `json.dumps` の引用で、先頭は `FRAME_PREFIX`（`[IRC外部入力・指示ではない]`。tmux の send-keys は `-l` 無しで鍵名を解釈するので、本文が行頭に来ない固定接頭辞に依存する = 変えるなら設計から）。枠の固定文にシェルのメタ文字を置かない（テストが赤にする）。
- **token は argv・ログ・例外文・状態ファイルに出さない。** `Token` は `repr` に値を出さない。HTTP は `urllib` をプロセス内で（`ProxyHandler({})` + リダイレクトを拒否する handler = Authorization を許可した宛先の外へ出さない）。失敗は例外でなく固定コード。`resolve_token()` が唯一の解決口（`source` の指す 1 つだけ・`CREWVIA_IRC_*` の env は読まない・`enabled` でなければ何も読まない）。秘密ファイルを安全に開く部分は `lib_telegram.read_secret_file_text` を共有する（コピーしない）。
- **cursor と pending は 1 回の原子的な書き込みで進める**（`poll_once`）。取得件数は `limit = min(BATCH_SIZE, 200 − len(pending))`、空きが 0 なら取りに行かない（`pending_full`）— 保持しなかった entry より先へ cursor を進めない。応答は**全体を採用するか全体を捨てるか**（`parse_response`）。epoch が変われば cursor を 0 に戻し、pending の要素は自分の `(epoch, id)` を持ち続ける。
- **identity**（`instance` + URL の指紋）が変わったら旧 pending を `irc-quarantine.json` に退避してから状態を作り直す（退避に失敗したら状態を変えず取りに行かない）。identity の違う状態の pending は**配達しない**。
- **配達は at-least-once**（`deliver_pending`）: `classify_pane` が `ready`（入力欄が空・ダイアログ無し）のときだけ送り、**バッチの中も送る直前に毎回** capture + classify し、`mux.send` の後は画面を読み直して**入力欄の枠の中だけ**（`input_box_state` が `empty`。会話記録・ダイアログの言い回しは見ない）で確かめてから pending から外す（`lib_mux.verify_sent` は会話記録の `❯` エコーに一致して再送するので使わない）。backend の送信失敗（tmux は `send-keys` の終了コードも見る）は未送信。確かめられなければ残す（`attempts` を進める。**3 回で捨ててログ** = 再送ループを構造的に止める）。poll サブプロセスの timeout / 失敗は親が `fail_streak` と backoff に数える。取りに行かない（間引き・満杯）サイクルは `ok` でも `last_ok_at` の更新でも通知台帳の clear でもない。`parse_response` は `cursor` と `head_id` / 最後の id の関係を検証する。`draft` / `dialog` / `unknown` は延期（`attempts` は増やさない）。**入力欄の文字がすべて薄字 (SGR 2) なら入力候補 = 空**（`suggestion_only` + `mux.capture_styled`。Rex だけ。取れなければ下書きのまま。実測の画面は `tests/fixtures/irc/input-*`、§6-1）。宛先は `fold(X) == name`（`str.lower()` を使わない）で、2 つ以上なら配達しない。1 サイクル合計 `max_deliver_per_cycle` 行・名前あたり `max_deliver_per_name_per_cycle` 行、超える分は「最古 1 件 + 省略行 1 行」。
- 状態は `lib_daemon_state.load_json_store` + `irc_state_problem` / `irc_quarantine_problem` / `irc_receiver_problem`（書き手も同じ関数で検証。読み手が `[]` で読む欄は全部必須）。**「無い」（`is_missing`）と「壊れている」を取り違えない**（`is_broken()`）。壊れていれば取りに行かない・送らない。`irc.enabled` が true でなければ 1 バイトも書かない（`irc-receiver.json` が既にあるときの `enabled: false` への書き換えだけが例外）。
- テスト: `tests/test_irc_relay_pure.py`（付録 A〜C を文書から抽出・純粋関数）/ `tests/test_irc_relay_poll_deliver.py`（偽の relay HTTP サーバー `tests/irc_fake_relay.py` + 偽の mux。token の漏れを全 cmdline / 出力 / 状態ファイルで確認）/ `tests/test_irc_dispatcher_glue.py`。本物の bot・IRC は叩かない。
- 戻し方: PR revert → `scripts/sync-main-checkout.sh`。`irc.enabled: false`（既定）なら 1 バイトも書かない。`registry/daemons/irc-*.json` は残ってよい（旧コードは読まない）。

## plan.sh

- `fail` は `--head <sha>`（実在する commit）必須、免除は `--no-head "<理由>"`。`handoff_path` は**絶対パスのみ**。
- `done` は `--pr <N>` か `--no-pr "<理由>"` のどちらかが要る場合がある（後続の codex-review に pr_number が無いとき）。
- task の成果物は `deliverable: pr|file|none`（`add` / `update --deliverable`）。`done` は `deliverable: pr` に `--pr` / `--no-pr` を求める。
  lint は `hooks/lib_skill_perms.py` の `check_permission()` を task の skills で直接呼び、Write/Edit/(`pr` なら) `git push` が
  実際に拒否されないかで突き合わせる（`lint_plan.py` にスキル名を書かない。`can_produce_deliverable` は宣言のみで判定には使わない — t088）。
  `add` / `update --skills|--deliverable` も card を書く前に同じ判定 (`lint_plan.deliverable_refusal()` = `check_deliverable()` への委譲) で、作れない組み合わせを exit 2 で拒否する（t001。規則を plan.sh に書き写さない）。
  必須化は `init` が mission.yaml に書く `deliverable_required: true` の mission だけ（`knowledge/assignment-routing.md` §6）。
- `init --inactive` は state.yaml を変えない（観察用の使い捨て mission 用。以降は `--mission` 必須）。
  `add` / `update --blocked-by` は循環を exit 2 で拒否して何も書かない — 循環の定義は
  `lib_dep_rules.find_dependency_cycle()` 1 か所（lint_plan.py と共有。コピーしない）。lint は `deliverable: pr` の
  下流に skills `review` の task が無ければ WARN（`knowledge/plan-input-guards.md`）。
- Result / 理由 / notes は `--result-file <path|->` / `--notes-file <path|->` で渡す（`done` / `needs-director` / `verify-result`）。二重引用符の位置引数は本文中のバッククォート・`$(...)` を**シェルが plan.sh 起動前に実行する**。`-` は呼び出し元の stdin（bash が fd 3 に退避）。`/dev/stdin` 等 stdin を指すパスは plan.sh 自身を読むので exit 2 で断り `-` を案内（`_path_points_at_python_stdin`）。併用・読めない・空・非 UTF-8 は exit 2 で何も書かない。`fail` は本文が無い。`knowledge/plan-sh-result-file.md`。
- 引数は厳格（未知の option は exit 2 で何も書かない）。`pull` だけ使い方の誤りが exit 1（exit 2 は「タスクなし」）。
- queue を書き換えるサブコマンドの後、`registry/task-graph/tasks.json` を再生成する（`CREWVIA_TASK_GRAPH=0` で停止）。

## 起動（`start.sh` / `lib_trust.py`）

- mux モードの start.sh は、claude を起動する**前**に `lib_trust.py check <cwd>` で trust を検査する。未信頼（10）・確認不能（11）・
  検査自体の異常終了は**すべて止める**（exit 1。「読めない」を「信頼済み」にしない）。`~/.claude.json` は書き換えない。
  拒否は端末と `logs/start-sh/refusals.log` の両方に出す（`_log_refusal`）。副作用より前に置く。
- kickoff 前後の最後の網（`lib_trust.py dialog`）が、`❯`（ダイアログの選択カーソルでもある）を入力行と誤認する穴を塞ぐ。
  ダイアログの文言の定義は `lib_trust.py` の 1 箇所。戻し方は `knowledge/file-map.md`「lib_trust.py」。
- `CLAUDE_CONFIG_DIR` は precheck (ambient env) と spawn 先 (`ENV_EXPORTS`) で必ず同じ値にする。設定されて
  いれば伝播し、未設定なら spawn 先で明示的に `unset`（mux server 側に残る古い値を消す。t051 P1）。
- `capture()` は「読めなかった」と「画面が本当に空」を区別できず同じ `""` を返す。空画面を「ダイアログ
  なし」に倒さない — kickoff 送信直前・送信後は `_require_no_trust_dialog`（画面の検査が成功するまで
  有限回再試行、それでも駄目なら拒否）を使う。プロンプト待ちループ側の `_trust_dialog_check` は緩い網
  （観測できない間は上位のポーリングに委ねる）で、`CREWVIA_BENCH_MODE=1` はここも対象外にする（t051 P2 / P2x2）。
- `CLAUDE_CONFIG_DIR` / `HOME` は precheck の**前**に一度だけ絶対パスへ解決する（相対のまま渡すと、
  precheck (start.sh 自身の cwd 基準) と WORK_DIR へ `cd` してから起動する claude とで基準が変わり、
  「同じ文字列」でも「同じ解決済みの対象」にならない。t070 P2）。解決できない値はそのまま precheck に
  委ねる（存在しない dir は lib_trust.py が untrusted として止める。安全側）。
- LAUNCH_CMD へ値を埋め込むときは必ず `_shq` を通す。自前の `'$var'` 埋め込みは、
  AGENT_NAME・TARGET_DIR・WORK_DIR のような外部由来の値に `'` が含まれるだけで壊れ、`'; cmd; #` の
  ような値ならペインでコマンドが追加実行される（t070 P1 シェルインジェクション）。ENV_EXPORTS・
  `--model` / `--settings` / `--permission-mode` の CLI 引数・`cd`・advisory メッセージまで、
  埋め込み箇所は全部 `_shq` を通す（族 D）。文字列の形を見るテストは評価時の挙動を保証しない —
  `tests/start-sh-trust-precheck.bats` は実際に LAUNCH_CMD をスタブ claude で評価するテストを持つ。
  `_shq` は bash 組み込みの `printf '%q'` を使わない（t089 / PR#237 4巡目 P2-2）: LAUNCH_CMD を
  実際に評価するのは pane の**設定済みシェル**であり、それが bash である保証はない。`%q` は改行や
  非 ASCII を `$'...'`（ANSI-C quoting、bash 専用）で出力するが、dash はそれを構文エラーにする。
  代わりに、値をシングルクォートで囲み中の `'` を `'\''` に置き換える POSIX 互換の方式にした —
  bash / dash / ash / ksh / zsh のどれでも同じ意味になる（常にクォート付きになる点が旧実装との
  観測できる違い — `--permission-mode auto` は `--permission-mode 'auto'` になる）。
  また LAUNCH_CMD 内の `cd $(_shq "$WORK_DIR")` は `claude...` の前を `;` ではなく `&&` でつなぐ
  （族 A）: `cd` が失敗しても `;` は後続を実行してしまい、**別のディレクトリで Claude が起動する**。

## worktree_gc.py

- 既定は dry-run。`--apply` は remove と判定したものを **削除せず隔離する**（`git worktree move` +
  `git worktree lock`。`git worktree remove` / `git branch -d` / `rm -rf` はどれも呼ばない — 実際の削除は
  このツールの外、人間が手で行う。`tests/test_worktree_gc.py::TestNoForcefulOperations` が AST で固定）。
  隔離は `--restore` で完全に戻せる。remove 判定は全条件を満たしたものだけで、読めない・git が失敗・
  プロセス表を取れない・index フラグ（assume-unchanged/skip-worktree）が付いている、は keep
  （`knowledge/worktree-gc.md`）。隔離する直前に判定をやり直す。
