import Foundation
import UIKit
import ReadiumShared

/// Bibliographic identity follows Android social/BookRef.kt. Locators remain keyed by EPUB SHA-256.
enum BookMetadata {
    static func normalizeISBN(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in:.whitespacesAndNewlines).lowercased() else { return nil }
        for prefix in ["urn:isbn:","isbn:","isbn"] where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count)).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        value = value.replacingOccurrences(of:"-",with:"").replacingOccurrences(of:" ",with:"")
        let chars = Array(value)
        func digit(_ c: Character) -> Int? { guard c >= "0", c <= "9" else { return nil }; return c.wholeNumberValue }
        if chars.count == 13, value.hasPrefix("978") || value.hasPrefix("979") {
            let digits = chars.compactMap(digit)
            guard digits.count == 13, digits.enumerated().reduce(0,{ $0 + $1.element * ($1.offset.isMultiple(of:2) ? 1 : 3) }).isMultiple(of:10) else { return nil }
            return value
        }
        guard chars.count == 10 else { return nil }
        let first = chars.prefix(9).compactMap(digit)
        guard first.count == 9, let last = chars[9] == "x" ? 10 : digit(chars[9]) else { return nil }
        guard (first.enumerated().reduce(0,{$0 + $1.element * (10 - $1.offset)}) + last).isMultiple(of:11) else { return nil }
        let body = "978" + String(value.prefix(9))
        let sum = body.enumerated().reduce(0) { $0 + $1.element.wholeNumberValue! * ($1.offset.isMultiple(of:2) ? 1 : 3) }
        return body + String((10 - sum % 10) % 10)
    }

    static func isbn(in publication: Publication) -> String? {
        normalizeISBN(publication.metadata.identifier)
    }

    /// Reads all package identifiers, including ISBNs when the unique identifier is a UUID.
    static func isbn(in asset: Asset) async -> String? {
        guard case .container(let archive) = asset,
              let containerURL = RelativeURL(path:"META-INF/container.xml"),
              let containerResource = archive.container[containerURL],
              let containerData = try? await containerResource.read(range:0..<65_537).get(),
              containerData.count <= 65_536 else { return nil }
        let roots = PackageIdentifiers()
        guard roots.parse(containerData), let packagePath = roots.packagePath,
              !packagePath.hasPrefix("/"), !packagePath.split(separator:"/").contains(".."),
              let packageURL = RelativeURL(path:packagePath),
              let package = archive.container[packageURL],
              let bytes = try? await package.read(range:0..<1_048_577).get(), bytes.count <= 1_048_576 else { return nil }
        let metadata = PackageIdentifiers()
        guard metadata.parse(bytes) else { return nil }
        return metadata.identifiers.lazy.compactMap(normalizeISBN).first
    }

    /// Cache a bounded raster thumbnail; never retains untrusted original image metadata.
    @MainActor static func coverJPEG(in publication: Publication) async -> Data? {
        guard let image = try? await publication.coverFitting(maxSize:CGSize(width:600,height:900)).get(), image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let raster = UIGraphicsImageRenderer(size:image.size,format:format).image { context in
            UIColor.white.setFill(); context.fill(CGRect(origin:.zero,size:image.size))
            image.draw(in:CGRect(origin:.zero,size:image.size))
        }
        return raster.jpegData(compressionQuality:0.85)
    }
}

private final class PackageIdentifiers: NSObject, XMLParserDelegate {
    var packagePath: String?
    var identifiers: [String] = []
    private var identifier: String?
    private var metadataDepth = 0
    func parse(_ data: Data) -> Bool {
        // EPUB package metadata does not need DTD/entity expansion or network access.
        let text = String(decoding:data,as:UTF8.self).uppercased()
        guard !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else { return false }
        let parser = XMLParser(data:data); parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false; parser.delegate = self
        return parser.parse()
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String:String]) {
        if elementName == "rootfile", packagePath == nil { packagePath = attributes["full-path"] }
        if elementName == "metadata" { metadataDepth += 1 }
        if elementName == "identifier", metadataDepth > 0, namespaceURI == "http://purl.org/dc/elements/1.1/" { identifier = "" }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if identifier != nil { identifier! += string } }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if elementName == "identifier", let value = identifier { identifiers.append(value); identifier = nil }
        if elementName == "metadata" { metadataDepth -= 1 }
    }
}
