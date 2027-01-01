# Contributing

Thank you for considering a contribution to `appsplit-win`.

## Before you start

- The project is licensed under the **Apache License 2.0**. By contributing you agree
  that your contributions are licensed under the same terms.
- Open an issue first for anything larger than a small fix, so we can agree on the
  approach before you invest time.
- **Never commit** real configuration (`split.json`, `settings.json`,
  `rules.local.json`, anything under `vendor/` or `state/`), secrets, personal paths,
  hostnames, IP addresses, or organization-specific identifiers. Use
  `settings.example.json` / `rules.example.json` as templates and keep test fixtures
  synthetic (RFC 5737 addresses, `example.org` domains).

## Development rules

1. **Dual PowerShell compatibility.** Every `.ps1` must run under both PowerShell 7
   (`pwsh`) and Windows PowerShell 5.1 (`powershell.exe`). Files containing non-ASCII
   text must be saved as **UTF-8 with BOM**; `.cmd` wrappers must be pure **ASCII with
   CRLF** line endings.
2. **Python 3.10+.** Keep `prepare.py` and `verify.py` dependency-free (standard
   library only).
3. **TrafficWidget** targets .NET 10 (Windows Desktop) with zero external NuGet
   references. Keep it that way.
4. **No personal identifiers.** Code, comments, tests, docs, and commit messages must
   not contain user names, real e-mail addresses, private IP ranges that belong to a
   specific network, GUIDs from a real machine, school/employer names, or local
   directory names. Product names that are part of a routing rule (for example a
   Store package family name) are fine; the machine they came from is not.
5. **No bundled third-party content.** Do not add binaries or GPL-licensed snapshots
   to the repository. Third-party data must be fetched at run time (see
   `network-split/prepare.py` for the pinned-commit + sha256 pattern) and declared in
   `NOTICE`.
6. **Commit identity.** Use a neutral display name and a GitHub `noreply` e-mail
   address.

## Development workflow

```powershell
# 1. PowerShell regression tests (both shells)
Get-ChildItem .\network-split\tests\Test-*.ps1 | ForEach-Object {
    pwsh -NoProfile -ExecutionPolicy Bypass -File $_.FullName
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File $_.FullName
}

# 2. Python unit tests (offline; synthetic snapshots are used)
python -m unittest discover -s .\network-split\tests -p "test_*.py"

# 3. TrafficWidget build + unit tests
pwsh -NoProfile -File .\traffic-widget\Build-TrafficWidget.ps1
```

All three must pass locally before you open a pull request. The same suite runs on
`windows-latest` via GitHub Actions (`.github/workflows/ci.yml`) and must stay green.

## Pull requests

- Create a feature branch from `main`; never push directly to `main`.
- Keep the PR focused; describe what changed and why, and list the test commands you
  ran.
- By opening a pull request you confirm that you have read and followed this guide.
