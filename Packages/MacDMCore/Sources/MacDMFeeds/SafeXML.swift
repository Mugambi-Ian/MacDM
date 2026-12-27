import Foundation

/// A small, hardened XML reader for documents from the network (feeds, and later search results).
///
/// It never loads a DTD or an external entity, refuses documents that declare entities, and bounds
/// the size, depth, and number of elements. Common mistakes in real feeds are repaired first: text
/// before the first tag, stray `&`, HTML entities, control characters, a wrong encoding, and
/// namespace prefixes that were never declared.
public enum SafeXML {
    public struct Limits: Sendable, Equatable {
        public var maxBytes = 10 * 1024 * 1024
        public var maxDepth = 64
        public var maxElements = 200_000
        public var maxAttributes = 64
        /// Longer text in one element is cut off.
        public var maxTextBytes = 64 * 1024
        /// Longer attribute values are cut off.
        public var maxAttributeBytes = 8 * 1024

        public init() {}
    }

    public enum Failure: Error, Sendable, Equatable {
        case empty, tooLarge, tooDeep, tooManyElements
        /// The document declares its own XML entities, which is refused outright.
        case entities
        case malformed(code: Int)
    }

    /// Namespace URIs, in the canonical spelling used in `Element.namespace`.
    public enum Namespace {
        public static let none = ""
        public static let atom = "http://www.w3.org/2005/Atom"
        public static let media = "http://search.yahoo.com/mrss/"
        public static let dublinCore = "http://purl.org/dc/elements/1.1/"
        public static let rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
        public static let rss1 = "http://purl.org/rss/1.0/"
        public static let enclosure = "http://purl.oclc.org/net/rss_2.0/enc#"
        public static let content = "http://purl.org/rss/1.0/modules/content/"
        public static let torznab = "http://torznab.com/schemas/2015/feed"
        public static let xml = "http://www.w3.org/XML/1998/namespace"

        /// Used when a document uses a prefix it never declared.
        static let byPrefix = ["atom": atom, "media": media, "dc": dublinCore, "rdf": rdf, "enc": enclosure,
                               "content": content, "torznab": torznab, "xml": xml]

        static func canonical(_ uri: String) -> String {
            uri == "http://search.yahoo.com/mrss" ? media : uri
        }
    }

    public struct Attribute: Sendable, Equatable {
        public var namespace: String
        public var name: String
        public var value: String
    }

    public struct Element: Sendable, Equatable {
        public var namespace: String
        /// Local name, without the prefix.
        public var name: String
        public var attributes: [Attribute]
        /// The element's own character data, not that of its children.
        public var text: String
        public var children: [Element]
        /// The address that relative references inside this element resolve against (`xml:base`).
        public var baseURL: URL?

        public func attribute(_ name: String, namespace: String = Namespace.none) -> String? {
            attributes.first { $0.name == name && $0.namespace == namespace }?.value
        }

        public func children(_ name: String, namespace: String = Namespace.none) -> [Element] {
            children.filter { $0.name == name && $0.namespace == namespace }
        }

        public func first(_ name: String, namespace: String = Namespace.none) -> Element? {
            children.first { $0.name == name && $0.namespace == namespace }
        }

        /// The text of this element and everything inside it (for Atom `xhtml` content).
        public var textContent: String {
            var result = text
            for child in children where result.utf8.count < 64 * 1024 { result += child.textContent }
            return result
        }
    }

    /// Parses `data` and returns the root element.
    public static func parse(_ data: Data, baseURL: URL? = nil, limits: Limits = Limits()) throws(Failure) -> Element {
        guard data.count <= limits.maxBytes else { throw .tooLarge }
        let clean = try XMLRepair.repair(data)
        let builder = TreeBuilder(baseURL: baseURL, limits: limits)
        let parser = XMLParser(data: clean)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = builder
        let succeeded = parser.parse()
        if let failure = builder.failure { throw failure }
        // Anything after the closing tag of the root is junk that some servers append.
        if let root = builder.root { return root }
        if !succeeded { throw .malformed(code: (parser.parserError as NSError?)?.code ?? 0) }
        throw .empty
    }

    private final class TreeBuilder: NSObject, XMLParserDelegate {
        let limits: Limits
        let documentBase: URL?
        var stack: [Element] = []
        var textBytes: [Int] = []
        var prefixes: [String: [String]] = [:]
        var count = 0
        var root: Element?
        var failure: Failure?

        init(baseURL: URL?, limits: Limits) {
            documentBase = baseURL
            self.limits = limits
        }

        private func abort(_ parser: XMLParser, _ reason: Failure) {
            failure = reason
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI uri: String) {
            prefixes[prefix, default: []].append(uri)
        }

        func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
            _ = prefixes[prefix]?.popLast()
        }

        /// `prefix:local` to a namespace and a local name. An undeclared prefix of a known
        /// vocabulary still gets its namespace.
        private func resolve(_ qualified: String) -> (namespace: String, name: String) {
            guard let colon = qualified.firstIndex(of: ":") else { return (Namespace.none, qualified) }
            let prefix = String(qualified[..<colon])
            let name = String(qualified[qualified.index(after: colon)...])
            if let declared = prefixes[prefix]?.last { return (Namespace.canonical(declared), name) }
            if let known = Namespace.byPrefix[prefix] { return (known, name) }
            return (Namespace.none, qualified)
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            guard root == nil else { return abort(parser, .malformed(code: 0)) }
            count += 1
            if count > limits.maxElements { return abort(parser, .tooManyElements) }
            if stack.count >= limits.maxDepth { return abort(parser, .tooDeep) }

            var namespace = Namespace.canonical(namespaceURI ?? "")
            var name = elementName
            if namespace.isEmpty, let qualifiedName, qualifiedName.contains(":") {
                (namespace, name) = resolve(qualifiedName)
            }
            var list: [Attribute] = []
            var base = stack.last?.baseURL ?? documentBase
            for key in attributes.keys.sorted().prefix(limits.maxAttributes) {
                guard key != "xmlns", !key.hasPrefix("xmlns:"), let value = attributes[key] else { continue }
                let resolved = resolve(key)
                let bounded = value.utf8.count > limits.maxAttributeBytes
                    ? String(decoding: value.utf8.prefix(limits.maxAttributeBytes), as: UTF8.self) : value
                list.append(Attribute(namespace: resolved.namespace, name: resolved.name, value: bounded))
                if resolved.namespace == Namespace.xml, resolved.name == "base",
                   let url = URL(string: bounded, relativeTo: base) {
                    base = url.absoluteURL
                }
            }
            stack.append(Element(namespace: namespace, name: name, attributes: list, text: "", children: [], baseURL: base))
            textBytes.append(0)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            guard let element = stack.popLast() else { return }
            textBytes.removeLast()
            if stack.isEmpty {
                root = element
            } else {
                stack[stack.count - 1].children.append(element)
            }
        }

        private func append(_ string: String) {
            guard !stack.isEmpty else { return }
            let room = limits.maxTextBytes - textBytes[textBytes.count - 1]
            guard room > 0 else { return }
            let size = string.utf8.count
            textBytes[textBytes.count - 1] += size
            stack[stack.count - 1].text += size <= room ? string : String(decoding: string.utf8.prefix(room), as: UTF8.self)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { append(string) }

        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            append(String(decoding: block.prefix(limits.maxTextBytes), as: UTF8.self))
        }
    }
}
