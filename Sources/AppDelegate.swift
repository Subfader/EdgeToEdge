import AppKit
import Carbon.HIToolbox

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var fillItem: NSMenuItem?
    private var hotKey: HotKey?
    private var viewer: Viewer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildStatusItem()

        // ⌥Space toggles the viewer from anywhere, typically while browsing in Photos. While EdgeToEdge
        // runs, ⌥Space no longer types a non-breaking space in other apps.
        hotKey = HotKey(keyCode: kVK_Space, modifiers: optionKey) { [weak self] in
            guard let self else { return }
            if let viewer = self.viewer { viewer.close(returningToPhotos: true) } else { self.showFromPhotos() }
        }
        if hotKey == nil { NSLog("EdgeToEdge: ⌥Space is already used by another app; use the menu-bar item instead.") }

        // `open EdgeToEdge.app --args --open a.heic b.mov` shows local files (handy for testing).
        let args = CommandLine.arguments
        if let flag = args.firstIndex(of: "--open"), flag + 1 < args.count {
            present(MediaList(args[(flag + 1)...].map { MediaItem.file(URL(fileURLWithPath: $0)) }))
        }
        // `--reveal <id>` runs what closing the viewer does to Photos: that photo, selected in the grid.
        // `--edit <id>` runs what Return does: that photo, open in Photos' editor.
        for (flag, edit) in [("--reveal", false), ("--edit", true)] {
            if let i = args.firstIndex(of: flag), i + 1 < args.count {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Photos").first?.activate()
                PhotosBridge.reveal(id: args[i + 1], edit: edit)
            }
        }
    }

    // MARK: Menu-bar item

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                                     accessibilityDescription: "EdgeToEdge")
        let menu = NSMenu()
        menu.delegate = self

        let show = NSMenuItem(title: "Show Photos Edge-to-Edge", action: #selector(showFromMenu), keyEquivalent: " ")
        show.keyEquivalentModifierMask = [.option]
        show.target = self
        menu.addItem(show)

        let fill = NSMenuItem(title: "Fill Screen (Crop to Edges)", action: #selector(toggleFill), keyEquivalent: "")
        fill.target = self
        menu.addItem(fill)
        fillItem = fill

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit EdgeToEdge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        fillItem?.state = Prefs.fill ? .on : .off
    }

    @objc private func showFromMenu() { showFromPhotos() }
    @objc private func toggleFill() { Prefs.fill.toggle() }

    // MARK: Showing

    /// Opens what you're looking at in Photos; see `PhotosBridge.browseList`.
    private func showFromPhotos() {
        let selection: [PhotosBridge.Selected]
        do {
            selection = try PhotosBridge.selection()
        } catch {
            report(error)
            return
        }
        Task {
            do {
                let (list, start) = try await PhotosBridge.browseList(selection: selection)
                present(list, start: start)
            } catch {
                report(error)
            }
        }
    }

    private func present(_ items: MediaList, start: Int = 0) {
        viewer?.close()
        let viewer = Viewer(items: items, start: start, screen: Self.screenUnderMouse())
        viewer.onClose = { [weak self, weak viewer] in
            if let self, self.viewer === viewer { self.viewer = nil }
        }
        self.viewer = viewer
        viewer.show()
    }

    private static func screenUnderMouse() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func report(_ error: Error) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "EdgeToEdge"
        alert.informativeText = error.localizedDescription
        let settingsURL = (error as? PhotosBridge.Failure)?.settingsURL
        if settingsURL != nil {
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
        }
        if alert.runModal() == .alertFirstButtonReturn, let settingsURL {
            NSWorkspace.shared.open(settingsURL)
        }
    }
}
