import AppKit

let app = NSApplication.shared
// A single collection check must never start a second browser or backend.
if CommandLine.arguments.count == 2, let worker = PageWorker(rawValue: CommandLine.arguments[1]) {
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
        switch worker {
        case .watch: await WatchWorker.serve()
        case .saved: await SavedX.serve()
        case .savedPages: await SavedX.serve(paged: true)
        }
    }
    app.run()
    exit(1)
}
guard InstalledInstance.acquire() else { exit(0) }
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
