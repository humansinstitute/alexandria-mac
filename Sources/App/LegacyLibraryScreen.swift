import SwiftUI

struct LegacyLibraryScreen: View {
    @ObservedObject var model: LibraryModel
    var scope: String? = nil
    var channel: String? = nil
    var folder: String? = nil
    var title = "Import old channel library"
    @State private var navigation: [(String,String)] = []
    @State private var items: [DriveLibraryItem] = []
    @State private var loading = false
    @State private var failure: String?
    var body: some View {
        List {
            Text("Browse only the channels your own identity can read. Import copies EPUBs into your own private library; it does not change the old library or grant access.").font(.caption)
            if let failure { Text(failure).foregroundStyle(.red); Button("Retry") { Task { await load() } } }
            if loading { ProgressView("Reading authorized library…") }
            if channel == nil {
                ForEach(navigation,id:\.0) { row in
                    if scope == nil { NavigationLink(row.1) { LegacyLibraryScreen(model:model,scope:row.0,title:row.1) } }
                    else { NavigationLink(row.1) { LegacyLibraryScreen(model:model,scope:scope,channel:row.0,title:row.1) } }
                }
            } else {
                Button("Import EPUBs in this folder and subfolders") { model.perform { try await importFolder() } }.disabled(loading)
                ForEach(items) { item in
                    if item.folder { NavigationLink { LegacyLibraryScreen(model:model,scope:scope,channel:channel,folder:item.id,title:item.name) } label: { Label(item.name,systemImage:"folder") } }
                    else { Button { model.perform { try await importFile(item.id) } } label: { Label("Import " + item.name,systemImage:"arrow.down.doc") } }
                }
            }
        }.navigationTitle(title).task { await load() }
    }
    func context() throws -> (Tower,Workspace,String) {
        guard let workspace = model.disk.workspace,let identity = model.identity else { throw AlexandriaError.invalid("Connect with your own identity first") }
        return (try model.tower(),workspace,identity.publicKey)
    }
    func check(_ workspace: Workspace,_ key: String,_ api: Tower) throws {
        guard model.identity?.publicKey == key,model.disk.workspace == workspace,model.disk.origin == api.origin.absoluteString else { throw CancellationError() }
    }
    func load() async {
        loading = true; defer { loading = false }
        do {
            let (api,workspace,key) = try context()
            if let channel { let result = try await api.driveFolder(workspace,channel:channel,folder:folder); try check(workspace,key,api); items = result.sorted { $0.folder == $1.folder ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.folder } }
            else { let path = scope.map { "/scopes/"+$0+"/channels" } ?? "/scopes"; let result = try await api.navigationRows(workspace,path:path,key:scope == nil ? "scopes" : "channels"); try check(workspace,key,api); navigation = result }
            failure = nil
        } catch { failure = error.localizedDescription }
    }
    func importFile(_ id: String) async throws {
        let (api,workspace,key) = try context(); let book = try await api.driveBook(id,workspace:workspace)
        try check(workspace,key,api); try model.enqueueDownload(book)
    }
    func importFolder() async throws {
        guard let channel else { return }
        let (api,workspace,key) = try context()
        var queue: [(String?,Int)] = [(folder,0)]; var visited = Set<String>(); var books: [String] = []
        while !queue.isEmpty {
            try Task.checkCancellation(); try check(workspace,key,api)
            let (current,depth) = queue.removeFirst(); guard visited.insert(current ?? "root").inserted else { continue }
            guard visited.count <= 5000 else { throw AlexandriaError.invalid("Import is limited to 5,000 folders") }
            for item in try await api.driveFolder(workspace,channel:channel,folder:current) {
                if item.folder && depth < 32 { queue.append((item.id,depth+1)) }
                else if !item.folder { books.append(item.id) }
                guard books.count <= 20_000 else { throw AlexandriaError.invalid("Import is limited to 20,000 EPUBs") }
            }
        }
        for id in books { let book = try await api.driveBook(id,workspace:workspace); try check(workspace,key,api); try model.enqueueDownload(book) }
        model.status = "Queued \(books.count) verified legacy EPUB imports"
    }
}
