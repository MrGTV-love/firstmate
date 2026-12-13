#!/usr/bin/env bash
# Invariant: a review profile never authorizes application calls. A fresh,
# complete panel can run when each exact route has capacity.
# Authority: docs/configuration.md Application model roles. Boundary: CLI
# admission of both judges before any launch, not a test of skill prose.
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
from concurrent.futures import ThreadPoolExecutor
import copy
import itertools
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
    with ThreadPoolExecutor(max_workers=8) as _p0:
        for _fut in (
            _p0.submit(invalid,'Gemini effort',effort='max'),
            _p0.submit(invalid,'incomplete',effort=''),
            _p0.submit(invalid,'unsupported',agent='openrouter'),
            _p0.submit(invalid,'reasoning class',agent='omp',tiers=['luna']),
            _p0.submit(invalid,'dispatch profile',model=panel['second']['model']),
            _p0.submit(invalid,'distinct',tiers=['neon','neon']),
            _p0.submit(check,dict(request,horizonSeconds=True),'positive integer'),
        ):
            _fut.result()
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

    def native_fixture(change=None, mode='healthy', target_home=home):
        report = copy.deepcopy(native)
        fetched = time.time_ns() // 1_000_000
        report['reports'][0]['fetchedAt'] = fetched
        for bound in report['reports'][0]['limits']:
            bound['window']['resetsAt'] = fetched + bound['window']['durationMs']
        if change:
            change(report, fetched)
        (target_home / 'native').write_text(json.dumps(report))
        (target_home / 'native-mode').write_text(mode)

    def glm_check(case, req=None, accepted=False, diagnostic=None, target_env=env):
        proc = subprocess.run([str(resolver)], input=json.dumps(req or glm_request),
                              capture_output=True, text=True, env=target_env)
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

    def add_bound(report, fetched, bound):
        report['reports'][0]['limits'].append(copy.deepcopy(bound))

    extra = copy.deepcopy(native['reports'][0]['limits'][0])
    extra['id'] = 'zai:features:zread:1mo'
    extra['window']['id'] = '1mo'
    extra['scope']['windowId'] = '1mo'

    def run_glm_iso(idx, case, change=None, mode='healthy', req=None, accepted=False, diagnostic=None):
        sub = home / f'gw-{idx}'
        sub.mkdir()
        (sub / 'pool').symlink_to(home / 'pool')
        (sub / 'toon').symlink_to(home / 'toon')
        native_fixture(change=change, mode=mode, target_home=sub)
        return glm_check(case, req=req, accepted=accepted, diagnostic=diagnostic,
                         target_env=dict(env, FM_HOME=str(sub)))

    glm_jobs = [
        *[dict(case=case, req={'requirements': {'judge': dict(glm, **changes)}})
          for case, changes in (
              ('wrong class fast', {'reasoning': 'fast'}),
              ('wrong effort low', {'effort': 'low'}),
              ('wrong effort max', {'effort': 'max'}),
              ('mixed glm and sol both discoverable', {'tiers': ['glm', 'sol']}),
              ('mixed sol and glm both discoverable', {'tiers': ['sol', 'glm']}),
              ('duplicate glm tiers', {'tiers': ['glm', 'glm']}),
              ('alternate agent', {'agent': 'agy'}),
          )],
        *[dict(case=case, change=lambda r, f, p=path, v=value: set_path(r, p, v)) for case, path, value in bad_fields],
        *[dict(case=case, change=lambda r, f, p=path: remove_path(r, p), diagnostic='reset' if 'reset' in case else None)
          for case, path in (
              ('missing credential id', report_path + ['metadata', 'credentialId']),
              ('missing weekly bound', report_path + ['limits', 1]),
              ('missing 5h amount', limit5 + ['amount', 'remaining']),
              ('missing 5h reset', limit5 + ['window', 'resetsAt']),
              ('missing weekly reset', limit7 + ['window', 'resetsAt']),
          )],
        dict(case='duplicate 5h bound', change=lambda r, f: add_bound(r, f, r['reports'][0]['limits'][0])),
        dict(case='extra unsupported bound', change=lambda r, f: add_bound(r, f, extra)),
    ]
    for idx_w, name in ((0, '5h'), (1, 'weekly')):
        glm_jobs.extend([
            dict(case=name + ' fetchedAt exactly at window start', accepted=True,
                 change=lambda r, f, i=idx_w: set_path(r, ['reports', 0, 'limits', i, 'window', 'resetsAt'],
                                                       f + r['reports'][0]['limits'][i]['window']['durationMs'])),
            dict(case=name + ' fetchedAt one millisecond before window start',
                 change=lambda r, f, i=idx_w: set_path(r, ['reports', 0, 'limits', i, 'window', 'resetsAt'],
                                                       f + r['reports'][0]['limits'][i]['window']['durationMs'] + 1)),
            dict(case=name + ' expired reset',
                 change=lambda r, f, i=idx_w: set_path(r, ['reports', 0, 'limits', i, 'window', 'resetsAt'], f)),
        ])
    for mode in ('missing', 'unreadable', 'failed', 'malformed', 'duplicate-key', 'stale', 'future'):
        glm_jobs.append(dict(case='native ' + mode, mode=mode))
    with ThreadPoolExecutor(max_workers=8) as pool:
        for fut in [pool.submit(run_glm_iso, idx, **job) for idx, job in enumerate(glm_jobs)]:
            fut.result()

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

    with ThreadPoolExecutor(max_workers=8) as pool:
        futs = [
            pool.submit(check_omp, 'omp terra xhigh', dict(tiers=['terra'], effort='xhigh', reasoning='powerful'), 'openai-codex/gpt-6.1-terra'),
            pool.submit(check_omp, 'omp luna medium', dict(tiers=['luna'], effort='medium', reasoning='fast'), 'openai-codex/gpt-6-luna'),
            pool.submit(check_omp, 'omp sol minimal', dict(tiers=['sol'], effort='minimal', reasoning='powerful'), 'openai-codex/gpt-6.2-sol'),
            *[pool.submit(check_omp, 'omp terra ' + level, dict(tiers=['terra'], effort=level, reasoning='powerful'), 'openai-codex/gpt-6.1-terra')
              for level in ('off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'auto')],
        ]
        for fut in futs:
            fut.result()

    # Pre-discovery validation refusals must make zero quota or omp subprocess calls.
    q_before = len((home / 'calls').read_text().splitlines())
    o_before = len((home / 'omp-calls').read_text().splitlines())
    missing_effort = {'requirements': {'role': dict(agent='omp', tiers=['terra'],
                      effortSource='explicit', reasoning='powerful')}}
    dup_stdin = ('{"requirements":{"role":{"agent":"omp","tiers":["terra"],'
                 '"effort":"xhigh","effort":"high","effortSource":"explicit","reasoning":"powerful"}}}')
    with ThreadPoolExecutor(max_workers=8) as pool:
        futs = [
            *[pool.submit(check, {'requirements': {'role': dict(agent='omp', tiers=['terra'], effort=bad_effort,
                          effortSource='explicit', reasoning='powerful')}}, 'incomplete or unsupported application effort')
              for bad_effort in ('ultra', '', ' xhigh', 'xhigh ', 'XHIGH', 'high\n', True, 123, None, ['xhigh'])],
            pool.submit(check, missing_effort, 'expected work requirements'),
            pool.submit(run_raw, dup_stdin),
            *[pool.submit(check, {'requirements': {'judge': dict(agent='omp', tiers=['glm'], effort=bad_glm,
                          effortSource='application', reasoning='powerful')}}, 'OMP GLM requires a separate powerful role at high effort')
              for bad_glm in ('xhigh', 'medium', 'minimal', 'low', 'off', 'auto', 'max')],
            pool.submit(check, {'requirements': {'subject': dict(agent='omp', tiers=['luna'], effort='medium',
                        effortSource='explicit', reasoning='powerful')}}, 'incompatible Backpass reasoning class'),
            *[pool.submit(check, {'requirements': {'g': dict(agent='agy', tiers=['neon'], effort=bad_other,
                          effortSource='application', reasoning='powerful')}}, 'incomplete or unsupported application effort')
              for bad_other in ('off', 'minimal', 'auto')],
            *[pool.submit(check, {'requirements': {'c': dict(agent='claude', tiers=['sonnet'], effort=bad_other,
                          effortSource='application', reasoning='powerful')}}, 'incomplete or unsupported application effort')
              for bad_other in ('off', 'minimal', 'auto')],
        ]
        for idx, fut in enumerate(futs):
            res = fut.result()
            if idx == 11:
                assert res.returncode and not res.stdout and 'duplicate field' in res.stderr, res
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

    # Pre-freeze multi-role evaluation plan preflight (--preflight-eval <eval-plan.json>).
    catalog('omp', 'openai-codex/gpt-6.1-terra', 'openai-codex/gpt-9-sol', 'zai/glm-5.10')
    catalog('teamclaude', 'claude-sonnet-8-1', 'claude-sonnet-8-1[1m]', 'claude-opus-9')
    catalog('agy', 'gemini-8-neon-xhigh')
    native_fixture()
    quota.write_text(toon)

    plan_seq = itertools.count()

    def preflight(plan_or_path, error=None, extra_args=(), use_shebang=False):
        exe = [str(resolver)] if use_shebang else [sys.executable, str(resolver)]
        if isinstance(plan_or_path, (str, Path)):
            cmd = [*exe, '--preflight-eval', str(plan_or_path), *extra_args]
            proc = subprocess.run(cmd, capture_output=True, text=True, env=env)
        else:
            pfile = home / f'eval-plan-{next(plan_seq)}.json'
            pfile.write_text(json.dumps(plan_or_path))
            cmd = [*exe, '--preflight-eval', str(pfile), *extra_args]
            proc = subprocess.run(cmd, capture_output=True, text=True, env=env)
        if error:
            assert proc.returncode != 0 and not proc.stdout and error in proc.stderr, (error, proc.returncode, proc.stdout, proc.stderr)
            return None
        assert proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr)
        return json.loads(proc.stdout)

    dod_roles = {
        'reviewer': {'agent': 'omp', 'tiers': ['terra'], 'effort': 'xhigh', 'effortSource': 'explicit',
                     'reasoning': 'powerful', 'estimated_calls': 100, 'estimated_seconds_per_call': 60},
        'sonnet': {'agent': 'claude', 'tiers': ['sonnet'], 'context': '[1m]', 'effort': 'high',
                   'effortSource': 'application', 'reasoning': 'powerful', 'estimated_calls': 400,
                   'estimated_seconds_per_call': 15},
        'glm': {'agent': 'omp', 'tiers': ['glm'], 'effort': 'high', 'effortSource': 'application',
                'reasoning': 'powerful', 'estimated_calls': 400, 'estimated_seconds_per_call': 15},
    }
    dod_plan = {
        'eval_id': 'dod-contract-review-quality',
        'reviewer': {'harness': 'omp', 'model': 'openai-codex/gpt-6.1-terra', 'effort': 'xhigh'},
        'judges': [
            {'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]'},
            {'harness': 'omp', 'model': 'zai/glm-5.10'},
        ],
        'judge_efforts': {'sonnet': 'high', 'glm': 'high'},
        'model_roles': dod_roles,
    }

    # (d) Complete 3-role dod-contract-review-quality panel + independent roles_sha256 test vector.
    pre_rec = preflight(dod_plan, use_shebang=True)
    assert pre_rec['schema'] == 'fm-eval-role-preflight.v1', pre_rec
    assert pre_rec['eval_id'] == 'dod-contract-review-quality', pre_rec
    assert pre_rec['horizonSeconds'] == 18000, pre_rec
    assert pre_rec['roles_sha256'] == '165a472b48e04c806b594dba563cea8182d7799b20d38c837712e6838fdf7f11', pre_rec
    assert pre_rec['roles']['reviewer']['model'] == 'openai-codex/gpt-6.1-terra', pre_rec
    assert pre_rec['roles']['sonnet']['model'] == 'claude-sonnet-8-1[1m]', pre_rec
    assert pre_rec['roles']['glm']['model'] == 'zai/glm-5.10', pre_rec
    assert set(pre_rec['evidence']['roles']) == {'reviewer', 'sonnet', 'glm'}, pre_rec
    dict_plan = dict(dod_plan, reviewer='openai-codex/gpt-6.1-terra',
                     judges={'sonnet': {'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]', 'role': 'sonnet'},
                             'glm': {'harness': 'omp', 'model': 'zai/glm-5.10', 'role': 'glm'}})
    swap_roles = {
        'j1': {'agent': 'omp', 'tiers': ['terra'], 'effort': 'xhigh', 'effortSource': 'explicit',
               'reasoning': 'powerful', 'estimated_calls': 5, 'estimated_seconds_per_call': 10},
        'j2': {'agent': 'omp', 'tiers': ['sol'], 'effort': 'high', 'effortSource': 'explicit',
               'reasoning': 'powerful', 'estimated_calls': 5, 'estimated_seconds_per_call': 10},
    }
    req_roles = {
        'a': {'agent': 'claude', 'tiers': ['sonnet'], 'context': '[1m]', 'effort': 'low',
              'effortSource': 'application', 'reasoning': 'powerful', 'estimated_calls': 2, 'estimated_seconds_per_call': 5},
        'b': {'agent': 'claude', 'tiers': ['sonnet'], 'context': '[1m]', 'effort': 'high',
              'effortSource': 'application', 'reasoning': 'powerful', 'estimated_calls': 2, 'estimated_seconds_per_call': 5},
        'c': {'agent': 'claude', 'tiers': ['opus'], 'context': '[1m]', 'effort': 'high',
              'effortSource': 'application', 'reasoning': 'powerful', 'estimated_calls': 2, 'estimated_seconds_per_call': 5},
    }
    req_judges = [
        {'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]'},
        {'harness': 'claude', 'effort': 'high'},
    ]
    with ThreadPoolExecutor(max_workers=8) as pool:
        f_replay = pool.submit(check, pre_rec, 'dispatch profile or saved proof')
        f_larger = pool.submit(preflight, {'eval_id': 'horizon-opt', 'horizon_seconds': 25000, 'model_roles': {'sonnet': dod_roles['sonnet']}})
        f_dict = pool.submit(preflight, dict_plan)
        f_j_stale = pool.submit(preflight, {'eval_id': 'judge-stale', 'judges': [{'harness': 'claude', 'model': 'claude-sonnet-5-5[1m]'}],
                                            'model_roles': {'sonnet': dod_roles['sonnet']}}, 'resolved model mismatch')
        f_r_stale = pool.submit(preflight, {'eval_id': 'rev-stale', 'reviewer': 'openai-codex/gpt-6.0-terra',
                                            'model_roles': {'reviewer': dod_roles['reviewer']}}, 'resolved model mismatch')
        f_swap_ok = pool.submit(preflight, {'eval_id': 'swap-ok', 'judges': [
            {'role': 'j1', 'harness': 'omp', 'model': 'openai-codex/gpt-6.1-terra'},
            {'role': 'j2', 'harness': 'omp', 'model': 'openai-codex/gpt-9-sol'},
        ], 'model_roles': swap_roles})
        f_req_uniq = pool.submit(preflight, {'eval_id': 'req-uniq', 'judges': req_judges,
                                             'judge_efforts': {'a': 'low', 'b': 'high'}, 'model_roles': req_roles})
        f_replay.result()
        assert f_larger.result()['horizonSeconds'] == 25000
        assert f_dict.result()['roles_sha256'] == pre_rec['roles_sha256']
        f_j_stale.result()
        f_r_stale.result()
        assert f_swap_ok.result()['roles']['j1']['model'] == 'openai-codex/gpt-6.1-terra'
        assert f_req_uniq.result()['horizonSeconds'] == 30

    # (a) agy Gemini judge with 25% remaining and unknown runway over estimated call horizon -> refused up front.
    agy_plan = {
        'eval_id': 'agy-panel',
        'model_roles': {
            'gemini': {'agent': 'agy', 'tiers': ['neon'], 'effort': 'xhigh', 'effortSource': 'application',
                       'reasoning': 'powerful', 'estimated_calls': 50, 'estimated_seconds_per_call': 30},
        },
    }
    quota.write_text(toon.replace('gemini,45,1.1,through_reset', 'gemini,25,unknown,unknown'))
    row = {'scope': 'gemini', 'status': 'known', 'effectivePercentRemaining': 25,
           'runway': {'status': 'unknown'}, 'selection': {'spendPriority': 1.1}}
    provider['quotaSemantics']['effectiveAvailability'] = [row]
    fallback()
    preflight(agy_plan, 'runway not established')

    # Finite agy projected_exhaustion runway (1800s) passes 1800s combined horizon but refuses 7200s or larger horizon_seconds.
    row['runway'] = {'status': 'projected_exhaustion', 'projectionConfidence': 'established', 'usableRunwaySeconds': 1800}
    fallback()
    finite_roles = {
        'sonnet': dict(dod_roles['sonnet'], estimated_calls=40, estimated_seconds_per_call=15),
        'gemini': {'agent': 'agy', 'tiers': ['neon'], 'effort': 'xhigh', 'effortSource': 'application',
                   'reasoning': 'powerful', 'estimated_calls': 40, 'estimated_seconds_per_call': 30},
    }
    with ThreadPoolExecutor(max_workers=3) as pool:
        f_fin_ok = pool.submit(preflight, {'eval_id': 'finite-ok', 'model_roles': finite_roles})
        f_fin_sum = pool.submit(preflight, {'eval_id': 'finite-bad-sum', 'model_roles': dict(
            finite_roles, sonnet=dict(finite_roles['sonnet'], estimated_calls=400))}, 'runway not established')
        f_fin_top = pool.submit(preflight, {'eval_id': 'finite-bad-top', 'horizon_seconds': 1801, 'model_roles': finite_roles}, 'runway not established')
        assert f_fin_ok.result()['horizonSeconds'] == 1800
        f_fin_sum.result()
        f_fin_top.result()
    quota.write_text(toon)

    # (b) omp glm judge with missing credit report -> refused up front.
    glm_only_plan = {'eval_id': 'glm-only', 'judges': [{'harness': 'omp', 'model': 'zai/glm-5.10'}],
                     'model_roles': {'glm': dod_roles['glm']}}
    native_fixture(mode='missing')
    preflight(glm_only_plan, 'omp failed')
    native_fixture(lambda report, fetched: report.__setitem__('reports', []))
    preflight(glm_only_plan, 'OMP Z.ai')
    native_fixture()

    # Priority-shifted explicit agy bindings vs matching control.
    catalog('agy', 'gemini-8-neon-xhigh', 'gemini-8-carbon-xhigh')
    agy_two_roles = {
        'j1': {'agent': 'agy', 'tiers': ['neon', 'carbon'], 'effort': 'xhigh', 'effortSource': 'application',
               'reasoning': 'powerful', 'estimated_calls': 5, 'estimated_seconds_per_call': 10},
        'j2': {'agent': 'agy', 'tiers': ['carbon'], 'effort': 'xhigh', 'effortSource': 'application',
               'reasoning': 'powerful', 'estimated_calls': 5, 'estimated_seconds_per_call': 10},
    }
    agy_judges = [
        {'harness': 'agy', 'model': 'gemini-8-neon-xhigh'},
        {'harness': 'agy', 'model': 'gemini-8-carbon-xhigh'},
    ]
    def agy_bounds(p_neon, p_carbon):
        extra = (f'  agy,default,model:gemini-8-neon-xhigh,50,{p_neon},through_reset,established,weekly,later\n'
                 f'  agy,default,model:gemini-8-carbon-xhigh,60,{p_carbon},through_reset,established,weekly,later\n')
        quota.write_text(toon.replace('quota[3]', 'quota[5]').replace('exhaustion', extra + 'exhaustion'))
    agy_bounds(3, 1)
    assert preflight({'eval_id': 'agy-bind-ok', 'judges': agy_judges, 'model_roles': agy_two_roles})['roles']['j1']['model'] == 'gemini-8-neon-xhigh'
    agy_bounds(1, 3)
    preflight({'eval_id': 'agy-bind-mismatch', 'judges': agy_judges, 'model_roles': agy_two_roles}, 'resolved model mismatch')
    quota.write_text(toon)
    catalog('agy', 'gemini-8-neon-xhigh')

    # Pre-discovery refusals (partial omission, legacy contradictions, ambiguity, custody, bad JSON/estimates) make zero quota/omp calls.
    q_before = len((home / 'calls').read_text().splitlines())
    o_before = len((home / 'omp-calls').read_text().splitlines())

    valid_path = home / 'valid-plan.json'
    valid_path.write_text(json.dumps(dod_plan))
    link_path = home / 'link-plan.json'
    link_path.symlink_to(valid_path)
    dir_path = home / 'dir-plan'
    dir_path.mkdir()
    fifo_path = home / 'fifo-plan'
    os.mkfifo(fifo_path)
    unreadable = home / 'unreadable-plan.json'
    if os.geteuid() != 0:
        unreadable.write_text(json.dumps(dod_plan))
        unreadable.chmod(0o000)

    cycle_roles = {k: dict(req_roles['b']) for k in ('j0', 'j1')}
    ten_roles = {f'j{i}': dict(req_roles['b']) for i in range(10)}
    ten_ambig = [{'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]'} for _ in range(10)]
    ten_hall = ten_ambig[:9] + [{'harness': 'omp', 'model': 'zai/glm-5.10'}]
    pre_cases = [
        # (c) Partial omission, swapped bindings, and legacy contradictions.
        (dict(dod_plan, model_roles={'sonnet': dod_roles['sonnet'], 'glm': dod_roles['glm']}), 'must cover every declared reviewer and judge'),
        (dict(dod_plan, model_roles={'reviewer': dod_roles['reviewer'], 'sonnet': dod_roles['sonnet']}), 'must cover every declared reviewer and judge'),
        (dict(dict_plan, model_roles={'reviewer': dod_roles['reviewer'], 'sonnet': dod_roles['sonnet']}), 'must cover every declared reviewer and judge'),
        (dict(dict_plan, judges={'sonnet': {'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]', 'role': 'glm'},
                                 'glm': {'harness': 'omp', 'model': 'zai/glm-5.10', 'role': 'glm'}}), 'must cover every declared reviewer and judge'),
        ({'eval_id': 'swap-bad', 'judges': [
            {'role': 'j1', 'harness': 'omp', 'model': 'openai-codex/gpt-9-sol'},
            {'role': 'j2', 'harness': 'omp', 'model': 'openai-codex/gpt-6.1-terra'},
        ], 'model_roles': swap_roles}, 'must cover every declared reviewer and judge'),
        *[({**dod_plan, **bad_legacy}, 'must cover every declared reviewer and judge') for bad_legacy in (
            {'reviewer': None}, {'judges': None}, {'judge_efforts': None}, {'judges': []}, {'judges': {}},
            {'reviewer': ' openai-codex/gpt-6.1-terra '},
            {'reviewer': 'openai-codex/gpt-6.1-terra', 'model_roles': dict(dod_roles, reviewer=dod_roles['sonnet'])},
            {'reviewer': {'harness': 'claude', 'model': 'openai-codex/gpt-6.1-terra', 'effort': 'xhigh'}},
            {'reviewer': {'harness': 'omp', 'model': 'openai-codex/gpt-6.1-terra', 'effort': 'high'}},
            {'judges': [{'harness': 'claude', 'model': 'claude-sonnet-8-1'}, {'harness': 'omp', 'model': 'zai/glm-5.10'}]},
            {'judge_efforts': {'sonnet': 'low', 'glm': 'high'}},
            {'judge_efforts': {'sonnet': 'high', 'glm': 'high'}, 'judges': [{'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]'}]},
        )],
        # Ambiguity via non-required alternating path, alternating 2-cycle, 10-role ambiguous & Hall-deficient panels.
        ({'eval_id': 'alt-path', 'judges': req_judges, 'judge_efforts': {'a': 'low'}, 'model_roles': req_roles}, 'ambiguous legacy judge mapping'),
        ({'eval_id': 'alt-cycle', 'judges': [
            {'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]'},
            {'harness': 'claude', 'model': 'claude-sonnet-8-1[1m]'},
        ], 'judge_efforts': {'j0': 'high', 'j1': 'high'}, 'model_roles': cycle_roles}, 'ambiguous legacy judge mapping'),
        ({'eval_id': 'ten-ambig', 'judges': ten_ambig, 'model_roles': ten_roles}, 'ambiguous legacy judge mapping'),
        ({'eval_id': 'ten-hall', 'judges': ten_hall, 'model_roles': ten_roles}, 'must cover every declared reviewer and judge'),
        # (e) Symlink, missing, directory, FIFO, unreadable, bad estimates, horizon_seconds, eval_id, model_roles.
        (link_path, 'regular non-symlink file'),
        (home / 'missing-plan.json', 'cannot be read'),
        (dir_path, 'regular non-symlink file'),
        (fifo_path, 'regular non-symlink file'),
        *[({'eval_id': 'bad-est', 'model_roles': {'s': dict(dod_roles['sonnet'], estimated_calls=bad_est)}}, 'positive integer')
          for bad_est in (0, -1, True, 1.5, '10', None)],
        *[({'eval_id': 'bad-sec', 'model_roles': {'s': dict(dod_roles['sonnet'], estimated_seconds_per_call=bad_est)}}, 'positive integer')
          for bad_est in (0, -1, True, 1.5, '10', None)],
        *[({'eval_id': 'bad-hz', 'horizon_seconds': bad_hz, 'model_roles': {'s': dod_roles['sonnet']}}, 'horizon_seconds must be a positive integer')
          for bad_hz in (None, 0, -5, True, '100')],
        ({'eval_id': '', 'model_roles': {'s': dod_roles['sonnet']}}, 'eval_id'),
        ({'eval_id': 'empty-roles', 'model_roles': {}}, 'nonempty model_roles'),
    ]
    if os.geteuid() != 0:
        pre_cases.append((unreadable, 'cannot be opened'))
    for idx, (bad_bytes, err_msg) in enumerate((
        (b'\xff\xfe', 'valid UTF-8'),
        (b'{', 'valid strict JSON'),
        (b'[]', 'JSON object'),
        (b'{"eval_id":"e","eval_id":"f","model_roles":{}}', 'duplicate field'),
        (b'{"eval_id":"e","horizon_seconds":NaN,"model_roles":{}}', 'non-standard JSON constant'),
    )):
        rf = home / f'raw-plan-{idx}.json'
        rf.write_bytes(bad_bytes)
        pre_cases.append((rf, err_msg))

    try:
        with ThreadPoolExecutor(max_workers=8) as pool:
            futs = [pool.submit(preflight, arg, err) for arg, err in pre_cases]
            f_bad_cli = pool.submit(subprocess.run, [str(resolver), '--preflight-eval'], capture_output=True, text=True, env=env)
            for fut in futs:
                fut.result()
            bad_cli = f_bad_cli.result()
            assert bad_cli.returncode and not bad_cli.stdout and '--preflight-eval' in bad_cli.stderr, bad_cli
    finally:
        if os.geteuid() != 0 and unreadable.exists():
            unreadable.chmod(0o644)

    assert len((home / 'calls').read_text().splitlines()) == q_before
    assert len((home / 'omp-calls').read_text().splitlines()) == o_before
    print('ok - direct review profiles, application intake, native GLM quota, eval preflight, catalog and refusal boundaries')
PY
