import SwiftUI

/// A number that can be typed, with a stepper beside it, at the trailing edge like a pop-up button.
struct NumberField: View {
    let title: LocalizedStringKey
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    /// Shown for 0, such as "Unlimited".
    var zero: String?
    /// Behind the field, such as "seconds".
    var unit: LocalizedStringKey?

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, value: limited, format: CountStyle(zero: zero))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 84)
                    .accessibilityLabel(Text(title))
                Stepper(title, value: limited, in: range, step: step)
                    .labelsHidden()
                    .accessibilityLabel(Text(title))
                    .accessibilityValue(CountStyle(zero: zero).format(value))
                if let unit { Text(unit).foregroundStyle(.secondary) }
            }
        }
    }

    private var limited: Binding<Int> {
        Binding { value } set: { value = min(max($0, range.lowerBound), range.upperBound) }
    }
}

/// A whole number, with a word for 0.
struct CountStyle: ParseableFormatStyle, ParseStrategy {
    var zero: String?

    var parseStrategy: CountStyle { self }

    func format(_ value: Int) -> String {
        if value == 0, let zero { return zero }
        return value.formatted(.number.grouping(.never))
    }

    func parse(_ text: String) throws -> Int {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let zero, text.isEmpty || text.localizedCaseInsensitiveCompare(zero) == .orderedSame { return 0 }
        return try Int(text, format: .number)
    }
}

/// Bytes a second, or no limit. Saved when editing ends.
struct SpeedLimitField: View {
    let title: LocalizedStringKey
    /// nil: no limit.
    let limit: Int64?
    let commit: (Int64?) -> Void

    @State private var text = ""
    @State private var unit = SpeedUnit.kilobytes
    @FocusState private var focused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack {
                TextField(title, text: $text, prompt: Text("None"))
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel(Text(title))
                    .frame(width: 90)
                    .focused($focused)
                    .onSubmit(save)
                Picker("Unit", selection: $unit) {
                    ForEach(SpeedUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .onChange(of: unit) { if !text.isEmpty { save() } }
            }
        }
        .onAppear(perform: show)
        .onChange(of: limit) { if !focused { show() } }
        .onChange(of: focused) { if !focused { save() } }
        .onDisappear(perform: save)
    }

    private func show() {
        (text, unit) = Self.shown(limit)
    }

    static func shown(_ limit: Int64?) -> (text: String, unit: SpeedUnit) {
        guard let limit, limit > 0 else { return ("", .kilobytes) }
        let unit = limit >= SpeedUnit.megabytes.rawValue ? SpeedUnit.megabytes : .kilobytes
        return ((Double(limit) / Double(unit.rawValue)).formatted(.number.grouping(.never)), unit)
    }

    private func save() {
        // What is shown may be rounded, and must not be stored for that.
        let old = Self.shown(limit)
        guard text != old.text || unit != old.unit && !text.isEmpty else { return }
        guard let new = SettingsRange.uploadLimit(text, unit) else { return show() }
        commit(new == 0 ? nil : new)
    }
}
