import Foundation

/// Cleaning for text that came from a source or is sent to one.
enum SearchText {
    /// One line without control or format characters (so no direction overrides or invisible
    /// characters), bounded in characters and in scalars.
    static func line(_ text: String, limit: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var count = 0
        var space = false
        // Bounds the work on a hostile value before anything else looks at it.
        for scalar in text.unicodeScalars.prefix(limit * 8) {
            if scalar.properties.isWhitespace {
                space = !scalars.isEmpty
                continue
            }
            switch scalar.properties.generalCategory {
            case .control, .privateUse, .surrogate, .unassigned: continue
            // The zero width joiner holds emoji together.
            case .format where scalar.value != 0x200D: continue
            default: break
            }
            if count >= limit * 4 { break }
            if space {
                scalars.append(" ")
                space = false
            }
            scalars.append(scalar)
            count += 1
        }
        return String(String(scalars).prefix(limit))
    }
}
