import MacDMImport
import SwiftUI

struct HyperDMSettingsView: View {
    let model: AppModel
    @State private var report: ImportReport?
    @State private var showingReport = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section {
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
            } footer: {
                Text("MacDM does not change Hyper Download Manager’s files.")
            }
        }
        .formStyle(.grouped)
        .task(id: model.importSession?.phase) { report = await model.support.importer.lastReport() }
        .sheet(isPresented: $showingReport) {
            if let report { ImportReportSheet(report: report) }
        }
    }
}
