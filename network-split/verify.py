"""Inspect current routing without collecting page contents or credentials."""
import concurrent.futures
import datetime
import json
import pathlib
import re
import subprocess
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent
CLASH_API_URL = 'http://127.0.0.1:37191/connections'

PROCESS_PATH_GROUPS = {
    'openai': '\\windowsapps\\openai.',
    'muse': '\\windowsapps\\facebook.muse_',
    'cursor': '\\appdata\\local\\programs\\cursor\\',
    'grok_bot': '\\program files\\grok bot\\',
}
WEBVIEW2_META_DOMAINS = ('meta.ai', 'metaaivm.com', 'facebook.com', 'muse.ai')

PROBES = [
    {
        'name': 'wired_baidu',
        'expectedOutbound': 'wired',
        'url': 'https://www.baidu.com/',
        'allowedStatuses': ('200',),
    },
    {
        'name': 'wifi_chatgpt',
        'expectedOutbound': 'wifi',
        'url': 'https://chatgpt.com/',
        'allowedStatuses': ('200', '301', '302', '403'),
    },
    {
        'name': 'wifi_google',
        'expectedOutbound': 'wifi',
        'url': 'https://www.google.com/generate_204',
        'allowedStatuses': ('204',),
    },
    {
        'name': 'wifi_github',
        'expectedOutbound': 'wifi',
        'url': 'https://api.github.com/',
        'allowedStatuses': ('200', '403'),
    },
    {
        'name': 'wifi_muse',
        'expectedOutbound': 'wifi',
        'url': 'https://muse.ai/',
        'allowedStatuses': ('200', '301', '302'),
    },
    {
        'name': 'wifi_x',
        'expectedOutbound': 'wifi',
        'url': 'https://x.com/',
        'allowedStatuses': ('200', '301', '302', '403'),
    },
]

_ENGINE_LOG_CONN_RE = re.compile(
    r'outbound/direct\[([^\]]+)\]:\s+outbound connection to ([^:\s]+):\d+',
    re.IGNORECASE,
)


def _host_matches_domain(host: str, domains: tuple[str, ...]) -> bool:
    host_l = (host or '').strip().lower().rstrip('.')
    if not host_l:
        return False
    return any(host_l == d or host_l.endswith('.' + d) for d in domains)


def _classify_outbound(chains: list) -> str:
    if chains == ['wifi']:
        return 'wifi'
    if chains == ['wired']:
        return 'wired'
    return 'other'


def _match_process_group(process_path: str, host: str) -> str | None:
    path_l = (process_path or '').lower()
    for group, needle in PROCESS_PATH_GROUPS.items():
        if needle in path_l:
            return group
    if 'msedgewebview2.exe' in path_l and _host_matches_domain(host, WEBVIEW2_META_DOMAINS):
        return 'webview2_meta'
    return None


def _fetch_connections(secret: str) -> list[dict]:
    request = urllib.request.Request(
        CLASH_API_URL,
        headers={'Authorization': 'Bearer ' + secret},
    )
    with urllib.request.urlopen(request, timeout=5) as response:
        data = json.load(response)
    return data.get('connections') or []


def _parse_engine_log_outbounds(log_text: str) -> dict[str, set[str]]:
    observed: dict[str, set[str]] = {}
    for match in _ENGINE_LOG_CONN_RE.finditer(log_text or ''):
        outbound = match.group(1).strip().lower()
        host = match.group(2).strip().lower().rstrip('.')
        observed.setdefault(host, set()).add(outbound)
    return observed


def _collect_curl_connection_outbounds(connections: list[dict]) -> dict[str, set[str]]:
    observed: dict[str, set[str]] = {}
    for item in connections:
        metadata = item.get('metadata') or {}
        proc = (metadata.get('processPath') or '').lower()
        if not proc.endswith('curl.exe'):
            continue
        host = (metadata.get('host') or '').strip().lower().rstrip('.')
        if not host:
            continue
        chains = item.get('chains') or []
        outbound = _classify_outbound(chains)
        observed.setdefault(host, set()).add(outbound)
    return observed


def _run_probe(probe: dict) -> dict:
    url = probe['url']
    host = (urllib.parse.urlsplit(url).hostname or '').lower().rstrip('.')
    try:
        completed = subprocess.run(
            [
                'curl.exe', '--noproxy', '*', '--connect-timeout', '5',
                '--max-time', '10', '-sS', '-o', 'NUL', '-w', '%{http_code}', url,
            ],
            capture_output=True,
            text=True,
            timeout=15,
        )
        return_code = completed.returncode
        http_status = completed.stdout.strip()
        error = completed.stderr.strip()
    except subprocess.TimeoutExpired:
        return_code = 124
        http_status = ''
        error = 'curl probe timed out after 15s'

    allowed_statuses = tuple(probe.get('allowedStatuses') or ())
    if not allowed_statuses and probe.get('requireStatus'):
        allowed_statuses = (str(probe['requireStatus']),)

    reachability_ok = return_code == 0 and bool(http_status) and http_status != '000'
    if allowed_statuses:
        service_status_ok = reachability_ok and http_status in allowed_statuses
    else:
        service_status_ok = reachability_ok and http_status.isdigit() and 200 <= int(http_status) < 500

    return {
        'name': probe['name'],
        'host': host,
        'expectedOutbound': probe['expectedOutbound'],
        'url': url,
        'returnCode': return_code,
        'httpStatus': http_status,
        'error': error,
        'reachabilityPassed': reachability_ok,
        'serviceStatusPassed': service_status_ok,
        'observedOutbounds': [],
        'outboundStatus': 'unverified',
        'outboundPassed': False,
        'passed': False,
    }


def verify(root: pathlib.Path = ROOT) -> dict:
    config = json.loads((root / 'split.json').read_text(encoding='utf-8-sig'))
    secret = config['experimental']['clash_api']['secret']

    log_path_cfg = (config.get('log') or {}).get('output')
    log_path = pathlib.Path(log_path_cfg) if log_path_cfg else (root / 'state/engine.log')
    log_offset = log_path.stat().st_size if log_path.exists() else 0

    with concurrent.futures.ThreadPoolExecutor(max_workers=len(PROBES)) as pool:
        probe_results = list(pool.map(_run_probe, PROBES))

    post_connections = _fetch_connections(secret)

    new_log_text = ''
    if log_path.exists():
        cur_size = log_path.stat().st_size
        read_from = log_offset if cur_size >= log_offset else 0
        with log_path.open('r', encoding='utf-8', errors='replace') as fh:
            fh.seek(read_from)
            new_log_text = fh.read()

    # Correlate probe outbounds from engine.log delta (primary) and post-probe curl.exe connections (fallback).
    log_outbounds = _parse_engine_log_outbounds(new_log_text)
    conn_outbounds = _collect_curl_connection_outbounds(post_connections)

    # Evaluate active process groups from the freshest post-probe snapshot.
    connections = post_connections
    outbound_summary = {'total': len(connections), 'wifi': 0, 'wired': 0, 'other': 0}

    group_names = list(PROCESS_PATH_GROUPS.keys()) + ['webview2_meta']
    group_records: dict[str, dict] = {
        name: {
            'observedCount': 0,
            'wifiCount': 0,
            'unexpectedCount': 0,
            'status': 'not_observed',
            'unexpected': [],
        }
        for name in group_names
    }

    for item in connections:
        metadata = item.get('metadata') or {}
        chains = item.get('chains') or []
        outbound_bucket = _classify_outbound(chains)
        outbound_summary[outbound_bucket] += 1

        process_path = metadata.get('processPath') or ''
        host = metadata.get('host') or metadata.get('destinationIP') or ''
        group = _match_process_group(process_path, host)
        if group is None:
            continue

        entry = group_records[group]
        entry['observedCount'] += 1
        if chains == ['wifi']:
            entry['wifiCount'] += 1
        else:
            entry['unexpectedCount'] += 1
            entry['unexpected'].append({
                'processPath': process_path,
                'host': host,
                'chains': chains,
                'uploadedBytes': item.get('upload'),
                'downloadedBytes': item.get('download'),
            })

    failures: list[str] = []
    observed_groups: list[str] = []
    unverified_groups: list[str] = []
    for name, entry in group_records.items():
        if entry['unexpectedCount'] > 0:
            entry['status'] = 'fail'
            observed_groups.append(name)
            failures.append(
                f"Process group '{name}' has {entry['unexpectedCount']} non-wifi connection(s)."
            )
        elif entry['observedCount'] > 0:
            entry['status'] = 'pass'
            observed_groups.append(name)
        else:
            entry['status'] = 'not_observed'
            unverified_groups.append(name)

    probes_by_name = {}
    for res in probe_results:
        host = res['host']
        observed = sorted(log_outbounds.get(host) or conn_outbounds.get(host) or set())
        res['observedOutbounds'] = observed
        expected = res['expectedOutbound']
        if not observed:
            res['outboundStatus'] = 'unverified'
            res['outboundPassed'] = False
        elif observed == [expected]:
            res['outboundStatus'] = 'pass'
            res['outboundPassed'] = True
        else:
            res['outboundStatus'] = 'mismatch'
            res['outboundPassed'] = False

        res['passed'] = bool(
            res['reachabilityPassed'] and res['serviceStatusPassed'] and res['outboundPassed']
        )
        probes_by_name[res['name']] = res

        if not res['reachabilityPassed']:
            failures.append(
                f"Probe '{res['name']}' ({res['url']}) unreachable: "
                f"rc={res['returnCode']} status={res['httpStatus']!r} err={res['error']!r}"
            )
        elif not res['serviceStatusPassed']:
            failures.append(
                f"Probe '{res['name']}' ({res['url']}) unexpected HTTP status {res['httpStatus']!r}."
            )
        if not res['outboundPassed']:
            failures.append(
                f"Probe '{res['name']}' ({host}) outbound {res['outboundStatus']}: "
                f"expected={expected!r}, observed={observed!r}."
            )

    checks = {
        'reachabilityPassed': all(p['reachabilityPassed'] for p in probe_results),
        'serviceStatusPassed': all(p['serviceStatusPassed'] for p in probe_results),
        'outboundEvidencePassed': all(p['outboundPassed'] for p in probe_results),
        'processGroupsObserved': observed_groups,
        'processGroupsUnverified': unverified_groups,
        'processGroupsStatus': (
            'fail'
            if any(g['status'] == 'fail' for g in group_records.values())
            else ('unverified_no_samples' if not observed_groups else ('all_observed_pass' if not unverified_groups else 'partial_observed_pass'))
        ),
    }

    result = {
        'capturedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'passed': len(failures) == 0,
        'checks': checks,
        'outboundSummary': outbound_summary,
        'processGroups': group_records,
        'probes': probes_by_name,
        'failures': failures,
    }
    (root / 'state/verification.json').write_text(
        json.dumps(result, ensure_ascii=False, indent=2) + '\n',
        encoding='utf-8',
    )
    return result


def main() -> int:
    result = verify(ROOT)
    summary = {
        'capturedAt': result['capturedAt'],
        'passed': result['passed'],
        'checks': result['checks'],
        'outboundSummary': result['outboundSummary'],
        'processGroups': {
            name: {
                'observedCount': info['observedCount'],
                'wifiCount': info['wifiCount'],
                'unexpectedCount': info['unexpectedCount'],
                'status': info['status'],
            }
            for name, info in result['processGroups'].items()
        },
        'probes': {
            name: {
                'httpStatus': info['httpStatus'],
                'returnCode': info['returnCode'],
                'expectedOutbound': info['expectedOutbound'],
                'observedOutbounds': info['observedOutbounds'],
                'outboundStatus': info['outboundStatus'],
                'serviceStatusPassed': info['serviceStatusPassed'],
                'passed': info['passed'],
            }
            for name, info in result['probes'].items()
        },
        'failures': result['failures'],
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    if not result['passed']:
        raise SystemExit('Verification failed: ' + '; '.join(result['failures']))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
