import Foundation

/// Only a bounded structured storage-provider expiry response invalidates a prepared URL.
/// Authorization denial, malformed requests and arbitrary 400/403 responses retain the checkpoint.
enum UploadExpiry {
    static func confirmed(status: Int, body: Data) -> Bool {
        guard [400,403].contains(status), !body.isEmpty, body.count <= 65536 else { return false }
        var code: String?; var message: String?
        if let json = try? JSONSerialization.jsonObject(with:body) as? [String:Any] {
            let error = json["error"] as? [String:Any] ?? [:]
            code = json["Code"] as? String ?? json["code"] as? String ?? error["code"] as? String ?? json["error"] as? String
            message = json["Message"] as? String ?? json["message"] as? String ?? error["message"] as? String
        } else if let text = String(data:body,encoding:.utf8), !text.uppercased().contains("<!DOCTYPE"), !text.uppercased().contains("<!ENTITY") {
            let delegate = ProviderError(); let parser = XMLParser(data:body)
            parser.shouldResolveExternalEntities = false; parser.delegate = delegate
            guard parser.parse(), delegate.root == "Error" else { return false }
            code = delegate.code; message = delegate.message
        }
        let normalized = code?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if ["requestexpired","expiredtoken","expiredauthenticationtoken"].contains(normalized ?? "") { return true }
        let detail = message?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        return normalized == "accessdenied" && ["request has expired","request expired","the provided token has expired"].contains(detail ?? "")
    }
    private final class ProviderError: NSObject, XMLParserDelegate {
        var root: String?; var code = ""; var message = ""
        private var path: [String] = []
        func parser(_ parser: XMLParser,didStartElement name: String,namespaceURI: String?,qualifiedName qName: String?,attributes: [String:String]) {
            if root == nil { root = name }; path.append(name)
        }
        func parser(_ parser: XMLParser,foundCharacters value: String) {
            if path == ["Error","Code"] { code += value }
            if path == ["Error","Message"] { message += value }
        }
        func parser(_ parser: XMLParser,didEndElement name: String,namespaceURI: String?,qualifiedName qName: String?) { if !path.isEmpty { path.removeLast() } }
    }
}
