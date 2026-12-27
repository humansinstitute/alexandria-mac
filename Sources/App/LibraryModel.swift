import Foundation
import SwiftUI
import ReadiumShared
import ReadiumStreamer

struct Book: Codable, Identifiable, Hashable {
    var id: String; var title: String; var authors: [String]
    var isbn: String? = nil; var coverFilename: String? = nil
}
struct DiskState: Codable {
    var books: [Book] = []; var reading = ReadingState()
    var device = UUID().uuidString.lowercased()
    var workspace: Workspace?; var origin = ""
    var confirmed = ""
    var discoveredRelays: [String]? = nil
    var readingScopes: [String:ReadingState]? = nil
}
struct PassageDraft: Identifiable { let id = UUID(); var book: Book; var text: String }
@MainActor final class LibraryModel: ObservableObject {
    @Published var disk: DiskState
    @Published var identity: Identity?
    @Published var passageDraft: PassageDraft?
    @Published var pendingConnection: String?
    @Published var signerAuthorizationURL: URL?
    @Published var uploadNotice: String?
    @Published var importReport: String?
    @Published var error: String?
    @Published var status = "Offline library"
    @Published var remote: [RemoteBook] = []
    @Published var workspaces: [Workspace] = []
    @Published var busy = false
    @Published var transfers: [LibraryTransfer] = []
    @Published var transferTask: Task<Void,Never>?
    var transferSession: URLSession = Tower.session
    var activeTransfer: String?
    @Published var transferLoadFailure = false
    @Published var transferRecoveryFiles: [URL] = []
    private var enriching = false
    private var syncing = false
    private var scheduled: Task<Void,Never>?
    let rootDirectory: URL
    private(set) var directory: URL
    private var generation = UUID()
    private var loadFailure = false
    @Published var accounts: [String] = []
    let retriever: AssetRetriever
    let opener: PublicationOpener
    init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Alexandria",isDirectory:true)
        self.rootDirectory = root; self.directory = root
        let http = DefaultHTTPClient()
        retriever = AssetRetriever(httpClient:http)
        opener = PublicationOpener(parser:DefaultPublicationParser(httpClient:http,assetRetriever:retriever,pdfFactory:DefaultPDFDocumentFactory()))
        do {
            try FileManager.default.createDirectory(at:self.directory,withIntermediateDirectories:true)
            var root = self.directory; var values = URLResourceValues(); values.isExcludedFromBackup = true; try root.setResourceValues(values)
            let file = self.directory.appendingPathComponent("library.json")
            disk = FileManager.default.fileExists(atPath:file.path) ? try JSONDecoder().decode(DiskState.self,from:Data(contentsOf:file)) : DiskState()
            do {
            identity = try Identity.load()
            if let identity {
                try identity.save()
                let binding = self.directory.appendingPathComponent("legacy-owner")
                if !FileManager.default.fileExists(atPath:binding.path) {
                    try Data(identity.publicKey.utf8).write(to:binding,options:[.atomic,.libraryProtection])
                }
                let owner = try String(contentsOf:binding,encoding:.utf8)
                if owner != identity.publicKey {
                    self.directory = self.rootDirectory.appendingPathComponent("accounts/"+identity.publicKey,isDirectory:true)
                    try FileManager.default.createDirectory(at:self.directory,withIntermediateDirectories:true)
                    let saved = self.directory.appendingPathComponent("library.json")
                    disk = FileManager.default.fileExists(atPath:saved.path) ? try JSONDecoder().decode(DiskState.self,from:Data(contentsOf:saved)) : DiskState()
                }
            }
            let savedAccounts = (try? JSONDecoder().decode([String].self,from:Data(contentsOf:self.rootDirectory.appendingPathComponent("accounts.json")))) ?? []
            accounts = Array(Set(savedAccounts.filter{Data(hex:$0)?.count == 32} + (try KeyStore.knownPublicKeys()))).sorted()
            if let identity, !accounts.contains(identity.publicKey) { accounts.append(identity.publicKey) }
            } catch { identity = nil; if self.directory != self.rootDirectory { disk = DiskState(); self.loadFailure = true }; self.error = "Identity is unavailable; saved library is preserved: \(error.localizedDescription)" }
        } catch { disk = DiskState(); self.loadFailure = true; self.error = "Could not open saved library: \(error.localizedDescription)" }
        loadTransfers()
        Identity.authorizationHandler = { [weak self] url in Task { @MainActor in self?.signerAuthorizationURL = url } }
    }
    var contextID: UUID { generation }
    func requireContext(_ revision: UUID) throws { guard generation == revision else { throw CancellationError() } }
    var dirty: Bool { disk.confirmed != SHA256Hex.of(canonical(disk.reading)) }
    private func persist(_ state: DiskState) throws {
        guard !loadFailure else { throw AlexandriaError.invalid("Saved library needs recovery") }
        let url = directory.appendingPathComponent("library.json")
        let data = try JSONEncoder().encode(state)
        #if targetEnvironment(macCatalyst)
        // Stage beside the library so replacement stays on the same sandbox volume.
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let stage = directory.appendingPathComponent(".library-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:stage) }
        try data.write(to:stage,options:.withoutOverwriting)
        guard rename(stage.path,url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
        }
        #else
        try data.write(to:url,options:[.atomic,.libraryProtection])
        #endif
    }

    func editMetadata(_ book: Book, title: String, authors: String) throws {
        var next = disk
        let name = title.trimmingCharacters(in:.whitespacesAndNewlines)
        let names = authors.components(separatedBy:";").map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let i = next.books.firstIndex(of:book), (1...500).contains(name.count),
              names.count <= 20, names.allSatisfy({ $0.count <= 200 }) else {
            throw AlexandriaError.invalid("Reopen the book and enter a title (up to 500 characters) and up to 20 authors (200 characters each).")
        }
        next.books[i].title = name
        next.books[i].authors = names
        try persist(next)
        disk = next
        uploadNotice = "Saved locally · Upload to update NStack"
    }

    func save() {
        guard !loadFailure else { return }
        do { try persist(disk) }
        catch { self.error = "Could not save library: \(error.localizedDescription)" }
    }
    func file(_ book: Book) -> URL { directory.appendingPathComponent(book.id+".epub") }
    func open(_ url: URL) async throws -> Publication {
        guard let local = FileURL(url:url) else { throw AlexandriaError.invalid("Invalid EPUB path") }
        let asset = try await retriever.retrieve(url:local).get()
        let p = try await opener.open(asset:asset,allowUserInteraction:false).get()
        guard p.conforms(to:.epub), !p.isRestricted, !p.readingOrder.isEmpty else { throw AlexandriaError.invalid("Only readable, DRM-free EPUBs can be imported") }
        return p
    }
    func enrichMetadata() async {
        guard !enriching, !loadFailure else { return }; enriching = true; defer { enriching = false }
        let revision = generation; let target = directory
        for book in disk.books.filter({$0.coverFilename == nil || $0.isbn == nil}).prefix(20) {
            guard revision == generation, !Task.isCancelled else { return }
            do {
                let publication = try await open(file(book))
                var updated = book
                if updated.isbn == nil { updated.isbn = BookMetadata.isbn(in:publication) }
                if updated.coverFilename == nil, let cover = await BookMetadata.coverJPEG(in:publication) {
                    guard revision == generation else { return }
                    let name = book.id+".jpg"; try cover.write(to:target.appendingPathComponent(name),options:[.atomic,.libraryProtection]); updated.coverFilename = name
                }
                guard revision == generation else { return }
                if let i = disk.books.firstIndex(where:{$0.id == book.id}), disk.books[i] != updated { disk.books[i].isbn = updated.isbn; disk.books[i].coverFilename = updated.coverFilename; save() }
            } catch { continue }
        }
    }
    @discardableResult func importBook(_ url: URL, trace: Trace = Trace.active ?? Trace()) async throws -> Book {
        var failure = Trace.Event.readFailed
        trace.log(.opening)
        do { return try await tracedImport(url, trace: trace, failure: &failure) }
        catch { trace.failure(error, fallback: failure); throw error }
    }

    private func tracedImport(_ url: URL, trace: Trace, failure: inout Trace.Event) async throws -> Book {
        guard !loadFailure else { throw AlexandriaError.invalid("Recover the saved library before importing books") }
        let revision = generation; let targetDirectory = directory
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        trace.log(access ? .scoped : .unscoped)
        trace.log(FileManager.default.isReadableFile(atPath: url.path) ? .readable : .unreadable)
        let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 200*1024*1024 else { throw AlexandriaError.invalid("EPUB must be between 1 byte and 200 MiB") }
        let hash = try await Task.detached(priority:.utility) { try SHA256Hex.ofFile(url) }.value
        guard revision == generation else { throw CancellationError() }
        if let existing = disk.books.first(where:{$0.id == hash}) { trace.log(.duplicate); return existing }
        failure = .parseFailed
        trace.log(.parsing)
        let publication = try await open(url)
        trace.log(.parsed)
        failure = .saveFailed
        trace.log(.saving)
        guard revision == generation else { throw CancellationError() }
        var book = Book(id:hash,title:publication.metadata.title ?? url.deletingPathExtension().lastPathComponent,authors:publication.metadata.authors.map(\.name))
        book.isbn = BookMetadata.isbn(in:publication)
        if book.isbn == nil, let local = FileURL(url:url), let asset = try? await retriever.retrieve(url:local).get() {
            book.isbn = await BookMetadata.isbn(in:asset)
            guard revision == generation else { throw CancellationError() }
        }
        if let cover = await BookMetadata.coverJPEG(in:publication) {
            guard revision == generation else { throw CancellationError() }
            let name = hash+".jpg"; try cover.write(to:targetDirectory.appendingPathComponent(name),options:[.atomic,.libraryProtection]); book.coverFilename = name
        }
        guard revision == generation else { throw CancellationError() }
        try Task.checkCancellation()
        if let existing = disk.books.first(where:{$0.id == hash}) { trace.log(.duplicate); return existing }
        let destination = file(book)
        let manager = FileManager.default
        let orphan = manager.fileExists(atPath:destination.path)
        if orphan {
            guard try SHA256Hex.ofFile(destination) == hash else {
                throw AlexandriaError.invalid("Saved EPUB has unexpected contents")
            }
        } else {
            try manager.copyItem(at:url,to:destination)
        }
        do {
            #if !targetEnvironment(macCatalyst)
            try manager.setAttributes([.protectionKey:FileProtectionType.complete],ofItemAtPath:destination.path)
            #endif
            var updated = disk
            updated.books.append(book)
            try persist(updated)
            disk = updated
            trace.log(.saved)
            return book
        } catch {
            if !orphan { try? manager.removeItem(at:destination) }
            throw error
        }
    }
    func stamp() -> Stamp {
        let last = disk.reading.maxStamp
        let now = Int64(Date().timeIntervalSince1970*1000)
        return Stamp(wall:max(now,last?.wall ?? 0),counter:now > (last?.wall ?? 0) ? 0 : (last?.counter ?? 0)+1,device:disk.device)
    }
    func resetFurthest(_ book: Book, locator: Locator) {
        guard let progress = locator.locations.totalProgression else { return }
        var state = disk.reading.books[book.id] ?? BookState()
        state.resetFurthest(locator: locator.description, progression: progress, stamp: stamp())
        disk.reading.books[book.id] = state
        save()
        scheduleSync()
    }

    func position(_ book: Book, locator: Locator) {
        var state = disk.reading.books[book.id] ?? BookState()
        guard state.positions[disk.device]?.locator != locator.description else { return }
        state.record(Position(locator:locator.description,progression:locator.locations.totalProgression,stamp:stamp(),
                              deviceLabel: UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"))
        disk.reading.books[book.id] = state; save(); scheduleSync()
    }
    func annotate(_ book: Book, kind: String, locator: Locator, text: String = "", existing: Annotation? = nil, deleted: Bool = false) {
        var state = disk.reading.books[book.id] ?? BookState()
        let s = stamp(); let id = existing?.id ?? UUID().uuidString.lowercased()
        let item = Annotation(id:id,locator:deleted && kind != "bookmarks" ? "" : locator.description,text:kind == "bookmarks" ? nil : (deleted ? "" : text),label:locator.title ?? book.title,progression:locator.locations.totalProgression,createdAt:existing?.createdAt ?? s.wall,deleted:deleted,stamp:s)
        switch kind { case "bookmarks": state.bookmarks[id] = item; case "highlights": state.highlights[id] = item; default: state.notes[id] = item }
        disk.reading.books[book.id] = state; save(); scheduleSync()
    }
    func signIn(_ input: String) throws {
        guard !loadFailure else { throw AlexandriaError.invalid("Saved library requires recovery before account changes") }
        try activate(Identity(input))
    }
    func activate(_ next: Identity) throws {
        guard !loadFailure else { throw AlexandriaError.invalid("Saved library requires recovery before account changes") }
        guard !busy, !syncing, transferTask == nil else { throw AlexandriaError.invalid("Wait for the current operation before switching identities") }
        if identity?.publicKey == next.publicKey { try next.save(); return }
        save(); scheduled?.cancel(); scheduled = nil
        let binding = rootDirectory.appendingPathComponent("legacy-owner")
        if identity == nil && !FileManager.default.fileExists(atPath:binding.path) {
            try Data(next.publicKey.utf8).write(to:binding,options:[.atomic,.libraryProtection])
        }
        let owner = try String(contentsOf:binding,encoding:.utf8)
        let target = owner == next.publicKey ? rootDirectory : rootDirectory.appendingPathComponent("accounts/"+next.publicKey,isDirectory:true)
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true)
        let file = target.appendingPathComponent("library.json")
        let replacement = FileManager.default.fileExists(atPath:file.path) ? try JSONDecoder().decode(DiskState.self,from:Data(contentsOf:file)) : DiskState()
        try next.save()
        generation = UUID(); directory = target; disk = replacement; identity = next
        importReport = nil; uploadNotice = nil; remote = []; workspaces = []; status = "Offline library"
        if !accounts.contains(next.publicKey) { accounts.append(next.publicKey) }
        try JSONEncoder().encode(accounts).write(to:rootDirectory.appendingPathComponent("accounts.json"),options:[.atomic,.libraryProtection])
        loadTransfers(); save()
    }
    func switchAccount(_ publicKey: String) throws {
        guard let account = try Identity.load(publicKey:publicKey) else { throw AlexandriaError.invalid("Identity key is unavailable") }
        try activate(account)
    }
    func signInRemote(_ bunker: String) async throws {
        guard !busy, !syncing, transferTask == nil else { throw AlexandriaError.invalid("Wait for current operations before connecting a signer") }
        let revision = generation
        let remote = try await RemoteSigner.connect(bunkerURL:bunker,authURL:Identity.authorizationHandler)
        guard revision == generation else { throw CancellationError() }
        try activate(Identity(remote:remote))
    }
    func createIdentity() throws { try signIn(Identity.create().backupSecret()) }
    func tower() throws -> Tower {
        guard let identity else { throw AlexandriaError.invalid("Import a Nostr identity first") }
        return try Tower(origin:disk.origin,identity:identity)
    }
    func connect(origin: String, direct: Bool) async throws {
        guard let identity else { throw AlexandriaError.invalid("Import a Nostr identity first") }
        guard transferTask == nil, !syncing else { throw AlexandriaError.invalid("Wait for current transfers and sync before changing connection") }
        let revision = generation
        let api = try Tower(origin:origin,identity:identity)
        let relays = try await api.discover(direct:direct)
        let list = try await api.workspaces()
        guard revision == generation else { throw CancellationError() }
        generation = UUID()
        switchReadingScope(origin:api.origin.absoluteString,workspace:nil)
        disk.origin = api.origin.absoluteString; disk.discoveredRelays = relays; disk.workspace = nil; disk.confirmed = ""; workspaces = list; remote = []; save()
    }
    func switchReadingScope(origin: String, workspace: Workspace?) {
        let old = disk.origin + "/" + (disk.workspace?.id ?? "offline")
        let next = origin + "/" + (workspace?.id ?? "offline")
        guard old != next else { return }
        remote = []
        uploadNotice = nil
        var scopes = disk.readingScopes ?? [:]; scopes[old] = disk.reading
        disk.reading = scopes[next] ?? ReadingState(); disk.readingScopes = scopes
        disk.confirmed = ""
    }
    func connectVerified(_ verified: VerifiedWorkspaceConnection, origin: String) async throws {
        guard !syncing, transferTask == nil else { throw AlexandriaError.invalid("Wait for sync and transfers before connecting") }
        guard let identity else { throw AlexandriaError.invalid("Sign in first") }
        let revision = generation
        let api = try Tower(origin:origin,identity:identity)
        try await api.ensure(verified.workspace)
        let relays = (try? await api.discover(direct:true)) ?? []
        guard revision == generation else { throw CancellationError() }
        switchReadingScope(origin:api.origin.absoluteString,workspace:verified.workspace)
        generation = UUID(); disk.origin = api.origin.absoluteString; disk.discoveredRelays = relays
        var workspace = verified.workspace
        workspace.service = verified.service; workspace.authority = verified.authority; workspace.owner = verified.owner
        disk.workspace = workspace; workspaces = [workspace]; remote = []; save(); try await refresh()
    }
    func disconnect() throws {
        guard !busy, !syncing, transferTask == nil else { throw AlexandriaError.invalid("Cancel or finish active transfers and wait for sync before disconnecting") }
        scheduled?.cancel(); scheduled = nil
        switchReadingScope(origin:"",workspace:nil); generation = UUID()
        disk.workspace = nil; disk.origin = ""; disk.discoveredRelays = nil
        importReport = nil; uploadNotice = nil; remote = []; workspaces = []; status = "Disconnected. Downloaded books and private data are preserved."; save()
    }
    func choose(_ w: Workspace) async throws {
        guard transferTask == nil, !syncing else { throw AlexandriaError.invalid("Wait for current transfers and sync before changing workspace") }
        let revision = generation
        let api = try tower(); try await api.ensure(w)
        guard revision == generation else { throw CancellationError() }
        generation = UUID()
        switchReadingScope(origin:disk.origin,workspace:w)
        disk.workspace = w; disk.confirmed = ""; save(); try await refresh()
    }
    func refresh() async throws {
        guard let w = disk.workspace else { return }
        let revision = generation
        let incoming = try await tower().catalog(w)
        guard revision == generation else { return }
        remote = incoming
        await sync()
    }
    func install(_ item: RemoteBook) async throws {
        if disk.books.contains(where:{$0.id == item.id}) { return }
        let bytes = try await tower().download(item)
        let temp = directory.appendingPathComponent(UUID().uuidString+".epub")
        try bytes.write(to:temp,options:.libraryProtection); defer { try? FileManager.default.removeItem(at:temp) }
        _ = try await importBook(temp)
    }
    func upload(_ book: Book) async throws {
        guard let w = disk.workspace else { throw AlexandriaError.invalid("Choose a workspace first") }
        try await tower().upload(Data(contentsOf:file(book)),hash:book.id,title:book.title,authors:book.authors,workspace:w)
        try await refresh()
    }
    func scheduleSync() {
        guard scheduled == nil, disk.workspace != nil else { return }
        scheduled = Task { [weak self] in
            try? await Task.sleep(for:.seconds(15)); guard !Task.isCancelled else { return }
            self?.scheduled = nil; await self?.sync()
        }
    }
    func sync() async {
        guard !syncing, let w = disk.workspace, let identity else { return }
        let revision = generation
        syncing = true; defer { syncing = false }
        do {
            status = "Syncing private reading state…"
            let api = try tower()
            let incoming = try await api.rows(w,"alexandria.state")
            guard revision == generation else { return }
            for row in incoming {
                guard let d = row["data"] as? [String:Any], let envelope = d["envelope"] as? String else { continue }
                let event = try JSONDecoder().decode(NostrEvent.self,from:Data(envelope.utf8))
                let other = try await Envelope.openAsync(event,identity:identity)
                guard revision == generation else { return }
                disk.reading.merge(other)
            }
            save()
            let snapshot = disk.reading
            if !snapshot.books.isEmpty {
                let event = try await Envelope.sealAsync(snapshot,identity:identity)
                guard revision == generation else { return }
                try await api.put(w,"alexandria.state",suffix:disk.device,data:["v":1,"device":disk.device,"envelope":canonical(event)])
            }
            guard revision == generation else { return }
            disk.confirmed = SHA256Hex.of(canonical(snapshot)); save(); status = dirty ? "Local changes waiting to sync" : "Private state synced"
        } catch { status = "Sync pending: \(error.localizedDescription)" }
    }
    func perform(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }; busy = true
        Task { defer { busy = false }; do { try await action() } catch { self.error = error.localizedDescription } }
    }
}

extension Data.WritingOptions {
    // Catalyst can reject explicit iOS protection classes on local Mac volumes.
    static var libraryProtection: Self {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        return .completeFileProtection
        #endif
    }
}
