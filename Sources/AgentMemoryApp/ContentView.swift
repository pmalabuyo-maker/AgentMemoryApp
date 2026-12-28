import SwiftUI
import SQLite3
import UniformTypeIdentifiers

struct ChatMessage: Identifiable, Codable {
    var id: Int64 = 0
    var timestamp: String
    var role: String
    var content: String
}

class MemoryDatabase: ObservableObject {
    @Published var messages: [ChatMessage] = []
    private var db: OpaquePointer?

    init() {
        openDatabase()
        createTable()
        loadMessages()
    }

    private func getDBPath() -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("agent_memory.db").path
    }

    private func openDatabase() {
        sqlite3_open(getDBPath(), &db)
    }

    private func createTable() {
        let sql = """
        CREATE TABLE IF NOT EXISTS messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp TEXT,
            role TEXT,
            content TEXT
        );
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    func addMessage(role: String, content: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let sql = "INSERT INTO messages (timestamp, role, content) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (ts as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 2, (role as NSString).utf8String, -1, nil)
            sqlite3_bind_text(stmt, 3, (content as NSString).utf8String, -1, nil)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        loadMessages()
    }

    func loadMessages(searchFilter: String = "") {
        var loaded: [ChatMessage] = []
        let sql = searchFilter.isEmpty
            ? "SELECT id, timestamp, role, content FROM messages ORDER BY id ASC;"
            : "SELECT id, timestamp, role, content FROM messages WHERE content LIKE ? ORDER BY id ASC;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if !searchFilter.isEmpty {
                let pattern = "%\(searchFilter)%"
                sqlite3_bind_text(stmt, 1, (pattern as NSString).utf8String, -1, nil)
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let ts = String(cString: sqlite3_column_text(stmt, 1))
                let role = String(cString: sqlite3_column_text(stmt, 2))
                let content = String(cString: sqlite3_column_text(stmt, 3))
                loaded.append(ChatMessage(id: id, timestamp: ts, role: role, content: content))
            }
        }
        sqlite3_finalize(stmt)
        DispatchQueue.main.async {
            self.messages = loaded
        }
    }

    func exportJSON() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        return (try? encoder.encode(messages)) ?? Data()
    }

    func importJSON(data: Data) {
        if let imported = try? JSONDecoder().decode([ChatMessage].self, from: data) {
            for msg in imported {
                addMessage(role: msg.role, content: msg.content)
            }
        }
    }
}

struct JSONBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ContentView: View {
    @StateObject private var db = MemoryDatabase()
    @State private var inputText = ""
    @State private var searchQuery = ""
    @State private var isLoading = false
    @State private var showingExporter = false
    @State private var showingImporter = false
    @State private var showingSettings = false

    @AppStorage("apiURL") private var apiURL = "https://openai.com"
    @AppStorage("apiKey") private var apiKey = ""
    @AppStorage("modelName") private var modelName = "gpt-4o-mini"

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                TextField("Search local memory (0 tokens)...", text: $searchQuery)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .onChange(of: searchQuery) { newValue in
                        db.loadMessages(searchFilter: newValue)
                    }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(db.messages) { msg in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(msg.role.uppercased())
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                    Text(msg.content)
                                        .padding(10)
                                        .background(msg.role == "user" ? Color.blue.opacity(0.15) : Color.gray.opacity(0.15))
                                        .cornerRadius(10)
                                }
                                .id(msg.id)
                            }
                        }
                        .padding()
                    }
                    .onChange(of: db.messages.count) { _ in
                        if let last = db.messages.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }

                HStack {
                    TextField("Message your agent...", text: $inputText)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                    Button(action: sendMessage) {
                        if isLoading {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title2)
                        }
                    }
                    .disabled(inputText.trimmingCharacters(in: .whitespaces).isEmpty || isLoading)
                }
                .padding()
            }
            .navigationTitle("Agent Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Menu {
                        Button("Export Memory (.json)") { showingExporter = true }
                        Button("Import Memory (.json)") { showingImporter = true }
                    } label: {
                        Image(systemName: "externaldrive")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: { showingSettings = true }) {
                        Image(systemName: "gear")
                    }
                }
            }
            .fileExporter(
                isPresented: $showingExporter,
                document: JSONBackupDocument(data: db.exportJSON()),
                contentType: .json,
                defaultFilename: "agent_memory_backup"
            ) { _ in }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.json]
            ) { result in
                if case .success(let url) = result,
                   url.startAccessingSecurityScopedResource(),
                   let data = try? Data(contentsOf: url) {
                    db.importJSON(data: data)
                    url.stopAccessingSecurityScopedResource()
                }
            }
            .sheet(isPresented: $showingSettings) {
                NavigationView {
                    Form {
                        Section(header: Text("Endpoint Settings")) {
                            TextField("API URL", text: $apiURL)
                                .autocapitalization(.none)
                            SecureField("API Key", text: $apiKey)
                            TextField("Model Name", text: $modelName)
                                .autocapitalization(.none)
                        }
                    }
                    .navigationTitle("Agent Config")
                    .toolbar {
                        Button("Done") { showingSettings = false }
                    }
                }
            }
        }
    }

    private func sendMessage() {
        let prompt = inputText.trimmingCharacters(in: .whitespaces)
        guard !prompt.isEmpty, let url = URL(string: apiURL) else { return }

        inputText = ""
        db.addMessage(role: "user", content: prompt)
        isLoading = true

        let recent = db.messages.suffix(10).map { ["role": $0.role, "content": $0.content] }
        let payload: [String: Any] = [
            "model": modelName,
            "messages": [["role": "system", "content": "You are a helpful AI assistant."]] + recent
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        request.addValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: request) { data, _, error in
            DispatchQueue.main.async { isLoading = false }
            if let error = error {
                db.addMessage(role: "assistant", content: "[Connection Error]: \(error.localizedDescription)")
                return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = json["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let reply = message["content"] as? String else {
                db.addMessage(role: "assistant", content: "[API Error]: Could not parse response.")
                return
            }
            db.addMessage(role: "assistant", content: reply)
        }.resume()
    }
}
