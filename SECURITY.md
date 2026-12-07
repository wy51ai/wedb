# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability in WeDB (for example, credential leakage, Keychain handling issues, SQL/shell injection bugs, or TLS verification bypasses), **please do not open a public issue**.

Instead, please report it privately using **GitHub Security Advisories** (the **Security › Report a vulnerability** button on this repository).

Please include:
- A description of the issue and potential impact
- Steps to reproduce or a proof of concept
- Affected WeDB version and macOS version

## Security Model & Notes

- **Credential storage**: Saved passwords are stored in the macOS login Keychain under service `dev.wyai.wedb.connections`. Connection metadata (`connections.json`) and query history (`history.json`) are written under `~/Library/Application Support/WeDB/` with `0600` permissions (directory `0700`). Passwords embedded in pasted MongoDB URIs are stripped from the stored URI and saved in the Keychain instead.
- **Connection export**: Exporting connections with **"Include Passwords"** writes passwords in plain text to the chosen JSON file—handle such exports carefully.
- **TLS / SSL**: Selecting **Require (no verify)** encrypts transport without verifying server certificates. Use **Verify Full** for production servers over untrusted networks.
- **Read-only mode**:
  - For PostgreSQL, MySQL, and MariaDB, WeDB sets a read-only transaction default on the session (`SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY` / `SET SESSION TRANSACTION READ ONLY`) and blocks destructive UI actions. For SQLite, WeDB opens files with `SQLITE_OPEN_READONLY` and `PRAGMA query_only = ON`. For ClickHouse, WeDB passes `readonly=1` to the server.
  - For MongoDB, Redis, and Elasticsearch, read-only mode is enforced on the client side in WeDB (blocking write commands, write HTTP methods/endpoints, data edits, and process termination). Always use a database-side read-only account for strict production enforcement.
