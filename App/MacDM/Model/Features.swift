/// Parts of the interface that wait for the core to be able to do what they say.
enum Features {
    /// Whether finished downloads are compared with a given SHA-256. The post-processor's checksum
    /// stage does nothing yet, so the fields for one are not shown: set this when it works.
    static let verifiesChecksums = false
}
