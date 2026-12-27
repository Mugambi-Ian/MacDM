import AppIntents

struct MacDMShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AddDownloadIntent(),
                    phrases: ["Add a download in \(.applicationName)", "Download a link with \(.applicationName)"],
                    shortTitle: "Add Download", systemImageName: "plus.circle")
        AppShortcut(intent: PauseAllDownloadsIntent(),
                    phrases: ["Pause all downloads in \(.applicationName)", "Pause \(.applicationName)"],
                    shortTitle: "Pause All Downloads", systemImageName: "pause.circle")
        AppShortcut(intent: ResumeAllDownloadsIntent(),
                    phrases: ["Resume all downloads in \(.applicationName)", "Resume \(.applicationName)"],
                    shortTitle: "Resume All Downloads", systemImageName: "play.circle")
        AppShortcut(intent: GetActiveDownloadsIntent(),
                    phrases: ["Get active downloads in \(.applicationName)",
                              "What is \(.applicationName) downloading"],
                    shortTitle: "Active Downloads", systemImageName: "arrow.down.circle")
    }
}
