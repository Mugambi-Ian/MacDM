import Foundation
import MacDMModels

/// One HyperDM job translated by the tables of spec/03 sections 2.1 to 2.3. Adoption is decided later.
struct MappedJob {
    var job: Job
    var secrets = JobSecrets()
    var warnings: [String] = []
    /// Keyed by path, for example `jobs.<id>.colour`.
    var unmapped: [String: JSONValue] = [:]
    var skipReason: String?
    /// As HyperDM wrote them; its file names are built from these.
    var original: Original

    struct Original {
        var url: String
        var name: String
        var directory: String
        var size: Int64
    }

    private static let knownKeys: Set<String> = [
        "id", "name", "url", "dest", "size", "status", "category", "priority", "error", "created_at", "connections",
        "referer", "user_agent", "cookie", "authorization", "headers", "expected_sha256", "explicit_name",
        "auto_category", "follows_default", "paused_by_schedule", "auto_organized",
    ]
    /// Never copied to the unmapped file, even when they have an unexpected type.
    private static let privateKeys: Set<String> = ["url", "cookie", "authorization", "referer", "headers"]

    init(_ fields: [String: JSONValue], fallbackDirectory: String, now: Date) {
        var object = LenientObject(fields)
        var warnings: [String] = []

        let idText = object.string("id")
        let parsedID = idText.flatMap(UUID.init(uuidString:))
        if parsedID == nil { warnings.append("It had no usable identifier, so a new one was made.") }
        let id = parsedID ?? UUID()

        // Address
        let rawURL = object.string("url") ?? ""
        var secrets = JobSecrets()
        var url: URL?
        if let parsed = URL(string: rawURL), parsed.isWebURL {
            let (clean, authorization) = parsed.separatingUserInfo()
            url = clean
            secrets.authorization = authorization
        } else {
            skipReason = "The address is not http or https"
        }

        // Name and place
        let rawName = object.string("name") ?? ""
        if rawName.isEmpty { warnings.append("It had no name, so one was taken from the address.") }
        let addressName = url.map { $0.lastPathComponent == "/" ? "" : $0.lastPathComponent } ?? ""
        let name = FileName.sanitise(rawName.isEmpty ? addressName : rawName)
        if !rawName.isEmpty, !name.isIdentical(to: rawName) { warnings.append("The name was changed to one that is safe for a file.") }

        let rawDirectory = object.string("dest") ?? ""
        let directory: String
        if let absolute = rawDirectory.asAbsoluteDirectory {
            directory = absolute
            var isDirectory: ObjCBool = false
            if !FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory) {
                warnings.append("Its folder does not exist. It is created when the download starts.")
            } else if !isDirectory.boolValue {
                warnings.append("Its folder is not a folder. Choose another before starting it.")
            }
        } else {
            directory = fallbackDirectory
            warnings.append("It had no usable folder, so the default download folder is used.")
        }

        let size = object.integer("size") ?? 0
        original = Original(url: rawURL, name: rawName, directory: directory, size: size)

        // Request
        var context = RequestContext()
        if let referer = object.text("referer") {
            if let parsed = URL(string: referer), parsed.isWebURL {
                context.referer = parsed.separatingUserInfo().url
            } else {
                warnings.append("Its referring page was not a web address and was left out.")
            }
        }
        func headerValue(_ text: String?, _ what: String) -> String? {
            guard let text else { return nil }
            guard text.isSafeHeaderValue else {
                warnings.append("Its \(what) contained characters that cannot be sent and was left out.")
                return nil
            }
            return text
        }
        context.userAgent = headerValue(object.text("user_agent"), "browser identification")
        secrets.cookie = headerValue(object.text("cookie"), "cookie")
        if let authorization = headerValue(object.text("authorization"), "sign-in") { secrets.authorization = authorization }

        var unmapped: [String: JSONValue] = [:]
        let path = "jobs.\(id.uuidString)"
        if let value = fields["headers"], !value.isBlank {
            if let headers = Self.headers(value) {
                for header in headers {
                    guard Self.isToken(header.name), header.value.isSafeHeaderValue else {
                        warnings.append("One of its headers cannot be sent and was left out.")
                        continue
                    }
                    switch header.name.lowercased() {
                    case "cookie": secrets.cookie = secrets.cookie ?? header.value
                    case "authorization": secrets.authorization = secrets.authorization ?? header.value
                    default:
                        if header.isSecret || header.isReserved {
                            warnings.append("The header \(header.name) is set by MacDM and was left out.")
                        } else {
                            context.headers.append(header)
                        }
                    }
                }
            } else {
                warnings.append("Its headers were in an unknown form and were left out.")
                // They may hold a cookie, so only their shape is recorded.
                unmapped["\(path).headers"] = HyperDMState.shape(value)
            }
        }
        context.hasCookie = secrets.cookie != nil
        context.hasAuthorization = secrets.authorization != nil

        // Everything else
        var policy = ConnectionPolicy.default
        let connections = object.integer("connections")
        if object.bool("follows_default") != true, let connections {
            policy = .fixed(Int(min(max(connections, 1), Int64(ConnectionPolicy.maximumConnections))))
        }
        var checksum: String?
        if let text = object.text("expected_sha256")?.lowercased() {
            if text.utf8.count == 64, text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) {
                checksum = text
            } else {
                warnings.append("Its SHA-256 value was not valid and was left out.")
            }
        }
        var created = now
        if let stamp = object.integer("created_at") {
            let seconds = stamp > 1_000_000_000_000 ? Double(stamp) / 1000 : Double(stamp)
            // Up to the year 9999.
            if seconds > 0, seconds < 253_402_300_800 { created = Date(timeIntervalSince1970: seconds) }
        }
        let errorText = object.text("error")

        job = Job(
            id: id, name: name, explicitName: object.bool("explicit_name") ?? false,
            sources: url.map { [Source(url: $0)] } ?? [], destinationDirectory: directory,
            totalBytes: size > 0 ? size : nil, status: .paused,
            category: object.string("category").flatMap(Self.category) ?? .classify(fileName: name),
            autoCategory: object.bool("auto_category") ?? true, priority: Int(object.integer("priority") ?? 0),
            connectionPolicy: policy, request: context, expectedSHA256: checksum, origin: .hyperDM(adopted: false),
            createdAt: created.roundedToMilliseconds,
            lastError: errorText.map { JobError(code: "imported", message: $0, date: now.roundedToMilliseconds) })

        // Status
        let status = fields["status"]
        let kind = status?["kind"]?.stringValue ?? status?.stringValue
        switch kind?.lowercased() {
        case "queued", "running", "paused": break
        case "done", "completed", "finished", "complete":
            if let modified = Self.finishedFile(original) {
                job.status = .completed
                job.finalPath = directory + "/" + rawName
                job.receivedBytes = size
                job.completedAt = modified.roundedToMilliseconds
            } else if skipReason == nil {
                skipReason = "It was finished, but its file is missing or has a different size"
            }
        case "failed", "error":
            job.status = .failed
            if job.lastError == nil {
                job.lastError = JobError(code: "imported", message: "This download failed in Hyper Download Manager.",
                                         date: now.roundedToMilliseconds)
            }
        case let unknown?: warnings.append("Its state \"\(FileName.sanitise(unknown).prefix(40))\" is unknown, so it was imported as paused.")
        case nil: warnings.append("It had no state, so it was imported as paused.")
        }

        for (key, value) in status?.objectValue ?? [:] where key != "kind" && !value.isBlank {
            unmapped["\(path).status.\(key)"] = value
        }
        for (key, value) in fields where !Self.knownKeys.contains(key) && !value.isBlank {
            unmapped["\(path).\(key)"] = value
        }
        for key in object.mismatched {
            warnings.append("Its value for \(key) was in an unknown form and was left out.")
            if !Self.privateKeys.contains(key) { unmapped["\(path).\(key)"] = fields[key] }
        }

        self.secrets = secrets
        self.warnings = warnings
        self.unmapped = unmapped
    }

    var isUnfinished: Bool { skipReason == nil && job.status != .completed }

    // MARK: -

    private static func category(_ name: String) -> Category? {
        switch name.lowercased() {
        case "archive", "archives", "compressed": .archives
        case "video", "videos": .video
        case "audio", "music": .music
        case "document", "documents", "doc": .documents
        case "image", "images", "picture": .images
        case "app", "apps", "program", "programs", "software": .apps
        default: nil
        }
    }

    /// `[["Name","Value"]]`, `[{"name":…,"value":…}]`, or `["Name: Value"]`; nil for any other shape.
    private static func headers(_ value: JSONValue) -> [HTTPHeader]? {
        guard let items = value.arrayValue else { return nil }
        var result: [HTTPHeader] = []
        for item in items {
            let name: String?, text: String?
            switch item {
            case .array(let pair) where pair.count == 2: (name, text) = (pair[0].stringValue, pair[1].stringValue)
            case .object: (name, text) = (item["name"]?.stringValue, item["value"]?.stringValue)
            case .string(let line):
                guard let colon = line.firstIndex(of: ":") else { return nil }
                (name, text) = (String(line[..<colon]), String(line[line.index(after: colon)...]))
            default: return nil
            }
            guard let name, let text else { return nil }
            result.append(HTTPHeader(name: name.trimmingCharacters(in: .whitespaces), value: text.trimmingCharacters(in: .whitespaces)))
        }
        return result
    }

    /// A valid header name (RFC 9110 "token").
    private static func isToken(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || "!#$%&'*+-.^_`|~".unicodeScalars.contains($0))
        }
    }

    /// The modification date of the finished file when it is there with the right size.
    private static func finishedFile(_ original: Original) -> Date? {
        guard original.name.isPlainFileName, original.size >= 0,
              let identity = try? ReadOnlyFile(path: original.directory + "/" + original.name).identity(),
              identity.size == original.size else { return nil }
        return identity.modified
    }
}
