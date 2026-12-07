import BSON
import Foundation
import NIOCore
import XCTest
@testable import WeDBCore

final class SQLSplitterTests: XCTestCase {
    func testSplitsOnSemicolonsOutsideQuotesAndComments() {
        let script = """
        SELECT 'a;b' AS x; -- comment; here
        SELECT "c;d" FROM t /* ; */ ;
        SELECT 3
        """
        let parts = SQLSplitter.split(script, dialect: .postgres)
        XCTAssertEqual(parts.count, 3)
        XCTAssertTrue(parts[0].contains("'a;b'"))
        XCTAssertTrue(parts[1].contains("\"c;d\""))
        XCTAssertEqual(parts[2].trimmingCharacters(in: .whitespacesAndNewlines), "SELECT 3")
    }

    func testPostgresDollarQuoting() {
        let script = "CREATE FUNCTION f() RETURNS int AS $$ BEGIN RETURN 1; END; $$ LANGUAGE plpgsql; SELECT f();"
        let parts = SQLSplitter.split(script, dialect: .postgres)
        XCTAssertEqual(parts.count, 2)
        XCTAssertTrue(parts[0].contains("END; $$"))
    }

    func testMySQLDelimiter() {
        let script = """
        DELIMITER //
        CREATE PROCEDURE p() BEGIN SELECT 1; SELECT 2; END //
        DELIMITER ;
        CALL p();
        """
        let parts = SQLSplitter.split(script, dialect: .mysql)
        XCTAssertEqual(parts.count, 2, "\(parts)")
        XCTAssertTrue(parts[0].contains("SELECT 1; SELECT 2;"))
        XCTAssertTrue(parts[1].hasPrefix("CALL"))
    }

    func testMySQLBackslashEscapeInString() {
        let parts = SQLSplitter.split(#"SELECT 'it\'s; fine'; SELECT 2"#, dialect: .mysql)
        XCTAssertEqual(parts.count, 2)
    }

    func testStatementAtCursor() {
        let script = "SELECT 1;\nSELECT 2;\nSELECT 3;"
        let loc = (script as NSString).range(of: "2").location
        XCTAssertEqual(SQLSplitter.statement(at: loc, in: script, dialect: .postgres)?.contains("SELECT 2"), true)
        XCTAssertEqual(SQLSplitter.statement(at: 0, in: script, dialect: .postgres)?.contains("SELECT 1"), true)
        XCTAssertEqual(SQLSplitter.statement(at: (script as NSString).length, in: script, dialect: .postgres)?.contains("SELECT 3"), true)
    }

    func testLeadingKeywordSkipsComments() {
        XCTAssertEqual(SQLSplitter.leadingKeyword("-- hi\n/* x */ (select 1)"), "SELECT")
        XCTAssertEqual(SQLSplitter.leadingKeyword("# mysql comment\nUSE shop"), "USE")
    }
}

final class SQLDialectTests: XCTestCase {
    func testQuotingAndLiterals() {
        XCTAssertEqual(SQLDialect.postgres.quoteIdentifier("we\"ird"), "\"we\"\"ird\"")
        XCTAssertEqual(SQLDialect.mysql.quoteIdentifier("we`ird"), "`we``ird`")
        XCTAssertEqual(SQLDialect.postgres.literal("O'Brien"), "'O''Brien'")
        XCTAssertEqual(SQLDialect.mysql.literal("a\\b'c\n"), "'a\\\\b\\'c\\n'")
        XCTAssertEqual(SQLDialect.postgres.literal(nil), "NULL")
    }

    func testSelectPage() {
        let ref = TableRef(database: "db", schema: "s", name: "t", kind: .table)
        let sql = SQLDialect.postgres.selectPage(ref, page: PageRequest(offset: 20, limit: 10, filter: "a > 1", sort: [SortKey(column: "b", ascending: false)]))
        XCTAssertEqual(sql, "SELECT * FROM \"s\".\"t\" WHERE a > 1 ORDER BY \"b\" DESC LIMIT 10 OFFSET 20")
        let my = SQLDialect.mysql.countQuery(TableRef(database: "shop", schema: nil, name: "users", kind: .table), filter: "")
        XCTAssertEqual(my, "SELECT COUNT(*) FROM `shop`.`users`")
    }

    func testChangeBuilder() {
        let ref = TableRef(database: "d", schema: "public", name: "users", kind: .table)
        let stmts = SQLChangeBuilder.statements(for: [
            .update(key: ["id": "1"], values: ["name": "X", "email": nil]),
            .insert(values: [:]),
            .insert(values: ["name": "Y"]),
            .delete(key: ["id": "2", "tenant": nil]),
        ], table: ref, columnOrder: ["id", "tenant", "name", "email"], dialect: .postgres)
        XCTAssertEqual(stmts, [
            "UPDATE \"public\".\"users\" SET \"name\" = 'X', \"email\" = NULL WHERE \"id\" = '1'",
            "INSERT INTO \"public\".\"users\" DEFAULT VALUES",
            "INSERT INTO \"public\".\"users\" (\"name\") VALUES ('Y')",
            "DELETE FROM \"public\".\"users\" WHERE \"id\" = '2' AND \"tenant\" IS NULL",
        ])
        let my = SQLChangeBuilder.statements(for: [.insert(values: [:])], table: ref, columnOrder: [], dialect: .mysql)
        XCTAssertEqual(my, ["INSERT INTO `d`.`users` () VALUES ()"])
    }
}

final class ShellParserTests: XCTestCase {
    func testParsesShellValues() throws {
        let doc = try ShellParser.parseDocument("""
        {
          // comment
          _id: ObjectId("6b07cd519247f853b256de57"),
          name: 'Bob',
          "quoted key": 1,
          big: NumberLong("9007199254740993"),
          dec: NumberDecimal("12.345"),
          when: ISODate("2024-01-02T03:04:05.678Z"),
          re: /^ab+c$/i,
          arr: [1, 2.5, true, null],
          nested: { $gt: 3 },
          ext: { $oid: "6b07cd519247f853b256de58" },
        }
        """)
        XCTAssertEqual((doc["_id"] as? ObjectId)?.hexString, "6b07cd519247f853b256de57")
        XCTAssertEqual(doc["name"] as? String, "Bob")
        XCTAssertEqual(doc["quoted key"] as? Int32, 1)
        XCTAssertEqual(doc["big"] as? Int, 9007199254740993)
        XCTAssertEqual((doc["dec"] as? Decimal128).map(BSONText.decimalString), "12.345")
        XCTAssertEqual((doc["when"] as? Date).map(BSONText.isoString), "2024-01-02T03:04:05.678Z")
        XCTAssertEqual((doc["re"] as? RegularExpression)?.pattern, "^ab+c$")
        XCTAssertEqual((doc["arr"] as? Document)?.values.count, 4)
        XCTAssertEqual((doc["nested"] as? Document)?["$gt"] as? Int32, 3)
        XCTAssertEqual((doc["ext"] as? ObjectId)?.hexString, "6b07cd519247f853b256de58")
    }

    func testRejectsNonDocument() {
        XCTAssertThrowsError(try ShellParser.parseDocument("[1, 2]"))
        XCTAssertThrowsError(try ShellParser.parseDocument("{ a: }"))
        XCTAssertEqual(try ShellParser.parseDocument("  ").keys.count, 0)
    }

    func testParsesScript() throws {
        let script = try ShellParser.parseScript("""
        show dbs
        use shop;
        db.users.find({ age: { $gte: 30 } }).sort({ age: -1 }).limit(5)
        db.getCollection("weird name").countDocuments({})
        db.stats()
        """)
        XCTAssertEqual(script.count, 5)
        guard case .showDatabases = script[0].statement else { return XCTFail("show dbs") }
        guard case .use(let db) = script[1].statement else { return XCTFail("use") }
        XCTAssertEqual(db, "shop")
        guard case .collection(let name, let method, let args, let chain) = script[2].statement else { return XCTFail("find") }
        XCTAssertEqual(name, "users")
        XCTAssertEqual(method, "find")
        XCTAssertEqual(args.count, 1)
        XCTAssertEqual(chain.map(\.name), ["sort", "limit"])
        guard case .collection(let n2, let m2, _, _) = script[3].statement else { return XCTFail("getCollection") }
        XCTAssertEqual(n2, "weird name")
        XCTAssertEqual(m2, "countDocuments")
        guard case .dbMethod(let dm, _) = script[4].statement else { return XCTFail("db.stats") }
        XCTAssertEqual(dm, "stats")
    }
}

final class BSONTextTests: XCTestCase {
    func testRoundTripThroughShellFormat() throws {
        let original = try ShellParser.parseDocument("""
        { _id: ObjectId("6b07cd519247f853b256de57"), n: NumberLong(5), i: 3, d: 1.0, s: "a\\"b",
          t: ISODate("2024-01-02T03:04:05.678Z"), dec: NumberDecimal("-0.001"), u: UUID("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"),
          nested: { list: [1, { z: null }] } }
        """)
        let text = BSONText.format(original)
        let reparsed = try ShellParser.parseDocument(text)
        XCTAssertEqual(BSONText.format(reparsed), text)
        XCTAssertTrue(text.contains("NumberLong(5)"))
        XCTAssertTrue(text.contains("d: 1.0"))
        XCTAssertTrue(text.contains("UUID(\"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11\")"))
    }

    func testDecimalParsing() {
        for s in ["0", "12.345", "-0.001", "100000000000.000", "1E+10"] {
            let d = BSONText.parseDecimal(s)
            XCTAssertNotNil(d, s)
        }
        XCTAssertEqual(BSONText.parseDecimal("12.345").map(BSONText.decimalString), "12.345")
        XCTAssertNil(BSONText.parseDecimal("abc"))
    }

    func testExtendedJSON() throws {
        let doc = try ShellParser.parseDocument("{ _id: ObjectId(\"6b07cd519247f853b256de57\"), n: NumberLong(5), i: 3, t: ISODate(\"2024-01-02T03:04:05.678Z\") }")
        let json = BSONText.extendedJSON(doc)
        let obj = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        XCTAssertEqual((obj?["_id"] as? [String: String])?["$oid"], "6b07cd519247f853b256de57")
        XCTAssertEqual((obj?["n"] as? [String: String])?["$numberLong"], "5")
        XCTAssertEqual(obj?["i"] as? Int, 3)
        XCTAssertEqual((obj?["t"] as? [String: String])?["$date"], "2024-01-02T03:04:05.678Z")
    }
}

final class ExporterTests: XCTestCase {
    let columns = [ResultColumn(name: "id", typeName: "int4"), ResultColumn(name: "name", typeName: "text"), ResultColumn(name: "meta", typeName: "jsonb")]
    let rows: [[String?]] = [["1", "a,\"b\"", "{\"k\": 1}"], ["2", nil, nil]]

    func testCSVQuoting() {
        let csv = Exporter.export(.csv, columns: columns, rows: rows)
        XCTAssertEqual(csv, "id,name,meta\r\n1,\"a,\"\"b\"\"\",\"{\"\"k\"\": 1}\"\r\n2,,\r\n")
    }

    func testTSV() {
        let tsv = Exporter.export(.tsv, columns: columns, rows: [["1", "x\ty\nz", nil]], includeHeader: false)
        XCTAssertEqual(tsv, "1\tx y z\t\n")
    }

    func testJSONIsValidAndTyped() throws {
        let json = Exporter.export(.json, columns: columns, rows: rows)
        let arr = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        XCTAssertEqual(arr?.count, 2)
        XCTAssertEqual(arr?[0]["id"] as? Int, 1)
        XCTAssertEqual(arr?[0]["name"] as? String, "a,\"b\"")
        XCTAssertEqual((arr?[0]["meta"] as? [String: Any])?["k"] as? Int, 1)
        XCTAssertTrue(arr?[1]["name"] is NSNull)
    }

    func testSQLInserts() {
        let sql = Exporter.export(.sqlInsert, columns: columns, rows: rows, tableName: "\"t\"", dialect: .postgres)
        XCTAssertEqual(sql, """
        INSERT INTO "t" ("id", "name", "meta") VALUES (1, 'a,"b"', '{"k": 1}');
        INSERT INTO "t" ("id", "name", "meta") VALUES (2, NULL, NULL);

        """)
    }

    func testMarkdownEscapesPipes() {
        let md = Exporter.markdown(columns: [ResultColumn(name: "a")], rows: [["x|y"]])
        XCTAssertEqual(md, "| a |\n| --- |\n| x\\|y |\n")
    }
}

final class ConnectionURLParserTests: XCTestCase {
    func testPostgresURL() {
        let c = ConnectionURLParser.parse("postgresql://u%40x:p%3Aw@db.example.com:6543/app?sslmode=require")
        XCTAssertEqual(c?.kind, .postgres)
        XCTAssertEqual(c?.host, "db.example.com")
        XCTAssertEqual(c?.port, 6543)
        XCTAssertEqual(c?.username, "u@x")
        XCTAssertEqual(c?.password, "p:w")
        XCTAssertEqual(c?.database, "app")
        XCTAssertEqual(c?.sslMode, .require)
    }

    func testDefaultsAndOtherSchemes() {
        let my = ConnectionURLParser.parse("mysql://root@localhost/shop")
        XCTAssertEqual(my?.kind, .mysql)
        XCTAssertEqual(my?.port, 3306)
        let mg = ConnectionURLParser.parse("mongodb://admin:pw@h1:27017/db?authSource=admin")
        XCTAssertEqual(mg?.kind, .mongodb)
        XCTAssertEqual(mg?.authSource, "admin")
        let srv = ConnectionURLParser.parse("mongodb+srv://cluster0.example.net/?retryWrites=true")
        XCTAssertEqual(srv?.uri, "mongodb+srv://cluster0.example.net/?retryWrites=true")
        XCTAssertNil(ConnectionURLParser.parse("http://example.com"))
        XCTAssertNil(ConnectionURLParser.parse("not a url"))
    }

    func testURLRoundTripWithoutPassword() {
        var c = ConnectionConfig(kind: .postgres, host: "h", port: 5433, username: "u", password: "secret", database: "d")
        c.name = "x"
        let url = ConnectionURLParser.url(for: c, includePassword: false)
        XCTAssertEqual(url, "postgresql://u@h:5433/d")
        XCTAssertFalse(url.contains("secret"))
    }

    func testConfigCodableExcludesPassword() throws {
        let c = ConnectionConfig(name: "n", kind: .mysql, password: "secret")
        let data = try JSONEncoder().encode(c)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret"))
        let back = try JSONDecoder().decode(ConnectionConfig.self, from: data)
        XCTAssertEqual(back.id, c.id)
        XCTAssertEqual(back.password, "")
    }

    func testMongoURISeparatesCredentialsFromURI() throws {
        let parsed = ConnectionURLParser.parse("mongodb+srv://u%40x:p%3Aw@cluster0.example.net/app?authSource=admin&retryWrites=true")
        XCTAssertEqual(parsed?.kind, .mongodb)
        XCTAssertEqual(parsed?.uri, "mongodb+srv://cluster0.example.net/app?authSource=admin&retryWrites=true")
        XCTAssertEqual(parsed?.username, "u@x")
        XCTAssertEqual(parsed?.password, "p:w")

        let data = try JSONEncoder().encode(parsed)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("p:w"))
        XCTAssertFalse(json.contains("p%3Aw"))

        let safeURL = ConnectionURLParser.url(for: parsed!, includePassword: false)
        XCTAssertEqual(safeURL, "mongodb+srv://u%40x@cluster0.example.net/app?authSource=admin&retryWrites=true")
        XCTAssertFalse(safeURL.contains("p:w"))

        let fullURL = ConnectionURLParser.url(for: parsed!, includePassword: true)
        XCTAssertEqual(fullURL, "mongodb+srv://u%40x:p%3Aw@cluster0.example.net/app?authSource=admin&retryWrites=true")

        let driverSettings = try MongoDriver(config: parsed!).settings()
        XCTAssertEqual(driverSettings.authentication, .auto(username: "u@x", password: "p:w"))
        XCTAssertEqual(driverSettings.authenticationSource, "admin")
    }

    func testSanitizingURICredentialsAndQueryAtSign() {
        let withQueryAt = ConnectionURLParser.extractCredentials(fromURI: "mongodb+srv://cluster0.example.net/db?appName=test@prod")
        XCTAssertEqual(withQueryAt.uri, "mongodb+srv://cluster0.example.net/db?appName=test@prod")
        XCTAssertEqual(withQueryAt.username, "")
        XCTAssertEqual(withQueryAt.password, "")

        let legacy = ConnectionConfig(kind: .mongodb, uri: "mongodb://admin:s3cr@t@h1:27017,h2:27017/app?replicaSet=rs0")
        let clean = ConnectionURLParser.sanitizingURICredentials(legacy)
        XCTAssertEqual(clean.uri, "mongodb://h1:27017,h2:27017/app?replicaSet=rs0")
        XCTAssertEqual(clean.username, "admin")
        XCTAssertEqual(clean.password, "s3cr@t")
        XCTAssertFalse(legacy.displayName.contains("s3cr@t"))
        XCTAssertFalse(ConnectionURLParser.url(for: legacy, includePassword: false).contains("s3cr@t"))
    }
}

final class ReadOnlyDriverTests: XCTestCase {
    func testMongoReadOnlyBlocksWriteCommandsAndKill() async {
        let driver = MongoDriver(config: ConnectionConfig(kind: .mongodb, readOnly: true))
        do {
            _ = try await driver.execute("db.runCommand({ dropDatabase: 1 })", database: "test", schema: nil, maxRows: 10)
            XCTFail("Expected read-only error")
        } catch let e as ScriptError {
            XCTAssertTrue(e.message.contains("read-only") || e.message.contains("只读"), e.message)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        do {
            try await driver.killProcess("42")
            XCTFail("Expected read-only error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("read-only") || error.localizedDescription.contains("只读"))
        }
    }

    func testSQLReadOnlyBlocksKill() async {
        let pg = PostgresDriver(config: ConnectionConfig(kind: .postgres, readOnly: true))
        do {
            try await pg.killProcess("123")
            XCTFail("Expected read-only error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("read-only") || error.localizedDescription.contains("只读"))
        }
        let my = MySQLDriver(config: ConnectionConfig(kind: .mysql, readOnly: true))
        do {
            try await my.killProcess("123")
            XCTFail("Expected read-only error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("read-only") || error.localizedDescription.contains("只读"))
        }
    }
}

final class SQLSchemaBuilderTests: XCTestCase {
    func testCreateTablePostgresAndMySQL() {
        let pgDraft = TableDraft(
            name: "items",
            columns: [
                ColumnDraft(name: "id", dataType: "bigserial", nullable: false, isPrimaryKey: true),
                ColumnDraft(name: "title", dataType: "text", nullable: false, defaultValue: "'untitled'", comment: "Item title"),
                ColumnDraft(name: "price", dataType: "numeric(10,2)", nullable: true),
            ],
            comment: "Catalog items"
        )
        let pgStmts = SQLSchemaBuilder.createTable(pgDraft, database: "shop", schema: "public", dialect: .postgres)
        XCTAssertEqual(pgStmts.count, 3)
        XCTAssertTrue(pgStmts[0].contains("CREATE TABLE \"public\".\"items\""))
        XCTAssertTrue(pgStmts[0].contains("\"title\" text NOT NULL DEFAULT 'untitled'"))
        XCTAssertTrue(pgStmts[0].contains("PRIMARY KEY (\"id\")"))
        XCTAssertEqual(pgStmts[1], "COMMENT ON TABLE \"public\".\"items\" IS 'Catalog items'")
        XCTAssertEqual(pgStmts[2], "COMMENT ON COLUMN \"public\".\"items\".\"title\" IS 'Item title'")

        let myDraft = TableDraft(
            name: "items",
            columns: [
                ColumnDraft(name: "id", dataType: "BIGINT", nullable: false, isPrimaryKey: true, autoIncrement: true),
                ColumnDraft(name: "title", dataType: "VARCHAR(100)", nullable: false, comment: "Item title"),
            ],
            comment: "Catalog items"
        )
        let myStmts = SQLSchemaBuilder.createTable(myDraft, database: "shop", schema: nil, dialect: .mysql)
        XCTAssertEqual(myStmts.count, 1)
        XCTAssertTrue(myStmts[0].contains("CREATE TABLE `shop`.`items`"))
        XCTAssertTrue(myStmts[0].contains("`id` BIGINT NOT NULL AUTO_INCREMENT"))
        XCTAssertTrue(myStmts[0].contains("`title` VARCHAR(100) NOT NULL COMMENT 'Item title'"))
        XCTAssertTrue(myStmts[0].contains("PRIMARY KEY (`id`)"))
        XCTAssertTrue(myStmts[0].contains("COMMENT='Catalog items'"))
    }

    func testAlterColumnPostgresGeneratesOnlyChanges() {
        let ref = TableRef(database: "shop", schema: "public", name: "users", kind: .table)
        let old = ColumnInfo(name: "name", dataType: "varchar(50)", nullable: true, defaultValue: "'anon'::text", isPrimaryKey: false, extra: "", comment: "Old")
        var unchanged = ColumnDraft.from(old, dialect: .postgres)
        XCTAssertEqual(SQLSchemaBuilder.alterColumn(from: old, to: unchanged, table: ref, dialect: .postgres), [])

        unchanged.name = "full_name"
        unchanged.dataType = "varchar(200)"
        unchanged.nullable = false
        unchanged.defaultValue = ""
        unchanged.comment = "New"
        let stmts = SQLSchemaBuilder.alterColumn(from: old, to: unchanged, table: ref, dialect: .postgres)
        XCTAssertEqual(stmts, [
            "ALTER TABLE \"public\".\"users\" RENAME COLUMN \"name\" TO \"full_name\"",
            "ALTER TABLE \"public\".\"users\" ALTER COLUMN \"full_name\" TYPE varchar(200)",
            "ALTER TABLE \"public\".\"users\" ALTER COLUMN \"full_name\" SET NOT NULL",
            "ALTER TABLE \"public\".\"users\" ALTER COLUMN \"full_name\" DROP DEFAULT",
            "COMMENT ON COLUMN \"public\".\"users\".\"full_name\" IS 'New'",
        ])
    }

    func testAlterColumnMySQLFormatsDefaultAndExtra() {
        let ref = TableRef(database: "shop", schema: nil, name: "users", kind: .table)
        let oldStr = ColumnInfo(name: "status", dataType: "varchar(20)", nullable: false, defaultValue: "active", isPrimaryKey: false, extra: "", comment: "")
        var draft = ColumnDraft.from(oldStr, dialect: .mysql)
        XCTAssertEqual(draft.defaultValue, "'active'")
        XCTAssertEqual(SQLSchemaBuilder.alterColumn(from: oldStr, to: draft, table: ref, dialect: .mysql), [])

        draft.dataType = "varchar(40)"
        draft.comment = "Account status"
        XCTAssertEqual(
            SQLSchemaBuilder.alterColumn(from: oldStr, to: draft, table: ref, dialect: .mysql),
            ["ALTER TABLE `shop`.`users` MODIFY COLUMN `status` varchar(40) NOT NULL DEFAULT 'active' COMMENT 'Account status'"]
        )

        let oldTS = ColumnInfo(name: "updated_at", dataType: "timestamp", nullable: false, defaultValue: "CURRENT_TIMESTAMP", extra: "DEFAULT_GENERATED on update CURRENT_TIMESTAMP")
        var tsDraft = ColumnDraft.from(oldTS, dialect: .mysql)
        XCTAssertEqual(tsDraft.defaultValue, "CURRENT_TIMESTAMP")
        tsDraft.name = "modified_at"
        let tsSQL = SQLSchemaBuilder.alterColumn(from: oldTS, to: tsDraft, table: ref, dialect: .mysql)
        XCTAssertEqual(tsSQL, ["ALTER TABLE `shop`.`users` CHANGE COLUMN `updated_at` `modified_at` timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP on update CURRENT_TIMESTAMP"])
    }

    func testIndexesForeignKeysRenameAndSchemas() {
        let pgRef = TableRef(database: "shop", schema: "app", name: "orders", kind: .table)
        XCTAssertEqual(
            SQLSchemaBuilder.createIndex(IndexDraft(name: "", columns: ["user_id", "created_at"], isUnique: true, method: "btree"), table: pgRef, dialect: .postgres),
            ["CREATE UNIQUE INDEX \"idx_orders_user_id_created_at\" ON \"app\".\"orders\" USING btree (\"user_id\", \"created_at\")"]
        )
        let regularIdx = IndexInfo(name: "idx_age", columns: ["age"], isUnique: false, isPrimary: false, isConstraint: false)
        let constraintIdx = IndexInfo(name: "orders_code_key", columns: ["code"], isUnique: true, isPrimary: false, isConstraint: true)
        XCTAssertEqual(SQLSchemaBuilder.dropIndex(regularIdx, table: pgRef, dialect: .postgres), ["DROP INDEX \"app\".\"idx_age\""])
        XCTAssertEqual(SQLSchemaBuilder.dropIndex(constraintIdx, table: pgRef, dialect: .postgres), ["ALTER TABLE \"app\".\"orders\" DROP CONSTRAINT \"orders_code_key\""])

        let fk = ForeignKeyDraft(name: "", columns: ["user_id"], referencedTable: "users", referencedColumns: ["id"], onUpdate: "NO ACTION", onDelete: "CASCADE")
        XCTAssertEqual(
            SQLSchemaBuilder.addForeignKey(fk, table: pgRef, dialect: .postgres),
            ["ALTER TABLE \"app\".\"orders\" ADD CONSTRAINT \"fk_orders_user_id\" FOREIGN KEY (\"user_id\") REFERENCES \"app\".\"users\" (\"id\") ON DELETE CASCADE"]
        )
        XCTAssertEqual(
            SQLSchemaBuilder.dropForeignKey(ForeignKeyInfo(name: "fk_orders_user_id", columns: ["user_id"], referencedTable: "users", referencedColumns: ["id"]), table: pgRef, dialect: .postgres),
            ["ALTER TABLE \"app\".\"orders\" DROP CONSTRAINT \"fk_orders_user_id\""]
        )

        let myRef = TableRef(database: "shop", schema: nil, name: "orders", kind: .table)
        XCTAssertEqual(SQLSchemaBuilder.dropIndex(regularIdx, table: myRef, dialect: .mysql), ["DROP INDEX `idx_age` ON `shop`.`orders`"])
        XCTAssertEqual(SQLSchemaBuilder.dropForeignKey(ForeignKeyInfo(name: "fk_u", columns: ["user_id"], referencedTable: "users", referencedColumns: ["id"]), table: myRef, dialect: .mysql), ["ALTER TABLE `shop`.`orders` DROP FOREIGN KEY `fk_u`"])
        XCTAssertEqual(SQLSchemaBuilder.renameObject(pgRef, to: "orders_v2", dialect: .postgres), ["ALTER TABLE \"app\".\"orders\" RENAME TO \"orders_v2\""])
        XCTAssertEqual(SQLSchemaBuilder.renameObject(myRef, to: "orders_v2", dialect: .mysql), ["RENAME TABLE `shop`.`orders` TO `shop`.`orders_v2`"])
        XCTAssertEqual(SQLSchemaBuilder.createSchema("analytics", dialect: .postgres), ["CREATE SCHEMA \"analytics\""])
        XCTAssertEqual(SQLSchemaBuilder.dropSchema("analytics", dialect: .postgres), ["DROP SCHEMA \"analytics\""])

        // SQLite & ClickHouse DDL
        let sqDraft = TableDraft(name: "notes", columns: [
            SQLSchemaBuilder.defaultPrimaryKeyColumn(for: .sqlite),
            ColumnDraft(name: "body", dataType: "TEXT", nullable: false),
        ])
        let sqCreate = SQLSchemaBuilder.createTable(sqDraft, database: "main", schema: nil, dialect: .sqlite)
        XCTAssertTrue(sqCreate[0].contains("\"id\" INTEGER PRIMARY KEY AUTOINCREMENT"))

        let chDraft = TableDraft(name: "events", columns: [
            ColumnDraft(name: "id", dataType: "UInt64", nullable: false, isPrimaryKey: true),
            ColumnDraft(name: "payload", dataType: "String", nullable: true, comment: "raw json"),
        ])
        let chCreate = SQLSchemaBuilder.createTable(chDraft, database: "analytics", schema: nil, dialect: .clickhouse)
        XCTAssertTrue(chCreate[0].contains("`payload` Nullable(String) COMMENT 'raw json'"))
        XCTAssertTrue(chCreate[0].contains("ENGINE = MergeTree()"))
        XCTAssertTrue(chCreate[0].contains("ORDER BY (`id`)"))
    }
}

final class SQLiteDriverTests: XCTestCase {
    func testEndToEndSQLiteCRUDAndSchema() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wedb-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let driver = SQLiteDriver(config: ConnectionConfig(name: "tmp", kind: .sqlite, host: "", port: 0, database: tmp.path))
        try await driver.connect()
        let ver = try await driver.serverVersion()
        XCTAssertTrue(ver.hasPrefix("SQLite "))
        let dbs = try await driver.databases()
        XCTAssertTrue(dbs.contains("main"))

        let createSQL = SQLSchemaBuilder.createTable(
            TableDraft(name: "products", columns: [
                SQLSchemaBuilder.defaultPrimaryKeyColumn(for: .sqlite),
                ColumnDraft(name: "sku", dataType: "TEXT", nullable: false),
                ColumnDraft(name: "price", dataType: "REAL", nullable: true, defaultValue: "0"),
            ]),
            database: "main",
            schema: nil,
            dialect: .sqlite
        )
        try await driver.applyDDL(createSQL, database: "main")

        let objs = try await driver.objects(in: "main", schema: nil)
        XCTAssertEqual(objs.map(\.name), ["products"])

        let ref = TableRef(database: "main", schema: nil, name: "products", kind: .table)
        let st = try await driver.structure(of: ref)
        XCTAssertEqual(st.columns.map(\.name), ["id", "sku", "price"])
        XCTAssertEqual(st.primaryKey, ["id"])
        XCTAssertTrue(st.ddl.contains("CREATE TABLE"))

        let edits = SQLChangeBuilder.statements(for: [
            .insert(values: ["sku": "SKU-1", "price": "19.5"]),
            .insert(values: ["sku": "SKU-2", "price": nil]),
        ], table: ref, columnOrder: ["id", "sku", "price"], dialect: .sqlite)
        let inserted = try await driver.runInTransaction(edits, database: "main")
        XCTAssertEqual(inserted, 2)

        let page = try await driver.fetch(ref, page: PageRequest(offset: 0, limit: 10, filter: "", sort: [SortKey(column: "id", ascending: true)]))
        XCTAssertEqual(page.rows.count, 2)
        XCTAssertEqual(page.rows[0][1], "SKU-1")
        XCTAssertNil(page.rows[1][2])
        let filteredCount = try await driver.count(ref, filter: "sku = 'SKU-1'")
        XCTAssertEqual(filteredCount, 1)

        // Add column, rename column, create index, drop index, rename table
        try await driver.applyDDL(SQLSchemaBuilder.addColumn(ColumnDraft(name: "note", dataType: "TEXT", nullable: true), table: ref, dialect: .sqlite), database: "main")
        let st2 = try await driver.structure(of: ref)
        XCTAssertTrue(st2.columns.map(\.name).contains("note"))

        try await driver.applyDDL(SQLSchemaBuilder.createIndex(IndexDraft(name: "idx_sku", columns: ["sku"], isUnique: true), table: ref, dialect: .sqlite), database: "main")
        let st3 = try await driver.structure(of: ref)
        XCTAssertTrue(st3.indexes.contains { $0.name == "idx_sku" && $0.isUnique })

        let execRes = try await driver.execute("SELECT sku FROM products ORDER BY id; SELECT count(*) AS total FROM products;", database: "main", schema: nil, maxRows: 1)
        XCTAssertEqual(execRes.count, 2)
        XCTAssertTrue(execRes[0].isTruncated)
        XCTAssertEqual(execRes[1].rows.first?.first, "2")
        await driver.disconnect()

        // Read-only mode blocks writes
        let ro = SQLiteDriver(config: ConnectionConfig(name: "ro", kind: .sqlite, host: "", port: 0, database: tmp.path, readOnly: true))
        try await ro.connect()
        do {
            _ = try await ro.execute("DELETE FROM products", database: "main", schema: nil, maxRows: 10)
            XCTFail("Expected read-only failure")
        } catch {
            // SQLite query_only prevents writes
        }
        await ro.disconnect()
    }
}

final class MultiEngineParserTests: XCTestCase {
    func testNewURLSchemes() {
        let ma = ConnectionURLParser.parse("mariadb://root:pw@127.0.0.1:3306/app")
        XCTAssertEqual(ma?.kind, .mariadb)
        XCTAssertEqual(ConnectionURLParser.url(for: ma!, includePassword: false), "mariadb://root@127.0.0.1:3306/app")

        let sq = ConnectionURLParser.parse("sqlite:///tmp/demo.db")
        XCTAssertEqual(sq?.kind, .sqlite)
        XCTAssertEqual(sq?.database, "/tmp/demo.db")
        XCTAssertEqual(ConnectionURLParser.url(for: sq!, includePassword: false), "sqlite:///tmp/demo.db")

        let ch = ConnectionURLParser.parse("clickhouses://default:pw@ch.example.com/analytics")
        XCTAssertEqual(ch?.kind, .clickhouse)
        XCTAssertEqual(ch?.port, 8443)
        XCTAssertEqual(ch?.sslMode, .require)

        let rd = ConnectionURLParser.parse("rediss://:secret@redis.example.com:6380/2")
        XCTAssertEqual(rd?.kind, .redis)
        XCTAssertEqual(rd?.port, 6380)
        XCTAssertEqual(rd?.database, "2")
        XCTAssertEqual(rd?.sslMode, .require)

        let es = ConnectionURLParser.parse("es+https://elastic:pw@es.example.com:9200")
        XCTAssertEqual(es?.kind, .elasticsearch)
        XCTAssertEqual(es?.sslMode, .require)
    }

    func testRedisRESPAndCommandParser() throws {
        var buf = ByteBufferAllocator().buffer(capacity: 64)
        RESPCodec.encodeCommand(["SET", "greeting", "hello world"], into: &buf)
        let encoded = buf.getString(at: 0, length: buf.readableBytes)
        XCTAssertEqual(encoded, "*3\r\n$3\r\nSET\r\n$8\r\ngreeting\r\n$11\r\nhello world\r\n")

        var replyBuf = ByteBufferAllocator().buffer(capacity: 64)
        replyBuf.writeString("*3\r\n+OK\r\n:42\r\n$-1\r\n")
        let decoded = try RESPCodec.decode(from: &replyBuf)
        XCTAssertEqual(decoded, .array([.simpleString("OK"), .integer(42), .null]))

        let cmds = try RedisCommandParser.parseScript("""
        # comment
        SET "user:1" "hello \\"world\\""
        HGETALL user:1
        """)
        XCTAssertEqual(cmds.count, 2)
        XCTAssertEqual(cmds[0].args, ["SET", "user:1", "hello \"world\""])
        XCTAssertFalse(RedisCommandParser.isReadOnlyCommand(cmds[0].args))
        XCTAssertTrue(RedisCommandParser.isReadOnlyCommand(cmds[1].args))
        XCTAssertFalse(RedisCommandParser.isReadOnlyCommand(["CLIENT", "KILL", "ID", "1"]))
        XCTAssertTrue(RedisCommandParser.isReadOnlyCommand(["CLIENT", "LIST"]))
    }

    func testClickHouseJSONCompactParsing() throws {
        let json = """
        {"meta":[{"name":"id","type":"UInt64"},{"name":"ok","type":"Bool"},{"name":"note","type":"Nullable(String)"}],"data":[[1,true,null],[2,false,"hi"]]}
        """
        let res = try ClickHouseDriver.parseJSONCompact(Data(json.utf8), statement: "SELECT 1", duration: 0.01, summaryHeader: nil)
        XCTAssertEqual(res.columns.map(\.name), ["id", "ok", "note"])
        XCTAssertEqual(res.rows.count, 2)
        XCTAssertEqual(res.rows[0], ["1", "true", nil])
        XCTAssertEqual(res.rows[1], ["2", "false", "hi"])
    }

    func testElasticsearchRequestAndSearchParsing() throws {
        let reqs = try ESRequestParser.parseScript("""
        // search products
        GET /products/_search
        {
          "query": { "match_all": {} }
        }

        DELETE /products
        """)
        XCTAssertEqual(reqs.count, 2)
        XCTAssertEqual(reqs[0].method, "GET")
        XCTAssertEqual(reqs[0].path, "/products/_search")
        XCTAssertTrue(ESRequestParser.isReadOnly(reqs[0]))
        XCTAssertFalse(ESRequestParser.isReadOnly(reqs[1]))
        XCTAssertTrue(ESRequestParser.isReadOnly(ESRequest(method: "POST", path: "/products/_search")))
        XCTAssertFalse(ESRequestParser.isReadOnly(ESRequest(method: "POST", path: "/products/_doc")))

        let searchPayload: [String: Any] = [
            "hits": [
                "hits": [
                    ["_id": "abc", "_score": 1.5, "_source": ["title": "Book", "price": 20]],
                ],
            ],
        ]
        let res = ElasticsearchDriver.searchResult(from: searchPayload, statement: "GET /products/_search", duration: 0.02)
        XCTAssertEqual(res.columns.map(\.name), ["_id", "_score", "price", "title"])
        XCTAssertEqual(res.rows, [["abc", "1.5", "20", "Book"]])
        XCTAssertEqual(res.documents?.count, 1)
    }
}

final class BackupSupportTests: XCTestCase {
    func testSQLBackupLiteralFormattingAndGeneratedFlags() {
        // PostgreSQL
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral(nil, columnType: "text", dialect: .postgres), "NULL")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("true", columnType: "bool", dialect: .postgres), "TRUE")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("false", columnType: "boolean", dialect: .postgres), "FALSE")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("42", columnType: "int4", dialect: .postgres), "42")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("-3.14", columnType: "numeric(10,2)", dialect: .postgres), "-3.14")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("NaN", columnType: "float8", dialect: .postgres), "'NaN'")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("Infinity", columnType: "float8", dialect: .postgres), "'Infinity'")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("O'Reilly", columnType: "text", dialect: .postgres), "'O''Reilly'")

        // MySQL
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("0xDEADBEEF", columnType: "blob", dialect: .mysql), "0xDEADBEEF")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("0xDEADBEEF", columnType: "varchar(32)", dialect: .mysql), "'0xDEADBEEF'")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("1", columnType: "bit(1)", dialect: .mysql), "1")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("a\\b\nc", columnType: "text", dialect: .mysql), "'a\\\\b\\nc'")

        // ClickHouse
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("100", columnType: "Nullable(UInt64)", dialect: .clickhouse), "100")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("true", columnType: "Nullable(Bool)", dialect: .clickhouse), "true")
        XCTAssertEqual(SQLBackupFormatter.sqlLiteral("hello", columnType: "LowCardinality(String)", dialect: .clickhouse), "'hello'")

        // Generated vs Identity columns
        let genCol = ColumnInfo(name: "full_name", dataType: "text", extra: "GENERATED ALWAYS AS (a || b) STORED")
        let idCol = ColumnInfo(name: "id", dataType: "bigint", extra: "GENERATED ALWAYS AS IDENTITY")
        XCTAssertTrue(SQLBackupFormatter.isComputedGenerated(genCol))
        XCTAssertFalse(SQLBackupFormatter.isComputedGenerated(idCol))
        XCTAssertTrue(SQLBackupFormatter.isAlwaysIdentity(idCol))

        let insertSQL = SQLBackupFormatter.multiRowInsert(
            tableName: "\"public\".\"items\"",
            columns: [ResultColumn(name: "id", typeName: "int8"), ResultColumn(name: "name", typeName: "text")],
            rows: [["1", "A"], ["2", "B"]],
            dialect: .postgres,
            overridingSystemValue: true
        )
        XCTAssertTrue(insertSQL.contains("OVERRIDING SYSTEM VALUE VALUES"))
        XCTAssertTrue(insertSQL.contains("  (1, 'A'),\n  (2, 'B');"))
    }

    func testTopologicalTableOrdering() {
        let categories = TableRef(database: "app", schema: "public", name: "categories", kind: .table)
        let products = TableRef(database: "app", schema: "public", name: "products", kind: .table)
        let orderItems = TableRef(database: "app", schema: "public", name: "order_items", kind: .table)

        let structures: [TableRef: TableStructure] = [
            orderItems: TableStructure(foreignKeys: [
                ForeignKeyInfo(name: "fk_prod", columns: ["product_id"], referencedTable: "products", referencedColumns: ["id"]),
            ]),
            products: TableStructure(foreignKeys: [
                ForeignKeyInfo(name: "fk_cat", columns: ["category_id"], referencedTable: "public.categories", referencedColumns: ["id"]),
            ]),
            categories: TableStructure(),
        ]

        let sorted = SQLBackupFormatter.topologicalSortTables([orderItems, products, categories], structures: structures)
        XCTAssertEqual(sorted.map(\.name), ["categories", "products", "order_items"])

        // Cycle resilience: should still return all tables without hanging
        let a = TableRef(database: "app", schema: nil, name: "a", kind: .table)
        let b = TableRef(database: "app", schema: nil, name: "b", kind: .table)
        let cyclic: [TableRef: TableStructure] = [
            a: TableStructure(foreignKeys: [ForeignKeyInfo(name: "fk_ab", columns: ["b_id"], referencedTable: "b", referencedColumns: ["id"])]),
            b: TableStructure(foreignKeys: [ForeignKeyInfo(name: "fk_ba", columns: ["a_id"], referencedTable: "a", referencedColumns: ["id"])]),
        ]
        let cycSorted = SQLBackupFormatter.topologicalSortTables([a, b], structures: cyclic)
        XCTAssertEqual(Set(cycSorted.map(\.name)), Set(["a", "b"]))
    }

    func testCompactExtendedJSONRoundTrip() throws {
        let oid = ObjectId()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let doc: Document = [
            "_id": oid,
            "count": Int(9_007_199_254_740_993),
            "created": date,
            "label": "line1\nline2",
            "active": true,
        ]
        let compact = BSONText.extendedJSON(doc, pretty: false)
        XCTAssertFalse(compact.contains("\n"))
        let parsed = try ShellParser.parseDocument(compact)
        XCTAssertEqual(parsed["_id"] as? ObjectId, oid)
        XCTAssertEqual(parsed["count"] as? Int, 9_007_199_254_740_993)
        XCTAssertEqual(parsed["label"] as? String, "line1\nline2")
        XCTAssertEqual(parsed["active"] as? Bool, true)
    }

    func testRedisQuoteArgHandlesHashCommentChar() throws {
        let quoted = RedisCommandParser.quoteArg("#channel:1")
        XCTAssertEqual(quoted, "\"#channel:1\"")
        let tokens = try RedisCommandParser.tokenize("SET \(quoted) \"value #2\"")
        XCTAssertEqual(tokens, ["SET", "#channel:1", "value #2"])
    }

    func testSQLiteSQLGzipAndBinaryBackupRestoreEndToEnd() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wedb-backup-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcDBURL = dir.appendingPathComponent("source.sqlite")
        let sqlURL = dir.appendingPathComponent("dump.sql")
        let gzURL = dir.appendingPathComponent("dump.sql.gz")
        let binURL = dir.appendingPathComponent("snapshot.sqlite")
        let restoredSQLURL = dir.appendingPathComponent("restored_sql.sqlite")
        let restoredGzURL = dir.appendingPathComponent("restored_gz.sqlite")
        let restoredBinURL = dir.appendingPathComponent("restored_bin.sqlite")

        let src = SQLiteDriver(config: ConnectionConfig(name: "src", kind: .sqlite, host: "", port: 0, database: srcDBURL.path))
        try await src.connect()
        _ = try await src.execute("""
            CREATE TABLE categories (
                id INTEGER PRIMARY KEY,
                name TEXT NOT NULL
            );
            CREATE TABLE products (
                id INTEGER PRIMARY KEY,
                category_id INTEGER NOT NULL REFERENCES categories(id),
                title TEXT NOT NULL,
                note TEXT,
                payload BLOB
            );
            CREATE INDEX idx_products_cat ON products(category_id);
            CREATE VIEW v_product_names AS SELECT p.id, p.title, c.name AS category FROM products p JOIN categories c ON c.id = p.category_id;
            INSERT INTO categories (id, name) VALUES (1, 'Books'), (2, 'Tools');
            INSERT INTO products (id, category_id, title, note, payload) VALUES
                (10, 1, 'O''Reilly Guide', 'Line 1\nLine 2', X'DEADBEEF'),
                (11, 2, 'Wrench', NULL, NULL);
            """, database: "main", schema: nil, maxRows: 100)

        // 1. Plain SQL backup & restore
        let sqlOpts = BackupOptions(database: "main", format: .sql, compress: false, includeStructure: true, includeData: true, includeDrop: true, wrapInTransaction: true)
        let sqlSummary = try await BackupService.backup(driver: src, options: sqlOpts, to: sqlURL)
        XCTAssertEqual(sqlSummary.objectsCount, 3) // 2 tables + 1 view
        XCTAssertEqual(sqlSummary.recordsCount, 4) // 2 categories + 2 products
        XCTAssertGreaterThan(sqlSummary.bytesWritten, 0)

        let dumpText = try String(contentsOf: sqlURL, encoding: .utf8)
        let catRange = dumpText.range(of: "-- Table: categories")
        let prodRange = dumpText.range(of: "-- Table: products")
        XCTAssertNotNil(catRange)
        XCTAssertNotNil(prodRange)
        if let c = catRange, let p = prodRange {
            XCTAssertTrue(c.lowerBound < p.lowerBound, "Parent table categories must precede child table products")
        }
        XCTAssertTrue(dumpText.contains("X'DEADBEEF'"))
        XCTAssertTrue(dumpText.contains("CREATE VIEW"))

        let dstSQL = SQLiteDriver(config: ConnectionConfig(name: "dstSQL", kind: .sqlite, host: "", port: 0, database: restoredSQLURL.path))
        try await dstSQL.connect()
        let restoreSQLSummary = try await BackupService.restore(driver: dstSQL, from: sqlURL, options: RestoreOptions(database: "main"))
        XCTAssertTrue(restoreSQLSummary.errors.isEmpty)
        let restoredRows = try await dstSQL.execute("SELECT id, title, note, payload FROM products ORDER BY id", database: "main", schema: nil, maxRows: 10).first?.rows
        XCTAssertEqual(restoredRows?.count, 2)
        XCTAssertEqual(restoredRows?[0], ["10", "O'Reilly Guide", "Line 1\nLine 2", "X'DEADBEEF'"])
        XCTAssertEqual(restoredRows?[1], ["11", "Wrench", nil, nil])
        let viewRows = try await dstSQL.execute("SELECT title, category FROM v_product_names ORDER BY id", database: "main", schema: nil, maxRows: 10).first?.rows
        XCTAssertEqual(viewRows, [["O'Reilly Guide", "Books"], ["Wrench", "Tools"]])
        await dstSQL.disconnect()

        // 2. Gzip-compressed SQL backup & restore
        let gzOpts = BackupOptions(database: "main", format: .sql, compress: true, includeStructure: true, includeData: true)
        let gzSummary = try await BackupService.backup(driver: src, options: gzOpts, to: gzURL)
        XCTAssertTrue(gzSummary.compressed)
        if case .sql(let compressed) = BackupService.detectBackupFile(url: gzURL, kind: .sqlite) {
            XCTAssertTrue(compressed)
        } else {
            XCTFail("Expected gzipped SQL detection")
        }

        let dstGz = SQLiteDriver(config: ConnectionConfig(name: "dstGz", kind: .sqlite, host: "", port: 0, database: restoredGzURL.path))
        try await dstGz.connect()
        _ = try await BackupService.restore(driver: dstGz, from: gzURL, options: RestoreOptions(database: "main"))
        let gzCount = try await dstGz.count(TableRef(database: "main", schema: nil, name: "products", kind: .table), filter: "")
        XCTAssertEqual(gzCount, 2)
        await dstGz.disconnect()

        // 3. Native SQLite online binary backup & restore
        let binOpts = BackupOptions(database: "main", format: .sqliteBinary)
        let binSummary = try await BackupService.backup(driver: src, options: binOpts, to: binURL)
        XCTAssertGreaterThan(binSummary.bytesWritten, 0)
        XCTAssertTrue(SQLiteDriver.isSQLiteFile(binURL))
        if case .sqliteBinary = BackupService.detectBackupFile(url: binURL, kind: .sqlite) {
            // ok
        } else {
            XCTFail("Expected SQLite binary detection")
        }

        let dstBin = SQLiteDriver(config: ConnectionConfig(name: "dstBin", kind: .sqlite, host: "", port: 0, database: restoredBinURL.path))
        try await dstBin.connect()
        _ = try await BackupService.restore(driver: dstBin, from: binURL, options: RestoreOptions(database: "main"))
        let binCount = try await dstBin.count(TableRef(database: "main", schema: nil, name: "products", kind: .table), filter: "")
        XCTAssertEqual(binCount, 2)
        await dstBin.disconnect()

        // 4. Selective single-table backup
        let singleURL = dir.appendingPathComponent("categories_only.sql")
        let singleOpts = BackupOptions(
            database: "main",
            objects: [DBObject(name: "categories", kind: .table)],
            format: .sql,
            includeStructure: true,
            includeData: true
        )
        let singleSummary = try await BackupService.backup(driver: src, options: singleOpts, to: singleURL)
        XCTAssertEqual(singleSummary.objectsCount, 1)
        XCTAssertEqual(singleSummary.recordsCount, 2)
        let singleText = try String(contentsOf: singleURL, encoding: .utf8)
        XCTAssertTrue(singleText.contains("categories"))
        XCTAssertFalse(singleText.contains("CREATE TABLE products"))

        await src.disconnect()

        // 5. Read-only connection blocks restore
        let ro = SQLiteDriver(config: ConnectionConfig(name: "ro", kind: .sqlite, host: "", port: 0, database: srcDBURL.path, readOnly: true))
        try await ro.connect()
        do {
            _ = try await BackupService.restore(driver: ro, from: sqlURL, options: RestoreOptions(database: "main"))
            XCTFail("Expected read-only restore failure")
        } catch {
            // expected
        }
        await ro.disconnect()
    }
}
