# WeDB

[English](README.md) | [简体中文](README.zh-CN.md)

A native macOS database client for **PostgreSQL**, **MySQL**, **MariaDB**, **SQLite**, **ClickHouse**, **MongoDB**, **Redis**, and **Elasticsearch**, built with SwiftUI + AppKit.

![Platform](https://img.shields.io/badge/macOS-14%2B-blue)
![Swift](https://img.shields.io/badge/Swift-6-orange)
![License](https://img.shields.io/badge/license-MIT-green)

![WeDB Screenshot](docs/screenshot.jpg)

## Build & Run

Requires **macOS 14+** (Sonoma or newer) and **Xcode / Swift 6**.

```bash
scripts/build-app.sh            # release build -> dist/WeDB.app
open dist/WeDB.app
# or install it:
cp -R dist/WeDB.app /Applications/
```

`swift run WeDB` also works directly for development.

### Packaging & Signing Notes

- `scripts/build-app.sh` uses ad-hoc signing (`codesign --sign -`) by default and builds for the host architecture. Set `UNIVERSAL=1` to produce an `arm64 + x86_64` universal binary, `VERSION=x.y.z` to set the bundle version, or `SIGN_IDENTITY="Developer ID Application: ..."` to sign with a Developer ID certificate.
- If you download an unsigned / ad-hoc-signed `.app` bundle from GitHub Releases and macOS Gatekeeper blocks it, remove the quarantine attribute or build from source:
  ```bash
  xattr -cr /Applications/WeDB.app
  ```
- Because ad-hoc builds have a new code signature hash on each rebuild, macOS Keychain may prompt you to allow access to saved passwords again after upgrading an ad-hoc build.

## Features

**Connections**
- 8 built-in database engines with zero external runtime dependencies: **PostgreSQL**, **MySQL**, **MariaDB**, **SQLite**, **ClickHouse**, **MongoDB**, **Redis**, and **Elasticsearch** (OpenSearch compatible)
- Saved connections with groups, color tags, read-only mode, connect timeout, and SSL/TLS modes (`Disable`, `Prefer`, `Require`, `Verify Full`)
- SQLite local file picker (`Browse…` / `New…`) plus `:memory:` databases
- Passwords stored in the macOS Keychain (optional; otherwise asked on connect); credentials embedded in MongoDB URIs are automatically stripped from stored configs and kept in the Keychain
- Paste a URL to quick-fill the form (`postgresql://`, `mysql://`, `mariadb://`, `sqlite://`, `clickhouse://`, `mongodb://`, `mongodb+srv://`, `redis://`, `rediss://`, `elasticsearch://`)
- Test connection, duplicate, copy URL (without password), import/export connections as JSON
- Multiple connections open at once, each with its own tabs

**Browsing & Schema**
- Sidebar tree: databases › schemas › tables / views / collections / indices / Redis keys, with row estimates (or key types) and a filter box
- Context menus: open data / structure / DDL, query templates, rename, truncate / clear, drop, create / drop database or schema, create table / collection / index / Redis key
- Visual structure editor (with live SQL preview): add / edit / drop columns, create / drop indexes (SQL & MongoDB), add / drop foreign keys, and create new tables

**Data Editor**
- Paged grid (50–5000 rows per page), click column headers to sort, SQL `WHERE` / MongoDB filter & projection / Redis filter / Elasticsearch query string or JSON DSL
- Inline cell editing, add / duplicate / delete rows, set `NULL`, server `DEFAULT` for new rows
- Changes are staged (highlighted), previewable as SQL, then committed in one transaction (⌘S) or discarded
- Value viewer / editor for long text and JSON (format / minify)
- MongoDB & Elasticsearch: insert / edit / duplicate / delete documents (MongoDB shell syntax or Elasticsearch JSON; MongoDB also supports inline field edits keeping BSON types)
- Redis: browse & edit String, Hash, List, Set, ZSet, and Stream keys directly, create keys with TTL, or flush DB
- "Filter by This Value", copy rows as TSV / JSON / SQL INSERT
- Export all matching rows to CSV, TSV, JSON (Extended JSON for MongoDB), SQL INSERT, or Markdown

**Query Editor**
- Syntax highlighting (SQL dialects, MongoDB shell, Redis commands, Elasticsearch DevTools HTTP + JSON), line numbers, auto-indent, find bar (⌘F), completion of object names and keywords (`Esc` or `⌃Space`)
- `⌘↵` runs the statement / command / request under the cursor (or the selection), `⇧⌘↵` runs the whole script, `⌘.` cancels
- Multiple result sets per script plus a Messages list; errors pinpoint which statement failed
- `EXPLAIN` / `EXPLAIN QUERY PLAN` button, database / schema switcher, `USE db` & Redis `SELECT` follow along
- MongoDB shell syntax: `db.coll.find(...).sort(...).limit(...)`, `aggregate`, `insertOne/Many`, `updateOne/Many`, `deleteOne/Many`, `findOneAnd*`, `countDocuments`, `distinct`, `createIndex`, `getIndexes`, `show dbs`, `show collections`, `use`, `db.runCommand(...)`; view results as a grid or JSON
- Redis CLI commands (`GET`, `SET`, `HGETALL`, `LRANGE`, `ZRANGE`, `SCAN`, `INFO`, …) and Elasticsearch DevTools requests (`GET /index/_search\n{ ... }`, `POST`, `PUT`, `DELETE`)
- Open / save `.sql` / `.js` / `.redis` / `.http` files

**Backup & Restore**
- Built-in native backup and restore across all 8 engines with zero external CLI tools (`pg_dump` / `mysqldump` / `mongodump` not required), live progress, cancellation, and optional Gzip (`.gz`) compression
- SQL databases (PostgreSQL, MySQL, MariaDB, SQLite, ClickHouse): foreign-key-ordered `.sql` dumps with selectable tables/views, DDL/data toggles, `DROP` & transaction wrappers, and PostgreSQL sequence resets
- SQLite: native hot binary snapshots (`.sqlite`) using SQLite's online backup API in addition to `.sql` dumps
- MongoDB (`.jsonl` Extended JSON Lines or `.js` shell scripts with indexes & options), Redis (`.redis` commands with exact millisecond `PTTL`), and Elasticsearch (`.ndjson` mappings/settings + documents via Scroll & `_bulk`)

**Other**
- DDL view for tables and views
- Server activity: running sessions / operations with auto-refresh and terminate
- Query history (searchable, per connection; double-click to reopen) — `⇧⌘Y`
- Settings: page size, max result rows, editor font size, confirmation for dangerous actions
- English / 简体中文 UI, switchable live in Settings or `View › Language` (default follows macOS)

## Data Locations & Security

- Bundle identifier: `dev.wyai.wedb`
- Connections and query history: `~/Library/Application Support/WeDB/` (written with `0600` file permissions)
- Passwords: macOS login Keychain, service `dev.wyai.wedb.connections`
- See [SECURITY.md](SECURITY.md) for vulnerability reporting and security notes (including read-only mode boundaries and TLS verification).

## Known Limitations

- SSH tunneling and client TLS certificates are not yet supported.
- Read-only mode in MongoDB is enforced client-side; for production databases, always use a database-side read-only account.

## Development

```bash
swift test                       # unit tests (SQL splitter, mongo shell parser, BSON, exporters, URL parser)
python3 scripts/check-l10n.py    # checks every L("…") key has a zh-Hans translation and flags unwrapped UI literals
```

To run live driver smoke tests against PostgreSQL, MySQL, and MongoDB using Docker:

```bash
docker compose up -d
swift run wedb-smoke
docker compose down -v
```

UI strings are written in English and wrapped in `L("…")` (templates use `{0}`, `{1}` placeholders); Chinese translations live in `Sources/WeDBCore/L10n/Zh+*.swift`.

Debug builds include a scripted UI walkthrough: set `WEDB_AUTOTEST=<output dir>` (and `WEDB_SUPPORT_DIR` to use a separate data directory, `WEDB_AUTOTEST_LANG=zh-Hans` for Chinese) to exercise the real models against configured servers and write window snapshots plus a PASS/FAIL log.

See [CONTRIBUTING.md](CONTRIBUTING.md) for contribution guidelines.

## Acknowledgments

Built on top of the Swift server and database ecosystem, including [PostgresNIO](https://github.com/vapor/postgres-nio), [MySQLNIO](https://github.com/vapor/mysql-nio), [MongoKitten](https://github.com/orlandos-nl/MongoKitten), and [SwiftNIO](https://github.com/apple/swift-nio). See [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md) for full dependency license details.

## License

WeDB is released under the [MIT License](LICENSE).
