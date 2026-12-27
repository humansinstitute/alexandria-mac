import Foundation

extension LibraryModel {
    func importFolder(_ folder: URL) async throws {
        let revision = contextID
        let access = folder.startAccessingSecurityScopedResource(); defer { if access { folder.stopAccessingSecurityScopedResource() } }
        guard let files = FileManager.default.enumerator(at:folder,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:[.skipsHiddenFiles,.skipsPackageDescendants]) else { throw AlexandriaError.invalid("Cannot read this folder") }
        var urls: [URL] = []
        while let url = files.nextObject() as? URL {
            guard urls.count < 20_000 else { throw AlexandriaError.invalid("Folder exceeds 20,000 EPUBs") }
            let values = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            if values.isSymbolicLink == true { files.skipDescendants(); continue }
            if values.isRegularFile == true && url.pathExtension.lowercased() == "epub" { urls.append(url) }
        }
        var added = 0, duplicates = 0, failed = 0
        var selected = [Book]()
        var failures = [String]()
        for (index,url) in urls.enumerated() {
            try requireContext(revision)
            try Task.checkCancellation()
            uploadNotice = "Importing EPUB \(index + 1) of \(urls.count)"
            let count = disk.books.count
            do {
                selected.append(try await importBook(url))
                if disk.books.count > count { added += 1 } else { duplicates += 1 }
            } catch {
                try requireContext(revision)
                try Task.checkCancellation()
                failed += 1
                if failures.count < 5 { failures.append(url.lastPathComponent + " — " + error.localizedDescription) }
            }
        }
        try requireContext(revision)
        status = "Added \(added) · already in library \(duplicates) · failed \(failed)"
        uploadNotice = status
        importReport = ([queueSelection(selected), status].compactMap { $0 } + failures).joined(separator:"\n")
    }
    func importManifest(_ url: URL) async throws {
        let revision = contextID
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf:url)
        guard data.count <= 16*1024*1024,
              let json = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              json["schema"] as? String == "org.wingman.alexandria.manifest", json["version"] as? Int == 1,
              let books = json["books"] as? [[String:Any]], books.count <= 20_000 else { throw AlexandriaError.invalid("Invalid Alexandria library manifest") }
        let api = try tower(); var seen = Set<String>()
        for entry in books {
            try Task.checkCancellation()
            var object = entry["storage_object_id"] as? String
            if object == nil, let file = entry["file_id"] as? String {
                guard UUID(uuidString:file) != nil, let workspace = disk.workspace else { throw AlexandriaError.invalid("Select a workspace to resolve Drive files") }
                let book = try await api.driveBook(file,workspace:workspace)
                guard entry["sha256"] == nil || entry["sha256"] as? String == book.id,
                      entry["size_bytes"] == nil || entry["size_bytes"] as? Int == book.size else { throw AlexandriaError.invalid("Manifest does not match Drive metadata") }
                try requireContext(revision); try enqueueDownload(book); continue
            }
            guard let object, UUID(uuidString:object) != nil else { throw AlexandriaError.invalid("Manifest storage object must be a UUID") }
            guard seen.insert(object).inserted else { continue }
            let meta = try await api.request("GET","/api/v4/storage/"+object)
            guard let hash = meta["sha256_hex"] as? String, hash.count == 64, Data(hex:hash)?.count == 32,
                  let size = meta["size_bytes"] as? Int, size > 0, size <= 200*1024*1024,
                  entry["sha256"] == nil || entry["sha256"] as? String == hash,
                  entry["size_bytes"] == nil || entry["size_bytes"] as? Int == size else { throw AlexandriaError.invalid("Manifest does not match Tower integrity metadata") }
            try requireContext(revision)
            try enqueueDownload(RemoteBook(id:hash,object:object,size:size,title:entry["title"] as? String ?? "Imported book",authors:[]))
        }
    }
}

extension LibraryModel {
    #if targetEnvironment(macCatalyst)
    func receiveDroppedEPUBs(_ urls: [URL]) -> Bool {
        guard !busy else { error = "Library busy. Drop the files again when it finishes."; return false }
        guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && $0.pathExtension.lowercased() == "epub" }) else {
            importReport = "Drop only EPUB files from Finder."
            return false
        }
        let trace = Trace()
        trace.log(.drop)
        receiveEPUBs(.success(urls), trace: trace, selection: contextID)
        return true
    }
    #endif

    func receiveEPUBs(_ result: Result<[URL],Error>, trace: Trace = Trace(), selection: UUID? = nil) {
        if let selection, selection != contextID {
            importReport = "Library changed. Check your workspace and select the files again."
            return
        }
        let urls: [URL]
        do { urls = try result.get() }
        catch {
            importReport = (error as? CocoaError)?.code == .userCancelled
                ? "The picker closed without returning files." : "Could not open selection — " + error.localizedDescription
            return
        }
        guard !urls.isEmpty else {
            importReport = "The picker returned no files. Try Add EPUB again."
            return
        }
        guard !busy else {
            trace.log(.busy)
            importReport = "Library busy. Please select the EPUB again when the current operation finishes."
            error = importReport
            return
        }
        let revision = contextID
        #if targetEnvironment(macCatalyst)
        importReport = "Opening EPUB selection…"
        #endif
        perform {
            defer {
                if self.contextID != revision { self.importReport = "Import stopped because the library changed." }
            }
            var lines = [String]()
            var selected = [Book]()
            for (index,url) in urls.enumerated() {
                try self.requireContext(revision)
                #if targetEnvironment(macCatalyst)
                self.importReport = "Importing EPUB " + String(index + 1) + " of " + String(urls.count) + " · " + url.lastPathComponent
                #endif
                let count = self.disk.books.count
                do {
                    let book = try await self.importBook(url, trace: trace)
                    if selection != nil { selected.append(book) }
                    lines.append(self.disk.books.count > count ? "Added “\(book.title)”" : "Already in library — \(book.title)")
                } catch {
                    lines.append("Could not import \(url.lastPathComponent) — \(error.localizedDescription)")
                }
                try self.requireContext(revision)
            }
            if let notice = self.queueSelection(selected) { lines.insert(notice, at:0) }
            self.importReport = lines.joined(separator:"\n")
        }
    }

    private func queueSelection(_ books: [Book]) -> String? {
        #if targetEnvironment(macCatalyst)
        guard !books.isEmpty else { return nil }
        var known = Set<String>()
        let pending = books.filter { known.insert($0.id).inserted }
        guard !pending.isEmpty else { return "Already in your private NStack library." }
        do {
            try enqueueUploads(pending,updateMetadata:false)
            return uploadNotice
        } catch {
            uploadNotice = "Saved locally. Private upload unavailable — " + error.localizedDescription
                + ". Check your connection and select or drop the same files or folder again."
            return uploadNotice
        }
        #else
        return nil
        #endif
    }
}
