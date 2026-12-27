import MacDMModels
import SwiftUI

/// The system path control, read only.
struct PathControl: NSViewRepresentable {
    let path: String

    func makeNSView(context: Context) -> NSPathControl {
        let control = NSPathControl()
        control.pathStyle = .standard
        control.isEditable = false
        control.focusRingType = .none
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return control
    }

    func updateNSView(_ control: NSPathControl, context: Context) {
        control.url = URL(filePath: path, directoryHint: .isDirectory)
        control.toolTip = path
        control.setAccessibilityLabel(path)
    }
}
