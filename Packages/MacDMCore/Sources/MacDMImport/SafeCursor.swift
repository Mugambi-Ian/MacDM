import Foundation

/// Where it is safe to continue a segment (spec/03 section 5.3). HyperDM may have recorded progress
/// for bytes that never reached the disk; those read as zeros in its preallocated file.
enum SafeCursor {
    static let rewind: Int64 = 1 << 20
    static let alignment: Int64 = 4096
    static let block: Int64 = 64 << 10
    static let walkLimit: Int64 = 64 << 20

    /// The result is `start`, or a position at or below `cursor - rewind` whose preceding byte is not zero.
    ///
    /// The specification steps back only over blocks that are entirely zero. A block can also be
    /// half data and half missing, so here the zero end of the last block is given up as well.
    static func find(start: Int64, cursor: Int64, read: (_ offset: Int64, _ count: Int) throws -> [UInt8]) throws -> Int64 {
        guard cursor > start else { return start }
        let first = max(start, alignedDown(cursor - rewind))
        var position = first
        while position > start {
            let length = min(block, position - start)
            let bytes = try read(position - length, Int(length))
            if let last = bytes.lastIndex(where: { $0 != 0 }) {
                let dataEnd = position - length + Int64(last) + 1
                if dataEnd == position { return position }
                if first - position >= walkLimit { return start }
                position = max(start, alignedDown(dataEnd))
            } else {
                if first - position >= walkLimit { return start }
                position -= length
            }
        }
        return start
    }

    private static func alignedDown(_ value: Int64) -> Int64 { value & ~(alignment - 1) }
}
