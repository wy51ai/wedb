# Contributing to WeDB

Thank you for your interest in contributing to WeDB!

## Requirements

- macOS 14+ (Sonoma or newer)
- Xcode / Swift 6 toolchain
- Python 3 (for the localization check script)
- Docker (optional, for running driver smoke tests against PostgreSQL, MySQL, and MongoDB)

## Local Workflow

1. Run unit tests:
   ```bash
   swift test
   ```

2. Verify localization completeness (every `L("…")` string must have a `zh-Hans` entry, and UI literals should be wrapped in `L()`):
   ```bash
   python3 scripts/check-l10n.py
   ```

3. Build the app bundle:
   ```bash
   scripts/build-app.sh release
   open dist/WeDB.app
   ```

4. (Optional) Run live driver smoke tests with Docker:
   ```bash
   docker compose up -d
   swift run wedb-smoke
   docker compose down -v
   ```
   You can also point `wedb-smoke` at existing local servers via environment variables (`WEDB_SMOKE_PG_*`, `WEDB_SMOKE_MYSQL_*`, `WEDB_SMOKE_MONGO_*`).

## Localization Guidelines

- Write UI copy in English and wrap it in `L("…")`.
- Use `{0}`, `{1}`, … placeholders instead of Swift string interpolation inside `L("…")` keys so translations can reorder arguments.
- Add the corresponding Simplified Chinese translation in the appropriate `Sources/WeDBCore/L10n/Zh+*.swift` file.
- Run `python3 scripts/check-l10n.py` before opening a PR.

## Pull Requests

- Keep PRs focused and include unit tests in `Tests/WeDBCoreTests` for changes to `WeDBCore` parsers, formatters, SQL builders, or exporters.
- Make sure `swift test`, `python3 scripts/check-l10n.py`, and `scripts/build-app.sh release` all pass cleanly without new warnings.
- Never include real credentials, personal data, or live database dumps in tests or screenshots.
