import ArchiveCore
import CoreGraphics
import Foundation
import PDFKit
import ProcessorCore
import VisionOCRKit

/// W42.int-s5-compress — a PDF/A-2b file made from finished pages without drawing them again, for the searchable
/// form's compressed page (`CompressedPage`): Quartz's PDF/A writer redraws every page
/// and re-encodes its JBIG2 images, which undoes the compression. qpdf copies the pages as they are (`--empty
/// --pages`), and its JSON update gives the catalog what PDF/A-2b asks of it: the XMP (`pdfaid` part 2, conformance
/// B, the header list, `PDFHeaderCarrier`), stored unfiltered as `ArchivalFinish` stores Quartz's; an sRGB output
/// intent; and the trailer `/ID` qpdf writes. `--newline-before-endstream` is PDF/A's stream rule (6.1.7.1). The
/// document info dictionary is dropped when creating fresh XMP. A single-document edit uses the existing document
/// as its base so bookmarks, page labels, document info and other catalog entries survive.
/// Used for a new searchable output, a merge with searchable pages and the class rewrite of one; Quartz stays
/// the writer where qpdf is missing (the pages then are not compressed either) and for files of pairs only.
enum SearchableArchival {
    enum Failure: LocalizedError {
        case noQPDF
        case qpdf(String)
        case check(String)

        var errorDescription: String? {
            switch self {
            case .noQPDF: return "qpdf not found"
            case .qpdf(let why): return "qpdf: " + why
            case .check(let why): return why
            }
        }
    }

    /// Whether this Mac can write it.
    static var isAvailable: Bool { CompressedPage.qpdf != nil }

    static func catalogueCopy(of source: URL, identity: CataloguePDFIdentity) throws -> Data {
        guard let bytes = try CloudDrivePolicy.withLocalFile(source, { try Data(contentsOf: source) }) else {
            throw PDFError.sourceUnreadable(source)
        }
        return try catalogueCopy(of: bytes, identity: identity)
    }

    static func catalogueCopy(of original: Data, identity: CataloguePDFIdentity) throws -> Data {
        try ReOCRIncrementalWriter.eligibility(of: original).get()
        return try withCatalogueRunner { try CataloguePDFCopy.addingIdentity(to: original, identity: identity, run: $0) }
    }

    static func nextGeneration(of candidate: Data, replacing old: CataloguePDFIdentity,
                               with identity: CataloguePDFIdentity) throws -> Data {
        try ReOCRIncrementalWriter.eligibility(of: candidate).get()
        return try withCatalogueRunner {
            try CataloguePDFCopy.replacingIdentity(in: candidate, replacing: old, with: identity, run: $0)
        }
    }

    static func updateMetadata(of candidate: Data, pageHeaders: [String?], pageRoles: [PDFPageRole]? = nil,
                               replacing oldIdentity: CataloguePDFIdentity? = nil,
                               with newIdentity: CataloguePDFIdentity? = nil) throws -> Data {
        try ReOCRIncrementalWriter.eligibility(of: candidate).get()
        return try withCatalogueRunner {
            try CataloguePDFCopy.updatingHeaders(in: candidate, pageHeaders: pageHeaders, pageRoles: pageRoles,
                                                 replacing: oldIdentity, with: newIdentity, run: $0)
        }
    }

    private static func withCatalogueRunner(_ body: (CataloguePDFCopy.Run) throws -> Data) throws -> Data {
        guard let qpdf = CompressedPage.qpdf else { throw Failure.noQPDF }
        var budget: PDFChildBudget?
        let bytes = try body { arguments, pages in
            let active = budget ?? PDFChildBudget(seconds: PDFChildBudget.secondsPerPage * Double(pages))
            budget = active
            return try run(qpdf, arguments, budget: active)
        }
        try budget?.check()
        return bytes
    }

    /// `sources`' pages in order as one PDF/A-2b file at `url`, written atomically. `pageHeaders`: one entry per page
    /// of the result (`PDFHeaderCarrier`), nil for an empty slot. Returns any warning from the note-link pass.
    @discardableResult
    static func write(_ sources: [URL], pageHeaders: [String?], pageRoles: [PDFPageRole]? = nil, to url: URL,
                      budget: PDFChildBudget, catalogueIdentity: CataloguePDFIdentity? = nil,
                      linkPrintedNotes: Bool = false, linkPrintedNavigation: Bool = false,
                      noteScans: [Int: PDFNoteLinkWriter.Scan] = [:],
                      pageImages: [Int: CGImage] = [:]) throws -> NoteLinkReport {
        let dir = try PDFGenerator.stagingDirectory(in: url.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: dir) }
        let candidate = try prepare(sources, pageHeaders: pageHeaders, pageRoles: pageRoles, in: dir, budget: budget,
                                    catalogueIdentity: catalogueIdentity)
        // The candidate has passed read-back. If linking is requested, its scan owns any remaining deadline.
        let addLinks = linkPrintedNotes || linkPrintedNavigation
        if !addLinks { try budget.check() }
        let output = addLinks
            ? try PDFNoteLinkWriter.linkedCandidate(candidate, budget: budget, scans: noteScans,
                                                    pageImages: pageImages,
                                                    notes: linkPrintedNotes, navigation: linkPrintedNavigation)
            : (url: candidate, report: NoteLinkReport())
        try PDFGenerator.installArchival(output.url, at: url)
        return output.report
    }

    /// The bounded header-edit API still returns bytes.
    static func data(_ sources: [URL], pageHeaders: [String?], pageRoles: [PDFPageRole]? = nil,
                     budget: PDFChildBudget? = nil, catalogueIdentity: CataloguePDFIdentity? = nil,
                     replacing: (index: Int, page: URL)? = nil) throws -> Data {
        let budget = budget ?? PDFChildBudget(seconds: PDFChildBudget.secondsPerPage * Double(max(1, pageHeaders.count)))
        let dir = try PDFGenerator.stagingDirectory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let candidate = try prepare(sources, pageHeaders: pageHeaders, pageRoles: pageRoles, in: dir, budget: budget,
                                    catalogueIdentity: catalogueIdentity, editing: sources.count == 1, replacing: replacing)
        try budget.check()
        return try Data(contentsOf: candidate)
    }

    private static func prepare(_ sources: [URL], pageHeaders: [String?], pageRoles: [PDFPageRole]?, in dir: URL,
                                budget: PDFChildBudget, catalogueIdentity: CataloguePDFIdentity?,
                                editing: Bool = false,
                                replacing: (index: Int, page: URL)? = nil) throws -> URL {
        try budget.check()
        guard let qpdf = CompressedPage.qpdf else { throw Failure.noQPDF }
        guard let first = sources.first, !pageHeaders.isEmpty,
              pageRoles == nil || pageRoles?.count == pageHeaders.count else { throw PDFError.writeFailed }

        let needsMerge = !editing && sources.count > 1
        let input = needsMerge ? dir.appendingPathComponent("merged.pdf") : first
        let patch = dir.appendingPathComponent("patch.json")
        let out = dir.appendingPathComponent("out.pdf")

        guard replacing == nil || editing else { throw PDFError.writeFailed }
        if needsMerge {
            try run(qpdf, ["--empty", "--pages"] + sources.map(\.path) + ["--", input.path], budget: budget)
        }
        let shape = try jsonShape(qpdf, input, budget: budget, includePages: replacing != nil)
        var objects: [String: Any] = [:]
        if !editing, shape.trailer["/Info"] != nil {
            // A new packet has its own properties. Remove the source /Info in the same object update.
            var trailer = shape.trailer
            trailer["/Info"] = nil
            objects["trailer"] = ["value": trailer]
        }
        var maxObject = shape.maxObject
        if let replacing {
            guard shape.pages.count == pageHeaders.count, shape.pages.indices.contains(replacing.index) else {
                throw PDFError.writeFailed
            }
            let replacement = try jsonShape(qpdf, replacing.page, budget: budget, includePages: true, includeStreams: true)
            try replacePage(shape.pages[replacing.index], in: shape, with: replacement,
                            objects: &objects, maxObject: &maxObject)
        }
        let packet = editing
            ? try editedMetadata(of: input, pageHeaders: pageHeaders, pageRoles: pageRoles,
                                 catalogueIdentity: catalogueIdentity)
            : metadata(pageHeaders: pageHeaders, pageRoles: pageRoles, catalogueIdentity: catalogueIdentity)
        guard let xmp = packet,
              let icc = CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData() as Data? else {
            throw Failure.check("the metadata could not be made")
        }
        let m = maxObject
        var catalog = shape.catalog
        catalog["/Metadata"] = "\(m + 1) 0 R"
        catalog["/OutputIntents"] = ["\(m + 2) 0 R"]
        objects["obj:\(shape.root)"] = ["value": catalog]
        objects["obj:\(m + 1) 0 R"] = ["stream": ["dict": ["/Type": "/Metadata", "/Subtype": "/XML"],
                                                 "data": xmp.base64EncodedString()]]
        objects["obj:\(m + 2) 0 R"] = ["value": ["/Type": "/OutputIntent", "/S": "/GTS_PDFA1",
                                                "/OutputConditionIdentifier": "u:sRGB IEC61966-2.1",
                                                "/Info": "u:sRGB IEC61966-2.1", "/DestOutputProfile": "\(m + 3) 0 R"]]
        objects["obj:\(m + 3) 0 R"] = ["stream": ["dict": ["/N": 3], "data": icc.base64EncodedString()]]
        let update: [String: Any] = ["qpdf": [
            ["jsonversion": 2, "pushedinheritedpageresources": false, "calledgetallpages": false, "maxobjectid": m + 3],
            objects,
        ]]
        // Slashes unescaped: qpdf reads "\/" in a stream's base64 as invalid input.
        try JSONSerialization.data(withJSONObject: update, options: .withoutEscapingSlashes).write(to: patch)
        try run(qpdf, [input.path, "--update-from-json=" + patch.path, "--newline-before-endstream", out.path], budget: budget)

        try check(out, against: sources, pageHeaders: pageHeaders, pageRoles: pageRoles, xmp: xmp,
                  catalogueIdentity: catalogueIdentity, budget: budget, editing: editing, replacing: replacing)
        return out
    }

    /// Keep the original page object so destinations, annotations, and the page tree still refer to the same page.
    /// Import only the objects needed to draw the new page, with fresh object numbers in the original PDF.
    private static func replacePage(_ target: String, in source: PDFObjects, with replacement: PDFObjects,
                                    objects: inout [String: Any], maxObject: inout Int) throws {
        guard replacement.pages.count == 1, let pageRef = replacement.pages.first,
              let page = replacement.dictionary(pageRef), var original = source.dictionary(target) else {
            throw Failure.check("the replacement is not a single PDF page")
        }
        guard original["/StructParents"] == nil, replacement.catalog["/StructTreeRoot"] == nil else {
            throw Failure.check("replacing this page would invalidate its PDF structure tags")
        }
        func hasAnnotations(_ page: [String: Any], in pdf: PDFObjects) -> Bool {
            guard let entry = page["/Annots"] else { return false }
            let value = (entry as? String).flatMap { pdf.value($0) } ?? entry
            return !(value is NSNull) && (value as? [Any])?.isEmpty != true
        }
        guard !hasAnnotations(original, in: source), !hasAnnotations(page, in: replacement) else {
            throw Failure.check("replacing this page would invalidate its annotations")
        }
        func inherited(_ key: String) -> Any? {
            var node = page
            var seen = Set<String>()
            while true {
                if let value = node[key] { return value }
                guard let parent = node["/Parent"] as? String, seen.insert(parent).inserted,
                      let dictionary = replacement.dictionary(parent) else { return nil }
                node = dictionary
            }
        }
        guard let mediaBox = inherited("/MediaBox") else {
            throw Failure.check("the replacement page has no media box")
        }
        var references = [pageRef: target]
        // qpdf JSON encodes literal strings with a u: or b: prefix. Only object references match an object key.
        func importValue(_ value: Any) -> Any {
            if let ref = value as? String, ref.first?.isNumber == true, ref.hasSuffix(" R") {
                if let existing = references[ref] { return existing }
                // An undefined reference is PDF null. Its object number could be in use in the source.
                guard let object = replacement.objects["obj:" + ref] else { return NSNull() }
                maxObject += 1
                let fresh = "\(maxObject) 0 R"
                references[ref] = fresh
                let copy = importValue(object)
                objects["obj:" + fresh] = copy
                return fresh
            }
            if let dictionary = value as? [String: Any] { return dictionary.mapValues(importValue) }
            if let array = value as? [Any] { return array.map(importValue) }
            return value
        }
        original["/MediaBox"] = importValue(mediaBox)
        original["/CropBox"] = importValue(inherited("/CropBox") ?? mediaBox)
        original["/Rotate"] = importValue(inherited("/Rotate") ?? 0)
        original["/Resources"] = importValue(inherited("/Resources") ?? [:])
        for key in ["/Contents", "/BleedBox", "/TrimBox", "/ArtBox", "/UserUnit", "/Group", "/Thumb"] {
            original[key] = page[key].map(importValue)
        }
        objects["obj:" + target] = ["value": original]
    }

    /// The result opens with every page in order, each with its source's size, turn and text, its XMP as written
    /// (unfiltered, so PDFium's rewrite in an Improve OCR revision keeps it) and the header/role lists as given.
    private static func check(_ url: URL, against sources: [URL], pageHeaders: [String?], pageRoles: [PDFPageRole]?,
                              xmp: Data, catalogueIdentity: CataloguePDFIdentity?, budget: PDFChildBudget, editing: Bool,
                              replacing: (index: Int, page: URL)?) throws {
        guard let made = PDFDocument(url: url), let ref = made.documentRef else { throw Failure.check("the file does not open") }
        guard editing || ref.info == nil else { throw Failure.check("the source document info was retained") }
        guard !ref.isEncrypted else { throw Failure.check("an encrypted file cannot be saved as PDF/A") }
        guard made.pageCount == pageHeaders.count else { throw Failure.check("the header list does not fit the pages") }
        let replacement = replacing.flatMap { PDFDocument(url: $0.page) }
        var index = 0
        for source in sources {
            try autoreleasepool {
                guard let doc = PDFDocument(url: source), !doc.isLocked else { throw PDFError.sourceUnreadable(source) }
                if editing { try checkDocumentEntries(doc, made) }
                let base = index
                for i in 0..<doc.pageCount {
                    try budget.check()
                    try autoreleasepool {
                        guard let old = doc.page(at: i),
                              let page = replacing?.index == index ? replacement?.page(at: 0) : old,
                              index < made.pageCount, let p = made.page(at: index),
                              ReOCRPreservationCheck.sameRect(p.bounds(for: .mediaBox), page.bounds(for: .mediaBox)),
                              ReOCRPreservationCheck.sameRect(p.bounds(for: .cropBox), page.bounds(for: .cropBox)),
                              p.rotation == page.rotation,
                              (p.string ?? "") == (page.string ?? ""),
                              !editing || p.label == old.label,
                              annotationsAgree(old, p, offset: base) else {
                            throw Failure.check("page \(index + 1) does not read back as it was")
                        }
                        index += 1
                    }
                }
            }
        }
        guard made.pageCount == index else { throw Failure.check("the file does not have every page") }
        var stream: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard let catalog = ref.catalog, CGPDFDictionaryGetStream(catalog, "Metadata", &stream), let stream,
              let dict = CGPDFStreamGetDictionary(stream), !CGPDFDictionaryGetObject(dict, "Filter", nil),
              CGPDFStreamCopyData(stream, &format) as Data? == xmp, format == .raw else {
            throw Failure.check("the XMP does not read back as written")
        }
        let wanted = pageHeaders.map { $0.flatMap { $0.isEmpty ? nil : $0 } }
        if (pageRoles != nil || wanted.contains(where: { $0 != nil })), PDFHeaderCarrier.pages(of: ref) != wanted {
            throw Failure.check("the headers do not read back")
        }
        if let pageRoles, PDFHeaderCarrier.roles(of: ref) != pageRoles {
            throw Failure.check("the page roles do not read back")
        }
        if let catalogueIdentity, CataloguePDFIdentity.identity(in: ref) != catalogueIdentity {
            throw Failure.check("the catalogue identity does not read back")
        }
    }

    private static let documentCatalogKeys = [
        "Outlines", "PageLabels", "Names", "Dests", "OpenAction", "StructTreeRoot", "Lang", "ViewerPreferences",
    ]

    /// A Quartz redraw would discard these entries along with the original page objects.
    static func hasDocumentEntries(_ document: PDFDocument) -> Bool {
        guard let ref = document.documentRef, let catalog = ref.catalog else { return false }
        return ref.info != nil || documentCatalogKeys.contains { CGPDFDictionaryGetObject(catalog, $0, nil) }
    }

    private static func checkDocumentEntries(_ before: PDFDocument, _ after: PDFDocument) throws {
        guard let old = before.documentRef, let new = after.documentRef,
              let oldCatalog = old.catalog, let newCatalog = new.catalog else {
            throw Failure.check("the document catalog could not be read")
        }
        for key in documentCatalogKeys {
            var original: CGPDFObjectRef?
            var copy: CGPDFObjectRef?
            _ = CGPDFDictionaryGetObject(oldCatalog, key, &original)
            _ = CGPDFDictionaryGetObject(newCatalog, key, &copy)
            guard original.map(CGPDFObjectGetType) == copy.map(CGPDFObjectGetType) else {
                throw Failure.check("the document catalog's /\(key) entry did not read back")
            }
        }
        guard (old.info == nil) == (new.info == nil),
              NSDictionary(dictionary: before.documentAttributes ?? [:])
                .isEqual(to: after.documentAttributes ?? [:]) else {
            throw Failure.check("the document information did not read back")
        }
    }

    private static func annotationsAgree(_ before: PDFPage, _ after: PDFPage, offset: Int) -> Bool {
        let originals = before.annotations
        let copies = after.annotations
        guard originals.count == copies.count else { return false }
        return zip(originals, copies).allSatisfy { a, b in
            guard a.type == b.type, ReOCRPreservationCheck.sameRect(a.bounds, b.bounds),
                  a.contents == b.contents, a.shouldDisplay == b.shouldDisplay, a.shouldPrint == b.shouldPrint,
                  a.hasAppearanceStream == b.hasAppearanceStream else { return false }
            let destination = (a.action as? PDFActionGoTo)?.destination ?? a.destination
            let copied = (b.action as? PDFActionGoTo)?.destination ?? b.destination
            guard let destination else {
                if let url = (a.action as? PDFActionURL)?.url { return url == (b.action as? PDFActionURL)?.url }
                return copied == nil && a.action == nil && b.action == nil &&
                    a.value(forAnnotationKey: .destination) == nil && b.value(forAnnotationKey: .destination) == nil
            }
            guard let old = destination.page, let copied, let new = copied.page,
                  let oldDoc = before.document, let newDoc = after.document,
                  old.document === oldDoc, new.document === newDoc else { return false }
            let index = oldDoc.index(for: old)
            return (0..<oldDoc.pageCount).contains(index) && index + offset == newDoc.index(for: new) &&
                ReOCRPreservationCheck.sameReal(destination.point.x, copied.point.x) &&
                ReOCRPreservationCheck.sameReal(destination.point.y, copied.point.y) &&
                ReOCRPreservationCheck.sameReal(destination.zoom, copied.zoom)
        }
    }

    /// A single-document edit keeps the original XMP and trailer /Info. Use /Info as the source of
    /// truth for its standard XMP counterparts, and keep all other properties in the packet.
    private static func editedMetadata(of source: URL, pageHeaders: [String?], pageRoles: [PDFPageRole]?,
                                       catalogueIdentity: CataloguePDFIdentity?) throws -> Data? {
        guard let document = CGPDFDocument(source as CFURL), let catalog = document.catalog else {
            throw PDFError.sourceUnreadable(source)
        }
        defer { withExtendedLifetime(document) {} }
        let base: Data
        if CGPDFDictionaryGetObject(catalog, "Metadata", nil) {
            guard let packet = ReOCRPreservationCheck.metadata(of: document, requireKnownStreamKeys: true) else {
                throw Failure.check("the source metadata could not be read")
            }
            base = packet
        } else {
            guard let packet = metadata(pageHeaders: []) else { return nil }
            base = packet
        }
        var packet = try synchronizedMetadata(base, info: document.info)
        let existing = PDFHeaderCarrier.metadata(inXMP: packet)
        if existing.headers != nil || existing.roles != nil || pageRoles != nil
            || pageHeaders.contains(where: { $0?.isEmpty == false }) {
            guard let updated = PDFHeaderCarrier.replacing(pages: pageHeaders, roles: pageRoles, in: packet) else {
                throw Failure.check("the source XMP could not carry the updated page headers")
            }
            packet = updated
        }
        if let catalogueIdentity {
            if let existing = CataloguePDFIdentity.identity(inXMP: packet) {
                guard existing == catalogueIdentity else {
                    throw Failure.check("a header edit cannot change the source catalogue identity")
                }
            } else {
                return catalogueIdentity.adding(to: packet)
            }
        }
        return packet
    }

    private static func synchronizedMetadata(_ packet: Data, info: CGPDFDictionaryRef?) throws -> Data {
        let xml = try XMLDocument(data: packet, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace])
        let rdfNamespace = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        let namespaces = ["pdfaid": "http://www.aiim.org/pdfa/ns/id/", "pdf": "http://ns.adobe.com/pdf/1.3/",
                          "xmp": "http://ns.adobe.com/xap/1.0/", "dc": "http://purl.org/dc/elements/1.1/"]
        guard xml.dtd == nil, let root = xml.rootElement(),
              let rdf = ([root] + (root.children ?? []))
                .first(where: { $0.localName == "RDF" && $0.uri == rdfNamespace }) as? XMLElement else {
            throw Failure.check("the source XMP does not have a document RDF packet")
        }
        let declarations = namespaces.sorted(by: { $0.key < $1.key })
            .map { "xmlns:\($0.key)=\"\($0.value)\"" }.joined(separator: " ")
        let additions = try XMLElement(xmlString:
            "<rdf:Description rdf:about=\"\" xmlns:rdf=\"\(rdfNamespace)\" \(declarations)/>")
        let iso = ISO8601DateFormatter()
        let descriptions = (rdf.children ?? []).compactMap { $0 as? XMLElement }
            .filter { $0.localName == "Description" && $0.uri == rdfNamespace }
        var changed = false

        func set(_ prefix: String, _ name: String, _ value: String, array: String? = nil, date: Date? = nil) throws {
            guard let namespace = namespaces[prefix] else { return }
            let matches = descriptions.flatMap { ($0.children ?? []) + ($0.attributes ?? []) }
                .filter { $0.localName == name && $0.uri == namespace }
            guard matches.count <= 1 else { throw Failure.check("duplicate XMP property \(prefix):\(name)") }

            if let array {
                let oldContainer = matches.first?.children?
                    .first { $0.localName == array && $0.uri == rdfNamespace } as? XMLElement
                if let oldContainer {
                    let oldItems = (oldContainer.children ?? []).compactMap { $0 as? XMLElement }
                        .filter { $0.localName == "li" && $0.uri == rdfNamespace }
                    if array == "Seq", oldItems.count > 1 {
                        let authors = oldItems.compactMap(\.stringValue)
                        // PDF/A-2 permits author lists. Keep the separate names when the document information
                        // gives the first author or gives the same list in its single writable string.
                        guard authors.first == value || authors.joined(separator: "; ") == value else {
                            throw Failure.check("the source XMP author list conflicts with the document information")
                        }
                        return
                    }
                    let item = array == "Alt"
                        ? oldItems.first { $0.attribute(forName: "xml:lang")?.stringValue == "x-default" }
                        : oldItems.first
                    if let item {
                        if item.stringValue != value {
                            item.stringValue = value
                            changed = true
                        }
                        return
                    }
                }
                let itemName = oldContainer.map { container in
                    container.prefix.flatMap { $0.isEmpty ? nil : "\($0):li" } ?? "li"
                } ?? "rdf:li"
                let item = XMLElement(name: itemName, uri: rdfNamespace)
                item.stringValue = value
                if array == "Alt", let lang = XMLNode.attribute(withName: "xml:lang", stringValue: "x-default") as? XMLNode {
                    item.addAttribute(lang)
                }
                if let oldContainer {
                    oldContainer.insertChild(item, at: 0)
                } else {
                    matches.first?.detach()
                    let property = XMLElement(name: "\(prefix):\(name)", uri: namespace)
                    let container = XMLElement(name: "rdf:\(array)", uri: rdfNamespace)
                    container.addChild(item)
                    property.addChild(container)
                    additions.addChild(property)
                }
            } else if let node = matches.first {
                if node.stringValue == value { return }
                if let date, let oldValue = node.stringValue, iso.date(from: oldValue) == date { return }
                node.stringValue = value
            } else {
                let property = XMLElement(name: "\(prefix):\(name)", uri: namespace)
                property.stringValue = value
                additions.addChild(property)
            }
            changed = true
        }

        try set("pdfaid", "part", "2")
        try set("pdfaid", "conformance", "B")
        if let info {
            let fields: [(String, String, String, String?)] = [
                ("Title", "dc", "title", "Alt"), ("Author", "dc", "creator", "Seq"),
                ("Subject", "dc", "description", "Alt"), ("Keywords", "pdf", "Keywords", nil),
                ("Creator", "xmp", "CreatorTool", nil), ("Producer", "pdf", "Producer", nil)
            ]
            for (key, prefix, name, array) in fields {
                var string: CGPDFStringRef?
                if CGPDFDictionaryGetString(info, key, &string), let string,
                   let value = CGPDFStringCopyTextString(string) as String? {
                    try set(prefix, name, value, array: array)
                }
            }
            for (key, name) in [("CreationDate", "CreateDate"), ("ModDate", "ModifyDate")] {
                var string: CGPDFStringRef?
                if CGPDFDictionaryGetString(info, key, &string), let string,
                   let date = CGPDFStringCopyDate(string) as Date? {
                    try set("xmp", name, iso.string(from: date), date: date)
                }
            }
        }
        if !changed, String(data: packet, encoding: .utf8) != nil { return packet }
        if additions.childCount > 0 { rdf.addChild(additions) }
        return Data((xml.children ?? []).map { $0.xmlString }.joined(separator: "\n").utf8)
    }

    /// The XMP packet: PDF/A-2b's identification, the tool and the time, and the header/role lists when present.
    static func metadata(pageHeaders: [String?], pageRoles: [PDFPageRole]? = nil, date: Date = Date(),
                         catalogueIdentity: CataloguePDFIdentity? = nil) -> Data? {
        let stamp = ISO8601DateFormatter.string(from: date, timeZone: .current,
                                                formatOptions: [.withInternetDateTime])
        let base = """
            <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
            <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about="" xmlns:pdfaid="http://www.aiim.org/pdfa/ns/id/">
            <pdfaid:part>2</pdfaid:part>
            <pdfaid:conformance>B</pdfaid:conformance>
            </rdf:Description>
            <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/">
            <xmp:CreatorTool>Archive Processor</xmp:CreatorTool>
            <xmp:CreateDate>\(stamp)</xmp:CreateDate>
            <xmp:ModifyDate>\(stamp)</xmp:ModifyDate>
            </rdf:Description>
            </rdf:RDF>
            </x:xmpmeta>
            <?xpacket end="w"?>
            """
        var packet = Data(base.utf8)
        if pageRoles != nil || pageHeaders.contains(where: { $0?.isEmpty == false }) {
            guard let withHeaders = PDFHeaderCarrier.adding(pages: pageHeaders, roles: pageRoles, to: packet) else {
                return nil
            }
            packet = withHeaders
        }
        if let catalogueIdentity { return catalogueIdentity.adding(to: packet) }
        return packet
    }

    private struct PDFObjects {
        let root: String
        let catalog: [String: Any]
        let trailer: [String: Any]
        let maxObject: Int
        let objects: [String: Any]
        let pages: [String]

        func value(_ reference: String) -> Any? {
            (objects["obj:" + reference] as? [String: Any])?["value"]
        }

        func dictionary(_ reference: String) -> [String: Any]? {
            value(reference) as? [String: Any]
        }
    }

    private static func jsonShape(_ qpdf: URL, _ pdf: URL, budget: PDFChildBudget,
                                  includePages: Bool, includeStreams: Bool = false) throws -> PDFObjects {
        var args = ["--json=2", "--json-key=qpdf"]
        if includePages { args.append("--json-key=pages") }
        if includeStreams { args += ["--json-stream-data=inline", "--decode-level=none"] }
        let json = try run(qpdf, args + [pdf.path], budget: budget)
        guard let top = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let q = top["qpdf"] as? [Any], q.count == 2,
              let header = q[0] as? [String: Any], let maxObject = header["maxobjectid"] as? Int,
              let objects = q[1] as? [String: Any],
              let trailer = (objects["trailer"] as? [String: Any])?["value"] as? [String: Any],
              let root = trailer["/Root"] as? String,
              let catalog = (objects["obj:" + root] as? [String: Any])?["value"] as? [String: Any] else {
            throw Failure.qpdf("its JSON could not be read")
        }
        let pages = (top["pages"] as? [[String: Any]] ?? []).compactMap { $0["object"] as? String }
        return PDFObjects(root: root, catalog: catalog, trailer: trailer,
                          maxObject: maxObject, objects: objects, pages: pages)
    }

    /// Runs qpdf; its output. Exit 3 ("succeeded with warnings") fails too: qpdf can write a damaged picture as empty,
    /// which no text or page-box read-back sees (S-462).
    @discardableResult
    static func run(_ qpdf: URL, _ arguments: [String], budget: PDFChildBudget) throws -> Data {
        let process = Process()
        process.executableURL = qpdf
        process.arguments = arguments
        let (data, message) = try budget.capture(process)
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let text = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.qpdf(text.isEmpty ? "exit \(process.terminationStatus)" : String(text.prefix(300)))
        }
        return data
    }
}
