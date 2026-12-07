import Foundation

public protocol DatabaseDriver: AnyObject, Sendable {
    var config: ConnectionConfig { get }

    func connect() async throws
    func disconnect() async
    func serverVersion() async throws -> String

    func databases() async throws -> [String]
    /// Schemas inside a database. Empty for engines without schemas.
    func schemas(in database: String) async throws -> [String]
    func objects(in database: String, schema: String?) async throws -> [DBObject]
    func structure(of table: TableRef) async throws -> TableStructure

    func fetch(_ table: TableRef, page: PageRequest) async throws -> QueryResult
    func count(_ table: TableRef, filter: String) async throws -> Int

    /// Runs one or more statements (SQL) or shell commands (MongoDB).
    func execute(_ text: String, database: String?, schema: String?, maxRows: Int) async throws -> [QueryResult]
    func cancelRunningQuery() async

    func truncate(_ table: TableRef) async throws
    func drop(_ table: TableRef) async throws
    func createDatabase(_ name: String) async throws
    func dropDatabase(_ name: String) async throws

    /// Server activity (sessions / running operations).
    func processList() async throws -> QueryResult
}

public enum DriverFactory {
    public static func make(_ config: ConnectionConfig) -> DatabaseDriver {
        switch config.kind {
        case .postgres: return PostgresDriver(config: config)
        case .mysql, .mariadb: return MySQLDriver(config: config)
        case .sqlite: return SQLiteDriver(config: config)
        case .clickhouse: return ClickHouseDriver(config: config)
        case .mongodb: return MongoDriver(config: config)
        case .redis: return RedisDriver(config: config)
        case .elasticsearch: return ElasticsearchDriver(config: config)
        }
    }
}

/// Serializes async work so multi-step operations on one connection never interleave.
public actor AsyncLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    public func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        do {
            let value = try await body()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }
}

func measure<T>(_ body: () async throws -> T) async rethrows -> (T, TimeInterval) {
    let start = DispatchTime.now().uptimeNanoseconds
    let value = try await body()
    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
    return (value, elapsed)
}
