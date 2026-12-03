import CLibPQ
import Foundation

struct SAPostgresProfile: Codable, Hashable {
    var host = "localhost"
    var port = "5432"
    var user = NSUserName()
    var database = ""
    var verifyTLS = true

    var name: String?

    var label: String {
        if let name, !name.isEmpty { return name }
        return "\(user)@\(host):\(port)/\(database)"
    }

    var keychainAccount: String {
        // Scoping by the full endpoint keeps a favorite edit from forwarding the old password.
        [user, host, port, database, verifyTLS ? "verify-full" : "disable"]
            .map { Data($0.utf8).base64EncodedString() }.joined(separator: ":")
    }
}

struct SAPostgresResult {
    let id = UUID()
    var columns: [String] = []
    var rows: [[String?]] = []
    var command = ""
    var total = 0
}

struct SAPostgresError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// All connection operations run on the window's serial queue. Cancellation has its own handle.
final class SAPostgresSession {
    private var connection: OpaquePointer?
    private let cancelLock = NSLock()
    private var cancelHandle: OpaquePointer?

    deinit { if let connection { PQfinish(connection) } }

    func connect(_ profile: SAPostgresProfile, password: String, rootCA: URL? = nil) throws {
        var parameters = [
            ("host", profile.host), ("port", profile.port), ("user", profile.user),
            ("dbname", profile.database.isEmpty ? "postgres" : profile.database),
            ("password", password), ("connect_timeout", "10"), ("client_encoding", "UTF8"),
            ("application_name", "Sequel Ace Dual"),
            ("sslmode", profile.verifyTLS ? "verify-full" : "disable")
        ]
        if profile.verifyTLS { parameters.append(("sslrootcert", rootCA?.path ?? "/etc/ssl/cert.pem")) }
        let keys = parameters.map { strdup($0.0) }
        let values = parameters.map { strdup($0.1) }
        defer {
            keys.forEach { free($0) }
            values.forEach { free($0) }
        }
        let keyList = keys.map { $0.map { UnsafePointer($0) } } + [nil]
        let valueList = values.map { $0.map { UnsafePointer($0) } } + [nil]
        let scoped = rootCA?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { rootCA?.stopAccessingSecurityScopedResource() } }
        guard let next = PQconnectdbParams(keyList, valueList, 0) else {
            throw SAPostgresError(message: NSLocalizedString("Could not allocate a PostgreSQL connection.", comment: "libpq allocation failed"))
        }
        guard PQstatus(next) == CONNECTION_OK else {
            let error = SAPostgresError(message: String(cString: PQerrorMessage(next)))
            PQfinish(next)
            throw error
        }
        if let connection { PQfinish(connection) }
        connection = next
    }

    static func identifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    func cancel() {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        guard let cancelHandle else { return }
        var error = [CChar](repeating: 0, count: 256)
        _ = PQcancel(cancelHandle, &error, Int32(error.count))
    }

    /// Extended protocol accepts a single statement and keeps NUMERIC, bytea, and custom types in server text format.
    func execute(_ sql: String, displayLimit: Int = 1000) throws -> SAPostgresResult {
        guard let connection, PQstatus(connection) == CONNECTION_OK else {
            throw SAPostgresError(message: NSLocalizedString("PostgreSQL connection is closed.", comment: "SQL execution error"))
        }
        guard PQsendQueryParams(connection, sql, 0, nil, nil, nil, nil, 0) == 1 else {
            throw SAPostgresError(message: String(cString: PQerrorMessage(connection)))
        }
        _ = PQsetSingleRowMode(connection)
        cancelLock.lock()
        cancelHandle = PQgetCancel(connection)
        cancelLock.unlock()
        defer {
            cancelLock.lock()
            if let cancelHandle { PQfreeCancel(cancelHandle) }
            cancelHandle = nil
            cancelLock.unlock()
        }
        var output = SAPostgresResult()
        var failure: SAPostgresError?
        while let result = PQgetResult(connection) {
            defer { PQclear(result) }
            switch PQresultStatus(result) {
            case PGRES_SINGLE_TUPLE, PGRES_TUPLES_OK, PGRES_COMMAND_OK, PGRES_EMPTY_QUERY:
                let fields = 0..<PQnfields(result)
                if output.columns.isEmpty { output.columns = fields.map { String(cString: PQfname(result, $0)) } }
                for row in 0..<PQntuples(result) {
                    if output.total < displayLimit {
                        output.rows.append(fields.map { field in
                            PQgetisnull(result, row, field) == 1 ? nil : String(cString: PQgetvalue(result, row, field))
                        })
                    }
                    output.total += 1
                }
                output.command = String(cString: PQcmdStatus(result))
            case PGRES_COPY_IN, PGRES_COPY_OUT, PGRES_COPY_BOTH:
                // COPY requires a separate protocol exchange. Closing also rolls back the incomplete transfer.
                PQfinish(connection)
                self.connection = nil
                throw SAPostgresError(message: NSLocalizedString("COPY streaming requires psql. Reconnect to continue.", comment: "COPY protocol unsupported"))
            default:
                failure = SAPostgresError(message: String(cString: PQresultErrorMessage(result)))
            }
        }
        if let failure { throw failure }
        guard PQstatus(connection) == CONNECTION_OK else {
            throw SAPostgresError(message: String(cString: PQerrorMessage(connection)))
        }
        return output
    }
}
