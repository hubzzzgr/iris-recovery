import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from generate import macho, bytes_at, render

raw = Path(sys.argv[1]).read_bytes()
uuid, segments, symbols = macho(raw)
hooks = []
for selector, replacement, slot in [('value', 'IRFixtureReplacement', 'IRFixtureOriginal'),
                                    ('classValue', 'IRFixtureClassReplacement', 'IRFixtureClassOriginal')]:
    rva = symbols['_' + replacement]
    hooks.append({'site': 'fixture-' + selector, 'class': 'IRFixtureChild', 'selector': selector,
                  'replacement': rva, 'slot': symbols['_' + slot], 'fingerprint': bytes_at(raw, segments, rva)})
config = {'uuid': uuid, 'sha256': 'fixture-only', 'unresolved_ids': [],
          'state': {'status': symbols['_IRFixtureStatus'], 'expiration': symbols['_IRFixtureExpiration'],
                    'forced_status': 1, 'forced_expiration': 0x7fffffffffffffff},
          'checks': [{'rva': hooks[0]['replacement'], 'bytes': hooks[0]['fingerprint']}], 'hooks': hooks}
output = Path(sys.argv[2])
output.mkdir(parents=True, exist_ok=True)
(output / 'TargetConfig.h').write_text(render(config))
config['checks'][0]['bytes'] = '00' * 16
(output / 'reject').mkdir(exist_ok=True)
(output / 'reject/TargetConfig.h').write_text(render(config))
