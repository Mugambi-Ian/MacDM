import Foundation
import MacDMModels

/// Something the owner must be told once after loading (spec/02 section 4.2).
public enum StoreNotice: Sendable, Equatable {
    case recoveredFromBackup
    /// The damaged file was moved here and the list starts empty.
    case startedEmpty(corruptFile: URL)
    /// Written by a newer MacDM; nothing will be saved.
    case readOnlyNewerSchema(version: Int)
}

/// Finds ffmpeg, 7zz, and the other external tools (spec/08 section 5, spec/09 section 5.3).
/// Lives here because both the media and post-processing modules need it.
public actor ToolLocator: ToolLocating {
    public init() {}
    public func locate(_ tool: ExternalTool, preferredPath: String?) async -> ToolLocation? { fatalError("WP18") }
}
