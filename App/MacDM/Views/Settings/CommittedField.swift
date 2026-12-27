import SwiftUI

/// A text field that saves when editing ends, not on every keystroke: a half-typed address or
/// password must not be stored. `commit` returns what is wrong when nothing was saved.
struct CommittedField: View {
    let title: LocalizedStringKey
    let value: String
    var prompt: Text?
    var isSecure = false
    /// A caption below the title.
    var note: LocalizedStringKey?
    let commit: (String) -> String?

    @State private var draft = ""
    @State private var message: String?
    @State private var saves = 0
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if isSecure {
                    SecureField(text: $draft, prompt: prompt) { label }
                } else {
                    TextField(text: $draft, prompt: prompt) { label }
                }
            }
            .focused($focused)
            .onSubmit(save)
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
        .onAppear { draft = value }
        .onChange(of: value) {
            draft = value
            message = nil
        }
        // The stored form may differ from what was typed, for example without the password.
        .onChange(of: saves) { draft = value }
        .onChange(of: focused) { if !focused { save() } }
        .onDisappear(perform: save)
    }

    /// Keeps its own font where the text is monospaced.
    @ViewBuilder private var label: some View {
        Text(title).font(.body)
        if let note { Text(note) }
    }

    private func save() {
        guard draft != value else {
            message = nil
            return
        }
        message = commit(draft)
        if message == nil { saves += 1 }
    }
}
