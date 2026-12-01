"""Check the packaged evidence and the generator's rejection of bad input."""
import copy
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
from generate import render

class ConfigTests(unittest.TestCase):
    def setUp(self):
        self.config = json.loads((ROOT / 'config/target.json').read_text())

    def test_evidence_counts(self):
        rows = self.config['hooks']
        self.assertEqual(len(rows), 250)
        self.assertEqual(sum(bool(x['class'] and x['selector']) for x in rows), 61)
        self.assertEqual(len(self.config['unresolved_ids']), 275)
        self.assertEqual(len({x['site'] for x in rows}), 250)
        self.assertEqual((ROOT / 'Sources/TargetConfig.h').read_text(), render(self.config))

    def test_reject_misalignment_and_embedded_nul(self):
        index = next(i for i, x in enumerate(self.config['hooks']) if x['class'] and x['selector'])
        for field, value in [('slot', 1), ('replacement', 1), ('class', 'bad\0name'), ('fingerprint', '00')]:
            config = copy.deepcopy(self.config)
            config['hooks'][index][field] = value
            with self.assertRaises(ValueError): render(config)

if __name__ == '__main__':
    unittest.main()
