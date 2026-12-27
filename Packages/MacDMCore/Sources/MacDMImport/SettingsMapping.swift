import Foundation
import MacDMModels

/// Settings values that belong in the secret store. Its description hides them.
struct SettingsSecrets: Sendable, CustomStringConvertible, CustomReflectable {
    /// Set when HyperDM's proxy was taken over; `proxyPassword` nil then clears an old one.
    var replacesProxy = false
    var proxyPassword: String?
    var webhookURL: String?

    var description: String { "SettingsSecrets" }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// The tables of spec/03 section 2.4, laid over MacDM's present settings.
struct SettingsMapping {
    var settings: Settings
    var secrets = SettingsSecrets()
    /// HyperDM's key names.
    var imported: [String] = []
    var skipped: [String] = []
    var warnings: [String] = []
    var unmapped: [String: JSONValue] = [:]

    private var object: LenientObject
    private static let privateKeys: Set<String> = ["proxy", "webhook_url"]

    init(_ fields: [String: JSONValue], extensions: JSONValue?, over current: Settings) {
        settings = current
        object = LenientObject(fields)
        for key in fields.keys.sorted() { map(key) }
        for key in object.mismatched {
            warnings.append("The setting \(key) was in an unknown form and was left out.")
            if !Self.privateKeys.contains(key) { unmapped["settings.\(key)"] = fields[key] }
        }
        mapExtensions(extensions)
    }

    private mutating func map(_ key: String) {
        switch key {
        case "download_dir":
            guard let text = object.text(key) else { return skip(key) }
            guard let path = text.asAbsoluteDirectory else { return skip(key, "The download folder was not a full path and was left out.") }
            settings.downloadDirectory = path
            take(key)
        case "default_connections": clamp(key, to: 1...Int64(ConnectionPolicy.maximumConnections), \.adaptiveStart)
        case "max_running_jobs": clamp(key, to: 0...10_000, \.maxRunningJobs)
        case "connect_timeout_secs": clamp(key, to: 5...120, \.connectTimeout)
        case "read_idle_timeout_secs": clamp(key, to: 10...600, \.readIdleTimeout)
        case "global_limit_bps": limit(key, "overall", \.globalLimit)
        case "job_limit_bps": limit(key, "per-download", \.defaultJobLimit)
        case "duplicate":
            guard let text = object.string(key) else { return skip(key) }
            let policy = DuplicatePolicy(rawValue: text.lowercased())
            if policy == nil { warnings.append("The rule for duplicate names was unknown, so new files are numbered.") }
            settings.duplicatePolicy = policy ?? .number
            take(key)
        case "after_done":
            settings.afterAllDownloads = .none
            if let text = object.text(key), text.lowercased() != "none" {
                warnings.append("The action after all downloads (\"\(FileName.sanitise(text).prefix(40))\") was not carried over. Set it again if you want it.")
            }
            skip(key)
        case "density":
            guard let text = object.string(key) else { return skip(key) }
            settings.compactRows = text.lowercased() == "compact"
            take(key)
        case "clipboard_watch": flag(key, \.clipboardWatch)
        case "organize_subfolders": flag(key, \.sortIntoCategoryFolders)
        case "auto_extract": flag(key, \.autoExtract)
        case "show_complete_dialog": flag(key, \.notifyOnComplete)
        case "user_agent":
            guard let text = object.text(key), !text.hasPrefix("HyperDownloadManager/") else { return skip(key) }
            guard text.isSafeHeaderValue else { return skip(key, "The browser identification cannot be sent and was left out.") }
            settings.userAgent = text
            take(key)
        case "proxy": proxy(key)
        case "proxy_bypass":
            guard let hosts = hostList(key) else { return skip(key) }
            settings.proxyBypass = hosts
            take(key)
        case "post_download_command":
            guard let text = object.text(key) else { return skip(key) }
            settings.postCommand = PostCommand(text: text, enabled: false)
            warnings.append("The command to run after a download was imported but is turned off.")
            take(key)
        case "webhook_url":
            guard let text = object.text(key) else { return skip(key) }
            guard let url = URL(string: text), url.isWebURL else { return skip(key, "The webhook was not a web address and was left out.") }
            secrets.webhookURL = text
            settings.webhook = Webhook(enabled: false, hasURL: true)
            warnings.append("The webhook was imported but is turned off.")
            take(key)
        case "windows_local_time":
            if object.bool(key) == false {
                warnings.append("Hyper Download Manager used UTC for its schedule. MacDM uses local time.")
            }
            skip(key)
        case "rss_feeds": feeds(key)
        case "schedule_windows", "bandwidth_windows", "speed_profiles":
            if record(key) { warnings.append("\(key) could not be carried over. Its value is in the list of unmapped values.") }
            skip(key)
        case "theme", "locale", "telemetry", "usage_stats", "crash_reports": skip(key)
        default:
            // Cloud storage, peer-to-peer, and anything a newer HyperDM added.
            record(key)
            skip(key)
        }
    }

    // MARK: Kinds of value

    private mutating func take(_ key: String) { imported.append(key) }

    private mutating func skip(_ key: String, _ warning: String? = nil) {
        skipped.append(key)
        if let warning { warnings.append(warning) }
    }

    @discardableResult
    private mutating func record(_ key: String) -> Bool {
        guard let value = object.fields[key], !value.isBlank else { return false }
        unmapped["settings.\(key)"] = value
        return true
    }

    private mutating func flag(_ key: String, _ target: WritableKeyPath<Settings, Bool>) {
        guard let value = object.bool(key) else { return skip(key) }
        settings[keyPath: target] = value
        take(key)
    }

    private mutating func clamp(_ key: String, to range: ClosedRange<Int64>, _ target: WritableKeyPath<Settings, Int>) {
        guard let value = object.integer(key) else { return skip(key) }
        settings[keyPath: target] = Int(min(max(value, range.lowerBound), range.upperBound))
        take(key)
    }

    private mutating func limit(_ key: String, _ what: String, _ target: WritableKeyPath<Settings, Int64>) {
        guard let value = object.integer(key) else { return skip(key) }
        settings[keyPath: target] = max(value, 0)
        if value > 0 {
            // The global limit has a switch of its own in MacDM, and an assumed unit is no reason to turn it on.
            let state = target == \.globalLimit && !settings.limitEnabled ? "It is switched off; check it before you turn it on." : "Check it."
            warnings.append("The \(what) speed limit was imported as \(value.formatted(.byteCount(style: .file))) per second (unit assumed). \(state)")
        }
        take(key)
    }

    private mutating func proxy(_ key: String) {
        guard let text = object.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return skip(key) }
        guard !text.isEmpty else {
            settings.proxy = ""
            secrets.replacesProxy = true
            return take(key)
        }
        guard var parts = URLComponents(string: text), ["http", "https", "socks5"].contains(parts.scheme?.lowercased()),
              parts.host?.isEmpty == false else {
            return skip(key, "The proxy was in an unknown form and was left out.")
        }
        let password = parts.password
        parts.password = nil
        guard let clean = parts.string else { return skip(key, "The proxy was in an unknown form and was left out.") }
        settings.proxy = clean
        secrets.replacesProxy = true
        secrets.proxyPassword = password?.isEmpty == false ? password : nil
        take(key)
    }

    /// A list, or one string separated by commas, semicolons, or white space.
    private mutating func hostList(_ key: String) -> [String]? {
        guard let value = object.fields[key], value != .null else { return nil }
        if case .string(let text) = value {
            return text.split { $0 == "," || $0 == ";" || $0.isWhitespace }.map(String.init)
        }
        if let hosts = Self.strings(value) { return hosts }
        record(key)
        warnings.append("The setting \(key) was in an unknown form and was left out.")
        return nil
    }

    private mutating func feeds(_ key: String) {
        guard let entries = object.array(key), !entries.isEmpty else { return skip(key) }
        var known = Set(settings.feeds.map(\.url))
        var unknown: [JSONValue] = []
        for entry in entries {
            guard let text = entry.stringValue ?? entry["url"]?.stringValue, let parsed = URL(string: text), parsed.isWebURL else {
                unknown.append(entry)
                continue
            }
            let (url, credentials) = parsed.separatingUserInfo()
            if credentials != nil { warnings.append("A feed's user name and password were not carried over.") }
            if known.insert(url).inserted { settings.feeds.append(Feed(url: url, enabled: false)) }
        }
        if !unknown.isEmpty {
            unmapped["settings.\(key)"] = .array(unknown)
            warnings.append("\(unknown.count) feeds were in an unknown form and were left out.")
        }
        if unknown.count == entries.count { skip(key) } else { take(key) }
    }

    private mutating func mapExtensions(_ value: JSONValue?) {
        guard let value, value != .null else { return }
        guard let members = value.objectValue else {
            unmapped["extensions"] = value
            return
        }
        for (key, list) in members.sorted(by: { $0.key < $1.key }) {
            let hosts = Self.strings(list)
            switch (key, hosts) {
            case ("allowed", let hosts?): settings.captureAllowedSites = hosts
            case ("blocked", let hosts?): settings.captureBlockedSites = hosts
            default:
                if !list.isBlank { unmapped["extensions.\(key)"] = list }
                skip("extensions.\(key)")
                continue
            }
            take("extensions.\(key)")
        }
    }

    private static func strings(_ value: JSONValue) -> [String]? {
        guard let items = value.arrayValue else { return nil }
        let strings = items.compactMap(\.stringValue)
        return strings.count == items.count ? strings : nil
    }
}
