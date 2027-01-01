# Security Policy

## Scope

AppSplit for Windows (`appsplit-win`) runs a local `sing-box` TUN interface, creates
Windows Firewall rules, and optionally installs per-user autostart entries. This
document describes the security boundary the project is designed around and how to
report problems.

## Security boundary

- **Local control API is loopback-only.** `prepare.py` generates a random
  `experimental.clash_api.secret` and binds the Clash API to `127.0.0.1:37191`.
  `split.json` (which contains that secret) is git-ignored and must never be committed
  or shared.
- **Least-privilege local API clients.** `WifiTrafficGuard.ps1` and the
  TrafficWidget only read the local `/connections` endpoint. `Show-WifiTraffic.ps1`
  is read-only by default and sends `DELETE /connections/{id}` only when the user
  explicitly requests closing a specific connection. TrafficWidget additionally
  validates that the controller address is a loopback address and refuses to send
  the secret to anything else.
- **No remote proxy nodes.** Both network exits use the machine's own physical
  adapters; the project does not ship, fetch, or configure any remote server.
- **Fail-closed routing vs firewall coverage.** While `sing-box` is running,
  traffic matched to the Wi-Fi exit is not silently moved to the wired exit if
  Wi-Fi drops. Windows Firewall wired-block rules cover Microsoft Store packages
  discovered dynamically plus any executables/directories you explicitly list in
  `settings.json` (`appPaths` / `protectedDirs`). Non-Store desktop apps that are
  not listed there are still routed by `sing-box` when it runs, but do not have
  firewall wired-block protection if the engine exits.
- **Privacy & local state.** Public IP, geolocation and IP-reputation results are
  shown in the terminal only and are never written to disk. TrafficWidget displays
  per-connection domains in memory only, and `traffic-widget/data/history.json`
  stores per-day aggregated byte counts only. Two optional local diagnostic files
  under `network-split/state/` (git-ignored, must not be uploaded) do persist limited
  connection metadata: `state/wifi-traffic-alerts.jsonl` (process path, domain,
  connection ID and byte counts when a 100 MB alert fires) and
  `state/verification.json` (process path, host, outbound chain and byte counts
  for unexpected connections during `verify.py`).
- **External IP/DNS diagnostics.** When `Check-DualIp.ps1` runs, it queries
  third-party services that will see your exit IP (and, for DoH fallback, the
  queried hostname): `ipqs.1ms.dog`, `ping0.cc`, Cloudflare DoH (`1.1.1.1`),
  `ip-api.com` (plain HTTP fallback), `ipwho.is` and `api.ipquery.io`. These are
  optional diagnostics only and do not affect core split routing.
- **No bundled binaries.** The repository contains no third-party executables. The
  `sing-box` engine and the `meta-rules-dat` snapshots are fetched separately by the
  user (the latter with sha256 verification against a pinned upstream commit).

## What this project does NOT protect against

- Anything running with the same user or administrator privileges on the machine can
  read `split.json` and therefore the local API secret.
- `Control.ps1` raises the integrity level of the user-supplied `sing-box.exe`
  before launching it as Administrator (to avoid Windows MIC downgrade under
  Low/Medium-IL directories). Treat that binary and `split.json` as part of your
  local trusted computing base.
- The project does not inspect, filter, or log the content of network traffic.
- Firewall rules are only created for the protected application list (`appPaths`,
  `protectedDirs`, and dynamically discovered Store packages); other traffic is
  routed by `sing-box` rules only.

## Reporting a vulnerability

Please **do not** open a public issue for security problems. Use GitHub's private
"Report a vulnerability" form on the repository's **Security** tab. Include the
commit, the affected script, and a minimal reproduction. You can expect an initial
response within a few days.

## Supported versions

Only the latest `main` branch is supported. There are no tagged releases.
