"""Unit tests for prepare.py."""
import hashlib
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import urllib.error

NETWORK_SPLIT_ROOT = pathlib.Path(__file__).resolve().parent.parent
PREPARE_SCRIPT = NETWORK_SPLIT_ROOT / 'prepare.py'
SING_BOX_EXE = NETWORK_SPLIT_ROOT / 'vendor/sing-box-1.14.4-windows-amd64/sing-box.exe'

sys.path.insert(0, str(NETWORK_SPLIT_ROOT))
import prepare  # noqa: E402

# Minimal synthetic stand-ins for the pinned upstream GPL-3.0 snapshots. The unit
# tests never touch the network: they seed these files under the cache directory
# and make prepare.py's expected sha256 for the run point at the synthetic content.
SYNTHETIC_SNAPSHOTS = {
    'meta.json': {
        'version': 2,
        'rules': [{'domain_suffix': ['example-social.example']}],
    },
    'google.json': {
        'version': 2,
        'rules': [{'domain_suffix': ['google.example'], 'domain': ['gstatic.example']}],
    },
    'github.json': {
        'version': 2,
        'rules': [{'domain_suffix': ['github.example', 'npmjs.example']}],
    },
}


def _synthetic_bytes(name: str) -> bytes:
    return (json.dumps(SYNTHETIC_SNAPSHOTS[name], indent=2) + '\n').encode('utf-8')


def _seed_workspace(tmp_root: pathlib.Path) -> None:
    (tmp_root / 'state').mkdir(parents=True, exist_ok=True)
    cache_dir = tmp_root / prepare.GEOSITE_CACHE_DIR
    cache_dir.mkdir(parents=True, exist_ok=True)
    for name in SYNTHETIC_SNAPSHOTS:
        (cache_dir / name).write_bytes(_synthetic_bytes(name))


class TestPrepare(unittest.TestCase):
    def _run_prepare(self, tmp_root: pathlib.Path, *extra_args: str) -> subprocess.CompletedProcess:
        # Run prepare.py in a child process (like real usage) but with the pinned
        # checksums replaced in-memory by the synthetic snapshots' checksums, so the
        # suite never needs network access. prepare.py itself has no test hooks.
        wrapper = (
            'import hashlib, pathlib, sys\n'
            'sys.path.insert(0, sys.argv[1])\n'
            'import prepare\n'
            'cache = pathlib.Path(sys.argv[2]) / prepare.GEOSITE_CACHE_DIR\n'
            'prepare.GEOSITE_SNAPSHOTS = tuple(\n'
            '    (name, label, hashlib.sha256((cache / name).read_bytes()).hexdigest())\n'
            '    for name, label, _ in prepare.GEOSITE_SNAPSHOTS\n'
            ')\n'
            'raise SystemExit(prepare.main(sys.argv[3:]))\n'
        )
        return subprocess.run(
            [sys.executable, '-c', wrapper, str(NETWORK_SPLIT_ROOT), str(tmp_root),
             '--root', str(tmp_root), *extra_args],
            capture_output=True,
            text=True,
            check=True,
        )

    def _run_sing_box_check_if_available(self, config_path: pathlib.Path) -> None:
        if not SING_BOX_EXE.exists():
            return
        res = subprocess.run(
            [str(SING_BOX_EXE), 'check', '-c', str(config_path)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)
        self.assertEqual(res.stderr.strip(), '', msg=f'Unexpected warnings: {res.stderr}')

    def test_preserves_live_settings_dns_secret_and_passes_sing_box_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_dir:
            tmp_root = pathlib.Path(tmp_dir)
            _seed_workspace(tmp_root)

            existing_app_file = tmp_root / 'existing_baseline_app.exe'
            existing_app_file.write_bytes(b'stub')
            stale_missing_app = str(tmp_root / 'deleted_stale_app.exe')

            baseline = {
                'capturedAt': '2026-11-10T23:20:39+08:00',
                'interfaces': [
                    {
                        'index': 20,
                        'alias': '以太网',
                        'ipv4': '192.168.50.10',
                        'gateway': '192.168.50.1',
                    },
                    {
                        'index': 21,
                        'alias': 'WLAN',
                        'ipv4': '10.0.10.20',
                        'gateway': '10.0.10.1',
                    },
                ],
                'apps': [stale_missing_app, str(existing_app_file)],
            }
            (tmp_root / 'state/baseline.json').write_text(
                json.dumps(baseline, ensure_ascii=False, indent=2), encoding='utf-8'
            )

            live_settings = {
                'wiredIndex': 31,
                'wiredAlias': '以太网',
                'wiredGuid': '{11111111-2222-3333-4444-555555555555}',
                'wiredIPv4': '192.168.50.220',
                'wifiIndex': 32,
                'wifiAlias': 'WLAN',
                'wifiGuid': '{AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE}',
                'wifiIPv4': '10.0.20.144',
                'appPaths': [
                    'C:\\Apps\\Keep.exe',
                    '',
                    '   ',
                    'C:\\Apps\\Keep.exe',
                ],
                'engineSha256': 'existing-hash-placeholder',
                'maxTrialMinutes': 15,
            }
            (tmp_root / 'settings.json').write_text(
                json.dumps(live_settings, ensure_ascii=False, indent=2), encoding='utf-8'
            )

            preserved_secret = 'test-preserved-secret-token-value'
            preserved_dns_server = '192.168.50.53'
            existing_split = {
                'dns': {
                    'servers': [
                        {'type': 'udp', 'tag': 'wired-dns', 'server': preserved_dns_server},
                    ],
                    'independent_cache': True,
                },
                'experimental': {
                    'clash_api': {
                        'external_controller': '127.0.0.1:37191',
                        'secret': preserved_secret,
                    }
                },
            }
            (tmp_root / 'split.json').write_text(
                json.dumps(existing_split, ensure_ascii=False, indent=2), encoding='utf-8'
            )

            self._run_prepare(tmp_root)

            split_cfg = json.loads((tmp_root / 'split.json').read_text(encoding='utf-8'))
            preflight_cfg = json.loads((tmp_root / 'preflight.json').read_text(encoding='utf-8'))
            out_settings = json.loads((tmp_root / 'settings.json').read_text(encoding='utf-8'))

            # 1. Deprecated independent_cache removed from both configs
            self.assertNotIn('independent_cache', split_cfg['dns'])
            self.assertNotIn('independent_cache', preflight_cfg['dns'])

            # 2. Live settings and GUIDs preserved (not overwritten by stale baseline)
            self.assertEqual(out_settings['wiredIndex'], 31)
            self.assertEqual(out_settings['wifiIndex'], 32)
            self.assertEqual(out_settings['wiredAlias'], '以太网')
            self.assertEqual(out_settings['wifiAlias'], 'WLAN')
            self.assertEqual(out_settings['wiredGuid'], '{11111111-2222-3333-4444-555555555555}')
            self.assertEqual(out_settings['wifiGuid'], '{AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE}')
            self.assertEqual(out_settings['wiredIPv4'], '192.168.50.220')
            self.assertEqual(out_settings['wifiIPv4'], '10.0.20.144')
            self.assertEqual(out_settings['maxTrialMinutes'], 15)

            # 3. appPaths filtered, deduplicated, stale missing baseline path not re-injected
            self.assertEqual(out_settings['appPaths'], ['C:\\Apps\\Keep.exe', str(existing_app_file)])
            self.assertNotIn(stale_missing_app, out_settings['appPaths'])

            # 4. wired-dns.server and live IPs preserved in split.json & preflight.json
            for cfg in (split_cfg, preflight_cfg):
                wired_dns = next(s for s in cfg['dns']['servers'] if s['tag'] == 'wired-dns')
                wifi_dns = next(s for s in cfg['dns']['servers'] if s['tag'] == 'wifi-dns')
                wired_out = next(o for o in cfg['outbounds'] if o['tag'] == 'wired')
                wifi_out = next(o for o in cfg['outbounds'] if o['tag'] == 'wifi')
                self.assertEqual(wired_dns['server'], preserved_dns_server)
                self.assertEqual(wired_dns['inet4_bind_address'], '192.168.50.220')
                self.assertEqual(wifi_dns['inet4_bind_address'], '10.0.20.144')
                self.assertEqual(wired_out['inet4_bind_address'], '192.168.50.220')
                self.assertEqual(wifi_out['inet4_bind_address'], '10.0.20.144')

            # 5. clash_api.secret preserved by default
            self.assertEqual(split_cfg['experimental']['clash_api']['secret'], preserved_secret)

            # 6. Local wired-only inbound (127.0.0.1:37182) & IPv4-only TUN/FakeIP present in split.json
            tun_inbound = next(ib for ib in split_cfg['inbounds'] if ib.get('tag') == 'split-tun')
            self.assertEqual(tun_inbound['address'], ['172.30.250.1/30'])
            mapped_dns = next(s for s in split_cfg['dns']['servers'] if s['tag'] == 'mapped-dns')
            self.assertEqual(mapped_dns['inet4_range'], '198.18.0.0/15')
            self.assertNotIn('inet6_range', mapped_dns)
            self.assertIn(
                {'query_type': ['AAAA'], 'action': 'predefined', 'rcode': 'NOERROR'},
                split_cfg['dns']['rules'],
            )
            self.assertIn(
                {'query_type': ['A'], 'action': 'route', 'server': 'mapped-dns'},
                split_cfg['dns']['rules'],
            )

            wired_only_inbounds = [
                ib for ib in split_cfg['inbounds'] if ib.get('tag') == 'wired-only'
            ]
            self.assertEqual(
                wired_only_inbounds,
                [{
                    'type': 'mixed',
                    'tag': 'wired-only',
                    'listen': '127.0.0.1',
                    'listen_port': 37182,
                }],
            )
            wifi_only_inbounds = [
                ib for ib in split_cfg['inbounds'] if ib.get('tag') == 'wifi-only'
            ]
            self.assertEqual(
                wifi_only_inbounds,
                [{
                    'type': 'mixed',
                    'tag': 'wifi-only',
                    'listen': '127.0.0.1',
                    'listen_port': 37183,
                }],
            )

            # 7. All 19 base routing rules present (without optional rules.local.json):
            # wired-only=2, wifi-only=3, svchost=4, CLI package managers=5, package registries=6,
            # GitHub release/archive assets=7
            rules = split_cfg['route']['rules']
            self.assertEqual(len(rules), 19)
            self.assertEqual(
                rules[2],
                {'inbound': ['wired-only'], 'action': 'route', 'outbound': 'wired'},
            )
            self.assertEqual(
                rules[3],
                {'inbound': ['wifi-only'], 'action': 'route', 'outbound': 'wifi'},
            )
            self.assertEqual(
                rules[4],
                {
                    'process_path_regex': [r'(?i)^C:\\Windows\\(System32|SysWOW64)\\svchost\.exe$'],
                    'action': 'route',
                    'outbound': 'wired',
                },
            )
            self.assertEqual(rules[5]['outbound'], 'wired')
            self.assertTrue(
                any(
                    all(pkg in p for pkg in ('DesktopAppInstaller', 'WindowsStore', 'StorePurchaseApp', 'GamingServices'))
                    for p in rules[5]['process_path_regex']
                )
            )
            self.assertTrue(
                any('winget' in p and 'pnpm' in p and 'cargo' in p for p in rules[5]['process_path_regex'])
            )
            self.assertEqual(rules[6]['outbound'], 'wired')
            for reg_domain in ('npmjs.org', 'npmjs.com', 'yarnpkg.com', 'pypi.org', 'pythonhosted.org', 'crates.io'):
                self.assertIn(reg_domain, rules[6]['domain_suffix'])
            # Package registry wired rule must precede the GitHub geosite wifi rule containing npmjs.org
            github_npm_idx = next(
                i for i, r in enumerate(rules)
                if r.get('outbound') == 'wifi' and 'npmjs.example' in r.get('domain_suffix', [])
            )
            self.assertLess(6, github_npm_idx)
            self.assertEqual(rules[7]['outbound'], 'wired')
            for gh_asset in (
                'release-assets.githubusercontent.com',
                'objects.githubusercontent.com',
                'codeload.github.com',
                'github-cloud.s3.amazonaws.com',
                'github-production-release-asset-2e65be.s3.amazonaws.com',
                'github-production-repository-file-5c1aeb.s3.amazonaws.com',
            ):
                self.assertIn(gh_asset, rules[7]['domain'])
            # GitHub snapshot wifi rule must come after the wired asset-host override above.
            github_geosite_idx = next(
                i for i, r in enumerate(rules)
                if r.get('outbound') == 'wifi' and 'github.example' in r.get('domain_suffix', [])
            )
            self.assertLess(7, github_geosite_idx)
            first_wifi_idx = next(
                i for i, r in enumerate(rules) if r.get('outbound') == 'wifi'
            )
            self.assertEqual(first_wifi_idx, 3)
            # Meta snapshot rule (first domain-based wifi rule) precedes the built-in app rules.
            meta_idx = next(
                i for i, r in enumerate(rules)
                if r.get('outbound') == 'wifi' and 'example-social.example' in r.get('domain_suffix', [])
            )
            self.assertEqual(meta_idx, 9)
            google_geosite_idx = next(
                i for i, r in enumerate(rules)
                if r.get('outbound') == 'wifi' and 'google.example' in r.get('domain_suffix', [])
            )
            self.assertLess(google_geosite_idx, github_geosite_idx)

            # 8. sing-box check exits 0 with ZERO warnings when vendor binary is present
            self._run_sing_box_check_if_available(tmp_root / 'split.json')
            self._run_sing_box_check_if_available(tmp_root / 'preflight.json')

    def test_optional_rules_local_json_appends_wifi_rules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_dir:
            tmp_root = pathlib.Path(tmp_dir)
            _seed_workspace(tmp_root)
            (tmp_root / 'settings.json').write_text(
                json.dumps({
                    'wiredIndex': 10, 'wifiIndex': 11,
                    'wiredAlias': '以太网', 'wifiAlias': 'WLAN',
                    'wiredIPv4': '192.168.50.10', 'wifiIPv4': '10.0.10.20',
                    'wiredDns': '192.168.50.1',
                }),
                encoding='utf-8',
            )
            (tmp_root / 'rules.local.json').write_text(
                json.dumps({
                    'wifi_domain': ['custom-host.example.org'],
                    'wifi_domain_suffix': ['custom-suffix.example.net'],
                }),
                encoding='utf-8',
            )
            self._run_prepare(tmp_root)
            split_cfg = json.loads((tmp_root / 'split.json').read_text(encoding='utf-8'))
            rules = split_cfg['route']['rules']
            self.assertIn({'domain': ['custom-host.example.org'], 'action': 'route', 'outbound': 'wifi'}, rules)
            self.assertIn({'domain_suffix': ['custom-suffix.example.net'], 'action': 'route', 'outbound': 'wifi'}, rules)
            self.assertEqual(len(rules), 21)

    def test_rotate_secret_flag_replaces_existing_secret(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_dir:
            tmp_root = pathlib.Path(tmp_dir)
            _seed_workspace(tmp_root)

            baseline = {
                'interfaces': [
                    {'index': 20, 'alias': '以太网', 'ipv4': '192.168.50.220', 'gateway': '192.168.50.1'},
                    {'index': 21, 'alias': 'WLAN', 'ipv4': '10.0.20.144', 'gateway': '10.0.20.1'},
                ],
                'apps': [],
            }
            (tmp_root / 'state/baseline.json').write_text(
                json.dumps(baseline, ensure_ascii=False, indent=2), encoding='utf-8'
            )

            old_secret = 'old-secret-before-rotation'
            (tmp_root / 'split.json').write_text(
                json.dumps({
                    'dns': {'servers': [{'type': 'udp', 'tag': 'wired-dns', 'server': '192.168.50.1'}]},
                    'experimental': {'clash_api': {'external_controller': '127.0.0.1:37191', 'secret': old_secret}},
                }),
                encoding='utf-8',
            )

            self._run_prepare(tmp_root, '--rotate-secret')

            split_cfg = json.loads((tmp_root / 'split.json').read_text(encoding='utf-8'))
            new_secret = split_cfg['experimental']['clash_api']['secret']
            self.assertTrue(new_secret)
            self.assertNotEqual(new_secret, old_secret)

    def test_fresh_bootstrap_from_baseline_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_dir:
            tmp_root = pathlib.Path(tmp_dir)
            _seed_workspace(tmp_root)

            baseline = {
                'interfaces': [
                    {'index': 10, 'alias': '以太网', 'ipv4': '192.168.1.50', 'gateway': '192.168.1.1'},
                    {'index': 11, 'alias': 'WLAN', 'ipv4': '10.0.0.50', 'gateway': '10.0.0.1'},
                ],
                'apps': [],
            }
            (tmp_root / 'state/baseline.json').write_text(
                json.dumps(baseline, ensure_ascii=False, indent=2), encoding='utf-8'
            )

            self._run_prepare(tmp_root)

            split_cfg = json.loads((tmp_root / 'split.json').read_text(encoding='utf-8'))
            wired_dns = next(s for s in split_cfg['dns']['servers'] if s['tag'] == 'wired-dns')
            self.assertEqual(wired_dns['server'], '192.168.1.1')
            self.assertTrue(split_cfg['experimental']['clash_api']['secret'])
            self.assertNotIn('independent_cache', split_cfg['dns'])

            self._run_sing_box_check_if_available(tmp_root / 'split.json')


class TestGeositeSnapshotIntegrity(unittest.TestCase):
    """Checksum verification and download-failure guidance for the pinned GPL snapshots."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)

    def _seed(self, name: str = 'meta.json', content: bytes | None = None) -> pathlib.Path:
        cache_dir = self.root / prepare.GEOSITE_CACHE_DIR
        cache_dir.mkdir(parents=True, exist_ok=True)
        path = cache_dir / name
        path.write_bytes(content if content is not None else _synthetic_bytes(name))
        return path

    def test_verified_cached_snapshot_is_reused_without_network(self) -> None:
        path = self._seed()
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        resolved = prepare._resolve_geosite_snapshot(self.root, 'meta.json', 'Meta', digest)
        self.assertEqual(resolved, path)

    def test_checksum_mismatch_is_rejected(self) -> None:
        self._seed(content=b'{"rules": [{"domain_suffix": ["tampered.example"]}]}')
        with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
            prepare._resolve_geosite_snapshot(self.root, 'meta.json', 'Meta', '0' * 64)

    def test_download_failure_raises_actionable_error_without_touching_rules(self) -> None:
        def _fail(url: str, dest: pathlib.Path) -> None:
            raise urllib.error.URLError('offline')

        original = prepare._download_geosite_snapshot
        prepare._download_geosite_snapshot = _fail
        self.addCleanup(setattr, prepare, '_download_geosite_snapshot', original)
        with self.assertRaisesRegex(FileNotFoundError, 'sha256') as ctx:
            prepare._resolve_geosite_snapshot(self.root, 'github.json', 'GitHub', '1' * 64)
        message = str(ctx.exception)
        self.assertIn(prepare.GEOSITE_UPSTREAM_COMMIT, message)
        self.assertIn(str(self.root / prepare.GEOSITE_CACHE_DIR / 'github.json'), message)
        self.assertFalse((self.root / prepare.GEOSITE_CACHE_DIR / 'github.json').exists())

    def test_downloaded_snapshot_is_verified_after_write(self) -> None:
        payload = _synthetic_bytes('google.json')
        seen: dict[str, pathlib.Path] = {}

        def _ok(url: str, dest: pathlib.Path) -> None:
            seen['url'] = url
            dest.write_bytes(payload)

        original = prepare._download_geosite_snapshot
        prepare._download_geosite_snapshot = _ok
        self.addCleanup(setattr, prepare, '_download_geosite_snapshot', original)
        resolved = prepare._resolve_geosite_snapshot(self.root, 'google.json', 'Google', hashlib.sha256(payload).hexdigest())
        self.assertEqual(resolved.read_bytes(), payload)
        self.assertIn(prepare.GEOSITE_UPSTREAM_COMMIT, seen['url'])
        self.assertTrue(seen['url'].endswith('/geo/geosite/google.json'))

    def test_pinned_checksums_and_cache_dir_are_consistent(self) -> None:
        names = [name for name, _, _ in prepare.GEOSITE_SNAPSHOTS]
        self.assertEqual(names, ['meta.json', 'google.json', 'github.json'])
        self.assertEqual(len(prepare.GEOSITE_UPSTREAM_COMMIT), 40)
        self.assertTrue(all(len(sha) == 64 and set(sha) <= set('0123456789abcdef') for _, _, sha in prepare.GEOSITE_SNAPSHOTS))
        self.assertEqual(prepare.GEOSITE_CACHE_DIR.parts[:1], ('vendor',))


if __name__ == '__main__':
    unittest.main()
