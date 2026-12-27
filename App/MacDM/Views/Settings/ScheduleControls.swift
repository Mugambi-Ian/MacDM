import MacDMModels
import SwiftUI

struct WarningText: View {
    let text: Text

    init(_ key: LocalizedStringKey) { text = Text(key) }
    init(text: Text) { self.text = text }

    var body: some View {
        Label { text } icon: { Image(systemName: "exclamationmark.triangle") }
            .font(.callout)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A number with its unit. Saves when editing ends or the unit changes; empty means no limit.
struct SpeedField: View {
    let title: LocalizedStringKey
    /// 0: none.
    let bytesPerSecond: Int64
    /// Set where empty is not allowed.
    var emptyMessage: LocalizedStringKey?
    let commit: (Int64?) -> Void

    @State private var draft = SpeedInput(bytesPerSecond: 0)
    @State private var message: LocalizedStringKey?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            LabeledContent(title) {
                HStack {
                    TextField(title, text: $draft.text, prompt: Text("None"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                        .focused($focused)
                        .onSubmit(save)
                    Picker("Unit", selection: unit) {
                        ForEach(SpeedUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel(Text("Unit of \(Text(title))"))
                }
            }
            if let message { WarningText(message) }
        }
        .onAppear { draft = SpeedInput(bytesPerSecond: bytesPerSecond) }
        // Also changed from the toolbar and the menu bar.
        .onChange(of: bytesPerSecond) {
            if draft.result != .limit(bytesPerSecond) {
                draft = SpeedInput(bytesPerSecond: bytesPerSecond)
                message = nil
            }
        }
        .onChange(of: focused) { if !focused { save() } }
        .onDisappear(perform: save)
    }

    private var unit: Binding<SpeedUnit> {
        Binding {
            draft.unit
        } set: { new in
            guard new != draft.unit else { return }
            draft.unit = new
            save()
        }
    }

    private func save() {
        // Untouched: rewriting it could round a value that was not typed here.
        guard draft.text != SpeedInput(bytesPerSecond: bytesPerSecond, unit: draft.unit).text else {
            message = nil
            return
        }
        switch draft.result {
        case .invalid:
            message = "Enter a speed above 0, without thousands separators."
        case .none:
            message = emptyMessage
            if emptyMessage == nil { commit(nil) }
        case .limit(let bytes):
            message = nil
            commit(bytes)
        }
    }
}

/// Seven toggle chips, Monday first.
struct DayChips: View {
    let days: Set<Weekday>
    let toggle: (Weekday, Bool) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Weekday.allCases, id: \.self) { day in
                Toggle(isOn: Binding(get: { days.contains(day) }, set: { toggle(day, $0) })) {
                    Text(Calendar.current.shortStandaloneWeekdaySymbols[day.calendarWeekday - 1])
                        .frame(minWidth: 30)
                }
                .toggleStyle(.button)
                .accessibilityLabel(Text(Calendar.current.standaloneWeekdaySymbols[day.calendarWeekday - 1]))
            }
        }
    }
}

struct TimeField: View {
    /// Shown beside the field, and its name to VoiceOver.
    let title: LocalizedStringKey
    let time: TimeOfDay
    let set: (TimeOfDay) -> Void

    var body: some View {
        // The picker's own label would be laid out as a form row of its own.
        HStack(spacing: 6) {
            Text(title).accessibilityHidden(true)
            DatePicker(title, selection: Binding(get: { ClockTime.date(time) }, set: { set(ClockTime.time($0)) }),
                       displayedComponents: .hourAndMinute)
                .labelsHidden()
                .datePickerStyle(.stepperField)
                .environment(\.timeZone, ClockTime.timeZone)
                .environment(\.calendar, ClockTime.calendar)
                .fixedSize()
        }
    }
}

/// One window of either editor.
struct WindowRow<Window: TimeWindow, Extra: View>: View {
    let model: AppModel
    let list: WritableKeyPath<Settings, [Window]> & Sendable
    let window: Window
    let number: Int
    let overlapNote: LocalizedStringResource
    let noDaysNote: LocalizedStringKey
    @ViewBuilder var extra: Extra

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Window \(number) on", isOn: Binding(get: { window.enabled }, set: { on in edit { $0.enabled = on } }))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                DayChips(days: window.days) { day, on in
                    edit { if on { $0.days.insert(day) } else { $0.days.remove(day) } }
                }
                Spacer()
                Button("Remove window \(number)", systemImage: "trash") { model.removeWindow(list, window.id) }
                    .labelStyle(.iconOnly)
                    .help("Remove this window")
            }
            HStack(spacing: 12) {
                TimeField(title: "From", time: window.start) { time in edit { $0.start = time } }
                TimeField(title: "to", time: window.end) { time in edit { $0.end = time } }
                switch WindowRules.span(start: window.start, end: window.end) {
                case .sameDay: EmptyView()
                case .nextDay: note("Ends the next day")
                case .wholeDay: note("24 hours")
                }
                Spacer()
            }
            extra
            if window.enabled && window.days.isEmpty { WarningText(noDaysNote) }
            let others = WindowRules.overlaps(of: window.id, in: model.settings[keyPath: list])
            if !others.isEmpty {
                let numbers = others.map { $0.formatted() }.formatted(.list(type: .and))
                WarningText(text: Text("Overlaps window \(numbers). \(String(localized: overlapNote))"))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Window \(number)")
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
    }

    private func edit(_ change: (inout Window) -> Void) {
        model.editWindow(list, window.id, change)
    }
}
