"""Workspace-only probe of the proposed state; never connects to a server."""
import json
import runpy
import sys
import time
from pathlib import Path

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / 'analysis'))
run = runpy.run_path(str(root / 'analysis/probe-auth.py'))['run']
clock = int(time.time())
records = []
for entry in (0x80c0, 0xba00, 0x38c1c4):
    kwargs = {'stop_before': [0x38c200, 0x38cbd0]} if entry == 0x38c1c4 else {}
    result = run(entry, b'', 2_000_000, status_fixture=1, time_fixture=clock,
                 expiration_fixture=0x7fffffffffffffff, **kwargs)
    if entry == 0x38c1c4:
        assert result['pc'] == '0x38cbd0', result
    else:
        assert result['stop'] == 'returned' and result['registers']['x0'] == '0x1', result
    records.append(result)
output = root / 'companion/build/state-probe.json'
output.parent.mkdir(exist_ok=True)
output.write_text(json.dumps(records, indent=2) + '\n')
print(json.dumps({'synthetic_cases_passed': 3, 'clock': clock, 'device_verified': False}))
