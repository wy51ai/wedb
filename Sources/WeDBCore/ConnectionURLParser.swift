import Foundation

/// Parses connection URLs such as postgres://user:pass@host:5432/db?sslmode=require.
public enum ConnectionURLParser {
    public static func parse(_ text: String) -> ConnectionConfig? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://") else { return nil }
        let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
        let kind: DatabaseKind
        var defaultTLS = false
        var defaultPortOverride: Int?
        switch scheme {
        case "postgres", "postgresql": kind = .postgres
        case "mysql": kind = .mysql
        case "mariadb": kind = .mariadb
        case "sqlite", "sqlite3": kind = .sqlite
        case "clickhouse": kind = .clickhouse
        case "clickhouses": kind = .clickhouse; defaultTLS = true; defaultPortOverride = 8443
        case "mongodb", "mongodb+srv": kind = .mongodb
        case "redis": kind = .redis
        case "rediss": kind = .redis; defaultTLS = true
        case "elasticsearch", "es": kind = .elasticsearch
        case "es+https", "elasticsearch+https": kind = .elasticsearch; defaultTLS = true
        default: return nil
        }
        var config = ConnectionConfig(kind: kind)
        if kind == .sqlite {
            let rawPath = String(trimmed[schemeEnd.upperBound...])
            let cleanPath = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath
            config.host = ""
            config.port = 0
            config.database = cleanPath.removingPercentEncoding ?? cleanPath
            config.name = config.displayName
            return config
        }
        if kind == .mongodb, scheme == "mongodb+srv" || trimmed.contains(",") {
            let extracted = extractCredentials(fromURI: trimmed)
            config.uri = extracted.uri
            config.username = extracted.username
            config.password = extracted.password
            config.host = ""
            return config
        }
        guard let comps = URLComponents(string: trimmed) else { return nil }
        config.host = comps.host ?? "127.0.0.1"
        config.port = comps.port ?? defaultPortOverride ?? kind.defaultPort
        config.username = comps.user?.removingPercentEncoding ?? ""
        config.password = comps.password?.removingPercentEncoding ?? ""
        if defaultTLS { config.sslMode = .require }
        let path = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        config.database = path.removingPercentEncoding ?? path
        for item in comps.queryItems ?? [] {
            let v = item.value ?? ""
            switch item.name.lowercased() {
            case "sslmode", "ssl-mode":
                switch v.lowercased() {
                case "disable", "disabled", "allow": config.sslMode = .disable
                case "prefer", "preferred": config.sslMode = .prefer
                case "require", "required": config.sslMode = .require
                case "verify-ca", "verify-full", "verify_identity", "verify_ca": config.sslMode = .verifyFull
                default: break
                }
            case "ssl", "tls":
                config.sslMode = (v == "true" || v == "1") ? .require : .disable
            case "authsource":
                config.authSource = v
            default: break
            }
        }
        config.name = "\(config.host)\(config.database.isEmpty ? "" : "/" + config.database)"
        return config
    }

    private static let userinfoAllowed: CharacterSet = CharacterSet.urlUserAllowed.subtracting(CharacterSet(charactersIn: ":@/?#"))

    /// Strips any embedded `username[:password]@` from a connection URI and returns the credential-free URI plus decoded credentials.
    public static func extractCredentials(fromURI uri: String) -> (uri: String, username: String, password: String) {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://") else { return (trimmed, "", "") }
        let afterScheme = trimmed[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? trimmed.endIndex
        let authority = trimmed[schemeEnd.upperBound..<authorityEnd]
        guard let atIdx = authority.lastIndex(of: "@") else { return (trimmed, "", "") }
        let userinfo = authority[..<atIdx]
        let hostPart = authority[authority.index(after: atIdx)...]
        let rawUser: Substring
        let rawPass: Substring
        if let colon = userinfo.firstIndex(of: ":") {
            rawUser = userinfo[..<colon]
            rawPass = userinfo[userinfo.index(after: colon)...]
        } else {
            rawUser = userinfo
            rawPass = ""
        }
        let user = String(rawUser).removingPercentEncoding ?? String(rawUser)
        let pass = String(rawPass).removingPercentEncoding ?? String(rawPass)
        let clean = String(trimmed[..<schemeEnd.upperBound]) + hostPart + trimmed[authorityEnd...]
        return (clean, user, pass)
    }

    /// Moves any credentials embedded in `config.uri` into `username`/`password` and strips them from `uri`.
    public static func sanitizingURICredentials(_ config: ConnectionConfig) -> ConnectionConfig {
        guard !config.uri.isEmpty else { return config }
        let extracted = extractCredentials(fromURI: config.uri)
        var out = config
        out.uri = extracted.uri
        if !extracted.username.isEmpty { out.username = extracted.username }
        if !extracted.password.isEmpty { out.password = extracted.password }
        return out
    }

    public static func url(for config: ConnectionConfig, includePassword: Bool) -> String {
        if !config.uri.isEmpty {
            let clean = extractCredentials(fromURI: config.uri)
            guard let schemeEnd = clean.uri.range(of: "://") else { return clean.uri }
            let user = config.username.isEmpty ? clean.username : config.username
            let pass = config.password.isEmpty ? clean.password : config.password
            guard !user.isEmpty else { return clean.uri }
            let encodedUser = user.addingPercentEncoding(withAllowedCharacters: userinfoAllowed) ?? user
            let auth: String
            if includePassword && !pass.isEmpty {
                let encodedPass = pass.addingPercentEncoding(withAllowedCharacters: userinfoAllowed) ?? pass
                auth = "\(encodedUser):\(encodedPass)@"
            } else {
                auth = "\(encodedUser)@"
            }
            return String(clean.uri[..<schemeEnd.upperBound]) + auth + clean.uri[schemeEnd.upperBound...]
        }
        if config.kind == .sqlite {
            return "sqlite://\(config.database)"
        }
        let scheme: String
        switch config.kind {
        case .postgres: scheme = "postgresql"
        case .mysql: scheme = "mysql"
        case .mariadb: scheme = "mariadb"
        case .sqlite: scheme = "sqlite"
        case .clickhouse: scheme = config.sslMode == .disable ? "clickhouse" : "clickhouses"
        case .mongodb: scheme = "mongodb"
        case .redis: scheme = config.sslMode == .disable ? "redis" : "rediss"
        case .elasticsearch: scheme = config.sslMode == .disable ? "elasticsearch" : "es+https"
        }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = config.host
        comps.port = config.port
        if !config.username.isEmpty { comps.user = config.username }
        if includePassword && !config.password.isEmpty { comps.password = config.password }
        comps.path = config.database.isEmpty ? "" : "/" + config.database
        return comps.string ?? ""
    }
}
