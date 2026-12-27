import Foundation

struct LibraryTransfer: Codable, Identifiable {
    var id = UUID().uuidString
    var direction: String
    var bookID: String
    var title: String
    var authors: [String] = []
    var object: String?; var size: Int?
    var workspace: Workspace
    var origin: String
    var state = "Queued"
    var fraction: Double = 0
    var error: String?
    var remoteFileID: String?
    var preparedObject: String?; var preparedURL: String?
    var updateMetadata: Bool?
    var retryPending: Bool?
    var abandonedObjects: [String]?
}

struct MissingBooks: Identifiable {
    let id = UUID()
    let context: UUID
    let workspace: Workspace
    let origin: String
    let books: [Book]
}

extension LibraryModel {
    func checkMissingBooks() async throws -> MissingBooks {
        guard let workspace = disk.workspace else { throw AlexandriaError.invalid("Connect a workspace first") }
        let context = contextID
        var api = try tower()
        api.transport = transferSession
        let catalog = try await api.catalog(workspace)
        try requireContext(context)
        remote = catalog
        var excluded = Set(catalog.map(\.id))
        for job in transfers where job.origin != disk.origin || job.workspace.id != workspace.id {
            excluded.insert(job.bookID)
        }
        let missing = disk.books.filter { !excluded.contains($0.id) && FileManager.default.fileExists(atPath:file($0).path) }
        return MissingBooks(context:context,workspace:workspace,origin:disk.origin,books:missing)
    }

    func uploadMissing(_ plan: MissingBooks, selected: Set<String>) throws {
        try requireContext(plan.context)
        guard disk.workspace == plan.workspace, disk.origin == plan.origin else { throw CancellationError() }
        let books = plan.books.filter { selected.contains($0.id) }
        guard !books.isEmpty else { throw AlexandriaError.invalid("Select books to upload") }
        try enqueueUploads(books,updateMetadata:false)
    }

    var transferFile: URL { directory.appendingPathComponent("transfers.json") }
    func loadTransfers() {
        transferLoadFailure = false
        do {
            if FileManager.default.fileExists(atPath:transferFile.path) {
                let data = try Data(contentsOf:transferFile)
                guard data.count <= 16*1024*1024 else { throw AlexandriaError.invalid("Transfer queue exceeds recovery limits") }
                let decoded = try JSONDecoder().decode([LibraryTransfer].self,from:data)
                guard decoded.count <= 20_000, decoded.allSatisfy({ job in
                    guard UUID(uuidString:job.id) != nil, ["Upload","Download"].contains(job.direction), Data(hex:job.bookID)?.count == 32,
                          UUID(uuidString:job.workspace.id) != nil,
                          let origin = URLComponents(string:job.origin), origin.scheme == "https", origin.host != nil, origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil, origin.path.isEmpty || origin.path == "/",
                          job.fraction.isFinite, (0...1).contains(job.fraction), job.remoteFileID == nil || UUID(uuidString:job.remoteFileID!) != nil,
                          (job.preparedObject == nil) == (job.preparedURL == nil), job.preparedObject == nil || UUID(uuidString:job.preparedObject!) != nil,
                          job.abandonedObjects == nil || job.abandonedObjects!.allSatisfy({ UUID(uuidString:$0) != nil }) else { return false }
                    if job.direction == "Download" { guard let object = job.object, UUID(uuidString:object) != nil, let size = job.size, (1...SharedEPUB.maximumSize).contains(size) else { return false } }
                    return true
                }) else { throw AlexandriaError.invalid("Transfer queue contains an invalid persisted job") }
                transfers = decoded
            } else { transfers = [] }
        }
        catch { transfers = []; transferLoadFailure = true; self.error = "Transfer queue needs recovery; its original file has been preserved: \(error.localizedDescription)" }
        for i in transfers.indices where transfers[i].state == "Transferring" {
            transfers[i].state = "Interrupted — retry required"; transfers[i].fraction = 0
        }
    }
    func recoverTransferQueue() throws {
        guard transferLoadFailure, transferTask == nil else { throw AlexandriaError.invalid("Only an inactive damaged queue can be archived") }
        let saved = try RecoveryArchive.preserve([transferFile],under:directory.appendingPathComponent("recovery/transfers",isDirectory:true))
        try JSONEncoder().encode([LibraryTransfer]()).write(to:transferFile,options:[.atomic,.libraryProtection])
        transfers = []; transferLoadFailure = false; transferRecoveryFiles = saved
        status = "Damaged queue archived. No old jobs were resumed; downloaded books and reading data are unchanged."
    }
    func persistTransfers() throws {
        guard !transferLoadFailure else { throw AlexandriaError.invalid("Recover the transfer queue first") }
        let data = try JSONEncoder().encode(transfers)
        guard data.count <= 16*1024*1024 else { throw AlexandriaError.invalid("Transfer queue full") }
        try data.write(to:transferFile,options:[.atomic,.libraryProtection])
    }
    func saveTransfers() {
        guard !transferLoadFailure else { return }
        do { try persistTransfers() }
        catch { self.error = "Could not persist transfer queue: \(error.localizedDescription)" }
    }
    func enqueueUpload(_ book: Book) throws {
        try enqueueUploads([book])
    }

    func enqueueUploads(_ books: [Book], updateMetadata: Bool = true) throws {
        guard !transferLoadFailure else { throw AlexandriaError.invalid("Recover the transfer queue before adding jobs") }
        guard let workspace = disk.workspace, identity != nil else { throw AlexandriaError.invalid("Connect a workspace first") }
        var jobs = transfers
        var indices = [String:Int]()
        for (i, job) in jobs.enumerated() where job.direction == "Upload" && job.workspace == workspace && job.origin == disk.origin && job.state != "Cancelled" {
            indices[job.bookID] = i
        }
        var added = 0, retried = 0, skipped = 0
        for book in books {
            if let i = indices[book.id] {
                let job = jobs[i]
                if job.state == "Transferring" || job.state == "Queued" {
                    skipped += 1
                    continue
                }
                jobs[i].updateMetadata = updateMetadata
                jobs[i].title = book.title
                jobs[i].authors = book.authors
                jobs[i].state = "Queued"
                jobs[i].fraction = 0
                jobs[i].error = nil
                jobs[i].retryPending = true
                retried += 1
            } else {
                indices[book.id] = jobs.count
                jobs.append(LibraryTransfer(direction:"Upload",bookID:book.id,title:book.title,authors:book.authors,workspace:workspace,origin:disk.origin,updateMetadata:updateMetadata))
                added += 1
            }
        }
        let data = try JSONEncoder().encode(jobs)
        guard jobs.count <= 20_000, data.count <= 16*1024*1024 else { throw AlexandriaError.invalid("Transfer queue full. Select fewer books.") }
        try data.write(to:transferFile,options:[.atomic,.libraryProtection])
        transfers = jobs
        if books.count == 1, let book = books.first, let i = indices[book.id] {
            let action = skipped > 0 ? "Already " + jobs[i].state.lowercased() : retried > 0 ? "Retry or update queued" : "Upload queued"
            uploadNotice = action + " · " + book.title
        } else {
            uploadNotice = "Queued \(added) · retries or updates \(retried) · already queued or uploaded \(skipped)"
        }
        runTransfers()
    }
    func enqueueDownload(_ book: RemoteBook) throws {
        guard !transferLoadFailure else { throw AlexandriaError.invalid("Recover the transfer queue before adding jobs") }
        guard !disk.books.contains(where:{$0.id == book.id}) else { return }
        guard let workspace = disk.workspace, identity != nil else { throw AlexandriaError.invalid("Connect a workspace first") }
        guard !transfers.contains(where:{$0.direction == "Download" && $0.bookID == book.id && $0.workspace == workspace && $0.origin == disk.origin && $0.state != "Cancelled"}) else { return }
        var job = LibraryTransfer(direction:"Download",bookID:book.id,title:book.title,authors:book.authors,object:book.object,size:book.size,workspace:workspace,origin:disk.origin)
        job.remoteFileID = book.fileID; transfers.append(job); saveTransfers(); runTransfers()
    }
    func cancelTransfer(_ id: String) {
        guard let i = transfers.firstIndex(where:{$0.id == id}) else { return }
        transfers[i].state = "Cancelled"; saveTransfers()
        if activeTransfer == id { transferTask?.cancel() }
    }
    func retryTransfer(_ id: String) {
        guard let i = transfers.firstIndex(where:{$0.id == id}), transfers[i].state != "Transferring" else { return }
        transfers[i].retryPending = true
        transfers[i].fraction = 0; transfers[i].state = "Queued"; transfers[i].error = nil; saveTransfers(); runTransfers()
    }
    func runTransfers() {
        guard transferTask == nil, let identity, let item = transfers.first(where:{$0.state == "Queued" && $0.workspace == disk.workspace && $0.origin == disk.origin}) else { return }
        let account = identity.publicKey
        activeTransfer = item.id
        transferTask = Task { [weak self] in
            guard let self else { return }
            defer { self.transferTask = nil; self.activeTransfer = nil; self.runTransfers() }
            guard let index = self.transfers.firstIndex(where:{$0.id == item.id}) else { return }
            let trace = Trace()
            trace.log(item.retryPending == true ? .retry : .transfer)
            self.transfers[index].retryPending = nil
            self.transfers[index].state = "Transferring"; self.saveTransfers()
            do {
                try await Trace.$active.withValue(trace) {
                    var api = try Tower(origin:item.origin,identity:identity)
                    api.transport = self.transferSession
                    if item.direction == "Download" {
                        let bytes = try await api.download(RemoteBook(id:item.bookID,object:item.object!,size:item.size!,title:item.title,authors:item.authors,fileID:item.remoteFileID,workspace:item.remoteFileID == nil ? nil : item.workspace),progress: { received,total in
                            Task { @MainActor [weak self] in
                                guard let self, self.identity?.publicKey == account, let i = self.transfers.firstIndex(where:{$0.id == item.id}), self.transfers[i].state == "Transferring", let total, total > 0 else { return }
                                self.transfers[i].fraction = min(0.99,Double(received)/Double(total))
                            }
                        })
                        try Task.checkCancellation()
                        guard self.identity?.publicKey == account, self.disk.workspace == item.workspace else { throw CancellationError() }
                        let url = self.directory.appendingPathComponent("transfer-"+item.id+".epub")
                        try bytes.write(to:url,options:.libraryProtection); defer { try? FileManager.default.removeItem(at:url) }
                        _ = try await self.importBook(url)
                    } else {
                        let book = Book(id:item.bookID,title:item.title,authors:item.authors)
                        let confirmed = try await api.upload(Data(contentsOf:self.file(book)),hash:item.bookID,title:item.title,authors:item.authors,workspace:item.workspace,updateMetadata:item.updateMetadata == true,checkpoint:item.preparedObject.flatMap { object in item.preparedURL.map { (object,$0) } },onPrepared: { object,url in
                            try Task.checkCancellation()
                            guard self.identity?.publicKey == account, self.disk.workspace == item.workspace else { throw CancellationError() }
                            self.transfers[index].preparedObject = object; self.transfers[index].preparedURL = url
                            try self.persistTransfers()
                        },progress: { value in
                            Task { @MainActor [weak self] in
                                guard let self, self.identity?.publicKey == account, let i = self.transfers.firstIndex(where:{$0.id == item.id}), self.transfers[i].state == "Transferring" else { return }
                                self.transfers[i].fraction = min(0.99,max(0,value))
                            }
                        })
                        try Task.checkCancellation()
                        guard self.identity?.publicKey == account, self.disk.workspace == item.workspace,
                              self.disk.origin == item.origin else { throw CancellationError() }
                        if let loser = self.transfers[index].preparedObject, loser != confirmed.object {
                            var history = self.transfers[index].abandonedObjects ?? []
                            if !history.contains(loser) { history.append(loser) }
                            self.transfers[index].abandonedObjects = history
                            self.transfers[index].preparedObject = nil
                            self.transfers[index].preparedURL = nil
                            try self.persistTransfers()
                        }
                        self.remote.removeAll { $0.id == confirmed.id }
                        self.remote.append(confirmed)
                    }
                }
                guard self.identity?.publicKey == account else { return }
                trace.log(.complete)
                self.transfers[index].state = "Complete"; self.transfers[index].fraction = 1
            } catch {
                guard self.identity?.publicKey == account else { return }
                trace.failure(error, fallback: error is ExpiredUploadURL ? .expired : .failed)
                if error is ExpiredUploadURL {
                    if let object = self.transfers[index].preparedObject {
                        var history = self.transfers[index].abandonedObjects ?? []
                        if !history.contains(object) { history.append(object) }
                        self.transfers[index].abandonedObjects = history
                    }
                    self.transfers[index].preparedObject = nil; self.transfers[index].preparedURL = nil
                }
                if self.transfers[index].state != "Cancelled" { self.transfers[index].state = "Failed"; self.transfers[index].error = error.localizedDescription }
            }
            if item.direction == "Upload" {
                let job = self.transfers[index]
                self.uploadNotice = job.title + " · " + (job.error.map { "Upload failed: " + $0 } ?? job.state)
            }
            self.saveTransfers()
        }
    }
}
