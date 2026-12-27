import MacDMModels
import MacDMPost
import SwiftUI

/// "Verify Checksum…" on a completed download (spec/09 section 2 step 5). With a value to compare
/// it says whether the file matches; with the field empty it shows the file's SHA-256.
struct VerifyChecksumSheet: View {
    let file: URL
    var expected: String = ""
    let copy: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var entered = ""
    @State private var actual: String?
    @State private var progress: Double?
    @State private var message: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Verify “\(file.lastPathComponent)”").font(.headline).lineLimit(2)
            TextField("SHA-256", text: $entered, prompt: Text("SHA-256 to compare with, or empty"))
                .textFieldStyle(.roundedBorder)
                .font(entered.isEmpty ? .body : .body.monospaced())
                .onSubmit(verify)
            if let progress {
                ProgressView(value: progress)
            }
            if let actual {
                LabeledContent("SHA-256 of the file") {
                    Text(actual).font(.callout.monospaced()).textSelection(.enabled)
                    Button("Copy", systemImage: "doc.on.doc") { copy(actual) }.labelStyle(.iconOnly)
                }
            }
            if let message { Text(message) }
            HStack {
                Spacer()
                Button("Close", role: .cancel) { dismiss() }
                Button("Verify", action: verify)
                    .keyboardShortcut(.defaultAction)
                    .disabled(work != nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { entered = expected }
        .onDisappear { work?.cancel() }
    }

    private func verify() {
        guard work == nil else { return }
        let wanted = entered.isEmpty ? nil : Checksum.normalise(entered)
        if !entered.isEmpty, wanted == nil {
            message = String(localized: "A SHA-256 has 64 characters, 0 to 9 and a to f.")
            return
        }
        message = nil
        actual = nil
        progress = 0
        let file = file
        let (updates, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        work = Task {
            async let hash = {
                defer { continuation.finish() }
                return try await Checksum.sha256(of: file) { continuation.yield($0) }
            }()
            for await value in updates { progress = value }
            do {
                let found = try await hash
                actual = found
                if let wanted {
                    message = found == wanted ? String(localized: "The file matches.")
                        : String(localized: "The file does not match the SHA-256 you provided.")
                }
            } catch is CancellationError {
            } catch {
                message = (error as? JobError)?.message ?? String(localized: "The file could not be read.")
            }
            progress = nil
            work = nil
        }
    }
}
