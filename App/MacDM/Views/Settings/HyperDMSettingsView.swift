import MacDMImport
import SwiftUI

/// The Import tab.
struct HyperDMSettingsView: View {
    let model: AppModel
    @State private var report: ImportReport?
    @State private var showingReport = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section("Hyper Download Manager") {
                Button("Import from HyperDM…") {
                    openWindow(id: "main")
                    model.showImportSheet()
                }
                Button("Show Last Report") {
                    Task {
                        report = await model.support.importer.lastReport()
                        showingReport = report != nil
                    }
                }
                .disabled(report == nil)
            }
            Section {
                Button("Import from Browser…") {
                    openWindow(id: "main")
                    model.showBrowserImport()
                }
            } header: {
                Text("Browsers")
            } footer: {
                Text("From Chrome, Chromium, Brave, Edge, Arc, and Vivaldi. MacDM does not change their files or Hyper Download Manager’s.")
            }
            Section {
                Button("Welcome to MacDM…") { openWindow(id: WelcomeView.id) }
            } footer: {
                Text("The steps of the first launch: the download folder, importing, and the browser extension.")
            }
        }
        .formStyle(.grouped)
        .task(id: model.importSession?.phase) { report = await model.support.importer.lastReport() }
        .sheet(isPresented: $showingReport) {
            if let report { ImportReportSheet(report: report) }
        }
    }
}
