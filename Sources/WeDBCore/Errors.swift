import Foundation

/// Thrown when one statement of a multi-statement script fails; keeps the results of earlier statements.
public struct ScriptError: LocalizedError, Sendable {
    public var results: [QueryResult]
    public var statement: String
    public var message: String

    public init(results: [QueryResult], statement: String, underlying: Error) {
        self.results = results
        self.statement = statement
        self.message = underlying.localizedDescription
    }

    public var errorDescription: String? { message }
}

/// Extra capabilities of SQL engines.
public protocol SQLDatabaseDriver: DatabaseDriver {
    var dialect: SQLDialect { get }
    /// Runs statements atomically; returns the total number of affected rows.
    func runInTransaction(_ statements: [String], database: String?) async throws -> Int
    /// Runs DDL statements (transactional on PostgreSQL, sequential on MySQL).
    func applyDDL(_ statements: [String], database: String?) async throws
    func killProcess(_ id: String) async throws
}
