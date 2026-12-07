# Changelog

All notable changes to WeDB will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Initial open-source release of WeDB (`dev.wyai.wedb`), a native macOS database client for PostgreSQL, MySQL, MariaDB, SQLite, ClickHouse, MongoDB, Redis, and Elasticsearch.
- Connection manager with groups, color tags, URL quick-fill, JSON import/export, SSL/TLS modes, read-only mode, and macOS Keychain password storage.
- Paged table/collection data grid with inline editing, staged transactional commits with SQL preview, JSON/value editor, MongoDB shell document editor, and multi-format export (CSV, TSV, JSON / Extended JSON, SQL INSERT, Markdown).
- Visual schema & structure editing with live SQL preview: create tables, add/edit/drop columns, create/drop indexes (PostgreSQL, MySQL, MongoDB), add/drop foreign keys, rename tables/collections, and create/drop PostgreSQL schemas.
- Native database backup & restore across all 8 engines (SQL scripts with FK ordering & gzip compression, SQLite online binary snapshots, MongoDB Extended JSON Lines / shell scripts, Redis command dumps with PTTL, and Elasticsearch NDJSON with Scroll / `_bulk`).
- Syntax-highlighted query editor with line numbers, autocomplete, multi-statement execution, EXPLAIN, MongoDB shell syntax support, query history, and server activity viewer.
- Live-switchable English and Simplified Chinese (`zh-Hans`) UI.
