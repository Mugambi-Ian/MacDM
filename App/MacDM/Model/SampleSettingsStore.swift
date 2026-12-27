import Foundation
import MacDMModels

/// Settings held in memory until the real store is wired in.
actor SampleSettingsStore: SettingsStoring {
    private var value: Settings

    init(_ value: Settings) { self.value = value }

    func load() async throws -> Settings { value }
    func update(_ change: @Sendable (inout Settings) -> Void) async throws -> Settings {
        change(&value)
        return value
    }
}
