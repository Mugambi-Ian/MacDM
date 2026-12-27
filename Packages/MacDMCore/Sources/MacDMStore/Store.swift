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
