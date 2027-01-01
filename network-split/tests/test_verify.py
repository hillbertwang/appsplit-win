"""Unit tests for verify.py outbound correlation and status validation."""
import io
import json
import pathlib
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

NETWORK_SPLIT_ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(NETWORK_SPLIT_ROOT))
import verify  # noqa: E402


class TestVerify(unittest.TestCase):
    def _seed_root(self, tmp_root: pathlib.Path) -> pathlib.Path:
        (tmp_root / 'state').mkdir(parents=True, exist_ok=True)
        log_path = tmp_root / 'state/engine.log'
        log_path.write_text('', encoding='utf-8')
        (tmp_root / 'split.json').write_text(
            json.dumps({
                'log': {'output': str(log_path)},
                'experimental': {'clash_api': {'secret': 'unit-test-secret'}},
            }),
            encoding='utf-8',
        )
        return log_path

    def test_fails_when_wifi_probes_actually_went_wired(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self._seed_root(root)
            all_wired_conns = [
                {'metadata': {'host': p['url'].split('/')[2], 'processPath': 'C:\\Windows\\System32\\curl.exe'}, 'chains': ['wired']}
                for p in verify.PROBES
            ]

            def fake_run(args, **kwargs):
                status = '204' if 'generate_204' in args[-1] else '200'
                return subprocess.CompletedProcess(args, 0, status, '')

            with patch.object(
                verify.urllib.request,
                'urlopen',
                side_effect=lambda *a, **kw: io.BytesIO(json.dumps({'connections': all_wired_conns}).encode()),
            ), patch.object(verify.subprocess, 'run', side_effect=fake_run):
                res = verify.verify(root)

            self.assertFalse(res['passed'])
            self.assertFalse(res['checks']['outboundEvidencePassed'])
            self.assertEqual(res['probes']['wired_baidu']['outboundStatus'], 'pass')
            self.assertEqual(res['probes']['wifi_chatgpt']['outboundStatus'], 'mismatch')

    def test_fails_on_503_and_unverified_outbounds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            self._seed_root(root)

            def fake_run(args, **kwargs):
                status = '200' if 'baidu.com' in args[-1] else '503'
                return subprocess.CompletedProcess(args, 0, status, '')

            with patch.object(
                verify.urllib.request,
                'urlopen',
                side_effect=lambda *a, **kw: io.BytesIO(json.dumps({'connections': []}).encode()),
            ), patch.object(verify.subprocess, 'run', side_effect=fake_run):
                res = verify.verify(root)

            self.assertFalse(res['passed'])
            self.assertFalse(res['checks']['serviceStatusPassed'])
            self.assertFalse(res['checks']['outboundEvidencePassed'])
            self.assertEqual(res['checks']['processGroupsStatus'], 'unverified_no_samples')
            self.assertEqual(res['probes']['wifi_muse']['outboundStatus'], 'unverified')

    def test_passes_with_engine_log_outbound_correlation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            log_path = self._seed_root(root)
            write_lock = threading.Lock()

            def fake_run(args, **kwargs):
                url = args[-1]
                host = url.split('/')[2]
                outbound = 'wired' if 'baidu.com' in host else 'wifi'
                with write_lock:
                    with log_path.open('a', encoding='utf-8') as fh:
                        fh.write(f'+0800 2026-12-26 10:45:00 INFO [1 0ms] outbound/direct[{outbound}]: outbound connection to {host}:443\n')
                status = '204' if 'generate_204' in url else '200'
                return subprocess.CompletedProcess(args, 0, status, '')

            conns = [
                {'metadata': {'host': 'muse.ai', 'processPath': 'C:\\Program Files\\WindowsApps\\Facebook.Muse_7.19\\Muse.Root.exe'}, 'chains': ['wifi']},
            ]
            with patch.object(
                verify.urllib.request,
                'urlopen',
                side_effect=lambda *a, **kw: io.BytesIO(json.dumps({'connections': conns}).encode()),
            ), patch.object(verify.subprocess, 'run', side_effect=fake_run):
                res = verify.verify(root)

            self.assertTrue(res['passed'], msg=res['failures'])
            self.assertTrue(res['checks']['reachabilityPassed'])
            self.assertTrue(res['checks']['serviceStatusPassed'])
            self.assertTrue(res['checks']['outboundEvidencePassed'])
            self.assertEqual(res['checks']['processGroupsStatus'], 'partial_observed_pass')
            self.assertEqual(res['checks']['processGroupsObserved'], ['muse'])


if __name__ == '__main__':
    unittest.main()
