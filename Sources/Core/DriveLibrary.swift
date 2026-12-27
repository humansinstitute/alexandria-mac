import Foundation

struct DriveLibraryItem: Identifiable {
    var id: String; var name: String; var folder: Bool
}
extension Tower {
    func driveBook(_ file: String, workspace: Workspace) async throws -> RemoteBook {
        guard UUID(uuidString:file) != nil else { throw AlexandriaError.invalid("Invalid Drive file UUID") }
        let result = try await request("GET",base(workspace)+"/files/"+file,app:workspace.app)
        guard let record = result["file"] as? [String:Any],record["id"] as? String == file.lowercased(),record["workspace_id"] as? String == workspace.id,
              record["deleted_at"] == nil || record["deleted_at"] is NSNull,
              let object = record["storage_object_id"] as? String, UUID(uuidString:object) != nil else { throw AlexandriaError.invalid("Drive file identity mismatch or deleted file") }
        let version = record["current_version"] as? [String:Any] ?? [:]
        let storage = ((record["object"] as? [String:Any])?["storage_object"] as? [String:Any]) ?? version["storage_object"] as? [String:Any] ?? version
        guard let hash = storage["sha256_hex"] as? String, Data(hex:hash)?.count == 32,
              let size = storage["size_bytes"] as? Int, (1...SharedEPUB.maximumSize).contains(size) else { throw AlexandriaError.invalid("Drive file has no verifiable size/checksum") }
        return RemoteBook(id:hash,object:object,size:size,title:record["display_name"] as? String ?? "Drive book",authors:[],fileID:file,workspace:workspace)
    }
    func driveFolder(_ workspace: Workspace, channel: String, folder: String?) async throws -> [DriveLibraryItem] {
        guard UUID(uuidString:channel) != nil, folder == nil || UUID(uuidString:folder!) != nil else { throw AlexandriaError.invalid("Invalid Drive folder") }
        var cursor: String?; var seen = Set<String>(); var result: [DriveLibraryItem] = []
        for _ in 0..<200 {
            var parts = URLComponents(); parts.queryItems = [URLQueryItem(name:"channel_id",value:channel),URLQueryItem(name:"parent_folder_id",value:folder ?? ""),URLQueryItem(name:"limit",value:"200")]
            if let cursor { parts.queryItems!.append(URLQueryItem(name:"cursor",value:cursor)) }
            let page = try await request("GET",base(workspace)+"/drive/tree?"+parts.percentEncodedQuery!,app:workspace.app)
            guard let items = page["items"] as? [[String:Any]], result.count + items.count <= 20_000 else { throw AlexandriaError.invalid("Drive folder exceeds supported limits") }
            for row in items {
                guard row["channel_id"] as? String == channel, (row["parent_folder_id"] as? String) == folder,
                      let id = row["id"] as? String, UUID(uuidString:id) != nil, let type = row["type"] as? String, ["folder","file"].contains(type) else { continue }
                let name = row["name"] as? String ?? "Untitled"
                if type == "folder" || name.lowercased().hasSuffix(".epub") { result.append(.init(id:id,name:name,folder:type == "folder")) }
            }
            guard let next = page["next_cursor"] as? String, !next.isEmpty else { return result }
            guard !items.isEmpty,seen.insert(next).inserted else { throw AlexandriaError.invalid("Invalid repeated Drive cursor") }; cursor = next
        }
        throw AlexandriaError.invalid("Drive folder has too many pages")
    }
    func navigationRows(_ workspace: Workspace,path: String,key: String) async throws -> [(String,String)] {
        var cursor: String?; var seen = Set<String>(); var result: [(String,String)] = []
        for _ in 0..<200 {
            var query = URLComponents(); query.queryItems = [.init(name:"limit",value:"200")]
            if let cursor { query.queryItems!.append(.init(name:"cursor",value:cursor)) }
            let page = try await request("GET",base(workspace)+path+"?"+query.percentEncodedQuery!,app:workspace.app)
            guard let rows = page[key] as? [[String:Any]], result.count + rows.count <= 20_000 else { throw AlexandriaError.invalid("Invalid workspace navigation page") }
            result += rows.compactMap { row in guard let id = row["id"] as? String, UUID(uuidString:id) != nil else { return nil }; return (id,row["name"] as? String ?? row["title"] as? String ?? "Untitled") }
            guard let next = page["next_cursor"] as? String, !next.isEmpty else { return result }
            guard !rows.isEmpty,seen.insert(next).inserted else { throw AlexandriaError.invalid("Repeated navigation cursor") }; cursor = next
        }
        throw AlexandriaError.invalid("Too many navigation pages")
    }
}
