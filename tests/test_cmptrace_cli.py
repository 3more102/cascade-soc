from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'tools/cmptrace.py'
KNOWN = '00000000 b00022f3 05 00000012 0 00000000 00000000 0\n'


def replace(field, value):
    words = KNOWN.split()
    words[field] = value
    return ' '.join(words) + '\n'


class CommitTraceTests(unittest.TestCase):
    def run_trace(self, rtl, ref):
        with tempfile.TemporaryDirectory() as folder:
            r, g = Path(folder) / 'rtl.log', Path(folder) / 'ref.log'
            r.write_text(rtl, encoding='ascii')
            g.write_text(ref, encoding='ascii')
            return subprocess.run([sys.executable, str(SCRIPT), str(r), str(g)],
                                  capture_output=True, text=True, check=False)

    def test_concrete_values_and_reference_counter_wildcard(self):
        for ref in (KNOWN, replace(3, 'xxxxxxxx')):
            with self.subTest(ref=ref):
                p = self.run_trace(KNOWN, ref)
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)

    def test_unknown_rtl_data_and_other_reference_wildcards_fail(self):
        unknown = replace(3, 'xxxxxxxx')
        partial = replace(3, '000000x2')
        for rtl, ref, field in ((unknown, KNOWN, 'rd_wdata'),
                                (unknown, unknown, 'rd_wdata'),
                                (KNOWN, replace(5, 'xxxxxxxx'), 'mem_addr'),
                                (partial, partial, 'rd_wdata')):
            with self.subTest(rtl=rtl, ref=ref):
                p = self.run_trace(rtl, ref)
                self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
                self.assertIn(f"field '{field}'", p.stdout)
