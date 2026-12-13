#!/usr/bin/env bash
# Invariant: a review profile never authorizes application calls. A fresh,
# complete panel can run when each exact route has capacity.
# Authority: docs/configuration.md Application model roles. Boundary: CLI
# admission of both judges before any launch, not a test of skill prose.
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

resolver = Path('bin/fm-application-roles.py').resolve()
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    env = dict(os.environ, FM_HOME=tmp, FM_CONFIG_OVERRIDE=tmp + '/config', FM_MODEL_CATALOG_DIR=tmp,
               PATH=tmp + ':' + os.environ['PATH'])
    env.pop('TC_ACCT', None)
    def tool(name, script):
        path = home / name
        path.write_text('#!/bin/sh\n' + script + '\n')
        path.chmod(0o700)

    tool('tc', 'test "$1" = status || exit 3; cat "$FM_HOME/pool"')
    tool('quota-axi', '''if [ "$1" = --version ]; then echo "quota-axi ${TEST_VERSION:-99.0.0}"; exit; fi
echo "${1:-default}" >> "$FM_HOME/calls"
case "$1" in --json) cat "$FM_HOME/fallback";; '') cat "$FM_HOME/toon";; *) exit 2;; esac''')
    def catalog(name, *ids):
        (home / (name + '.json')).write_text(json.dumps({'models':[{'id':x} for x in ids]}))

    def check(request, error=None, expected=None):
        proc = subprocess.run([str(resolver)], input=json.dumps(request), capture_output=True, text=True, env=env)
        if error:
            assert proc.returncode and not proc.stdout and error in proc.stderr, (error,proc)
            return
        assert proc.returncode == 0, proc.stderr
        receipt = json.loads(proc.stdout)
        assert receipt['roles'] == (expected or roles), receipt
        return receipt

    panel = {'first':{'agent':'claude','model':'claude-sonnet-8-1[1m]','effort':'high'},
             'second':{'agent':'agy','model':'gemini-8-neon-xhigh','effort':'xhigh'}}
    profiles = [{'harness':s['agent'],'model':s['model'],'effort':s['effort']} for s in panel.values()]
    (home / 'config').mkdir()
    rules = home / 'config/crew-dispatch.json'
    rules.write_text(json.dumps({'rules':[{'when':'Isolated independent quality review','use':profiles}]}))
    check({'roles':dict(zip(panel, profiles))}, 'dispatch profile')
    check({'requirements':panel}, 'dispatch profile')
    roles = {k:dict(v,reasoning='powerful',effortSource='application') for k,v in panel.items()}
    check({'requirements':roles}, 'dispatch profile')
    specs = {'first':dict(agent='claude',tiers=['sonnet'],context='[1m]',effort='high'),
             'second':dict(agent='agy',tiers=['neon'],effort='xhigh')}
    for spec in specs.values():
        spec.update(reasoning='powerful',effortSource='application')
    request = {'requirements': specs}
    catalog('teamclaude','claude-sonnet-8-1','claude-sonnet-8-1[1m]','claude-opus-9')
    catalog('agy','gemini-8-neon-xhigh','gemini-8-neon','gemini-9-neon-preview')
    pool = {'accounts':[{'type':'oauth','provider':'anthropic','status':'active','disabled':False,
                         'quota':{'unifiedStatus':'allowed','unified7d':0.4}}], 'blockedModels':[]}
    (home / 'pool').write_text(json.dumps(pool))
    toon = '''bin: quota-axi
generatedAt: now
quota[3]{provider,accountKey,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,default,gemini,45,1.1,through_reset,established,weekly,later
  agy,default,claude_gpt,100,1,through_reset,established,weekly,later
  claude,default,all_models,90,1,through_reset,established,weekly,later
exhaustion[0]:
attention[0]:
'''
    quota = home / 'toon'
    quota.write_text(toon)
    receipt = check(request)
    assert (home / 'calls').read_text().splitlines() == ['default']
    facts = receipt['evidence']['roles']
    assert facts['first']['capacity']['provider'] == 'teamclaude'
    assert facts['second']['capacity']['bounds'][0]['spendPriority'] == 1.1
    check(receipt, 'saved proof')
    rules.unlink()
    check(request)
    assert facts['second']['effectiveEffort'] == 'xhigh'
    env['TEST_VERSION']='0.0.1'
    check(request, 'version')
    del env['TEST_VERSION']
    def invalid(error, **change):
        check({'requirements':{'second':dict(specs['second'],**change)}},error)
    invalid('Gemini effort',effort='max')
    invalid('incomplete',effort='')
    invalid('unsupported',agent='openrouter')
    invalid('reasoning class',agent='omp',tiers=['luna'])
    invalid('dispatch profile',model=panel['second']['model'])
    invalid('distinct',tiers=['neon','neon'])
    check(dict(request,horizonSeconds=True),'positive integer')
    quota.write_text(toon.replace('gemini,45','gemini,0'))
    check(request,'exhausted')
    quota.write_text('malformed')
    check(request,'fm-quota-choose.sh failed')
    quota.unlink()
    check(request,'quota-axi failed')
    quota.write_text(toon.replace('gemini,45,1.1,through_reset','gemini,45,unknown,unknown'))
    row = {'scope':'gemini','status':'known','effectivePercentRemaining':45,
           'runway':{'status':'projected_exhaustion','projectionConfidence':'established','usableRunwaySeconds':60},
           'selection':{'spendPriority':1.1}}
    provider = {'provider':'agy','accountKey':'other','quotaSemantics':{'status':'known','effectiveAvailability':[row]}}
    def fallback():
        (home / 'fallback').write_text(json.dumps({'schemaVersion':6,'providers':[provider]}))
    fallback()
    check(request,'missing Gemini quota')
    provider['accountKey']='default'
    fallback()
    check(request,'runway')
    check(dict(request,horizonSeconds=61),'runway')
    check(dict(request,horizonSeconds=60))
    assert (home / 'calls').read_text().splitlines()[-2:] == ['default','--json']
    scope = 'model:' + panel['second']['model']
    attention = f'''attention[1]{{provider,accountKey,scope,kind,detail,remedy}}:
  agy,default,{scope},headroom_unknown,unmeasurable,check'''
    quota.write_text(toon.replace('attention[0]:', attention))
    row['runway'] = {'status':'through_reset'}
    fallback()
    check(request,'previously reported scope')
    provider['quotaSemantics']['effectiveAvailability'].append({'scope':scope,'status':'unknown'})
    fallback()
    check(request,'runway')
    provider['quotaSemantics']['effectiveAvailability'][1] = dict(row,scope=scope)
    fallback()
    assert len(check(request)['evidence']['roles']['second']['capacity']['bounds']) == 2
    quota.write_text(toon)
    pool['accounts'][0]['quota']['unified7d']=1
    (home / 'pool').write_text(json.dumps(pool))
    check(request,'TeamClaude subscription quota')
    pool['accounts'][0]['quota']['unified7d']=0.2
    (home / 'pool').write_text(json.dumps(pool))
    # Independent named windows, with a common bounding Gemini window.
    a, b = panel['second']['model'], 'gemini-8-carbon-xhigh'
    catalog('agy',b,a,'gemini-7-carbon-xhigh')
    alternatives = {'requirements':{'judge':dict(specs['second'],tiers=['neon','carbon'])}}
    def compete(p, q, winner, remaining=50, product=None):
        bounds = [('model:'+a,p,remaining),('model:'+b,q,60)]
        if product is not None:
            bounds.append(('product:'+b,product,60))
        extra = ''.join(f'  agy,default,{scope},{r},{s},through_reset,established,weekly,later\n'
                        for scope,s,r in bounds)
        quota.write_text(toon.replace('quota[3]', f'quota[{3+len(bounds)}]').replace('exhaustion',extra+'exhaustion'))
        if not winner:
            provider['quotaSemantics']['effectiveAvailability'] = [row] + [
                dict(row,scope=scope,selection={'spendPriority':s},effectivePercentRemaining=r)
                for scope,s,r in bounds]
            fallback()
            check(alternatives,'no unique eligible')
            assert (home/'calls').read_text().splitlines()[-2:] == ['default','--json']
            return
        receipt = check(alternatives,expected={'judge':dict(roles['second'],model=winner)})
        candidates = receipt['evidence']['roles']['judge']['candidates']
        assert {c['model'] for c in candidates} == {a,b}
        assert receipt['evidence']['quotaSource'] == 'quota-axi'
        if not remaining:
            assert any(c['model']==a and 'exhausted' in c['rejected'] for c in candidates)
    compete(2,1,a)
    compete(1,2,b)
    compete(2,1,b,remaining=0)
    compete(1,1,None)
    compete(2,3,None,product=4)
    compete(2,3,b,product=3)
    # A measured priority does not establish a finite completion runway.
    projected = '''exhaustion[1]{provider,accountKey,scope,usableRunwaySeconds,projectedExhaustedAt,limitingWindowId}:
  agy,default,gemini,60,later,weekly'''
    quota.write_text(toon.replace('through_reset','projected_exhaustion',1).replace('exhaustion[0]:',projected))
    row['runway'] = {'status':'projected_exhaustion','projectionConfidence':'established','usableRunwaySeconds':60}
    provider['quotaSemantics']['effectiveAvailability'] = [row]
    fallback()
    check(dict(request,horizonSeconds=61),'runway')
    check(dict(request,horizonSeconds=60))
    assert (home/'calls').read_text().splitlines()[-2:] == ['default','--json']
    quota.write_text(toon)
    catalog('agy','gemini-8-neon')
    bare = dict(specs['second'],effort='high')
    check({'requirements':{'second':bare}},expected={'second':dict(roles['second'],model='gemini-8-neon',effort='high')})
    catalog('agy','gemini-8-neon-xhigh','gemini-8.0-neon-xhigh','gemini-8-0-neon-xhigh')
    check(request,'ambiguous current')
    catalog('agy','gemini-8-neon-xhigh','gemini-9-neon-high')
    check(request,'superseded')
    catalog('agy','gemini-8-neon-xhigh')
    (home / 'config/model-index.json').write_text(json.dumps({'version':1,'roles':{},'retired':[panel['second']['model']]}))
    check(request,'fm-model-index.sh failed')
    (home / 'config/model-index.json').unlink()

    # R1/R2: the application CLI admits GLM only against its own native
    # two-window report, never against another route's quota.
    # Authority: application role GLM admission design, R1/R2 and review N2.
    # Boundary: resolver CLI receipt or nonzero refusal before a caller launches.
    glm = dict(agent='omp', tiers=['glm'], effort='high', reasoning='powerful',
               effortSource='application')
    glm_request = {'requirements': {'judge': glm}}
    glm_role = dict(agent='omp', model='zai/glm-5.10', effort='high',
                    reasoning='powerful', effortSource='application')
    catalog('omp', 'zai/glm-5.9', 'zai/glm-5.10',
            'zai/glm-99.1-turbo', 'zai/glm-99.2-air', 'zai/glm-99.3v',
            'other/glm-99.4', 'openai-codex/gpt-9-sol')
    quota.write_text(toon)

    # Values copied from the redacted native report; capacity is not evidence.
    native = {
        'accountsWithoutUsage': [], 'disabledCredentials': [], 'capacity': 'object',
        'reports': [{
            'provider': 'zai', 'metadata': {'credentialId': 1},
            'limits': [
                {'amount': {'used': 0, 'limit': 12000, 'remaining': 12000,
                            'usedFraction': 0, 'remainingFraction': 1, 'unit': 'credits'},
                 'status': 'ok', 'id': 'zai:credits:5h',
                 'scope': {'provider': 'zai', 'windowId': '5h', 'shared': True},
                 'window': {'id': '5h', 'label': '5 Hours', 'durationMs': 18000000}},
                {'amount': {'used': 6298, 'limit': 60000, 'remaining': 53701,
                            'usedFraction': 0.10496666666666667,
                            'remainingFraction': 0.8950333333333333, 'unit': 'credits'},
                 'status': 'ok', 'id': 'zai:credits:1w',
                 'scope': {'provider': 'zai', 'windowId': '1w', 'shared': True},
                 'window': {'id': '1w', 'label': 'Weekly', 'durationMs': 604800000}}
            ]
        }]
    }
    # The report is assembled before resolver launch. Its generation timestamp
    # is stamped by the fake usage command, inside the resolver's observation.
    omp = home / 'omp'
    omp.write_text(f'#!{sys.executable}\n' + '''
import json, os, sys, time
from pathlib import Path
home = Path(os.environ['FM_HOME'])
with (home / 'omp-calls').open('a') as calls:
    calls.write(json.dumps(sys.argv[1:]) + '\\n')
if sys.argv[1:] == ['usage', '--provider', 'openai-codex', '--json']:
    now = time.time_ns() // 1_000_000
    print(json.dumps({'reports': [{'provider': 'openai-codex', 'fetchedAt': now,
        'limits': [{'scope': {'shared': True}, 'amount': {'unit': 'percent', 'remaining': 52}}]}]}))
    sys.exit(0)
if sys.argv[1:] != ['usage', '--provider', 'zai', '--no-extensions', '--json']:
    sys.exit(2)
mode = (home / 'native-mode').read_text()
if mode == 'failed':
    sys.exit(7)
if mode == 'missing':
    sys.exit(8)
if mode == 'malformed':
    print('{')
    sys.exit(0)
report = json.loads((home / ('unreadable-native' if mode == 'unreadable' else 'native')).read_text())
now = time.time_ns() // 1_000_000
report['generatedAt'] = now - 3600000 if mode == 'stale' else now + 3600000 if mode == 'future' else now
if mode == 'duplicate-key':
    print(json.dumps(report)[:-1] + ',"reports":[]}')
else:
    print(json.dumps(report))
''')
    omp.chmod(0o700)

    def native_fixture(change=None, mode='healthy'):
        report = copy.deepcopy(native)
        fetched = time.time_ns() // 1_000_000
        report['reports'][0]['fetchedAt'] = fetched
        for bound in report['reports'][0]['limits']:
            bound['window']['resetsAt'] = fetched + bound['window']['durationMs']
        if change:
            change(report, fetched)
        (home / 'native').write_text(json.dumps(report))
        (home / 'native-mode').write_text(mode)

    def glm_check(case, req=None, accepted=False, diagnostic=None):
        proc = subprocess.run([str(resolver)], input=json.dumps(req or glm_request),
                              capture_output=True, text=True, env=env)
        if not accepted:
            assert proc.returncode != 0 and not proc.stdout, (case, proc.returncode, proc.stdout, proc.stderr)
            if diagnostic:
                assert diagnostic in proc.stderr.lower(), (case, proc.stderr)
            return
        assert proc.returncode == 0, (case, proc.stderr)
        receipt = json.loads(proc.stdout)
        assert receipt['roles']['judge'] == glm_role, (case, receipt)
        evidence = receipt['evidence']['roles']['judge']
        assert evidence['capacity']['provider'] == 'zai', (case, evidence)
        assert evidence['effectiveEffort'] == 'high', (case, evidence)
        return receipt

    native_fixture()
    glm_check('healthy redacted native report and numeric newest 5.10 over 5.9', accepted=True)
    calls = [json.loads(line) for line in (home / 'omp-calls').read_text().splitlines()]
    assert calls[-1] == ['usage', '--provider', 'zai', '--no-extensions', '--json'], ('usage argv', calls)
    native_fixture()
    two_roles = {'requirements': {'judge': glm, 'sonnet': specs['first']}}
    receipt = glm_check('distinct GLM and Sonnet panel', two_roles, accepted=True)
    assert receipt['roles']['sonnet'] == roles['first'], ('distinct GLM and Sonnet panel', receipt)
    assert receipt['evidence']['roles']['sonnet']['capacity']['provider'] == 'teamclaude', (
        'distinct GLM and Sonnet panel', receipt)

    # Discovery is independent of catalog order and excludes every lookalike.
    catalog('omp', 'zai/glm-5.10', 'zai/glm-5.9', 'zai/glm-99.1-turbo',
            'zai/glm-99.2-air', 'zai/glm-99.3v', 'other/glm-99.4', 'openai-codex/gpt-9-sol')
    native_fixture()
    glm_check('reversed catalog order and old model veto', accepted=True)
    for lookalike in ('zai/glm-99.1-turbo', 'zai/glm-99.2-air', 'zai/glm-99.3v',
                      'other/glm-99.4', 'zai/glm-99.5:alias'):
        catalog('omp', lookalike)
        glm_check('lookalike only ' + lookalike)
    catalog('omp', 'zai/glm-5.10')
    (home / 'config/model-index.json').write_text(json.dumps(
        {'version': 1, 'roles': {}, 'retired': ['zai/glm-5.10']}))
    glm_check('retired only model')
    (home / 'config/model-index.json').unlink()
    catalog('omp', 'zai/glm-5.9', 'zai/glm-5.10', 'openai-codex/gpt-9-sol')

    for case, changes in (
        ('wrong class fast', {'reasoning': 'fast'}),
        ('wrong effort low', {'effort': 'low'}),
        ('wrong effort max', {'effort': 'max'}),
        ('mixed glm and sol both discoverable', {'tiers': ['glm', 'sol']}),
        ('mixed sol and glm both discoverable', {'tiers': ['sol', 'glm']}),
        ('duplicate glm tiers', {'tiers': ['glm', 'glm']}),
        ('alternate agent', {'agent': 'agy'}),
    ):
        glm_check(case, {'requirements': {'judge': dict(glm, **changes)}})

    def set_path(obj, path, value):
        for key in path[:-1]:
            obj = obj[key]
        obj[path[-1]] = value

    def remove_path(obj, path):
        for key in path[:-1]:
            obj = obj[key]
        del obj[path[-1]]

    report_path = ['reports', 0]
    limit5 = report_path + ['limits', 0]
    limit7 = report_path + ['limits', 1]
    bad_fields = [
        ('wrong provider', report_path + ['provider'], 'openai-codex'),
        ('missing accounts with usage', ['accountsWithoutUsage'], [{'provider': 'zai'}]),
        ('disabled credentials', ['disabledCredentials'], [1]),
        ('no account report', ['reports'], []),
        ('ambiguous accounts', ['reports'], [native['reports'][0], native['reports'][0]]),
        ('invalid credential zero', report_path + ['metadata', 'credentialId'], 0),
        ('invalid credential boolean', report_path + ['metadata', 'credentialId'], True),
        ('future fetchedAt', report_path + ['fetchedAt'], 9999999999999),
        ('wrong 5h bound id', limit5 + ['id'], 'zai:tokens:5h'),
        ('wrong 5h scope provider', limit5 + ['scope', 'provider'], 'openai-codex'),
        ('unshared weekly scope', limit7 + ['scope', 'shared'], False),
        ('contradictory scope window', limit7 + ['scope', 'windowId'], '5h'),
        ('wrong 5h duration', limit5 + ['window', 'durationMs'], 17999999),
        ('wrong weekly duration', limit7 + ['window', 'durationMs'], 604799999),
        ('wrong unit', limit5 + ['amount', 'unit'], 'tokens'),
        ('unhealthy status', limit5 + ['status'], 'warning'),
        ('depleted 5h', limit5 + ['amount', 'remaining'], 0),
        ('depleted weekly', limit7 + ['amount', 'remaining'], 0),
        ('contradictory remaining amount', limit7 + ['amount', 'remaining'], 100),
        ('contradictory used fraction', limit7 + ['amount', 'usedFraction'], 0.9),
        ('contradictory remaining fraction', limit7 + ['amount', 'remainingFraction'], 0.5),
        ('negative used', limit5 + ['amount', 'used'], -1),
        ('nonfinite remaining', limit5 + ['amount', 'remaining'], float('nan')),
        ('boolean remaining', limit5 + ['amount', 'remaining'], True),
    ]
    for case, path, value in bad_fields:
        native_fixture(lambda report, fetched, p=path, v=value: set_path(report, p, v))
        glm_check(case)
    for case, path in (
        ('missing credential id', report_path + ['metadata', 'credentialId']),
        ('missing weekly bound', report_path + ['limits', 1]),
        ('missing 5h amount', limit5 + ['amount', 'remaining']),
        ('missing 5h reset', limit5 + ['window', 'resetsAt']),
        ('missing weekly reset', limit7 + ['window', 'resetsAt']),
    ):
        native_fixture(lambda report, fetched, p=path: remove_path(report, p))
        glm_check(case, diagnostic='reset' if 'reset' in case else None)

    def add_bound(report, fetched, bound):
        report['reports'][0]['limits'].append(copy.deepcopy(bound))

    native_fixture(lambda report, fetched: add_bound(report, fetched, report['reports'][0]['limits'][0]))
    glm_check('duplicate 5h bound')
    extra = copy.deepcopy(native['reports'][0]['limits'][0])
    extra['id'] = 'zai:features:zread:1mo'
    extra['window']['id'] = '1mo'
    extra['scope']['windowId'] = '1mo'
    native_fixture(lambda report, fetched: add_bound(report, fetched, extra))
    glm_check('extra unsupported bound')

    # Each measurement must be inside both windows, inclusive at the start.
    for index, name in ((0, '5h'), (1, 'weekly')):
        def boundary(report, fetched, offset, i=index):
            window = report['reports'][0]['limits'][i]['window']
            window['resetsAt'] = fetched + window['durationMs'] + offset
        native_fixture(lambda report, fetched: boundary(report, fetched, 0))
        glm_check(name + ' fetchedAt exactly at window start', accepted=True)
        native_fixture(lambda report, fetched: boundary(report, fetched, 1))
        glm_check(name + ' fetchedAt one millisecond before window start')
        native_fixture(lambda report, fetched: set_path(
            report, ['reports', 0, 'limits', index, 'window', 'resetsAt'], fetched))
        glm_check(name + ' expired reset')

    for mode in ('missing', 'unreadable', 'failed', 'malformed', 'duplicate-key', 'stale', 'future'):
        native_fixture(mode=mode)
        glm_check('native ' + mode)

    # A healthy quota-axi Z.ai row is not a substitute for missing native data.
    zai_row = '  zai,default,all_models,100,1,through_reset,established,weekly,later\n'
    quota.write_text(toon.replace('quota[3]', 'quota[4]').replace('exhaustion', zai_row + 'exhaustion'))
    native_fixture(mode='missing')
    glm_check('healthy zai quota-axi but absent native report')
    native_fixture()
    glm_check('healthy native report with healthy zai quota-axi', accepted=True)

    # Verified omp --thinking levels (off, minimal, low, medium, high, xhigh, max, auto),
    # preserved GLM/Luna/agy/claude limits, catalog failures, and concurrent calls.
    catalog('omp', 'openai-codex/gpt-6.1-terra', 'openai-codex/gpt-6-luna',
            'openai-codex/gpt-6.2-sol', 'zai/glm-5.10')
    catalog('agy', 'gemini-8-neon-xhigh')
    catalog('teamclaude', 'claude-sonnet-8-1')
    quota.write_text(toon)

    def run_raw(raw_stdin):
        return subprocess.run([str(resolver)], input=raw_stdin, capture_output=True, text=True, env=env)

    def check_omp(case, spec, expected_model):
        req = {'requirements': {'role': dict(spec, agent='omp', effortSource='explicit')}}
        receipt = check(req, expected={'role': {
            'agent': 'omp', 'model': expected_model, 'effort': spec['effort'],
            'effortSource': 'explicit', 'reasoning': spec['reasoning'],
        }})
        ev = receipt['evidence']['roles']['role']
        assert ev['capacity']['provider'] == 'openai-codex', (case, ev)
        assert ev['effectiveEffort'] == spec['effort'], (case, ev)
        return receipt

    check_omp('omp terra xhigh', dict(tiers=['terra'], effort='xhigh', reasoning='powerful'), 'openai-codex/gpt-6.1-terra')
    check_omp('omp luna medium', dict(tiers=['luna'], effort='medium', reasoning='fast'), 'openai-codex/gpt-6-luna')
    check_omp('omp sol minimal', dict(tiers=['sol'], effort='minimal', reasoning='powerful'), 'openai-codex/gpt-6.2-sol')
    for level in ('off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'auto'):
        check_omp('omp terra ' + level, dict(tiers=['terra'], effort=level, reasoning='powerful'), 'openai-codex/gpt-6.1-terra')

    # Pre-discovery validation refusals must make zero quota or omp subprocess calls.
    q_before = len((home / 'calls').read_text().splitlines())
    o_before = len((home / 'omp-calls').read_text().splitlines())
    for bad_effort in ('ultra', '', ' xhigh', 'xhigh ', 'XHIGH', 'high\n', True, 123, None, ['xhigh']):
        check({'requirements': {'role': dict(agent='omp', tiers=['terra'], effort=bad_effort,
               effortSource='explicit', reasoning='powerful')}}, 'incomplete or unsupported application effort')
    missing_effort = {'requirements': {'role': dict(agent='omp', tiers=['terra'],
                      effortSource='explicit', reasoning='powerful')}}
    check(missing_effort, 'expected work requirements')
    dup_stdin = ('{"requirements":{"role":{"agent":"omp","tiers":["terra"],'
                 '"effort":"xhigh","effort":"high","effortSource":"explicit","reasoning":"powerful"}}}')
    dup_proc = run_raw(dup_stdin)
    assert dup_proc.returncode and not dup_proc.stdout and 'duplicate field' in dup_proc.stderr, dup_proc
    for bad_glm in ('xhigh', 'medium', 'minimal', 'low', 'off', 'auto', 'max'):
        check({'requirements': {'judge': dict(agent='omp', tiers=['glm'], effort=bad_glm,
               effortSource='application', reasoning='powerful')}}, 'OMP GLM requires a separate powerful role at high effort')
    check({'requirements': {'subject': dict(agent='omp', tiers=['luna'], effort='medium',
           effortSource='explicit', reasoning='powerful')}}, 'incompatible Backpass reasoning class')
    for bad_other in ('off', 'minimal', 'auto'):
        check({'requirements': {'g': dict(agent='agy', tiers=['neon'], effort=bad_other,
               effortSource='application', reasoning='powerful')}}, 'incomplete or unsupported application effort')
        check({'requirements': {'c': dict(agent='claude', tiers=['sonnet'], effort=bad_other,
               effortSource='application', reasoning='powerful')}}, 'incomplete or unsupported application effort')
    assert len((home / 'calls').read_text().splitlines()) == q_before
    assert len((home / 'omp-calls').read_text().splitlines()) == o_before

    # Catalog failure states: missing, unreadable (non-root), malformed.
    omp_cat = home / 'omp.json'
    omp_req = {'requirements': {'role': dict(agent='omp', tiers=['terra'], effort='xhigh',
                effortSource='explicit', reasoning='powerful')}}
    omp_cat.unlink()
    check(omp_req, 'fm-model-index.sh failed')
    omp_cat.write_text('{')
    check(omp_req, 'fm-model-index.sh failed')
    catalog('omp', 'openai-codex/gpt-6.1-terra', 'openai-codex/gpt-6-luna', 'openai-codex/gpt-6.2-sol')
    if os.geteuid() != 0:
        omp_cat.chmod(0o000)
        try:
            check(omp_req, 'fm-model-index.sh failed')
        finally:
            omp_cat.chmod(0o644)

    # Concurrent application-role invocations stay isolated and return matching selections.
    req_a = json.dumps({'requirements': {'reviewer': dict(agent='omp', tiers=['terra'], effort='xhigh',
                                                        effortSource='explicit', reasoning='powerful')}})
    req_b = json.dumps({'requirements': {'subject': dict(agent='omp', tiers=['luna'], effort='medium',
                                                       effortSource='explicit', reasoning='fast')}})
    proc_a = subprocess.Popen([str(resolver)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    proc_b = subprocess.Popen([str(resolver)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    out_a, err_a = proc_a.communicate(req_a)
    out_b, err_b = proc_b.communicate(req_b)
    assert proc_a.returncode == 0 and not err_a, (proc_a.returncode, err_a)
    assert proc_b.returncode == 0 and not err_b, (proc_b.returncode, err_b)
    rec_a, rec_b = json.loads(out_a), json.loads(out_b)
    assert rec_a['roles']['reviewer']['model'] == 'openai-codex/gpt-6.1-terra' and rec_a['roles']['reviewer']['effort'] == 'xhigh', rec_a
    assert rec_b['roles']['subject']['model'] == 'openai-codex/gpt-6-luna' and rec_b['roles']['subject']['effort'] == 'medium', rec_b
    print('ok - direct review profiles, application intake, native GLM quota, catalog and refusal boundaries')
PY
