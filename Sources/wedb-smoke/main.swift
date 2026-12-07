import Foundation
import WeDBCore

func show(_ r: QueryResult, max: Int = 10) {
    print("  [\(r.statement.prefix(80))] -> \(r.summary)")
    if !r.columns.isEmpty {
        print("    cols: " + r.columns.map { "\($0.name):\($0.typeName)" }.joined(separator: ", "))
        for row in r.rows.prefix(max) {
            print("    " + row.map { $0 ?? "NULL" }.joined(separator: " | "))
        }
    }
}

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    if !cond { failures += 1; print("  FAIL: \(msg)") } else { print("  ok: \(msg)") }
}

@MainActor
func runSQL(_ name: String, _ d: DatabaseDriver & SQLDatabaseDriver, seed: String, db: String, schema: String?, table: String) async {
    print("== \(name)")
    do {
        try await d.connect()
        print("  version: \(try await d.serverVersion())")
        let seedResults = try await d.execute(seed, database: name == "mysql" ? nil : db, schema: nil, maxRows: 1000)
        for r in seedResults { show(r, max: 3) }
        let dbs = try await d.databases()
        check(dbs.contains(db), "databases contains \(db): \(dbs)")
        if let schema {
            let schemas = try await d.schemas(in: db)
            check(schemas.contains(schema), "schemas: \(schemas)")
        }
        let objs = try await d.objects(in: db, schema: schema)
        print("  objects: " + objs.map { "\($0.name)(\($0.kind.rawValue))" }.joined(separator: ", "))
        let ref = TableRef(database: db, schema: schema, name: table, kind: .table)
        let st = try await d.structure(of: ref)
        print("  columns: " + st.columns.map { "\($0.name) \($0.dataType)\($0.isPrimaryKey ? " PK" : "")\($0.nullable ? "" : " NN")" }.joined(separator: "; "))
        print("  indexes: " + st.indexes.map { "\($0.name)(\($0.columns.joined(separator: ","))) u=\($0.isUnique) p=\($0.isPrimary)" }.joined(separator: "; "))
        print("  fks: " + st.foreignKeys.map { "\($0.name) \($0.columns) -> \($0.referencedTable)\($0.referencedColumns)" }.joined(separator: "; "))
        print("  ddl:\n" + st.ddl.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n"))
        check(st.primaryKey == ["id"], "primary key is id")
        let page = try await d.fetch(ref, page: PageRequest(offset: 0, limit: 2, filter: "", sort: [SortKey(column: "id", ascending: false)]))
        show(page)
        check(page.rows.count == 2, "page has 2 rows")
        let total = try await d.count(ref, filter: "id > 1")
        check(total == 2, "count id>1 == 2 (got \(total))")
        // Edits
        let stmts = SQLChangeBuilder.statements(for: [
            .update(key: ["id": "1"], values: ["name": "O'Brien \\ test", "age": nil]),
            .insert(values: ["name": "New Row", "email": "new@x.com"]),
            .delete(key: ["id": "2"]),
        ], table: ref, columnOrder: st.columns.map(\.name), dialect: d.dialect)
        stmts.forEach { print("  sql: \($0)") }
        let affected = try await d.runInTransaction(stmts, database: db)
        check(affected == 3, "transaction affected 3 (got \(affected))")
        let after = try await d.execute("SELECT id, name, age FROM \(d.dialect.qualifiedName(ref)) ORDER BY id", database: db, schema: schema, maxRows: 100)
        show(after[0])
        check(after[0].rows.first?[1] == "O'Brien \\ test" && after[0].rows.first?[2] == nil, "update roundtrip with quote+backslash and NULL")
        // Failing transaction rolls back
        do {
            _ = try await d.runInTransaction(["UPDATE \(d.dialect.qualifiedName(ref)) SET name = 'rolled' WHERE id = 1", "INSERT INTO nope VALUES (1)"], database: db)
            check(false, "failing transaction should throw")
        } catch {
            print("  expected error: \(error.localizedDescription)")
            let r = try await d.execute("SELECT name FROM \(d.dialect.qualifiedName(ref)) WHERE id = 1", database: db, schema: schema, maxRows: 10)
            check(r[0].rows.first?[0] == "O'Brien \\ test", "rollback kept original value")
        }
        // Script error keeps earlier results
        do {
            _ = try await d.execute("SELECT 1 AS a; SELECT * FROM missing_table; SELECT 2", database: db, schema: schema, maxRows: 10)
            check(false, "script error expected")
        } catch let e as ScriptError {
            check(e.results.count == 1, "script error keeps 1 earlier result; message: \(e.message)")
        }
        let trunc = try await d.execute("SELECT * FROM \(d.dialect.qualifiedName(ref))", database: db, schema: schema, maxRows: 1)
        check(trunc[0].isTruncated && trunc[0].rows.count == 1, "maxRows truncation")
        let empty = try await d.execute("SELECT id, name FROM \(d.dialect.qualifiedName(ref)) WHERE 1 = 0", database: db, schema: schema, maxRows: 10)
        show(empty[0])
        let pl = try await d.processList()
        print("  processlist rows: \(pl.rows.count) cols: \(pl.columns.map(\.name))")
        // cancel a long query
        let task = Task { try await d.execute(name == "postgres" ? "SELECT pg_sleep(10)" : "SELECT SLEEP(10)", database: db, schema: nil, maxRows: 10) }
        try await Task.sleep(nanoseconds: 700_000_000)
        let t0 = Date()
        await d.cancelRunningQuery()
        let res = await task.result
        let waited = Date().timeIntervalSince(t0)
        switch res {
        case .success(let r): print("  cancel result: \(r.first?.rows ?? [])")
        case .failure(let e): print("  cancel error: \(e.localizedDescription)")
        }
        check(waited < 3, "cancel returned quickly (\(String(format: "%.2f", waited))s)")
        await d.disconnect()
    } catch {
        failures += 1
        print("  ERROR: \(error.localizedDescription)")
    }
}

let pgSeed = """
DROP SCHEMA IF EXISTS shop CASCADE;
CREATE SCHEMA shop;
CREATE TYPE shop.mood AS ENUM ('sad', 'ok', 'happy');
CREATE TABLE shop.users (
  id serial PRIMARY KEY,
  name text NOT NULL,
  email varchar(200) UNIQUE,
  age int,
  balance numeric(20,3),
  ratio double precision,
  active boolean DEFAULT true,
  created_at timestamptz DEFAULT now(),
  born date,
  wake time,
  span interval,
  tags text[],
  scores int[],
  meta jsonb,
  raw bytea,
  uid uuid,
  ip inet,
  mood shop.mood,
  big bigint,
  money_col money
);
COMMENT ON TABLE shop.users IS 'User accounts';
COMMENT ON COLUMN shop.users.name IS 'Full name';
CREATE INDEX idx_users_age ON shop.users (age DESC);
INSERT INTO shop.users (name, email, age, balance, ratio, born, wake, span, tags, scores, meta, raw, uid, ip, mood, big, money_col) VALUES
 ('张三', 'zs@x.com', 30, 1234.5, 0.25, '1994-05-06', '07:30:00', '1 year 2 mons 3 days 04:05:06.5', ARRAY['a','b c',NULL], ARRAY[1,2,3], '{"k": [1, 2], "s": "v"}', '\\xdeadbeef', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', '192.168.1.0/24', 'happy', 9007199254740993, 12.34),
 ('Bob', 'bob@x.com', 41, -0.001, 1e-10, '2000-01-01', '23:59:59.123', '-00:00:01', '{}', NULL, 'null', NULL, NULL, '::1', 'sad', -1, -5),
 ('Carol', NULL, NULL, 100000000000.000, 1.5, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
CREATE TABLE shop.orders (id bigserial PRIMARY KEY, user_id int REFERENCES shop.users(id) ON DELETE CASCADE, amount numeric);
INSERT INTO shop.orders (user_id, amount) VALUES (1, 9.99);
CREATE VIEW shop.v_users AS SELECT id, name FROM shop.users;
CREATE OR REPLACE FUNCTION shop.f() RETURNS int AS $$ BEGIN RETURN 1; END; $$ LANGUAGE plpgsql;
SELECT * FROM shop.users ORDER BY id;
"""

let mySeed = """
DROP DATABASE IF EXISTS smoke;
CREATE DATABASE smoke;
USE smoke;
CREATE TABLE users (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100) NOT NULL, email VARCHAR(200) UNIQUE, age INT, balance DECIMAL(10,2), created_at DATETIME DEFAULT CURRENT_TIMESTAMP, flag BIT(1), data BLOB, doc JSON, KEY idx_age (age)) COMMENT='User accounts';
INSERT INTO users(name,email,age,balance,flag,data,doc) VALUES ('张三','zs@x.com',30,100.50,b'1',0xDEADBEEF,'{"a":1}'),('李四','ls@x.com',25,NULL,b'0','hello',NULL),('Bob','bob@x.com',41,9.99,NULL,NULL,'[1,2]');
CREATE TABLE orders (id BIGINT AUTO_INCREMENT PRIMARY KEY, user_id INT, CONSTRAINT fk_user FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE);
DELIMITER //
CREATE PROCEDURE p1() BEGIN SELECT 1; END //
DELIMITER ;
SELECT * FROM users;
"""

let env = ProcessInfo.processInfo.environment
func envString(_ key: String, _ fallback: String) -> String { env[key].flatMap { $0.isEmpty ? nil : $0 } ?? fallback }
func envInt(_ key: String, _ fallback: Int) -> Int { env[key].flatMap(Int.init) ?? fallback }

let pg = DriverFactory.make(ConnectionConfig(
    name: "pg",
    kind: .postgres,
    host: envString("WEDB_SMOKE_PG_HOST", "127.0.0.1"),
    port: envInt("WEDB_SMOKE_PG_PORT", 15432),
    username: envString("WEDB_SMOKE_PG_USER", "postgres"),
    password: envString("WEDB_SMOKE_PG_PASSWORD", "secret"),
    database: envString("WEDB_SMOKE_PG_DB", "postgres")
)) as! PostgresDriver
await runSQL("postgres", pg, seed: pgSeed, db: envString("WEDB_SMOKE_PG_DB", "postgres"), schema: "shop", table: "users")

let my = DriverFactory.make(ConnectionConfig(
    name: "my",
    kind: .mysql,
    host: envString("WEDB_SMOKE_MYSQL_HOST", "127.0.0.1"),
    port: envInt("WEDB_SMOKE_MYSQL_PORT", 13306),
    username: envString("WEDB_SMOKE_MYSQL_USER", "root"),
    password: envString("WEDB_SMOKE_MYSQL_PASSWORD", "secret")
)) as! MySQLDriver
await runSQL("mysql", my, seed: mySeed, db: "smoke", schema: nil, table: "users")

// Mongo
print("== mongodb")
let mg = MongoDriver(config: ConnectionConfig(
    name: "mg",
    kind: .mongodb,
    host: envString("WEDB_SMOKE_MONGO_HOST", "127.0.0.1"),
    port: envInt("WEDB_SMOKE_MONGO_PORT", 37017),
    username: envString("WEDB_SMOKE_MONGO_USER", ""),
    password: envString("WEDB_SMOKE_MONGO_PASSWORD", "")
))
do {
    try await mg.connect()
    print("  version: \(try await mg.serverVersion())")
    let script = """
    use smoke
    db.users.drop()
    db.users.insertMany([
      { name: "张三", age: 30, tags: ["a", "b"], created: ISODate("2024-01-02T03:04:05.678Z"), price: NumberDecimal("12.345"), big: NumberLong("9007199254740993"), d: 1.0, nested: { x: 1, y: [1, { z: 2 }] } },
      { name: 'Bob', age: 41, email: "bob@x.com", re: /^ab+c$/i, uid: UUID("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11") },
      { _id: "custom", name: "Carol", age: null }
    ])
    db.users.find({ age: { $gte: 30 } }).sort({ age: -1 }).limit(5)
    db.users.find().count()
    db.users.countDocuments({ age: { $exists: true } })
    db.users.updateOne({ name: "Bob" }, { $set: { age: 42 } })
    db.users.aggregate([{ $group: { _id: null, avg: { $avg: "$age" } } }])
    db.users.distinct("name")
    db.users.createIndex({ name: 1 }, { unique: true })
    db.users.getIndexes()
    db.getCollection("users").findOne({ _id: "custom" })
    db.runCommand({ ping: 1 })
    show collections
    show dbs
    """
    let results = try await mg.execute(script, database: "test", schema: nil, maxRows: 1000)
    for r in results { show(r, max: 5) }
    check(results.count == 15, "15 shell results (got \(results.count))")
    let ref = TableRef(database: "smoke", schema: nil, name: "users", kind: .collection)
    let objs = try await mg.objects(in: "smoke", schema: nil)
    check(objs.map(\.name).contains("users"), "collections: \(objs.map(\.name))")
    let page = try await mg.fetch(ref, page: PageRequest(offset: 0, limit: 10, filter: "{ age: { $gt: 1 } }", sort: [SortKey(column: "age", ascending: true)], projection: ""))
    show(page)
    check(page.rows.count == 2, "fetch with filter got 2")
    let first = page.documents![0]
    print("  doc:\n\(first)")
    let reparsed = try ShellParser.parseDocument(first)
    check(BSONText.format(reparsed) == first, "document text roundtrip")
    try await mg.updateField(ref, document: first, field: "age", newText: "31")
    try await mg.updateField(ref, document: first, field: "name", newText: "张三丰")
    let again = try await mg.fetch(ref, page: PageRequest(offset: 0, limit: 10, filter: "{ name: '张三丰' }"))
    check(again.rows.count == 1 && (again.documents?.first?.contains("age: 31") ?? false), "updateField keeps int type")
    var edited = again.documents![0].replacingOccurrences(of: "age: 31", with: "age: 32, added: true")
    try await mg.replaceDocument(ref, original: again.documents![0], newText: edited)
    let afterReplace = try await mg.fetch(ref, page: PageRequest(offset: 0, limit: 10, filter: "{ added: true }"))
    check(afterReplace.rows.count == 1, "replaceDocument")
    edited = ""
    let newID = try await mg.insertDocument(ref, text: "{ name: 'Dan', age: 5 }")
    print("  inserted \(newID)")
    let dan = try await mg.fetch(ref, page: PageRequest(offset: 0, limit: 10, filter: "{ name: 'Dan' }"))
    let deleted = try await mg.deleteDocuments(ref, documents: dan.documents!)
    check(deleted == 1, "deleteDocuments")
    let st = try await mg.structure(of: ref)
    print("  fields: " + st.columns.map { "\($0.name):\($0.dataType)" }.joined(separator: ", "))
    print("  ddl: \(st.ddl)")
    let c = try await mg.count(ref, filter: "")
    check(c == 3, "count == 3 (got \(c))")
    do {
        _ = try await mg.execute("db.users.find({ bad: })", database: "smoke", schema: nil, maxRows: 10)
        check(false, "parse error expected")
    } catch {
        print("  expected parse error: \(error.localizedDescription)")
    }
    let pl = try await mg.processList()
    print("  currentOp rows: \(pl.rows.count)")
    await mg.disconnect()
} catch {
    failures += 1
    print("  ERROR: \(error.localizedDescription)")
}

print(failures == 0 ? "ALL OK" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
