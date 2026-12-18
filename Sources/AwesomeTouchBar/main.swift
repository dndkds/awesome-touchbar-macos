import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let touchBarController = TouchBarController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        touchBarController.start()
    }
}

if CommandLine.arguments.contains("--dump-temps") {
    ATBPrintCPUTemps()
    exit(0)
}

if CommandLine.arguments.contains("--dump-fan") {
    ATBPrintFanState()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
