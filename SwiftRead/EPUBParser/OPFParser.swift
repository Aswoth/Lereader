import Foundation

struct EPUBMetadata {
    var title: String = ""
    var author: String = ""
    var publisher: String = ""
    var language: String = ""
    var identifier: String = ""
}

struct TOCItem: Identifiable, Hashable {
    var title: String
    var href: String
    var level: Int
    var chapterIndex: Int?

    var id: String { "\(chapterIndex ?? -1)|\(href)|\(title)|\(level)" }
}

enum EPUBPath {
    static func split(_ href: String) -> (path: String, fragment: String) {
        if let hash = href.firstIndex(of: "#") {
            return (String(href[href.startIndex..<hash]), String(href[href.index(after: hash)...]))
        }
        return (href, "")
    }

    static func resolve(_ href: String, relativeTo baseFile: String) -> String {
        resolveHref(href, relativeTo: baseFile).components(separatedBy: "#").first ?? href
    }

    static func resolveHref(_ href: String, relativeTo baseFile: String) -> String {
        let (path, fragment) = split(href)
        let decoded = path.removingPercentEncoding ?? path
        let baseDirectory = (baseFile as NSString).deletingLastPathComponent
        var combined: [String] = []
        if decoded.hasPrefix("/") {
            combined = decoded.split(separator: "/").map(String.init)
        } else {
            if !baseDirectory.isEmpty {
                combined = baseDirectory.split(separator: "/").map(String.init)
            }
            combined.append(contentsOf: decoded.split(separator: "/").map(String.init))
        }
        var stack: [String] = []
        for component in combined {
            switch component {
            case "", ".": continue
            case "..": if !stack.isEmpty { stack.removeLast() }
            default: stack.append(component)
            }
        }
        let resolved = stack.joined(separator: "/")
        return fragment.isEmpty ? resolved : resolved + "#" + fragment
    }
}

final class OPFParser: NSObject, XMLParserDelegate {
    struct ManifestItem {
        var id: String
        var href: String
        var mediaType: String
        var properties: String
    }

    private(set) var metadata = EPUBMetadata()
    private(set) var manifest: [String: ManifestItem] = [:]
    private(set) var spine: [String] = []
    private(set) var tocID: String?
    private(set) var coverID: String?
    private(set) var guideCoverHref: String?

    func parse(xml: String) -> Bool {
        parser = XMLParser(data: Data(xml.utf8))
        parser?.delegate = self
        parser?.shouldResolveExternalEntities = false
        let success = parser?.parse() ?? false
        if !success {
            fallbackParse(xml)
        }
        return !spine.isEmpty
    }

    private var parser: XMLParser?
    private var currentElement = ""
    private var buffer = ""
    private var inMetadata = false

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        currentElement = name
        buffer = ""

        switch name {
        case "metadata":
            inMetadata = true
        case "item":
            if let id = attributeDict["id"] {
                manifest[id] = ManifestItem(id: id,
                                            href: attributeDict["href"] ?? "",
                                            mediaType: attributeDict["media-type"] ?? "",
                                            properties: attributeDict["properties"] ?? "")
            }
        case "itemref":
            if let idref = attributeDict["idref"] { spine.append(idref) }
        case "spine":
            if let toc = attributeDict["toc"], !toc.isEmpty { tocID = toc }
        case "meta":
            if attributeDict["name"]?.lowercased() == "cover", let content = attributeDict["content"] {
                coverID = content
            }
        case "reference":
            if attributeDict["type"]?.lowercased() == "cover", let href = attributeDict["href"], !href.isEmpty {
                guideCoverHref = href
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let value = buffer.trimmed
        switch name {
        case "metadata":
            inMetadata = false
        case "title":
            if inMetadata, metadata.title.isEmpty { metadata.title = value }
        case "creator":
            if inMetadata, metadata.author.isEmpty { metadata.author = value }
        case "publisher":
            if inMetadata, metadata.publisher.isEmpty { metadata.publisher = value }
        case "language":
            if inMetadata, metadata.language.isEmpty { metadata.language = value }
        case "identifier":
            if inMetadata, metadata.identifier.isEmpty { metadata.identifier = value }
        default:
            break
        }
        buffer = ""
    }

    private func fallbackParse(_ xml: String) {
        guard let itemRegex = try? NSRegularExpression(pattern: "(?is)<item\\s+([^>]*)/?>") else { return }
        let ns = xml as NSString
        for match in itemRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let attrs = attributeMap(ns.substring(with: match.range(at: 1)))
            if let id = attrs["id"] {
                manifest[id] = ManifestItem(id: id,
                                            href: attrs["href"] ?? "",
                                            mediaType: attrs["media-type"] ?? "",
                                            properties: attrs["properties"] ?? "")
            }
        }
        guard let spineRegex = try? NSRegularExpression(pattern: "(?is)<itemref\\s+([^>]*)/?>") else { return }
        for match in spineRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let attrs = attributeMap(ns.substring(with: match.range(at: 1)))
            if let idref = attrs["idref"] { spine.append(idref) }
        }
        if let titleRange = xml.range(of: "(?is)<dc:title[^>]*>(.*?)</dc:title>", options: .regularExpression) {
            let raw = String(xml[titleRange])
            metadata.title = raw.replacingOccurrences(of: "(?is)</?dc:title[^>]*>", with: "", options: .regularExpression).trimmed
        }
        if let guideRegex = try? NSRegularExpression(pattern: "(?is)<reference\\s+([^>]*)/?>") {
            for match in guideRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
                let attrs = attributeMap(ns.substring(with: match.range(at: 1)))
                if attrs["type"]?.lowercased() == "cover", let href = attrs["href"], !href.isEmpty {
                    guideCoverHref = href
                    break
                }
            }
        }
    }

    private func attributeMap(_ source: String) -> [String: String] {
        var result: [String: String] = [:]
        guard let regex = try? NSRegularExpression(pattern: "([\\w:-]+)\\s*=\\s*[\"']([^\"']*)[\"']") else { return result }
        let ns = source as NSString
        for match in regex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            result[ns.substring(with: match.range(at: 1)).lowercased()] = ns.substring(with: match.range(at: 2))
        }
        return result
    }
}

enum EPUBNavParser {
    static func parse(_ html: String) -> [TOCItem] {
        let tokens = HTMLTokenizer.tokenize(html)
        var navs: [(type: String, items: [TOCItem])] = []
        var insideNav = false
        var currentType = ""
        var currentItems: [TOCItem] = []
        var orderedListDepth = 0
        var collecting = false
        var currentHref: String?
        var buffer = ""

        for token in tokens {
            switch token {
            case .startTag(let name, let attributes, _):
                switch name {
                case "nav":
                    if !insideNav {
                        insideNav = true
                        currentType = (attributes["epub:type"] ?? attributes["type"] ?? "").lowercased()
                        currentItems = []
                        orderedListDepth = 0
                    }
                case "ol":
                    if insideNav { orderedListDepth += 1 }
                case "a":
                    if insideNav, let href = attributes["href"] {
                        currentHref = href
                        buffer = ""
                        collecting = true
                    }
                default:
                    break
                }
            case .endTag(let name):
                switch name {
                case "nav":
                    if insideNav {
                        navs.append((currentType, currentItems))
                        insideNav = false
                    }
                case "ol":
                    if insideNav { orderedListDepth = max(0, orderedListDepth - 1) }
                case "a":
                    if insideNav, collecting, let href = currentHref {
                        let title = buffer.whiteSpaceCollapsed()
                        if !title.isEmpty {
                            currentItems.append(TOCItem(title: title,
                                                        href: href,
                                                        level: max(0, orderedListDepth - 1),
                                                        chapterIndex: nil))
                        }
                    }
                    collecting = false
                    currentHref = nil
                default:
                    break
                }
            case .text(let text):
                if collecting { buffer += text }
            }
        }

        let chosen = navs.first(where: { $0.type.contains("toc") }) ?? navs.first
        return chosen?.items ?? []
    }
}

final class NCXParser: NSObject, XMLParserDelegate {
    private final class Node {
        var title = ""
        var src = ""
        var children: [Node] = []
    }

    private var roots: [Node] = []
    private var stack: [Node] = []
    private var collectingText = false

    func parse(_ data: Data) -> [TOCItem] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()
        return flatten(level: 0)
    }

    private func flatten(level: Int) -> [TOCItem] {
        var result: [TOCItem] = []
        func walk(_ nodes: [Node], level: Int) {
            for node in nodes {
                let title = node.title.whiteSpaceCollapsed()
                if !title.isEmpty || !node.src.isEmpty {
                    result.append(TOCItem(title: title, href: node.src, level: level, chapterIndex: nil))
                }
                walk(node.children, level: level + 1)
            }
        }
        walk(roots, level: level)
        return result
    }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        switch name {
        case "navPoint":
            let node = Node()
            if let parent = stack.last {
                parent.children.append(node)
            } else {
                roots.append(node)
            }
            stack.append(node)
        case "text":
            collectingText = true
        case "content":
            if let src = attributeDict["src"], let node = stack.last {
                node.src = src
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if collectingText, let node = stack.last {
            node.title += string
        }
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if name == "text" { collectingText = false }
        if name == "navPoint", !stack.isEmpty { stack.removeLast() }
    }
}
