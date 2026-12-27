import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

struct AdvancedSettingsView: View {
    let model: AppModel
    @State private var diagnostics: DiagnosticsFile?
    @State private var exporting = false
    @State private var notice: String?

    var body: some View {
        Form {
            Section {
                Stepper(value: model.setting(\.stallTimeout, in: SettingsRange.stallTimeout),
                        in: SettingsRange.stallTimeout, step: 30) {
                    LabeledContent("Stall timeout") { Text("\(model.settings.stallTimeout) seconds").monospacedDigit() }
                }
            } footer: {
                Text("A download that receives no data for this long is reported as stalled.")
            }
            Section {
                Button("Reveal Data Folder") { model.revealDataFolder() }
                Button("Reset Host Profiles") {
                    Task {
                        await model.support.hostProfiles.reset()
                        notice = String(localized: "Host profiles were reset.")
                    }
                }
                Button("Export Diagnostics…") {
                    Task {
                        do {
                            diagnostics = DiagnosticsFile(data: try await model.diagnostics().json())
                            exporting = true
                        } catch {
                            notice = String(localized: "The diagnostics could not be written. Try again.")
                        }
                    }
                }
            } footer: {
                VStack(alignment: .leading) {
                    Text("Diagnostics list versions, settings without passwords, and numbers of downloads. They contain no links, cookies, or tokens.")
                    if let notice { Text(notice) }
                }
            }
        }
        .formStyle(.grouped)
        .fileExporter(isPresented: $exporting, document: diagnostics, contentType: .json,
                      defaultFilename: "MacDM Diagnostics") { result in
            if case .failure = result { notice = String(localized: "The diagnostics could not be written. Try again.") }
        }
    }
}

struct DiagnosticsFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
