import XCTest

final class SAPostgresSessionTests: XCTestCase {
    func testLegacyFavoriteAndKeychainScope() throws {
        var local = try JSONDecoder().decode(SAPostgresProfile.self, from: Data(
            #"{"host":"localhost","port":"5432","user":"dbuser","database":"main","verifyTLS":false}"#.utf8))
        XCTAssertEqual(local.label, "dbuser@localhost:5432/main")
        let initialAccount = local.keychainAccount
        local.name = "Development"
        XCTAssertEqual(local.label, "Development")
        XCTAssertEqual(local.keychainAccount, initialAccount)
        local.host = "/private/production-tunnel"
        XCTAssertNotEqual(local.keychainAccount, initialAccount)
    }

    func testQuotedIdentifier() {
        XCTAssertEqual(SAPostgresSession.identifier("A\"B"), "\"A\"\"B\"")
    }

    func testLocalPostgreSQL() throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["SA_PG_TEST_PORT"] else { throw XCTSkip("Set SA_PG_TEST_PORT for a disposable PostgreSQL server") }
        var profile = SAPostgresProfile()
        profile.host = "127.0.0.1"
        profile.user = "postgres"
        profile.port = port
        let db = SAPostgresSession()
        XCTAssertThrowsError(try db.connect(profile, password: "")) // fixture certificate is outside the system trust store
        if let certificate = env["SA_PG_TEST_CA"] {
            let ca = URL(fileURLWithPath: certificate)
            try db.connect(profile, password: "", rootCA: ca)
            XCTAssertEqual(try db.execute("SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()").rows, [["t"]])
            var mismatch = profile
            mismatch.host = "localhost"
            XCTAssertThrowsError(try db.connect(mismatch, password: "", rootCA: ca))
        }
        profile.verifyTLS = false
        try db.connect(profile, password: "")
        XCTAssertEqual(try db.execute("SELECT current_database()").rows, [["postgres"]])
        _ = try db.execute("CREATE TEMP TABLE sample (n numeric, value text)")
        let rows = try db.execute(#"INSERT INTO sample VALUES (12345678901234567890.123400, 'a\b'), (NULL, '') RETURNING *"#)
        XCTAssertEqual(rows.rows, [["12345678901234567890.123400", #"a\b"#], [nil, ""]])
        XCTAssertEqual(try db.execute("UPDATE sample SET value = NULL RETURNING value").rows, [[nil], [nil]])
        let empty = try db.execute("SELECT n FROM sample WHERE false")
        XCTAssertEqual(empty.columns, ["n"])
        let limited = try db.execute("SELECT generate_series(1, 2000)")
        XCTAssertEqual(limited.rows.count, 1000)
        XCTAssertEqual(limited.total, 2000)
        profile.database = "absent_fixture_db"
        XCTAssertThrowsError(try db.connect(profile, password: ""))
        XCTAssertEqual(try db.execute("DELETE FROM sample RETURNING n").total, 2)
        profile.database = "postgres"
        try db.connect(profile, password: "")
        _ = try db.execute("CREATE TEMP TABLE sample (n int, value text)")
        _ = try db.execute("BEGIN")
        _ = try db.execute("INSERT INTO sample VALUES (1, 'test')")
        _ = try db.execute("ROLLBACK")
        XCTAssertEqual(try db.execute("SELECT count(*) FROM sample").rows, [["0"]])
    }
}
