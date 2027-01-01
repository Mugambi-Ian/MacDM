import Foundation
import MacDMModels

/// "Export Diagnostics…": versions, settings without secrets, and job counts (spec/05 section 10).
/// Every field is chosen by name, so that nothing free-form (addresses, paths, commands, host names,
/// cookies, tokens) can get in, including settings added later.
struct Diagnostics: Codable, Equatable {
    struct SettingsSummary: Codable, Equatable {
        var schemaVersion: Int
        var duplicatePolicy: String
        var sortIntoCategoryFolders: Bool
        var compactRows: Bool
        var keepRunningWhenWindowCloses: Bool
        var removeCompletedAfterDays: Int
        var adaptiveConnections: Bool
        var maximumConnections: Int
        var adaptiveStart: Int
        var maxRunningJobs: Int
        var maxTotalConnections: Int
        var usesDefaultUserAgent: Bool
        var connectTimeout: Int
        var readIdleTimeout: Int
        var stallTimeout: Int
        var proxyConfigured: Bool
        var proxyBypassCount: Int
        var globalLimit: Int64
        var defaultJobLimit: Int64
        var limitEnabled: Bool
        var clipboardWatch: Bool
        var captureAPIEnabled: Bool
        var verifyChecksums: Bool
        var autoExtract: Bool
        var commandEnabled: Bool
        var webhookEnabled: Bool
        var feedCount: Int
    }

    var appVersion: String
    var systemVersion: String
    var settings: SettingsSummary
    var jobCount: Int
    var jobsByStatus: [String: Int]
    var jobsByKind: [String: Int]

    init(settings s: Settings, jobs: [Job], appVersion: String, systemVersion: String) {
        self.appVersion = appVersion
        self.systemVersion = systemVersion
        let adaptive = if case .adaptive = s.defaultConnectionPolicy { true } else { false }
        settings = SettingsSummary(
            schemaVersion: s.schemaVersion, duplicatePolicy: s.duplicatePolicy.rawValue,
            sortIntoCategoryFolders: s.sortIntoCategoryFolders, compactRows: s.compactRows,
            keepRunningWhenWindowCloses: s.keepRunningWhenWindowCloses,
            removeCompletedAfterDays: s.removeCompletedAfterDays, adaptiveConnections: adaptive,
            maximumConnections: adaptive ? s.adaptiveMaximum : s.defaultConnectionPolicy.maximum, adaptiveStart: s.adaptiveStart,
            maxRunningJobs: s.maxRunningJobs, maxTotalConnections: s.maxTotalConnections,
            usesDefaultUserAgent: s.userAgent == Settings().userAgent, connectTimeout: s.connectTimeout,
            readIdleTimeout: s.readIdleTimeout, stallTimeout: s.stallTimeout, proxyConfigured: !s.proxy.isEmpty,
            proxyBypassCount: s.proxyBypass.count, globalLimit: s.globalLimit, defaultJobLimit: s.defaultJobLimit,
            limitEnabled: s.limitEnabled, clipboardWatch: s.clipboardWatch, captureAPIEnabled: s.captureAPIEnabled,
            verifyChecksums: s.verifyChecksums, autoExtract: s.autoExtract, commandEnabled: s.postCommand.enabled,
            webhookEnabled: s.webhook.enabled, feedCount: s.feeds.count)
        jobCount = jobs.count
        jobsByStatus = Dictionary(jobs.map { ("\($0.status)", 1) }, uniquingKeysWith: +)
        jobsByKind = Dictionary(jobs.map { ("\($0.kind)", 1) }, uniquingKeysWith: +)
    }

    func json() throws -> Data { try MacDMJSON.encoder(pretty: true).encode(self) }
}
