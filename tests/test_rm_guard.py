"""再帰 + 強制の rm の判定 (scripts/lib_rm_guard.py) と hooks/pre-tool-use.sh の結線。設計: knowledge/rm-guard.md

D = 許可した dir (テストの tmp 内)・S = `.superpowers/sdd` の名前の並び。本物のホームも本物のパスも使わない。
ケースは task t001 の表そのまま。
"""
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
from fixture_tree import copy_plan_tree  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / 'scripts'))
import lib_rm_guard as rg  # noqa: E402

ALLOW = [
    'rm -rf {D}/plan1d',
    'rm -rf {R}/.superpowers/sdd/2026-x',
    'rm -fr {D}/a {D}/b',
    'rm -r -f -- {D}/x',
    'rm --recursive --force {D}/x',
    'rm -rf "{D}/with space"',
    'rm -rf {D}/link',
    'rm -rf {D}/x/',
]
DENY = [
    'rm -rf {D}/link/x',
    'rm -rf {D}',
    'rm -rf {D}/..',
    'rm -rf {D}/../work',
    'rm -rf ~/disposable/x',
    'rm -rf {D}/*',
    'cd {D} && rm -rf x',
    'rm -rf disposable/x',
    'rm -fr {W}/work',
    'rm -Rf /',
    'rm -r -f {W}/work',
    '/bin/rm -rf {D}/x',
    'sudo rm -rf {D}/x',
    'find /tmp | xargs rm -rf',
    'rm -rf {D}/x; rm -rf /home',
    'rm -rf {D}/$X',
    'rm -rf {R}/.superpowers/sdd',
    'rm -rf {R}/.superpowers',
    '"rm" -rf {W}/work',
    '\\rm -rf {W}/work',
    'echo x && rm -rf {W}/work',
    'bash -c "rm -rf {W}/work"',
    "sh -c 'rm -rf /home'",
    'env rm -rf {W}/work',
    'find . -exec rm -rf {{}} +',
    # 取りこぼしやすい形 (迷ったら止める)
    'r""m -rf {W}/work',
    'rm -r "{W}/a;b" -f',
    'rm -rf {D}/x > /dev/null',
    'rm -rf {D}/x\nrm -rf /home',
    'command rm -rf {W}/work',
    'rm -rf',
    # t002 review P1-1: 長オプションの一意な省略形 (GNU rm は getopt_long)
    'rm --rec --for {W}/work',
    'rm --recur --forc {W}/work',
    'rm --r --f {W}/work',
    'rm --recursive --f {W}/work',
    'rm --rec -f {W}/work',
    # P1-2: ブレース展開で組み立てた rm
    '{rm,-rf,{W}/work}',
    '{rm,-r,-f,{W}/work}',
    # P1-3: ANSI-C 引用 ($'\xHH' / $'\NNN') で書いた rm
    "$'\\x72m' -rf {W}/work",
    "$'\\162m' -rf {W}/work",
    "$'\\x72\\x6d' -rf {W}/work",
    # P1-4: 末尾 / 付きのリンクは rm がリンク先に降りて中身を消す
    'rm -rf {D}/link/',
    'rm -rf {D}/link//',
    'rm -rf {D}/sub/up/',
    # P3: rm の直後が ) や ` の形
    '$(which rm) -rf {W}/work',
    '`which rm` -rf {W}/work',
    '$(which rm ) -rf {W}/work',
    '$(which rm;) -rf {W}/work',
    # 本物のブレース展開 (文字置換では見えない形)
    'r{m,} -rf {W}/work',
    '{r,}m -rf {W}/work',
    'rm -{r,f} {W}/work',
    '{rm,} -rf {W}/work',
    'rm {-rf,-v} {W}/work',
    '{{r,},}m -rf {W}/work',
    # 展開の外に別のコマンドが続く形 (展開が後ろを複製して見失わない)
    '{rm,-rf,{W}/work}; true',
    'true; {rm,-rf,{W}/work}',
    '{rm,-rf,{W}/work}&&true',
    '{rm,-rf,{W}/work}\ntrue',
    # t004 P1-B: 安い正規化で見つける形 (連番ブレース・$IFS・glob・行継続)
    '{r..r}m -rf {W}/work',
    '{r..r}m -{r..r}{f..f} {W}/work',
    'rm${IFS}-rf${IFS}{W}/work',
    'rm$IFS-rf$IFS{W}/work',
    'rm${IFS:0:1}-rf${IFS:0:1}{W}/work',
    '/usr/bin/r[m] -rf {W}/work',
    '/usr/bin/r? -rf {W}/work',
    'r? -rf {W}/work',
    'r* -rf {W}/work',
    'r\\\nm -rf {W}/work',
    'rm -r\\\nf {W}/work',
    # セキュリティレビュー: bash の [^x] は否定・POSIX クラス・文字の範囲
    '/usr/bin/r[^x] -rf {W}/work',
    '/usr/bin/r[[:alpha:]] -rf {W}/work',
    '{q..s}m -rf {W}/work',
    'rm -{a..z} {W}/work',
    'rm -{a..z}{a..z} {W}/work',
    'rm -{a..z..2}{a..z..3} {W}/work',
    '{q..s..1}m -rf {W}/work',
]
PASS = [
    'rm file.txt',
    'rm -r {W}/x',
    'rm -f /tmp/x',
    'git status',
    'echo farm -rf',
    'rm -r a && git push -f',
    'rm --verbose --dir {W}/x',            # --v / --d は再帰でも強制でもない
    'rm --version',
    # t004 P1-A: rm が見えない日常のコマンドは、{…,…} がいくつあっても何もしない
    'printf "%s\\n" ' + ''.join(['{a,b}'] * 12),
    'printf "%s\\n" ' + ' '.join(['{a,b}'] * 40),
    "python3 - <<'EOF'\n" + ''.join('d%d = {"a": 0, "b": 0}\n' % i for i in range(12)) + 'EOF',
    "python3 - <<'EOF'\n" + ''.join('d%d = {"a": 0, "b": 0}\n' % i for i in range(150)) + 'EOF',
    "gh api repos/o/r/issues --input - <<'EOF'\n" + '{"title": "x", "body": "' + 'y' * 6000 + '", "labels": ["a", "b"]}\nEOF',
    "git commit -F - <<'EOF'\nfix\n\n" + 'const o = {a: 1, b: 2};\n' * 200 + 'EOF',
    'cp * dest/',
    'ls ? -rf',
    'echo [1] {a,b} ${IFS}',
]


@pytest.fixture
def world(tmp_path):
    root = tmp_path / 'root'
    D = root / 'disposable'
    R = root / 'repo'
    W = root / 'work'
    for d in (D / 'plan1d', D / 'a', D / 'b', D / 'x', D / 'with space', R / '.superpowers' / 'sdd' / '2026-x', W / 'work'):
        d.mkdir(parents=True)
    (D / 'link').symlink_to(W / 'work')
    (D / 'link2').symlink_to(W / 'work')
    (D / 'sub').mkdir()
    (D / 'sub' / 'up').symlink_to(D)         # D の親ではなく D 自体 (D/sub/up/ を消すと D の中身が消える)
    return {'D': str(D), 'R': str(R), 'W': str(W), 'root': root}


def _write_cfg(root, dirs, seqs):
    """crewvia.yaml だけを置いた偽の repo root (local は無い)。"""
    (root / 'config').mkdir(parents=True, exist_ok=True)
    body = 'rm_guard:\n  allowed_dirs: %s\n  allowed_name_sequences: %s\n' % (json.dumps(dirs), json.dumps(seqs))
    (root / 'config' / 'crewvia.yaml').write_text(body)
    return root


def _judge(cmd, repo_root):
    v = rg.judge_command(cmd, repo_root)
    return None if v is None else ('ALLOW' if v.reason is None else 'DENY')


def _fill(case, w):
    return case.replace('{D}', w['D']).replace('{R}', w['R']).replace('{W}', w['W']).replace('{{}}', '{}')


@pytest.fixture
def cfg_root(world):
    return _write_cfg(world['root'] / 'cfg', [world['D']], ['.superpowers/sdd'])


@pytest.mark.parametrize('case', ALLOW)
def test_allow(case, world, cfg_root):
    assert _judge(_fill(case, world), cfg_root) == 'ALLOW'


@pytest.mark.parametrize('case', DENY)
def test_deny(case, world, cfg_root):
    assert _judge(_fill(case, world), cfg_root) == 'DENY'


@pytest.mark.parametrize('case', PASS)
def test_pass_guard_does_nothing(case, world, cfg_root):
    assert _judge(_fill(case, world), cfg_root) is None


@pytest.mark.parametrize('case', ALLOW)
def test_empty_config_denies_every_allow_case(case, world):
    empty = _write_cfg(world['root'] / 'empty', [], [])
    assert _judge(_fill(case, world), empty) == 'DENY'


@pytest.mark.parametrize('dirs,seqs', [('"x"', '1'), ('{}', '{}'), ('["relative"]', '["", "..", "a/../b"]'), ('["/"]', '[]')])
def test_malformed_places_allow_nothing(dirs, seqs, world):
    root = world['root'] / 'bad'
    (root / 'config').mkdir(parents=True)
    (root / 'config' / 'crewvia.yaml').write_text('rm_guard:\n  allowed_dirs: %s\n  allowed_name_sequences: %s\n' % (dirs, seqs))
    assert _judge('rm -rf %s/plan1d' % world['D'], root) == 'DENY'
    assert _judge('rm -rf /etc/x', root) == 'DENY'


def test_unreadable_config_denies(world):
    root = world['root'] / 'broken'
    (root / 'config').mkdir(parents=True)
    (root / 'config' / 'crewvia.yaml').write_text('rm_guard: [unclosed\n')
    assert _judge('rm -rf %s/plan1d' % world['D'], root) == 'DENY'


def test_missing_config_denies(world):
    root = world['root'] / 'nothing'
    root.mkdir()
    assert _judge('rm -rf %s/plan1d' % world['D'], root) == 'DENY'


def test_non_recursive_rm_is_not_judged_even_when_config_is_broken(world):
    root = world['root'] / 'broken2'
    (root / 'config').mkdir(parents=True)
    (root / 'config' / 'crewvia.yaml').write_text('rm_guard: [unclosed\n')
    assert _judge('rm file.txt', root) is None


def test_shipped_default_is_empty():
    places = rg.load_places(REPO)
    assert places == ([], [])


# ---- hook 経由 (pre-tool-use.sh に JSON を流す) ----

def _run_hook(payload, repo, agent='Hana', extra_env=None):
    env = {k: v for k, v in os.environ.items() if not k.startswith('CREWVIA_') and k not in ('TASK_ID', 'TARGET_DIR')}
    env.update({'AGENT_NAME': agent, 'CREWVIA_REPO': str(repo), 'CREWVIA_TASKVIA': 'disabled', 'CREWVIA_MUX_TEST_ISOLATION': '1'})
    env.update(extra_env or {})
    p = subprocess.run(['bash', str(repo / 'hooks' / 'pre-tool-use.sh')], input=json.dumps(payload),
                       capture_output=True, text=True, env=env, timeout=60)
    return p


def _decision(p):
    for line in p.stdout.splitlines():
        line = line.strip()
        if line.startswith('{'):
            try:
                return json.loads(line)['hookSpecificOutput']
            except (ValueError, KeyError):
                pass
    return None


@pytest.fixture
def hook_repo(world):
    """hooks と scripts の lib だけを写した使い捨ての repo。config は rm_guard の許可つき。director の registry も置く。"""
    root = world['root'] / 'hookrepo'
    shutil.copytree(REPO / 'hooks', root / 'hooks')
    copy_plan_tree(root)
    (root / 'config').mkdir()
    for f in (REPO / 'config').glob('*.yaml'):
        shutil.copy(f, root / 'config' / f.name)
    _write_cfg(root, [world['D']], ['.superpowers/sdd'])
    (root / 'registry').mkdir()
    (root / 'registry' / 'workers.yaml').write_text('workers:\n  - name: Sora\n    role: director\n')
    return root


@pytest.mark.parametrize('agent', ['Hana', 'Sora'])   # Sora は registry 上の director
def test_hook_denies_outside_place_for_every_role(agent, world, hook_repo):
    p = _run_hook({'tool_name': 'Bash', 'tool_input': {'command': 'rm -rf %s/work' % world['W']}}, hook_repo, agent)
    d = _decision(p)
    assert d and d['permissionDecision'] == 'deny' and '[rm-guard]' in d['permissionDecisionReason'], (p.stdout, p.stderr)


def test_hook_passes_the_real_reason_not_the_fail_closed_fallback(world, hook_repo):
    """t002 review P2: lib の JSON が hook の前方一致 (空白なし) に合わず、毎回 fallback の理由に置き換わっていた。"""
    p = _run_hook({'tool_name': 'Bash', 'tool_input': {'command': 'rm -rf %s/work' % world['W']}}, hook_repo, 'Hana')
    d = _decision(p)
    assert d and d['permissionDecision'] == 'deny'
    assert '消してよい場所' in d['permissionDecisionReason'], d
    assert 'fail-closed' not in d['permissionDecisionReason'], d


def test_deny_json_has_no_spaces_after_separators():
    out = rg.deny_json('x')
    assert out.startswith('{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny",')


def test_hook_allows_inside_place_for_director(world, hook_repo):
    p = _run_hook({'tool_name': 'Bash', 'tool_input': {'command': 'rm -rf %s/plan1d' % world['D']}}, hook_repo, 'Sora')
    assert p.returncode == 0
    d = _decision(p)
    assert d is None or d['permissionDecision'] != 'deny', (p.stdout, p.stderr)


def test_hook_director_non_rm_command_still_passes(world, hook_repo):
    p = _run_hook({'tool_name': 'Bash', 'tool_input': {'command': 'git status'}}, hook_repo, 'Sora')
    assert p.returncode == 0 and _decision(p) is None


def test_hook_fails_closed_when_lib_is_broken(world, hook_repo):
    (hook_repo / 'scripts' / 'lib_rm_guard.py').write_text('raise SystemExit(7)\n')
    p = _run_hook({'tool_name': 'Bash', 'tool_input': {'command': 'git status'}}, hook_repo, 'Sora')
    d = _decision(p)
    assert d and d['permissionDecision'] == 'deny' and 'fail-closed' in d['permissionDecisionReason']


def test_hook_fails_closed_when_lib_prints_garbage(world, hook_repo):
    (hook_repo / 'scripts' / 'lib_rm_guard.py').write_text('print("allow")\n')
    p = _run_hook({'tool_name': 'Bash', 'tool_input': {'command': 'git status'}}, hook_repo, 'Sora')
    d = _decision(p)
    assert d and d['permissionDecision'] == 'deny'


def test_settings_no_longer_has_blanket_deny():
    s = json.loads((REPO / '.claude' / 'settings.json').read_text())
    deny = s['permissions']['deny']
    assert not any(x.startswith('Bash(rm') for x in deny)
    assert 'Bash(git push --force:*)' in deny


def test_brace_heavy_input_is_bounded_in_time(world, cfg_root):
    """security review: ブレースだらけの入力でも処理量が上限で切れる (hook の timeout まで走らない)。"""
    import time
    nasty = [
        ' '.join(['{a,b}' * 12] * 50),                      # 展開 4096 通り × 50 単語
        '{' * 5000 + ',' * 5000,                            # 閉じない {
        '{a,' * 2000 + '}' * 2000,                          # 深い入れ子
        'x' * 100000 + '{a,b}',
    ]
    for cmd in nasty:
        t = time.monotonic()
        rg.judge_command(cmd, cfg_root)
        assert time.monotonic() - t < 5, cmd[:40]


@pytest.mark.parametrize('case', [
    '{rm,"-r -f",{W}/work}',
    "{rm,'-r -f',{W}/work}",
    '{rm,"-rf",{W}/work} ; true',
])
def test_brace_groups_with_quoted_spaces_are_found(case, world, cfg_root):
    assert _judge(_fill(case, world), cfg_root) == 'DENY'


@pytest.mark.parametrize('case', [
    '{rm,"-r -f",{W}/work}',
    "{rm,'-r -f',{W}/work}",
    '{{rm,x},"-r -f",{W}/work}',          # 入れ子
    '{rm,"-r -f"',                        # 閉じていない
    '{rm,$(echo -rf),{W}/work}',
])
def test_long_padded_brace_groups_still_deny(case, world, cfg_root):
    """security review: 4096 字を超える区間でも、引用つきの {} を素通しにしない。"""
    pad = ' ' * 5000
    assert _judge(_fill(case, world) + pad, cfg_root) == 'DENY'
    assert _judge('echo ' + 'x' * 5000 + ' ; ' + _fill(case, world), cfg_root) == 'DENY'
    assert _judge('true;' + pad + ';' + _fill(case, world), cfg_root) == 'DENY'


def test_json_braces_in_an_ordinary_command_are_not_a_target(world, cfg_root):
    assert _judge('echo \'{"a":1,"b":[1,2]}\' > /tmp/x', cfg_root) is None


_COMMA_SPLIT_WORDS = ['{r,x}m', 'r{m,x}', '{r,s}{m,n}', '{r,q}{m,}', '/bin/{r,x}m']
_COMMA_SPLIT_SHAPES = ['{w} -rf {W}/work', 'echo a; {w} -rf {W}/work', '$({w} -rf {W}/work)',
                       '{w}${{IFS}}-rf${{IFS}}{W}/work']


@pytest.mark.parametrize('shape', _COMMA_SPLIT_SHAPES)
@pytest.mark.parametrize('word', _COMMA_SPLIT_WORDS)
def test_comma_brace_splitting_the_command_word_is_denied(word, shape, world, cfg_root):
    """t006 P1: カンマのブレースで rm の語を割る形 (1 つめの選択肢が rm になる)。"""
    cmd = shape.replace('{w}', word).replace('{{IFS}}', '{IFS}')
    assert _judge(_fill(cmd, world), cfg_root) == 'DENY', cmd


@pytest.mark.parametrize('case', ['rm -r{x,f} {W}/work', 'rm {-r,-f} {W}/work'])
def test_comma_brace_in_the_flags_is_denied(case, world, cfg_root):
    assert _judge(_fill(case, world), cfg_root) == 'DENY'


@pytest.mark.parametrize('case', ['{x,r}m -rf {W}/work', 'r{x,m} -rf {W}/work'])
def test_comma_brace_whose_first_alternative_is_not_rm_is_pinned_as_not_a_target(case, world, cfg_root):
    """1 つめが rm にならない形は本物の展開をしないので対象にしない (現状を固定。実害なし)。"""
    assert _judge(_fill(case, world), cfg_root) is None


@pytest.mark.parametrize('case', [
    '{r,x}m -r{e..g} {W}/work',
    'r{m,x} -{q..s}f {W}/work',
    '{r,s}{m,n} -r{e..g} {W}/work',
    'echo a; {r,q}{m,} -{q..s}f {W}/work',
])
def test_comma_brace_command_word_with_sequence_flags_is_denied(case, world, cfg_root):
    """t008 P1: 1 つめの選択肢の形にも連番のブレースを当てる。"""
    assert _judge(_fill(case, world), cfg_root) == 'DENY', case


@pytest.mark.parametrize('case', ['echo {1..20} {a..z}', 'for i in {1..5}; do echo $i; done'])
def test_daily_sequence_braces_still_pass(case, world, cfg_root):
    assert _judge(_fill(case, world), cfg_root) is None, case


def test_python_dict_heredoc_and_printf_braces_pass(world, cfg_root):
    d = ', '.join('"k%d": {"a": %d, "b": [1, 2]}' % (i, i) for i in range(12))
    assert _judge("python3 - <<'EOF'\nx = {%s}\nprint(x)\nEOF" % d, cfg_root) is None
    assert _judge("printf '%s\\n' " + '{a,b}{c,d}' * 6, cfg_root) is None


def test_plain_single_command_inside_place_still_allows(world, cfg_root):
    assert _judge(_fill('rm -rf {D}/plan1d', world), cfg_root) == 'ALLOW'
