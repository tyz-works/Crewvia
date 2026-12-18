#!/usr/bin/env python3
"""デーモン側 JSON 状態ストアの読み取りが、**1 つの入口** を通っていること (t026)。

## なぜ構造で見るのか

PR #214 で **同じ根の欠陥が 3 回** 出た (`scripts/lib_daemon_state.py` の docstring 参照):
読めた JSON を、**中身の形を確かめずに** 使う型である。

  1. t019 1 巡目  `lib_review_refusal.load()`  欄の存在しか見ない → `diff_bytes: null` で
                  `describe()` が TypeError → dispatch サイクル全体が落ちる
  2. t019 3 巡目  `load_told()`  外側しか見ない → 内側のエントリで `prune_told()` が
                  TypeError → 毎サイクル繰り返し・prune 不能・**永久沈黙**
  3. t015 (#217)  `released_deps` が未検証で `true` / `123` → TypeError

1 件ずつ振る舞いで固定しても、4 回目は「まだ書かれていないストア」に出る。だから
「どの関数が JSON を `json.loads` しているか」そのものをテストにする。向きは
`tests/test_queue_reads_go_through_the_guard.py` と同じ: **表 (allowlist) に無い
`json.load` / `json.loads` が 1 つでもあれば落ちる**。新しい読み取りを足したら必ず赤になる。
allowlist は「理由を書けるものだけ」— 載せるとは、形の検証が入口の外にあることを誰かが
引き受けたという意味である。

## 走査の範囲

`AUDITED_MODULES` (queue / registry を読む側の全モジュール) + `lib_*.py` 全部 +
`lib_review_refusal.py` / `lib_daemon_state.py`。**`.sh` は埋め込み python を全ブロック**
(`dispatcher.sh` の `<<'PYEOF'` を含む — QA t002 の F2 で、dispatcher.sh 内の直接読み取りが
検出できないことが実証されている)。`lib_*.py` を glob にしたのは、新しい lib が
黙って対象から漏れないようにするため。

## 検出器が見えるもの / 見えないもの

見える: `json.load` / `json.loads` / `json.JSONDecoder` (import の別名を解決した
`import json as j`、`from json import loads as parse` を含む)、呼ばずに取り置く形
(`parse = json.loads`)、`getattr(json, "loads")`、`__import__("json")` /
`importlib.import_module("json")`。

見えない (**実態より狭く書かない**): `exec()` / `eval()` / 完全に動的な属性名 /
`json` を変数に入れて渡す形 / `pickle` / `yaml.safe_load` など JSON 以外のパーサ /
走査対象外のモジュール (`hooks/` 等)。これは「うっかり足す」ことを止める補助であって、
敵対的なすり抜けを防ぐ境界ではない (`test_queue_reads_go_through_the_guard.py` と同じ立場)。

    python3 -m pytest tests/test_daemon_state_reads_go_through_the_entry.py -v
"""

from __future__ import annotations

import ast
import json
import os
import pathlib
import re
import sys

import pytest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPTS_DIR = REPO_ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

# 走査の対象と別名解決の道具は、姉妹テストのものをそのまま使う (別々に持つと食い違う)。
from test_queue_reads_go_through_the_guard import (  # noqa: E402
    AUDITED_MODULES, _from_import_aliases, _module_aliases, _owner_by_line,
)

import lib_daemon_state  # noqa: E402
from lib_task_cards import Unreadable, is_missing, is_unreadable  # noqa: E402


# ---------------------------------------------------------------------------
# 対象のソースを取り出す
# ---------------------------------------------------------------------------

pytestmark = pytest.mark.structural  # 構造ガード (pytest -m structural。tests/conftest.py に登録)


def _scanned_modules() -> list[str]:
    modules = set(AUDITED_MODULES) | {"lib_review_refusal.py", "lib_daemon_state.py"}
    modules |= {p.name for p in SCRIPTS_DIR.glob("lib_*.py")}
    return sorted(modules)


def _python_blocks(script: str) -> list[str]:
    """`.py` はそのまま、`.sh` は `<<'PYEOF'` ブロックを **全部**。"""
    text = (SCRIPTS_DIR / script).read_text()
    if script.endswith(".py"):
        return [text]
    blocks = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", text, re.DOTALL)
    assert blocks, f"{script}: python ヒアドキュメント (PYEOF) が見つからない"
    return blocks


# ---------------------------------------------------------------------------
# 検出器
# ---------------------------------------------------------------------------

_JSON_PARSERS = frozenset({"load", "loads", "JSONDecoder"})


def _scan_json_parses(source: str, filename: str = "<synthetic>"):
    """`(関数名, ソース断片)` を、JSON を読む式の全部について返す。

    **合成ソースでも呼べる形にしてある** — 検出器そのものの回帰テストが、本番コードを
    触らずに「この形を見落としていないか」を確かめられるように。
    """
    tree = ast.parse(source, filename=filename)
    aliases = _module_aliases(tree)
    json_names = {name for name, mod in aliases.items() if mod == "json"}
    from_names = _from_import_aliases(tree, {"json"}, _JSON_PARSERS)
    owner = _owner_by_line(tree)
    call_of_func = {id(n.func): n for n in ast.walk(tree) if isinstance(n, ast.Call)}

    found = []

    def _record(node):
        # 呼び出しなら呼び出し全体を断片にする (同じ関数の中の別の呼び出しと区別するため)。
        shown = call_of_func.get(id(node), node)
        segment = ast.get_source_segment(source, shown) or "<unparsed>"
        found.append((owner.get(node.lineno, "<module>"), " ".join(segment.split())))

    for node in ast.walk(tree):
        if (isinstance(node, ast.Attribute) and node.attr in _JSON_PARSERS
                and isinstance(node.value, ast.Name) and node.value.id in json_names):
            _record(node)                       # json.loads(...) / parse = json.loads
        elif (isinstance(node, ast.Name) and node.id in from_names
                and isinstance(node.ctx, ast.Load)):
            _record(node)                       # from json import loads as parse; parse(...)
        elif (isinstance(node, ast.Call) and isinstance(node.func, ast.Name)
                and node.func.id == "getattr" and len(node.args) >= 2
                and isinstance(node.args[0], ast.Name) and node.args[0].id in json_names
                and isinstance(node.args[1], ast.Constant)
                and node.args[1].value in _JSON_PARSERS):
            _record(node)                       # getattr(json, "loads")
        elif isinstance(node, ast.Call) and node.args:
            func = node.func
            name = (func.id if isinstance(func, ast.Name)
                    else func.attr if isinstance(func, ast.Attribute) else None)
            first = node.args[0]
            if (name in ("__import__", "import_module")
                    and isinstance(first, ast.Constant) and first.value == "json"):
                _record(node)                   # __import__("json") / importlib.import_module("json")
    return found


def _all_parses():
    out = []
    for script in _scanned_modules():
        for block in _python_blocks(script):
            for owner, fragment in _scan_json_parses(block, script):
                out.append((script, owner, fragment))
    return out


# ---------------------------------------------------------------------------
# allowlist: この JSON 読み取りは、なぜ入口 (load_json_store) を通さなくてよいか
# ---------------------------------------------------------------------------
#
# **理由を書けないものは載せない。** 分類は 2 つ:
#
#   (E) 外から来る応答 (subprocess の stdout / socket / HTTP)、または観測専用のログ。
#       ファイルの状態ストアではない — 壊れていれば呼び出し側が例外・空応答として扱う経路を
#       既に持ち、結果が割り当て・破壊・通知の判定に入らない
#   (Q) **queue 側** (`registry/daemons/` の外) の小さな sidecar。t026 では移していない。
#       plan.sh は単体コピーの隔離テストが多く、新しい lib への依存を足すと fixture が
#       まとめて壊れる (memory: shared-module-breaks-single-script-fixtures)。
#       「まだ移していない」ことを **明示して凍結** するのが目的で、ここに新しい行が
#       増えるなら、それは入口を通さない理由を新しく引き受けるということ。
#       移す先 (backlog) は knowledge/notify-once.md「入口を通していない読み取り (backlog)」に書いた。

_EXTERNAL_RESPONSE = "(E) 外から来る応答。ファイルの状態ストアではない: "
_QUEUE_SIDE = "(Q) queue 側 (registry/daemons の外)。t026 では移していない: "

ALLOWED_JSON_PARSES: dict[tuple[str, str, str], str] = {
    ("lib_rm_guard.py", "main", "json.loads(sys.stdin.read())"):
        "PreToolUse hook の stdin (Claude Code が渡すツール呼び出し)。デーモン側状態ストア "
        "(registry/daemons) のファイルではない。JSON でない・dict でないときは deny を返す "
        "(形の検証はこの関数の中で、読めないことを許可に倒さない)",
    # -- (E) herdr の応答 -----------------------------------------------------
    ("lib_review_engine.py", "diagnose", "json.loads(raw_out)"):
        _EXTERNAL_RESPONSE + "失敗した agy の stdout (診断用に status / denied_actions を読むだけ)。"
        "デーモン側状態ストア (registry/daemons) のファイルではない。壊れていれば診断に出さないだけ (ValueError を捕まえる)",
    ("lib_ci_status.py", "parse_view", "json.loads(text)"):
        _EXTERNAL_RESPONSE + "`gh pr view --json headRefOid,statusCheckRollup` の stdout。形の検証はこの関数の中 "
        "(head は 40 hex・rollup は list・頼んだ欄が無ければ ValueError → 呼び出し元が unknown にする)",
    ("lib_ci_status.py", "fetch_pr_head", "json.loads(out)"):
        _EXTERNAL_RESPONSE + "`gh pr view --json headRefOid` の stdout (門が PR の現 head を取り直す)。形が違えば "
        "(JSON でない・dict でない・head が 40 hex でない) 理由コードを返し、門は通さない",
    ("lib_ci_status.py", "parse_pr_list", "json.loads(text)"):
        _EXTERNAL_RESPONSE + "`gh pr list --json number,isCrossRepository` の stdout。形が違えば ValueError → unknown",
    ("lib_ci_status.py", "parse_pr_state", "json.loads(text)"):
        _EXTERNAL_RESPONSE + "`gh pr view --json ...,state` の stdout (parse_view と同じ出力から PR の state を読む)。"
        "欄が無ければ None (OPEN 扱い)・知らない値は ValueError → unknown (MERGED / CLOSED と取り違えない)",
    ("lib_ci_status.py", "parse_main_runs", "json.loads(text)"):
        _EXTERNAL_RESPONSE + "`gh run list --branch main --json ...` の stdout (main の最新 run)。形の検証はこの関数の中 "
        "(list・各要素の欄の型・sha は 40 hex)。違えば ValueError → 呼び出し元は何も通知しない (落ちていないとも言わない)",
    ("lib_review_engine.py", "extract_cursor_findings", "json.loads(out_text, object_pairs_hook=_no_duplicate_keys)"):
        _EXTERNAL_RESPONSE + "cursor-agent の stdout (JSON 1 個)。デーモン側状態ストアではない。"
        "読めない・形が違う・重複キーなら固定コードで失敗 (cursor は比較専用。失敗は併記だけ)",
    ("lib_review_engine.py", "extract_cursor_findings", "json.JSONDecoder(object_pairs_hook=_no_duplicate_keys)"):
        _EXTERNAL_RESPONSE + "cursor-agent の result (自由文) の末尾の findings JSON を取り出す decoder (重複キーは拒否)。"
        "取り出した値は findings の schema で検証し、通らなければ失敗 (cursor は比較専用。失敗は併記だけ)",
    ("lib_review_engine.py", "extract_claude_findings", "json.loads(out_text, object_pairs_hook=_no_duplicate_keys)"):
        _EXTERNAL_RESPONSE + "`claude -p --output-format json` の stdout (JSON 1 個)。デーモン側状態ストアではない。"
        "読めない・is_error・subtype・permission_denials・structured_output が無い・schema 不適合・重複キーなら固定コードで失敗 (fail-closed)",
    ("lib_review_engine.py", "extract_agy_findings", "json.loads(out_text, object_pairs_hook=_no_duplicate_keys)"):
        _EXTERNAL_RESPONSE + "`agy --output-format json` の stdout (JSON 1 個)。デーモン側状態ストアではない。"
        "読めない・status・denied_actions・structured_output が無い・schema 不適合・重複キーなら固定コードで失敗 (fail-closed。bench が呼ぶ)",
    ("lib_review_engine.py", "main", "json.load(f)"):
        _EXTERNAL_RESPONSE + "extract-cursor / extract-claude / extract-agy に渡された findings の JSON schema "
        "(config/kai-review-findings.schema.json。codex / agy にも渡す同じファイル)。読めなければ fail-closed",
    ("lib_mux.py", "_herdr_ping", "json.loads(data.decode().strip())"):
        _EXTERNAL_RESPONSE + "herdr socket の ping 応答。壊れていれば「応答なし」と読む",
    ("lib_mux.py", "_herdr_run", "json.loads(r.stdout)"):
        _EXTERNAL_RESPONSE + "herdr CLI の stdout。`JSONDecodeError` を捕まえて次の経路へ",
    ("lib_mux.py", "_herdr_run", "json.loads(r.stderr)"):
        _EXTERNAL_RESPONSE + "同上 (エラー本文が stderr の JSON で来る版)",
    ("lib_mux.py", "_rex_json", "json.loads(res.out)"):
        _EXTERNAL_RESPONSE + "`rex ... --json` / `rex block call` の stdout (JSON オブジェクト 1 個)。デーモン側状態ストア "
        "(registry/daemons) のファイルではない。読めない・オブジェクトでない・exit 非 0 は None = 「読めなかった」"
        "(空の dict / list に潰さない)",
    ("lib_mux.py", "_herdr_close_tab_bound", "json.loads(data.split(b\"\\n\")[0].decode())"):
        _EXTERNAL_RESPONSE + "herdr socket の応答。壊れていれば「閉じられなかった」と読む",
    ("lib_mux.py", "_herdr_pane_get_bound", "json.loads(data.split(b\"\\n\")[0].decode())"):
        _EXTERNAL_RESPONSE + "herdr socket の `pane.get` 応答 (束縛済み接続)。デーモン側状態ストア "
        "(registry/daemons) のファイルではない。壊れていれば None = 「観測できなかった」と読む",
    ("lib_mux.py", "_hc_data", "json.loads(res.out)"):
        _EXTERNAL_RESPONSE + "`hc <cmd> --json` の stdout (JSON オブジェクト 1 個。design doc §5)。デーモン側状態ストア "
        "(registry/daemons) のファイルではない。読めない・オブジェクトでないは None = 「読めなかった」(空の dict に潰さない)",
    ("lib_mux.py", "_hc_error_kind", "json.loads(res.err)"):
        _EXTERNAL_RESPONSE + "`hc <cmd> --json` が失敗したときの stderr のエラー封筒 (design doc §5)。"
        "壊れていれば None = 「kind 不明」として呼び出し側の catch-all に委ねる",
    ("lib_mux.py", "_hc_connect", "json.loads(line)"):
        _EXTERNAL_RESPONSE + "`hc connect` の line-delimited JSON-RPC 応答 1 行 (design doc §3.5)。"
        "壊れていれば (None, 'unparseable hc connect response') = 「読めなかった」",
    # -- (E) Telegram Bot API の応答 / poll サブプロセスの標準出力 (PR-A) -----------------
    ("lib_telegram.py", "api_call", "json.loads(raw.decode('utf-8', errors='replace'))"):
        _EXTERNAL_RESPONSE + "Telegram Bot API の HTTP 応答。壊れていれば `ApiResult(error='bad_json')` = 何も受けなかった扱い "
        "(offset を進めない・転送しない)。外側 (dict か) は直後に強制し、`ok` / `result` の型は使う側が検証する",
    ("lib_telegram.py", "run_cycle", "json.loads(proc.stdout)"):
        _EXTERNAL_RESPONSE + "dispatcher が起動した `poll` サブプロセスの標準出力 (要約 JSON)。壊れていれば `poll_failed` = "
        "「今回は何も受けなかった」で次のサイクルへ。要約はログ用で、判断 (転送・答えの確定) は台帳 (入口を通る) だけが根拠",
    # -- (E) IRC relay bot の HTTP 応答 / poll サブプロセスの標準出力 (t007) --------------
    ("lib_irc_relay.py", "parse_response", "json.loads(bytes(body).decode('utf-8'))"):
        _EXTERNAL_RESPONSE + "relay bot の `GET /v1/mentions` の 200 の本文 (1MiB 以内)。壊れていれば `bad_json`、形が違えば `bad_shape` = "
        "**応答の全体を捨てる** (一部だけ採用しない・状態を変えない)。外側 (dict か) の直後に `api` / `epoch` / `instance` / `cursor` / "
        "`mentions[]` の各要素を欄ごとに検証してから pending に写す (形の検証はこの関数の中。`_parse_mention`)",
    ("lib_irc_relay.py", "parse_conflict", "json.loads(bytes(body or b'').decode('utf-8'))"):
        _EXTERNAL_RESPONSE + "relay bot の 409 `after_ahead` の本文。`error` と `epoch` (8 桁 hex) を検証し、合わなければ None = `bad_shape` として捨てる",
    ("lib_irc_relay.py", "_run_poll", "json.loads(proc.stdout)"):
        _EXTERNAL_RESPONSE + "dispatcher が起動した `poll` サブプロセスの標準出力 (要約 JSON)。壊れていれば `poll_failed` = 「今回は何も受けなかった」で次のサイクルへ。"
        "要約は通知の材料 (固定コードと数だけ) で、判断 (配達・cursor) は状態ファイル (入口を通る) だけが根拠",
    # -- (E) Taskvia の HTTP 応答 --------------------------------------------
    ("plan.sh", "_taskvia_request", "json.loads(resp.read().decode())"):
        _EXTERNAL_RESPONSE + "Taskvia の HTTP 応答。同期は best-effort (Taskvia 非依存)",
    ("taskvia-sync.sh", "http_post", "json.loads(resp.read().decode())"):
        _EXTERNAL_RESPONSE + "Taskvia の HTTP 応答。同期は best-effort",
    ("taskvia-sync.sh", "http_get", "json.loads(resp.read().decode())"):
        _EXTERNAL_RESPONSE + "同上",
    ("taskvia-sync.sh", "http_patch", "json.loads(resp.read().decode())"):
        _EXTERNAL_RESPONSE + "同上",
    ("taskvia-sync.sh", "http_delete", "json.loads(resp.read().decode())"):
        _EXTERNAL_RESPONSE + "同上",
    # -- (E) 観測専用 ---------------------------------------------------------
    ("watchdog.py", "_newest_notification", "json.loads(payload_text)"):
        _EXTERNAL_RESPONSE + "Claude Code の notification payload。★観測専用 (ログにだけ出し、"
        "check() の判定に使わない)。`except Exception` で '(unparseable)' に倒す",
    # -- (Q) queue 側の sidecar ----------------------------------------------
    ("plan.sh", "predecessor_cleanup_pending", "json.loads(text)"):
        _QUEUE_SIDE + "registry/retirements の marker (t021)。読むのは「前任の後始末待ちと証明できるか」の"
        "判定だけで、外側 (dict か) は強制済み・内側は phase の一致と `_recorded_pid()` の検証を通る。"
        "**証明できない形はすべて False = 待たずに従来どおり拒否** (壊れた marker が拒否を緩めない向き)。"
        "入口へ移すなら lib_daemon_state を plan.sh の依存に足すことになり、単体コピーの fixture が壊れる",
    ("lib_task_controller.py", "parse_reopen_intent", "json.loads(text)"):
        _QUEUE_SIDE + "queue/missions/<slug>/reopen-intents/<root>-<n>.json (vNext 02 PR-F t059。reopen の決定の記録)。"
        "読み口は `lib_state_store.read_reopen_intent` (= `lib_task_cards` の入口を通した text) の後の parse だけ。"
        "**JSON でない・欄が足りない・型違い・名前と root の食い違いはすべて `REOPEN_INTENT_INCOMPLETE` (その mission の pull を止める)**: "
        "「intent が無い」にも既定値にも倒さない (推測で補わない・壊れた intent は消さない)",
    ("lib_state_store.py", "_read_identity", "json.loads(text)"):
        _QUEUE_SIDE + "queue/assignments の実行アイデンティティ sidecar の読み (S3 で plan.sh の "
        "`_read_assignment_identity` はこちらに一本化された)。外側 (dict か) は強制済みで、読めない・形が違うは None = 世代不明 = "
        "classify が UNVERIFIABLE (**消さない側**)。本体を先に読むので、この失敗が撤去の許可になる経路は無い",
    ("lib_state_store.py", "read_execution_record", "json.loads(text)"):
        _QUEUE_SIDE + "queue/missions/<slug>/executions/<ID>.json (01c E1。試行の record = card からの projection)。"
        "読み口は `lib_task_cards` の入口 (`read_regular_text_or_unreadable`) を通した後の parse だけで、外側 (dict か) は強制済み。"
        "**JSON でない・dict でないは `('unreadable', 固定コード)` で、「無い」にも既定値にも倒さない** (消さない・上書きしない = "
        "R-5 は報告だけ)。record は判断に使わない (正本は card) ので、壊れていても照合・冪等の答えは変わらない",
    ("lib_state_store.py", "locked_update_json", "json.loads(text)"):
        _QUEUE_SIDE + "S5 で taskvia map (`queue/.taskvia-map.json`) の更新に使う専用ロック下の読み直し。"
        "ENOENT だけ {} から始め、読めない・JSON でない・top-level が dict でないは **StoreReadError で止めて"
        "上書きしない** (plan.sh `_load_taskvia_map` の「壊れていれば {}」より厳しい向き)。呼び出し元ゼロ (S2)",
    ("plan.sh", "_load_taskvia_map", "json.loads(text)"):
        _QUEUE_SIDE + "queue/.taskvia-map.json (Taskvia id のキャッシュ)。外側は強制済みで、"
        "壊れていれば {} = もう一度送る (冪等)",
    ("taskvia-sync.sh", "load_map", "json.loads(text)"):
        _QUEUE_SIDE + "同じ .taskvia-map.json。**外側の型も未検証** (list だと呼び出し側の "
        ".get が落ちうる既知の穴 — plan.sh 側と揃える 1 行の修正で閉じる。backlog)",
}


# ---------------------------------------------------------------------------
# 1. 表に無い JSON 読み取りが 1 つも残っていない (negative)
# ---------------------------------------------------------------------------

def test_no_json_parse_bypasses_the_entry():
    """`json.load` / `json.loads` が、入口 (`load_json_store`) の外に増えていないこと。

    落ちたら: そのストアを `lib_daemon_state.load_json_store(path, check=...)` で読むこと。
    形の検証 (`check`) を書くのが要点 — 外側だけ確かめると、内側のエントリで
    `TypeError` になり、サイクルが毎回落ちる。
    """
    unexpected = [(s, o, f) for (s, o, f) in _all_parses()
                  if (s, o, f) not in ALLOWED_JSON_PARSES
                  and not (s == "lib_daemon_state.py" and o == "load_json_store")]
    assert not unexpected, (
        "入口を通さない JSON 読み取りが増えた:\n"
        + "\n".join(f"  {s}:{o}()  {f}" for s, o, f in unexpected)
        + "\n  → lib_daemon_state.load_json_store(path, check=<形の検証>) で読むこと。"
          "\n    どうしても通せないなら、理由付きで ALLOWED_JSON_PARSES に載せる "
          "(載せるとは、形の検証が入口の外にあることを引き受けるという意味)")


def test_the_allowlist_has_no_stale_entries():
    """コードが消えたのに allowlist に残っている行は、次の欠陥の隠れ場所になる。"""
    present = set(_all_parses())
    stale = [k for k in ALLOWED_JSON_PARSES if k not in present]
    assert not stale, ("allowlist に載っているが、もう存在しない読み取り "
                       f"(表から消すこと): {stale}")


def test_every_allowlist_entry_carries_a_reason():
    weak = [k for k, why in ALLOWED_JSON_PARSES.items()
            if not isinstance(why, str) or len(why.strip()) < 12]
    assert not weak, f"理由が書かれていない (または短すぎる) allowlist 行: {weak}"


def test_the_entry_itself_is_the_only_parser_inside_lib_daemon_state():
    """入口の中の `json.loads` は 1 つだけ。増えたら「入口が 2 つ」になっている。"""
    here = [(o, f) for (s, o, f) in _all_parses() if s == "lib_daemon_state.py"]
    assert here == [("load_json_store", "json.loads(text)")], here


# ---------------------------------------------------------------------------
# 2. 表 (positive): このストアの読み手は、この入口を通っている
# ---------------------------------------------------------------------------

def _function(script: str, name: str) -> ast.FunctionDef:
    for block in _python_blocks(script):
        for node in ast.walk(ast.parse(block, filename=script)):
            if isinstance(node, ast.FunctionDef) and node.name == name:
                return node
    pytest.fail(f"{script}: 関数 {name}() が見つからない — 改名したなら、この表も直すこと")


def _called_names(node: ast.AST) -> set[str]:
    names: set[str] = set()
    for sub in ast.walk(node):
        if isinstance(sub, ast.Call):
            if isinstance(sub.func, ast.Name):
                names.add(sub.func.id)
            elif isinstance(sub.func, ast.Attribute):
                names.add(sub.func.attr)
    return names


#: (スクリプト, 関数, 通っていなければならない入口)
ENTRY_READERS = [
    ("dispatcher.sh", "load_told", {"load_json_store"}),
    ("lib_review_refusal.py", "load", {"load_json_store"}),
    ("lib_daemon_state.py", "load_json_store", {"read_regular_text_or_unreadable"}),
]


@pytest.mark.parametrize("script,function,entries", ENTRY_READERS,
                         ids=[f"{s}:{f}" for s, f, _ in ENTRY_READERS])
def test_the_store_reader_goes_through_the_entry(script, function, entries):
    called = _called_names(_function(script, function))
    assert called & entries, (
        f"{script}:{function}() が {sorted(entries)} のどれも通っていない。実際: {sorted(called)}")


#: (スクリプト, 関数, 渡していなければならない形の検証)。`check=` を渡さない読み方は
#: 「外側 (object か) しか検証しない」ことになり、内側の欄を信じて `TypeError` になる
#: (Kai 3 巡目 P2 の根)。検証器の中身は tests/test_daemon_state_fail_direction.py が見る。
VALIDATED_STORES = [
    ("dispatcher.sh", "load_told", "told_ledger_problem"),
    ("dispatcher.sh", "load_notify_cache", "notify_cache_problem"),
    ("dispatcher.sh", "_load_state_entry", "rule5_state_problem"),
    ("verifier-dispatcher.sh", "load_notify_cache", "notify_cache_problem"),
    ("lib_daemon_watch.py", "_read_state", "watch_state_problem"),
]


@pytest.mark.parametrize("script,function,validator", VALIDATED_STORES,
                         ids=[f"{s}:{f}" for s, f, _ in VALIDATED_STORES])
def test_the_store_reader_passes_a_shape_validator(script, function, validator):
    fn = _function(script, function)
    calls = [n for n in ast.walk(fn) if isinstance(n, ast.Call)
             and isinstance(n.func, ast.Name) and n.func.id == "load_json_store"]
    assert calls, f"{script}:{function}() が load_json_store() を呼んでいない"
    assert any(kw.arg == "check" and isinstance(kw.value, ast.Name)
               and kw.value.id == validator
               for c in calls for kw in c.keywords), \
        f"{script}:{function}() が {validator} を check= に渡していない (外側しか検証しない読み方)"


def test_pull_and_resolve_mission_share_one_search_order():
    """`plan.sh pull` と `plan.sh resolve-mission` は、`--mission` 省略時の探索順を
    `mission_search_order()` から得ていること (t026 / Kai 3 巡目 P2 の 2 件目)。

    kai-review.sh が拒否記録を書く先と、pull が実際に task を取る先が食い違うと、記録は別
    mission の名前で書かれて dispatcher に見つけられず、#11 の再 spawn ループが戻る。
    別々に解決しない。"""
    for function in ("cmd_pull", "cmd_resolve_mission"):
        assert "mission_search_order" in _called_names(_function("plan.sh", function)), \
            f"plan.sh:{function}() が mission_search_order() を通っていない"


# ---------------------------------------------------------------------------
# 3. 検出器の回帰: **実際の呼び出し形** で見落としていないこと
# ---------------------------------------------------------------------------
#
# 「増えたら赤」の正規表現が実形で緑のまま、という事故を避けるため
# (memory: structural-guard-must-match-real-call-shape)、合成だけでなく
# **本物の dispatcher.sh の `load_told` を欠陥の形に戻したもの** を走査する。

_OLD_LOAD_TOLD = '''\
def load_told():
    text = read_regular_text_or_unreadable(TOLD_FILE)
    if is_missing(text):
        return {}
    if is_unreadable(text):
        return text
    try:
        data = json.loads(text)
    except ValueError as e:
        return Unreadable(TOLD_FILE, f'malformed JSON ({e})')
    if not isinstance(data, dict):
        return Unreadable(TOLD_FILE, 'not a JSON object')
    return data
'''


def _dispatcher_with_the_old_ledger_reader() -> str:
    """本物の dispatcher.sh の全文のうち、`load_told()` だけを外側検証の形に戻したもの。"""
    text = (SCRIPTS_DIR / "dispatcher.sh").read_text()
    new, n = re.subn(r"def load_told\(\):\n.*?\n(?=def save_told)", _OLD_LOAD_TOLD + "\n\n",
                     text, count=1, flags=re.S)
    assert n == 1, "load_told() を差し替えられなかった (このテストの前提が崩れている)"
    return new


def test_the_detector_sees_the_reverted_ledger_reader_in_the_real_dispatcher():
    """欠陥の形 (外側だけ検証する `json.loads`) を **本物の dispatcher.sh の中に** 戻すと、
    検出器がそれを拾う。dispatcher.sh の埋め込み python が走査対象に入っていることの実証。"""
    text = _dispatcher_with_the_old_ledger_reader()
    blocks = re.findall(r"<<'PYEOF'\n(.*?)\nPYEOF", text, re.DOTALL)
    hits = [h for b in blocks for h in _scan_json_parses(b, "dispatcher.sh")]
    assert ("load_told", "json.loads(text)") in hits, hits


@pytest.mark.parametrize("source,expected", [
    ("import json\ndef f(t):\n    return json.loads(t)\n", "json.loads(t)"),
    ("import json\ndef f(p):\n    return json.load(open(p))\n", "json.load(open(p))"),
    ("import json as j\ndef f(t):\n    return j.loads(t)\n", "j.loads(t)"),
    ("from json import loads as parse\ndef f(t):\n    return parse(t)\n", "parse"),
    ("import json\nparse = json.loads\n", "json.loads"),
    ("import json\ndef f(t):\n    return json.JSONDecoder().decode(t)\n", "json.JSONDecoder"),
    ("import json\ndef f(t):\n    return getattr(json, 'loads')(t)\n", "getattr(json, 'loads')"),
    ("def f(t):\n    return __import__('json').loads(t)\n", "__import__('json')"),
    ("import importlib\ndef f(t):\n    return importlib.import_module('json').loads(t)\n",
     "importlib.import_module('json')"),
], ids=["loads", "load-open", "module-alias", "from-alias", "unreferenced", "decoder",
        "getattr", "dunder-import", "import_module"])
def test_the_detector_sees_every_way_to_parse_json(source, expected):
    fragments = [f for _, f in _scan_json_parses(source)]
    assert any(expected in f for f in fragments), (expected, fragments)


@pytest.mark.parametrize("source", [
    "import json\ndef f(x):\n    return json.dumps(x)\n",
    "import json\ndef f(x):\n    try:\n        pass\n    except json.JSONDecodeError:\n        pass\n",
    "import orjson\ndef f(t):\n    return orjson.loads(t)\n",
    "def f(loads, t):\n    return loads(t)\n",
], ids=["dumps", "decode-error-type", "other-module", "local-name"])
def test_the_detector_ignores_what_is_not_a_json_parse(source):
    assert _scan_json_parses(source) == []


# ---------------------------------------------------------------------------
# 4. 入口の振る舞い
# ---------------------------------------------------------------------------

def test_missing_file_is_missing_not_empty(tmp_path):
    got = lib_daemon_state.load_json_store(tmp_path / "nope.json")
    assert is_unreadable(got) and is_missing(got)


@pytest.mark.parametrize("body", ["{ not json", "", "﻿{", "[" * 20000],
                         ids=["truncated", "empty", "bom", "recursion"])
def test_unparseable_is_unreadable_not_missing_and_never_raises(tmp_path, body):
    p = tmp_path / "s.json"
    p.write_text(body)
    got = lib_daemon_state.load_json_store(p)
    assert is_unreadable(got) and not is_missing(got)


@pytest.mark.parametrize("body", ["[]", "null", "123", '"str"'],
                         ids=["list", "null", "number", "string"])
def test_wrong_outer_type_is_unreadable(tmp_path, body):
    p = tmp_path / "s.json"
    p.write_text(body)
    assert is_unreadable(lib_daemon_state.load_json_store(p))


def test_a_failing_validator_means_unreadable_not_a_crash(tmp_path):
    p = tmp_path / "s.json"
    p.write_text("{}")

    def boom(_):
        raise RuntimeError("validator bug")

    got = lib_daemon_state.load_json_store(p, check=boom)
    assert is_unreadable(got) and "validator failed" in got.reason


def test_a_broken_warn_callback_does_not_change_the_answer(tmp_path):
    p = tmp_path / "s.json"
    p.write_text("[]")

    def bad_warn(_):
        raise OSError("stderr is closed")

    assert is_unreadable(lib_daemon_state.load_json_store(p, warn=bad_warn))


def test_a_fifo_in_the_place_of_the_store_does_not_hang(tmp_path):
    p = tmp_path / "s.json"
    os.mkfifo(p)
    got = lib_daemon_state.load_json_store(p)      # 書き手のいない FIFO。待たずに返る
    assert is_unreadable(got) and not is_missing(got)


def test_a_valid_store_comes_back_as_is(tmp_path):
    p = tmp_path / "s.json"
    body = {"k": {"fp": "a", "kind": "needs_director", "slug": "m", "task": "t001"}}
    p.write_text(json.dumps(body))
    assert lib_daemon_state.load_json_store(
        p, check=lib_daemon_state.told_ledger_problem) == body


# -- 台帳の形 (壊れたエントリが 1 つでもあれば全体が使えない) ---------------------

_GOOD = {"fp": "abc", "kind": "needs_director", "slug": "m", "task": "t001"}

BAD_LEDGERS = {
    "outer-list": [],
    "entry-list": {"k": []},
    "entry-null": {"k": None},
    "slug-list": {"k": {**_GOOD, "slug": []}},                    # Kai 3 巡目の実例
    "fingerprint-dict": {"k": {**_GOOD, "fp": {"a": 1}}},
    "fingerprint-number": {"k": {**_GOOD, "fp": 123}},
    "task-number": {"k": {**_GOOD, "task": 1}},
    "kind-bool": {"k": {**_GOOD, "kind": True}},
    "field-missing": {"k": {"fp": "abc", "kind": "x", "slug": "m"}},
    "field-empty": {"k": {**_GOOD, "slug": ""}},
    "one-bad-among-good": {"good": _GOOD, "bad": {"slug": []}},   # 良いエントリがあっても全体が不可
}


@pytest.mark.parametrize("name", sorted(BAD_LEDGERS))
def test_a_malformed_ledger_is_unreadable_as_a_whole(tmp_path, name):
    p = tmp_path / "notified-state.json"
    p.write_text(json.dumps(BAD_LEDGERS[name]))
    got = lib_daemon_state.load_json_store(
        p, check=lib_daemon_state.told_ledger_problem)
    assert isinstance(got, Unreadable) and not is_missing(got), name


def test_the_empty_ledger_is_valid():
    assert lib_daemon_state.told_ledger_problem({}) is None


def test_what_the_writer_writes_the_reader_accepts():
    """書き手が書く形 (`record_told` のエントリ) を、読み手が必ず受け付けること。

    読み手だけが厳しいと、書いたばかりの台帳を自分が「壊れている」と読み、永久に再送側へ
    倒れる (a new guard creates a new state)。"""
    entry = {"fp": "0123456789abcdef", "kind": "review-refused", "slug": "20260925-x",
             "task": "t010"}
    assert lib_daemon_state.told_entry_problem("needs_director_20260925-x_t010", entry) is None
