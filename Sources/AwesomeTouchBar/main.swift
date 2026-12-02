import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private let touchBarController = TouchBarController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            btn.image = NSImage(systemSymbolName: "rectangle.inset.filled", accessibilityDescription: "AwesomeTouchBar")
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Перезагрузить бар", action: #selector(restartApp), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "Показать / Скрыть Touch Bar", action: #selector(toggleTouchBar), keyEquivalent: "t"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Выход", action: #selector(quitApp), keyEquivalent: "q"))
        item.menu = menu
        self.statusItem = item

        touchBarController.start()
    }

    @objc private func restartApp() {
        touchBarController.dismiss()
        NSApp.terminate(nil)
    }

    @objc private func toggleTouchBar() {
        touchBarController.toggle()
    }

    @objc private func quitApp() {
        touchBarController.dismiss()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
