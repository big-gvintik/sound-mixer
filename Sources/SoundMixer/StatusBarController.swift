import AppKit
import SwiftUI

/// Owns the menu bar icon and the popover that holds the mixer.
@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let audio = AudioController()
    private let updater = Updater()

    override init() {
        super.init()

        let hosting = NSHostingController(rootView: MixerView(audio: audio, updater: updater))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Sound Mixer")
            image?.isTemplate = true
            button.image = image
            button.target = self
            button.action = #selector(handleClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    @objc private func handleClick() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        audio.setVisible(true)
        // Updates are offered only when the user opens the app from the menu bar.
        updater.checkIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Sound Mixer \(Updater.currentVersion)", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Sound Mixer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// Writes any batched per-app settings to disk right away.
    func saveSettings() {
        audio.saveNow()
    }

    func popoverDidClose(_ notification: Notification) {
        audio.setVisible(false)
        audio.saveNow()
    }
}
