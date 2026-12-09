# 定型の待ちの共通スクリプト（watch_mission / wait_pid / wait_ci_gate）

## なぜ

Director と Worker は Monitor / `run_in_background` の待ちを毎回その場で書いていて、次の実害が出た。

- **自己一致**: 一括収集の終わりを `pgrep -f "tools/collect/run.mjs"` で待ったら、Monitor 自身のコマンド行に一致して、対象が終わっても待ちが終わらなかった（Director・Worker の両方）。
- **card を sed で読む**: Director が card を直接 `sed` で読んでいた（root CLAUDE.md の不変条件 1 に反する。読めない card が「空」「pending」に化ける）。
- **30 分切れ**: Monitor は最長 30 分で切れる。そのたびに長いコマンドを書き直していた。

定型の待ちは `scripts/` の 3 本に寄せる。**実行ビットは付けない**（user の deny で `chmod` が使えない）ので、必ず `bash scripts/<name>.sh …` で呼ぶ。

## 使い方

### `bash scripts/watch_mission.sh <slug> [--interval 秒]`

mission の全 task の status を見張り、**変化したときだけ** 1 行出す（`HH:MM t001=in_progress t002=pending …`）。
起動時に現状を 1 行出すので、Monitor が 30 分で切れて張り直しても同じ出力から再開できる。
全 task が終端（`lib_task_status.TERMINAL_STATUSES` = done / verified / skipped）になったら `HH:MM DONE …` を出して exit 0。
mission が無い・archive 済みは 1 行出して exit 1。

- card は `lib_task_cards.list_task_cards` だけで読む。読めない card は `tNNN=UNREADABLE` と出し、終端とも pending とも数えない（その mission は完了しない）。
- 待つのは card の status だけで、プロセスの名前は見ない（自己一致しない）。
- failed / blocked 等は終端ではないので待ち続ける（出力の変化で気づく）。

### `bash scripts/wait_pid.sh <pid> [--timeout 秒]`

名前ではなく **pid** で終わりを待つ。`/proc/<pid>/stat` の starttime で pid の再利用も見分ける（再利用されたら元のプロセスは終わっている）。zombie も終了。
終わったら exit 0、timeout は exit 1 と 1 行。**`pgrep -f` で待たない。**

起動側は pid を先に記録する:

```bash
long_cmd & echo $! > /tmp/job.pid
bash scripts/wait_pid.sh "$(cat /tmp/job.pid)" --timeout 3600
```

### `bash scripts/wait_ci_gate.sh <pr> [--repo owner/name | --target-dir dir] [--timeout 秒] [--interval 秒]`

`plan.sh ci-gate` を引き直し続け、**結論の出ない DENY の間は待つ**。PASS か結論の出た DENY で `ci-gate:` の行をそのまま出して終わる（PASS = 0・DENY = 1・timeout = 3・使い方の誤り = 2）。
待つか結論かの判定は `lib_ci_status.gate_reason_is_waitable` の 1 か所（`GATE_WAIT_REASONS` = `running` / `none` / `stale` / `head_mismatch` / `no_required_check` / `unknown:no_record`、と一過性の取得失敗 `unknown:gh_timeout` / `gh_unavailable` / `gh_exit_N`）。スクリプトは語を持たず python で呼ぶだけ。それ以外（`failed`・`no_required_check_config`・`gh_pr_not_found`・他の `unknown:*`）は結論として即終了する。`plan.sh` の stderr は捨てず、結論で終わるとき stderr に流す（使い方の誤りの理由が見える）。最初の判定が `unknown:no_record` なら「PR 番号・--repo の打ち間違いかも」と 1 行出して待つ。
**再実行の直後でも待てる**: 待ち始めより前に取った `failed` の記録は結論にせず（`plan.sh ci-gate --since <待ち始めの epoch>` が `failed_before_wait` を返す。`lib_ci_status.reason_for_wait`）、dispatcher が取り直した記録（結論の出た記録は最長 5 分）で判定する。
門の判定そのものは `plan.sh ci-gate` の 1 か所で、このスクリプトは条件を持たない。**待ちを解く・done にする・Rule 5 を黙らせることには使わない**（`knowledge/ci-wait-operations.md` §2.2）。PASS の head は `gh pr merge --match-head-commit` にそのまま渡す。

## Monitor との組み合わせ

```text
Monitor: bash scripts/watch_mission.sh 20261208-common-wait-scripts      # 変化と完了の行が通知になる
Monitor: bash scripts/wait_ci_gate.sh 123 --timeout 1700 --interval 30  # 30 分で切れる Monitor に収まる timeout
Bash(run_in_background): bash scripts/wait_pid.sh "$(cat /tmp/job.pid)" --timeout 3600
```

Monitor が切れたら同じコマンドで張り直す（watch_mission は起動時に現状を出す。wait_ci_gate は引き直すだけ）。

## 不変条件

- queue を開くのは `lib_task_cards` の入口だけ。3 本とも queue / registry / config を自分で開かない。
- 共有規則に env の停止スイッチを付けない。
- テスト: `tests/test_common_wait_scripts.py`（偽の queue・偽の pid・`plan.sh` の stub）。

## 戻し方

3 本と文書を revert するだけ。queue・registry には何も書かない。
