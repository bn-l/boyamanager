import AppKit
import OSLog
import SwiftUI

private let logger = Logger(subsystem: BoyaLog.subsystem, category: "UI")

/// The menu bar item and its popover, AppKit's rather than a `MenuBarExtra`.
/// A `MenuBarExtra` opens only when clicked — its one control is whether it is
/// in the menu bar at all — and a low battery has to open the popover by
/// itself. The same arrangement as aliexpress-ring's `StatusItem`; the app is
/// still a SwiftUI `App`, so the Settings scene and its toolbar tabs stay.
@MainActor
final class StatusItem: NSObject, NSPopoverDelegate {
    private let item: NSStatusItem
    private let popover = NSPopover()
    private let controller: AppController
    /// Clicks in other apps while the popover is up, which close it.
    private var outside: Any?

    init(controller: AppController) {
        self.controller = controller
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        let content = NSHostingController(rootView: PopoverView(state: controller.state) { [weak self] in
            self?.openSettings()
        })
        content.sizingOptions = [.preferredContentSize]
        popover.contentViewController = content
        popover.behavior = .transient
        // At once, no growing in and out.
        popover.animates = false
        popover.delegate = self
        if let button = item.button {
            button.target = self
            button.action = #selector(toggle)
            button.imagePosition = .imageOnly
        }
        updateIcon()
        controller.state.onLowBattery = { [weak self] in
            self?.show(activating: false)
        }
    }

    /// Redrawn whenever what it shows changes. Observation fires once per
    /// change, so it is armed again each time.
    private func updateIcon() {
        withObservationTracking {
            guard let button = item.button else { return }
            button.image = controller.menuBarImage
            button.toolTip = controller.state.tooltip
            button.setAccessibilityLabel(controller.state.tooltip)
        } onChange: {
            Task { @MainActor [weak self] in
                self?.updateIcon()
            }
        }
    }

    @objc
    private func toggle() {
        if popover.isShown {
            popover.close()
        } else {
            show(activating: true)
        }
    }

    /// `activating`: take the keyboard, as for a click. Without it — a low
    /// battery — the popover appears and typing carries on in the app in front,
    /// so nothing meant for that app lands in the popover.
    func show(activating: Bool) {
        guard !popover.isShown, let button = item.button else { return }
        if activating {
            NSApp.activate()
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if activating {
            // A transient popover closes on a click elsewhere only while its
            // window is key, which an accessory app's is not by itself.
            popover.contentViewController?.view.window?.makeKey()
        }
        // And should that not hold, or when it opened without the keyboard, a
        // click in any other app closes it.
        outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.popover.close()
            }
        }
    }

    /// The popover says when it opens, which `MenuBarExtra` never did — the
    /// view's own appearing had to stand in. Someone looking at it is what
    /// makes polling every second worth it.
    nonisolated func popoverWillShow(_: Notification) {
        MainActor.assumeIsolated {
            controller.state.setPopoverVisible(true)
        }
    }

    /// Every way it closes ends here.
    nonisolated func popoverDidClose(_: Notification) {
        MainActor.assumeIsolated {
            if let outside {
                NSEvent.removeMonitor(outside)
            }
            outside = nil
            controller.state.setPopoverVisible(false)
        }
    }

    /// Opens the Settings scene by sending its own menu item's action, found by
    /// its ⌘, shortcut. SwiftUI's `openSettings` is for views inside its scenes,
    /// which the popover's no longer are, and the action's name is SwiftUI's
    /// and changes between releases (aliexpress-ring found `showSettingsWindow:`
    /// unanswered).
    private func openSettings() {
        popover.close()
        NSApp.activate()
        let appMenu = NSApp.mainMenu?.items.first?.submenu
        guard let menuItem = appMenu?.items.first(where: { $0.keyEquivalent == "," && $0.keyEquivalentModifierMask == .command }),
              let action = menuItem.action else {
            logger.error("No Settings menu item to open the settings window with")
            return
        }
        if !NSApp.sendAction(action, to: menuItem.target, from: menuItem) {
            logger.error("The Settings menu item's \(NSStringFromSelector(action), privacy: .public) was not handled")
        }
    }
}
