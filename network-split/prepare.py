"""Build an interface-bound, process-selected local routing configuration."""
import argparse
import hashlib
import json
import pathlib
import secrets
import urllib.error
import urllib.request

DEFAULT_WIRED_ALIAS = '\u4ee5\u592a\u7f51'
DEFAULT_WIFI_ALIAS = 'WLAN'
ENGINE_REL_PATH = pathlib.Path('vendor/sing-box-1.14.4-windows-amd64/sing-box.exe')

# Community domain routing snapshots (MetaCubeX/meta-rules-dat, GPL-3.0).
# They are NOT bundled in this repository (the project itself is Apache-2.0).
# prepare.py downloads them on demand from a pinned upstream commit and verifies
# the sha256 of each file, so a moving branch can never silently change the rules.
# The downloaded files are cached under vendor/ (git-ignored) and can also be
# placed there manually.
GEOSITE_UPSTREAM_REPO = 'MetaCubeX/meta-rules-dat'
GEOSITE_UPSTREAM_COMMIT = '3253738d2a21592cad028926f691a98db37dde92'
GEOSITE_CACHE_DIR = pathlib.Path('vendor/meta-rules-dat') / GEOSITE_UPSTREAM_COMMIT
GEOSITE_SNAPSHOTS = (
    # (file name, routing label, sha256 of the pinned upstream file)
    ('meta.json', 'Meta', 'af1a7e330ad9b7ebf92244bc9749e64c08a466d8e04a839e621fe7e40f3e6be0'),
    ('google.json', 'Google', '764d54ec88ee69d943465d7ed5dc29f5befdda6fa8eced176898b6d899f187a2'),
    ('github.json', 'GitHub', '5bbf86c8c1b805be4f105f6708ef2ead7de94dd136633afd2d9d4baac1a00f11'),
)
GEOSITE_URL_TEMPLATE = (
    f'https://raw.githubusercontent.com/{GEOSITE_UPSTREAM_REPO}/{GEOSITE_UPSTREAM_COMMIT}/geo/geosite/'
)


def _geosite_snapshot(file_name: str) -> tuple[str, str, str]:
    for name, label, sha256 in GEOSITE_SNAPSHOTS:
        if name == file_name:
            return name, label, sha256
    raise KeyError(f'Unknown geosite snapshot: {file_name}')


def _read_json(path: pathlib.Path) -> dict:
    return json.loads(path.read_text(encoding='utf-8-sig'))


def _write_json(path: pathlib.Path, data: dict) -> None:
    path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


def _extract_wired_dns_server(existing_split: dict) -> str | None:
    for server in existing_split.get('dns', {}).get('servers', []):
        if isinstance(server, dict) and server.get('tag') == 'wired-dns':
            value = server.get('server')
            if isinstance(value, str) and value.strip():
                return value.strip()
    return None


def _extract_clash_secret(existing_split: dict) -> str | None:
    secret = existing_split.get('experimental', {}).get('clash_api', {}).get('secret')
    if isinstance(secret, str) and secret.strip():
        return secret.strip()
    return None


def _resolve_adapter(role: str, default_alias: str, previous: dict, interfaces: dict) -> dict:
    alias = previous.get(f'{role}Alias') or default_alias
    base = interfaces.get(alias, {})
    index = previous.get(f'{role}Index')
    if index is None:
        index = base.get('index')
    ipv4 = previous.get(f'{role}IPv4') or base.get('ipv4')
    guid = previous.get(f'{role}Guid') or base.get('guid')
    if index is None or not alias or not ipv4:
        raise ValueError(f"Missing required adapter settings for '{role}' (alias={alias!r}).")
    adapter = {
        'index': index,
        'alias': alias,
        'ipv4': ipv4,
        'gateway': base.get('gateway'),
    }
    if isinstance(guid, str) and guid.strip():
        adapter['guid'] = guid.strip()
    return adapter


def _resolve_app_paths(previous: dict, baseline: dict) -> list[str]:
    raw_paths: list[str] = []
    prev_paths = previous.get('appPaths')
    if isinstance(prev_paths, list):
        raw_paths.extend(p for p in prev_paths if isinstance(p, str))
    for app_path in baseline.get('apps', []):
        if isinstance(app_path, str):
            stripped = app_path.strip()
            if stripped and pathlib.Path(stripped).exists():
                raw_paths.append(stripped)
    return list(dict.fromkeys(p.strip() for p in raw_paths if isinstance(p, str) and p.strip()))


def _load_geosite_rules(root: pathlib.Path, file_name: str, label: str, expected_sha256: str) -> list[dict]:
    data = _read_json(_resolve_geosite_snapshot(root, file_name, label, expected_sha256))
    rules: list[dict] = []
    for rule in data['rules']:
        if not set(rule) <= {'domain', 'domain_suffix', 'domain_regex'}:
            raise ValueError(
                f'Unexpected {label} rule fields; review the upstream snapshot before generating.'
            )
        rules.append({**rule, 'action': 'route', 'outbound': 'wifi'})
    return rules


def _verify_geosite_snapshot(path: pathlib.Path, label: str, expected_sha256: str) -> None:
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != expected_sha256:
        raise ValueError(
            f'{label} domain snapshot checksum mismatch for {path.name}: '
            f'expected {expected_sha256}, got {actual}. '
            'Delete the file and re-run to re-download it.'
        )


def _download_geosite_snapshot(url: str, dest: pathlib.Path) -> None:
    request = urllib.request.Request(url, headers={'User-Agent': 'appsplit-win-prepare'})
    with urllib.request.urlopen(request, timeout=60) as response:
        dest.write_bytes(response.read())


def _resolve_geosite_snapshot(root: pathlib.Path, file_name: str, label: str, expected_sha256: str) -> pathlib.Path:
    """Return a verified snapshot path; download the pinned upstream copy when it is missing.

    Raises FileNotFoundError with actionable guidance when the snapshot cannot be
    obtained (offline / blocked). The script never rewrites routing rules to
    work around a missing snapshot.
    """
    cache_path = root / GEOSITE_CACHE_DIR / file_name
    if cache_path.is_file():
        _verify_geosite_snapshot(cache_path, label, expected_sha256)
        return cache_path
    url = GEOSITE_URL_TEMPLATE + file_name
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    try:
        _download_geosite_snapshot(url, cache_path)
    except (urllib.error.URLError, OSError, TimeoutError) as exc:
        cache_path.unlink(missing_ok=True)
        raise FileNotFoundError(
            f'Cannot download the {label} domain snapshot ({label} rules route matching traffic to Wi-Fi).\n'
            f'  URL    : {url}\n'
            f'  Save to: {cache_path}\n'
            f'  sha256 : {expected_sha256}\n'
            f'  Reason : {exc}\n'
            'Download the file manually (any machine with GitHub access is fine), verify its sha256, '
            'then place it at the path above and re-run.'
        ) from exc
    _verify_geosite_snapshot(cache_path, label, expected_sha256)
    return cache_path


def _load_local_rules(root: pathlib.Path) -> list[dict]:
    local_path = root / 'rules.local.json'
    if not local_path.exists():
        return []
    data = _read_json(local_path)
    extra: list[dict] = []
    for field_src, field_dst in (
        ('wifi_process_path_regex', 'process_path_regex'),
        ('wifi_domain', 'domain'),
        ('wifi_domain_suffix', 'domain_suffix'),
    ):
        vals = data.get(field_src)
        if isinstance(vals, list):
            cleaned = [v.strip() for v in vals if isinstance(v, str) and v.strip()]
            if cleaned:
                extra.append({field_dst: cleaned, 'action': 'route', 'outbound': 'wifi'})
    return extra


def prepare(root: pathlib.Path, rotate_secret: bool = False) -> dict:
    root = pathlib.Path(root).resolve()
    baseline_path = root / 'state/baseline.json'
    baseline = _read_json(baseline_path) if baseline_path.exists() else {}
    settings_path = root / 'settings.json'
    previous = _read_json(settings_path) if settings_path.exists() else {}
    split_path = root / 'split.json'
    existing_split = _read_json(split_path) if split_path.exists() else {}

    interfaces = {
        v['alias']: v for v in baseline.get('interfaces', []) if isinstance(v, dict) and v.get('alias')
    }
    wired = _resolve_adapter('wired', DEFAULT_WIRED_ALIAS, previous, interfaces)
    wifi = _resolve_adapter('wifi', DEFAULT_WIFI_ALIAS, previous, interfaces)

    wired_dns_server = (
        _extract_wired_dns_server(existing_split)
        or (previous.get('wiredDns').strip() if isinstance(previous.get('wiredDns'), str) and previous.get('wiredDns').strip() else None)
        or wired.get('gateway')
    )
    if not wired_dns_server:
        raise ValueError("Missing wired-dns server in split.json, wiredDns in settings.json, and wired gateway in baseline.json.")

    outbounds = [
        {
            'type': 'direct',
            'tag': 'wifi',
            'bind_interface': wifi['alias'],
            'inet4_bind_address': wifi['ipv4'],
            'domain_resolver': {'server': 'wifi-dns', 'strategy': 'ipv4_only'},
        },
        {
            'type': 'direct',
            'tag': 'wired',
            'bind_interface': wired['alias'],
            'inet4_bind_address': wired['ipv4'],
            'domain_resolver': {'server': 'wired-dns', 'strategy': 'ipv4_only'},
        },
    ]

    preflight_dns = {
        'servers': [
            {
                'type': 'udp',
                'tag': 'wired-dns',
                'server': wired_dns_server,
                'bind_interface': wired['alias'],
                'inet4_bind_address': wired['ipv4'],
            },
            {
                'type': 'https',
                'tag': 'wifi-dns',
                'server': '1.1.1.1',
                'tls': {'server_name': 'cloudflare-dns.com'},
                'bind_interface': wifi['alias'],
                'inet4_bind_address': wifi['ipv4'],
            },
        ],
        'final': 'wired-dns',
    }

    preflight = {
        'log': {'level': 'info', 'timestamp': True},
        'dns': preflight_dns,
        'inbounds': [
            {'type': 'mixed', 'tag': 'wifi-test', 'listen': '127.0.0.1', 'listen_port': 37181},
            {'type': 'mixed', 'tag': 'wired-test', 'listen': '127.0.0.1', 'listen_port': 37182},
        ],
        'outbounds': outbounds,
        'route': {
            'rules': [
                {'inbound': ['wifi-test'], 'action': 'route', 'outbound': 'wifi'},
            ],
            'final': 'wired',
        },
    }
    _write_json(root / 'preflight.json', preflight)

    split_dns = json.loads(json.dumps(preflight_dns))
    split_dns['servers'].append({
        'type': 'fakeip',
        'tag': 'mapped-dns',
        'inet4_range': '198.18.0.0/15',
    })
    split_dns['rules'] = [
        {'domain_suffix': ['local', 'lan', 'arpa', 'localhost'], 'action': 'route', 'server': 'wired-dns'},
        # Physical NICs (wired Ethernet + phone hotspot WLAN) have no public IPv6; return empty
        # NOERROR for AAAA so apps (e.g., WeChat/WeChatAppEx) do not dial unreachable IPv6 endpoints.
        {'query_type': ['AAAA'], 'action': 'predefined', 'rcode': 'NOERROR'},
        {'query_type': ['A'], 'action': 'route', 'server': 'mapped-dns'},
    ]

    existing_secret = _extract_clash_secret(existing_split)
    token = secrets.token_urlsafe(24) if (rotate_secret or not existing_secret) else existing_secret

    route_rules: list[dict] = [
        {'protocol': 'dns', 'action': 'hijack-dns'},
        {'port': 53, 'action': 'hijack-dns'},
        # Explicit local wired-only proxy inbound (127.0.0.1:37182) always bypasses wifi rules.
        {'inbound': ['wired-only'], 'action': 'route', 'outbound': 'wired'},
        # Explicit local wifi-only proxy inbound (127.0.0.1:37183) always routes via hotspot wifi.
        {'inbound': ['wifi-only'], 'action': 'route', 'outbound': 'wifi'},
        # Windows system services (BITS / Delivery Optimization / Windows Update / WinGet downloads)
        # always route via wired Ethernet so background downloads never burn hotspot data.
        {
            'process_path_regex': [r'(?i)^C:\\Windows\\(System32|SysWOW64)\\svchost\.exe$'],
            'action': 'route',
            'outbound': 'wired',
        },
        # Dedicated CLI package managers, installers, Microsoft Store packages, and downloaders
        # always route via wired Ethernet (even when spawned by desktop AI apps or downloading
        # GitHub Releases). Shared runtimes (node.exe, python.exe, git.exe, curl.exe, pwsh.exe)
        # are intentionally excluded so AI SDKs, GitHub git ops, and verify.py keep working;
        # their package registry traffic (npm/npx/yarn/pip) is locked to wired by the domain rule below.
        {
            'process_path_regex': [
                r'(?i)^C:\\Program Files\\WindowsApps\\Microsoft\.(DesktopAppInstaller|WindowsStore|StorePurchaseApp|GamingServices)_[^\\]*\\',
                r'(?i)\\(winget|WindowsPackageManagerServer|msiexec|bitsadmin|choco|aria2c|wget|pnpm|yarn|bun|uv|uvx|pip3?(?:\.\d+)?|cargo|rustup|rustup-init|go|dotnet|nuget|conda|mamba|micromamba|scoop)\.exe$',
            ],
            'action': 'route',
            'outbound': 'wired',
        },
        # CLI package registries (covers npm/npx/yarn inside node.exe and pip inside python.exe
        # without locking those shared runtimes out of AI/GitHub APIs). Overrides npmjs.* in the
        # GitHub geosite snapshot below.
        {
            'domain_suffix': [
                'npmjs.org',
                'npmjs.com',
                'yarnpkg.com',
                'npmmirror.com',
                'pypi.org',
                'pythonhosted.org',
                'crates.io',
                'static.rust-lang.org',
                'proxy.golang.org',
                'sum.golang.org',
                'nuget.org',
                'rubygems.org',
                'packagist.org',
                'chocolatey.org',
                'anaconda.org',
                'anaconda.com',
                'maven.org',
                'gradle.org',
            ],
            'action': 'route',
            'outbound': 'wired',
        },
        # GitHub bulk download / release asset / source archive hosts always route via wired
        # Ethernet across every app (including browsers), overriding the GitHub geosite snapshot
        # below so large release downloads never burn hotspot data.
        {
            'domain': [
                'release-assets.githubusercontent.com',
                'objects.githubusercontent.com',
                'codeload.github.com',
                'github-cloud.s3.amazonaws.com',
                'github-production-release-asset-2e65be.s3.amazonaws.com',
                'github-production-repository-file-5c1aeb.s3.amazonaws.com',
            ],
            'action': 'route',
            'outbound': 'wired',
        },
        # Meta Store packages (version-independent); browser traffic uses domain rules below.
        {
            'process_path_regex': [r'(?i)^C:\\Program Files\\WindowsApps\\Facebook\.Muse_[^\\]*__8xx8rvfyw5nnt\\'],
            'action': 'route',
            'outbound': 'wifi',
        },
    ]
    # Community Meta snapshot includes domains used by Meta services and lookalikes;
    # it is a routing list, not proof of ownership. Keep the reviewed snapshot.
    route_rules.extend(_load_geosite_rules(root, *_geosite_snapshot('meta.json')))
    route_rules.extend([
        # Desktop app and bundled helper sockets, regardless of target domain.
        {
            'process_path_regex': [
                r'(?i)^C:\\Users\\[^\\]+\\AppData\\Local\\Programs\\cursor\\',
                r'(?i)^C:\\Program Files\\Grok Bot\\',
            ],
            'action': 'route',
            'outbound': 'wifi',
        },
        {
            'process_path_regex': [r'(?i)^C:\\Program Files\\WindowsApps\\OpenAI\.(Codex|ChatGPT)[^\\]*\\'],
            'action': 'route',
            'outbound': 'wifi',
        },
        # Chrome-installed Threads/X apps share the browser network process.
        {
            'domain_suffix': [
                'x.com', 'twitter.com', 'twimg.com', 't.co',
                'threads.com', 'threads.net', 'instagram.com', 'cdninstagram.com', 'fbcdn.net',
            ],
            'action': 'route',
            'outbound': 'wifi',
        },
        # Grok/xAI and SpaceX services, including their dedicated content hosts.
        {
            'domain_suffix': [
                'grok.com', 'x.ai', 'grokusercontent.com', 'grok-sandbox.com',
                'groktpcontent.com', 'spacex.com', 'starlink.com',
            ],
            'action': 'route',
            'outbound': 'wifi',
        },
        # OpenAI websites and their dedicated assets use the hotspot in every browser.
        {
            'domain_suffix': [
                'chatgpt.com', 'openai.com', 'oaistatic.com', 'oaiusercontent.com',
                'oaistatsig.com', 'openaimerge.com', 'openai.org', 'chat.com', 'sora.com',
            ],
            'action': 'route',
            'outbound': 'wifi',
        },
        # Shared providers: restrict matching to the documented service hostnames.
        {
            'domain': [
                'challenges.cloudflare.com', 'cdn.workos.com', 'forwarder.workos.com',
                'frontend-apps-multi-region.workos.com', 'images.workoscdn.com',
                'setup.workos.com', 'workos.imgix.net', 'js.stripe.com',
            ],
            'action': 'route',
            'outbound': 'wifi',
        },
        # Pixiv website, login and dedicated image/static resources.
        {'domain_suffix': ['pixiv.net', 'pximg.net'], 'action': 'route', 'outbound': 'wifi'},
    ])
    # Optional user-defined extra Wi-Fi rules from rules.local.json (if present).
    route_rules.extend(_load_local_rules(root))
    # Pinned Google domain snapshot; all matched services use the Wi-Fi hotspot.
    route_rules.extend(_load_geosite_rules(root, *_geosite_snapshot('google.json')))
    # GitHub web/API/Copilot use the hotspot (npmjs.* and release/archive asset hosts are overridden to wired above).
    route_rules.extend(_load_geosite_rules(root, *_geosite_snapshot('github.json')))

    config = {
        'log': {'level': 'info', 'timestamp': True, 'output': str(root / 'state/engine.log')},
        'dns': split_dns,
        'inbounds': [
            {
                'type': 'tun',
                'tag': 'split-tun',
                'interface_name': 'AppSplit',
                'address': ['172.30.250.1/30'],
                'mtu': 1500,
                'auto_route': True,
                'strict_route': True,
                'stack': 'mixed',
            },
            {
                'type': 'mixed',
                'tag': 'wired-only',
                'listen': '127.0.0.1',
                'listen_port': 37182,
            },
            {
                'type': 'mixed',
                'tag': 'wifi-only',
                'listen': '127.0.0.1',
                'listen_port': 37183,
            },
        ],
        'outbounds': outbounds,
        'route': {
            'rules': route_rules,
            'final': 'wired',
            'default_domain_resolver': 'wired-dns',
        },
        'experimental': {
            'clash_api': {
                'external_controller': '127.0.0.1:37191',
                'secret': token,
            },
        },
    }
    _write_json(split_path, config)

    engine_path = root / ENGINE_REL_PATH
    if engine_path.exists():
        engine_sha256 = hashlib.sha256(engine_path.read_bytes()).hexdigest()
    else:
        engine_sha256 = previous.get('engineSha256', '')

    new_settings = {
        'wiredIndex': wired['index'],
        'wifiIndex': wifi['index'],
        'wiredAlias': wired['alias'],
        'wifiAlias': wifi['alias'],
        'wiredIPv4': wired['ipv4'],
        'wifiIPv4': wifi['ipv4'],
        'appPaths': _resolve_app_paths(previous, baseline),
        'engineSha256': engine_sha256,
        'maxTrialMinutes': previous.get('maxTrialMinutes', 10),
    }
    if 'guid' in wired:
        new_settings['wiredGuid'] = wired['guid']
    if 'guid' in wifi:
        new_settings['wifiGuid'] = wifi['guid']
    if 'wiredDns' in previous:
        new_settings['wiredDns'] = previous['wiredDns']
    if 'protectedDirs' in previous:
        new_settings['protectedDirs'] = previous['protectedDirs']

    _write_json(settings_path, new_settings)
    return {'preflight': preflight, 'split': config, 'settings': new_settings}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description='Generate sing-box split.json, preflight.json, and settings.json.'
    )
    parser.add_argument(
        '--root',
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent,
        help='Network-split root directory (defaults to script directory).',
    )
    parser.add_argument(
        '--rotate-secret',
        action='store_true',
        help='Rotate experimental.clash_api.secret instead of preserving existing secret.',
    )
    args = parser.parse_args(argv)
    prepare(args.root, rotate_secret=args.rotate_secret)
    print('Prepared split.json, preflight.json and settings.json (not activated).')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
