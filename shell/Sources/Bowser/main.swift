import AppKit

let app = NSApplication.shared
// Watch renders a single source without starting another browser or backend.
if CommandLine.arguments.dropFirst().elementsEqual([WatchWorker.argument]) {
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in await WatchWorker.serve() }
    app.run()
    exit(1)
}
guard InstalledInstance.acquire() else { exit(0) }
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
