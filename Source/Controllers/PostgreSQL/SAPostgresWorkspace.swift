import AppKit
import SwiftUI

private struct SARelation: Hashable {
    let schema: String
    let name: String
    var qualified: String { [schema, name].map(SAPostgresSession.identifier).joined(separator: ".") }
}

private struct SACatalog {
    let databases: [String]
    let relations: [SARelation]

    init(_ session: SAPostgresSession) throws {
        databases = try session.execute("""
            SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate
            AND has_database_privilege(datname, 'CONNECT') ORDER BY datname
            """, displayLimit: .max).rows.compactMap { $0[0] }
        relations = try session.execute("""
            SELECT n.nspname, c.relname FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r','p','v','m','f') AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
            AND has_schema_privilege(n.oid, 'USAGE') AND has_table_privilege(c.oid, 'SELECT')
            ORDER BY n.nspname, c.relname
            """, displayLimit: .max).rows.compactMap {
                guard let schema = $0[0], let name = $0[1] else { return nil }
                return SARelation(schema: schema, name: name)
            }
    }
}

private final class SAPostgresModel: ObservableObject {
    @Published var profile = SAPostgresProfile()
    @Published var password = ""
    @Published var rememberPassword = false
    private static let keychainService = "Sequel Ace Dual PostgreSQL"
    @Published var caFile: URL?
    @Published var sql = "SELECT current_database(), current_user;"
    @Published var connected = false
    @Published var busy = false
    @Published var message = ""
    @Published var catalog: SACatalog?
    @Published var output = SAPostgresResult()
    @Published var profiles: [SAPostgresProfile]
    private static let profileKey = "SAPostgresProfiles"
    private let queue = DispatchQueue(label: "SequelAce.PostgreSQL")
    private var session = SAPostgresSession()

    init() {
        let data = UserDefaults.standard.data(forKey: Self.profileKey)
        profiles = data.flatMap { try? JSONDecoder().decode([SAPostgresProfile].self, from: $0) } ?? []
    }

    func saveProfile() {
        if !profiles.contains(profile) {
            profiles.append(profile)
            UserDefaults.standard.set(try? JSONEncoder().encode(profiles), forKey: Self.profileKey)
        }
        guard rememberPassword, !password.isEmpty else { return }
        let store = SAKeychainAccess.make()
        let service = Self.keychainService, account = profile.keychainAccount
        if store.passwordExists(name: service, account: account) {
            store.updateItem(name: service, account: account, toName: service, newAccount: account, password: password)
        } else {
            store.add(password: password, name: service, account: account, label: profile.label)
        }
    }

    func connect(database: String? = nil) {
        var next = profile
        if let database { next.database = database }
        let settings = next, secret = password, ca = caFile
        let lookup = secret.isEmpty && profiles.contains(profile)
        let account = profile.keychainAccount
        perform {
            let saved = lookup ? SAKeychainAccess.make().password(name: Self.keychainService, account: account) : nil
            // Validate the replacement and its catalog before releasing the active database.
            let newSession = SAPostgresSession()
            let sessionPassword = saved ?? secret
            try newSession.connect(settings, password: sessionPassword, rootCA: ca)
            return try (newSession, SACatalog(newSession), sessionPassword)
        } then: { newSession, catalog, sessionPassword in
            self.password = sessionPassword
            self.session = newSession
            self.catalog = catalog
            self.profile = settings
            if self.profile.database.isEmpty { self.profile.database = "postgres" }
            self.connected = true
            self.output = SAPostgresResult()
        }
    }

    func disconnect() {
        session = SAPostgresSession()
        connected = false
        catalog = nil
        password = ""
        message = ""
        output = SAPostgresResult()
    }

    func refresh() {
        let active = session
        perform { try SACatalog(active) } then: { self.catalog = $0 }
    }

    func run(_ statement: String) {
        output = SAPostgresResult()
        let active = session
        perform { try active.execute(statement) } then: { result in
            self.output = result
            self.message = result.total > result.rows.count
                ? String(format: NSLocalizedString("%@ · Showing %ld of %ld rows", comment: "Large SQL result preview"), result.command, result.rows.count, result.total)
                : result.command
        }
    }

    func cancel() {
        let active = session
        DispatchQueue.global(qos: .userInitiated).async { active.cancel() }
    }

    private func perform<T>(_ work: @escaping () throws -> T, then apply: @escaping (T) -> Void) {
        guard !busy else { return }
        busy = true
        message = ""
        queue.async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let value): apply(value)
                case .failure(let error): self.message = error.localizedDescription
                }
            }
        }
    }
}

struct SAPostgresWorkspace: View {
    @StateObject private var model = SAPostgresModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.connected {
                HStack {
                    Text(verbatim: model.profile.label)
                    Menu(model.profile.database) {
                        ForEach(model.catalog?.databases ?? [], id: \.self) { db in
                            Button(db) { model.connect(database: db) }
                        }
                    }.fixedSize()
                    Button("Refresh") { model.refresh() }
                    Spacer()
                    Button("Disconnect") { model.disconnect() }
                }.disabled(model.busy)
                Divider()
                HSplitView {
                    List(model.catalog?.relations ?? [], id: \.self) { relation in
                        Button {
                            let query = "SELECT * FROM \(relation.qualified) LIMIT 200"
                            model.sql = query
                            model.run(query)
                        } label: { Text(verbatim: "\(relation.schema).\(relation.name)") }
                        .buttonStyle(.link)
                    }.frame(minWidth: 140, idealWidth: 190).disabled(model.busy)
                    VSplitView {
                        VStack(alignment: .leading) {
                            TextEditor(text: $model.sql).font(.system(.body, design: .monospaced))
                            HStack {
                                Button("Run Statement") { model.run(model.sql) }
                                    .keyboardShortcut(.return, modifiers: .command)
                                    .disabled(model.busy || model.sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                if model.busy { Button("Cancel") { model.cancel() } }
                            }
                        }.frame(minHeight: 85, idealHeight: 150)
                        SAPostgresGrid(result: model.output).frame(minHeight: 100)
                    }.padding(.leading, 6)
                }
            } else {
                if !model.profiles.isEmpty {
                    Menu("Saved connections") {
                        ForEach(model.profiles, id: \.self) { profile in
                            Button(profile.label) { model.profile = profile; model.password = ""; model.rememberPassword = false; model.caFile = nil }
                        }
                    }.fixedSize().disabled(model.busy)
                }
                Form {
                    if let name = model.profile.name { Text(verbatim: name).font(.headline) }
                    TextField("Host", text: $model.profile.host)
                    TextField("Port", text: $model.profile.port)
                    TextField("User", text: $model.profile.user)
                    SecureField("Password", text: $model.password)
                    Toggle("Save password in Keychain", isOn: $model.rememberPassword)
                    TextField("Database", text: $model.profile.database, prompt: Text(verbatim: "postgres"))
                    Toggle("Verify server with TLS", isOn: $model.profile.verifyTLS)
                    if model.profile.verifyTLS {
                        HStack {
                            Button("Choose CA certificate…") {
                                let panel = NSOpenPanel()
                                if panel.runModal() == .OK { model.caFile = panel.url }
                            }
                            if let file = model.caFile {
                                Text(verbatim: file.lastPathComponent)
                                Button("Reset") { model.caFile = nil }
                            }
                        }
                    }
                    HStack {
                        Button("Connect") { model.connect() }.keyboardShortcut(.defaultAction)
                        Button("Save connection") { model.saveProfile() }
                    }.disabled(model.profile.host.isEmpty || model.profile.user.isEmpty || UInt16(model.profile.port).map { $0 > 0 } != true)
                }.disabled(model.busy).frame(maxWidth: 520)
                Spacer()
            }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Text(verbatim: model.message).textSelection(.enabled).font(.callout)
            }
        }.padding().frame(minWidth: 610, minHeight: 430)
            .onDisappear { model.cancel() }
    }
}

/// A reusable native table keeps wide columns scrollable and large result previews inexpensive.
private struct SAPostgresGrid: NSViewRepresentable {
    let result: SAPostgresResult

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var result = SAPostgresResult()
        func numberOfRows(in tableView: NSTableView) -> Int { result.rows.count }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let index = Int(column.identifier.rawValue) else { return nil }
            let reuse = NSUserInterfaceItemIdentifier("pgCell")
            let field = tableView.makeView(withIdentifier: reuse, owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
            field.identifier = reuse
            let value = result.rows[row][index]
            field.stringValue = value ?? "NULL"
            field.textColor = value == nil ? .secondaryLabelColor : .labelColor
            field.isSelectable = true
            return field
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let table = NSTableView()
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView, context.coordinator.result.id != result.id else { return }
        if context.coordinator.result.columns != result.columns {
            table.tableColumns.forEach(table.removeTableColumn)
            for (index, label) in result.columns.enumerated() {
                let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
                col.title = label
                col.width = 145
                table.addTableColumn(col)
            }
        }
        context.coordinator.result = result
        table.reloadData()
    }
}
