import SwiftUI
import AppKit
import Carbon

@main
struct DirectMain {
    static func main() {
        if DirectCLIAndMCP.handleIfCLI(arguments: CommandLine.arguments) {
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: AgentController!
    private var dropOverlay: DropOverlayController!
    private var sessionHUD: SessionHUDController!
    private var settingsWindow: NSWindow?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        controller = AgentController()
        controller.onBeforeDriveAction = { [weak self] in
            if self?.popover.isShown == true {
                self?.popover.performClose(nil)
            }
        }
        dropOverlay = DropOverlayController(controller: controller)
        sessionHUD = SessionHUDController(controller: controller)

        // Menu Bar Status Item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "drop.fill", accessibilityDescription: "Direct")
            button.action = #selector(togglePopover)
            button.target = self
        }

        // Menu Bar Popover
        popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 390, height: 480)
        popover.contentViewController = NSHostingController(
            rootView: MenuBarPopoverView(
                controller: controller,
                voice: controller.voice,
                permissions: controller.permissions,
                onOpenSettings: { [weak self] in self?.openSettingsWindow() },
                onQuit: { NSApp.terminate(nil) }
            )
        )

        registerControlSpaceHotkey()

        // Open popover on launch so the user immediately sees Direct ready
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            self.togglePopover()
        }
    }

    @objc func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func openSettingsWindow() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let view = SettingsView(controller: controller, permissions: controller.permissions)
            let hosting = NSHostingController(rootView: view)
            let win = NSWindow(contentViewController: hosting)
            win.title = "Direct Settings"
            win.styleMask = [.titled, .closable, .miniaturizable]
            win.center()
            win.isReleasedWhenClosed = false
            settingsWindow = win
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Main Menu (Enables ⌘V / ⌘C / ⌘X / ⌘A / ⌘Z / ⌘W in Settings & Popover)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Direct", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Global ⌃Space Hotkey (Carbon)

    private func registerControlSpaceHotkey() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData = userData else { return noErr }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    delegate.controller.toggleListening()
                    if !delegate.popover.isShown {
                        delegate.togglePopover()
                    }
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x41495246), id: 1) // 'AIRF'
        // Virtual key 49 = Space, controlKey modifier (⌃Space)
        RegisterEventHotKey(49, UInt32(controlKey), hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)

        // Also support ⌘D inside Direct to switch between Voice and HUD Text in the same session (Skydive-style)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "d" {
                Task { @MainActor in
                    self?.controller.toggleHUDTextInput()
                }
                return nil
            }
            return event
        }
    }
}
