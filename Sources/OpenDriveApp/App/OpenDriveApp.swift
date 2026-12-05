import AppKit
import Darwin
import OpenDriveCore
import SwiftUI

/// Entry point: hosts the main NavigationSplitView window, Settings window,
/// and a persistent AppKit NSStatusItem + NSPopover menu-bar controller that
/// stays alive in `.accessory` mode when all windows are closed.
@main
struct OpenDriveApp: App {
    @NSApplicationDelegateAdaptor(OpenDriveAppDelegate.self) private var delegate
    @StateObject private var viewModel = OpenDriveAppViewModel()

    var body: some Scene {
        WindowGroup(AppConstants.appName, id: "main") {
            MainWindowHostView(viewModel: viewModel)
                .frame(minWidth: 740, minHeight: 480)
        }
        .defaultSize(width: 900, height: 820)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            SidebarCommands()
            ToolbarCommands()
            CommandGroup(replacing: .saveItem) {
                Button("Close Window") {
                    if let keyWin = NSApp.keyWindow {
                        OpenDriveAppDelegate.shared?.hideWindowToMenuBar(keyWin)
                    }
                }
                .keyboardShortcut("w", modifiers: [.command])
            }
            CommandGroup(after: .sidebar) {
                Button("Global Search") {
                    viewModel.paletteController?.togglePalette()
                }
                .keyboardShortcut("f", modifiers: [.control, .option])

                Button("Refresh Sync") {
                    if !viewModel.isSeedMode {
                        DarwinNotifier.shared.post(.signal)
                        viewModel.mountManager.signalFileProviderRefresh()
                        Task { await viewModel.refreshStorageQuotas() }
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("Open in Finder") {
                    NSWorkspace.shared.open(viewModel.mountManager.activeMountURL)
                }
                .keyboardShortcut("o", modifiers: [.command])
            }
        }

        Settings {
            SettingsView(viewModel: viewModel)
        }
        .windowResizability(.contentSize)
    }
}

private struct MainWindowHostView: View {
    @ObservedObject var viewModel: OpenDriveAppViewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        MainWindowView(viewModel: viewModel)
            .background(
                MainWindowAccessor { window in
                    OpenDriveAppDelegate.shared?.registerMainWindow(window)
                }
            )
            .onAppear {
                OpenDriveAppDelegate.shared?.configureMenuBarIfNeeded(
                    viewModel: viewModel,
                    openMainWindow: { openWindow(id: "main") },
                    openSettingsWindow: { openSettings() }
                )
                OpenDriveAppDelegate.shared?.syncDockVisibility()
                Snapshot.runIfRequested(viewModel: viewModel, openSettings: openSettings)
            }
    }
}

private struct MainWindowAccessor: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> WindowHookView {
        let view = WindowHookView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: WindowHookView, context: Context) {}

    final class WindowHookView: NSView {
        var onWindow: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                onWindow?(window)
            }
        }
    }
}

@MainActor
public final class OpenDriveAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    public static weak var shared: OpenDriveAppDelegate?
    public static weak var pendingMountManager: MountManager?
    public weak var mountManager: MountManager?
    public var openMainWindowAction: (() -> Void)?
    public var openSettingsWindowAction: (() -> Void)?
    public var isSeedMode: Bool = false

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private weak var mainWindow: NSWindow?
    private var eventMonitor: Any?
    private var backgroundActivity: NSObjectProtocol?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        if self.mountManager == nil {
            self.mountManager = Self.pendingMountManager
        }
        self.isSeedMode = (ProcessInfo.processInfo.environment["APP_SEED"] == "1")

        let processInfo = ProcessInfo.processInfo
        backgroundActivity = processInfo.beginActivity(
            options: [.automaticTerminationDisabled, .suddenTerminationDisabled],
            reason: "Open Drive stays running in the menu bar and serves mounted Google Drive files"
        )
        processInfo.disableAutomaticTermination("Open Drive stays running in the menu bar and serves mounted Google Drive files")
        processInfo.disableSuddenTermination()
        processInfo.automaticTerminationSupportEnabled = false

        if !isSeedMode {
            NSAppleEventManager.shared().setEventHandler(
                self,
                andSelector: #selector(handleQuitAppleEvent(_:withReplyEvent:)),
                forEventClass: AEEventClass(kCoreEventClass),
                andEventID: AEEventID(kAEQuitApplication)
            )
        }

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            let win = note.object as? NSWindow
            Task { @MainActor in
                if let win {
                    self?.attachCloseInterceptorIfNeeded(to: win)
                }
                self?.syncDockVisibility()
            }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            let closingWindow = note.object as? NSWindow
            DispatchQueue.main.async {
                Task { @MainActor in
                    self?.syncDockVisibility(excluding: closingWindow)
                }
            }
        }

        // If macOS state restoration hid the main window from a previous session, explicitly show it on launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, !self.isSeedMode else { return }
            for win in NSApp.windows where Self.isStandardAppWindow(win) {
                if self.mainWindow == nil && win.identifier?.rawValue.contains("Settings") != true {
                    self.mainWindow = win
                }
                self.attachCloseInterceptorIfNeeded(to: win)
            }
            let hasVisibleStandard = NSApp.windows.contains { Self.isStandardAppWindow($0) }
            if !hasVisibleStandard {
                NSApp.setActivationPolicy(.regular)
                self.openMainWindowAction?()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func configureMenuBarIfNeeded(
        viewModel: OpenDriveAppViewModel,
        openMainWindow: @escaping () -> Void,
        openSettingsWindow: @escaping () -> Void
    ) {
        self.openMainWindowAction = openMainWindow
        self.openSettingsWindowAction = openSettingsWindow

        guard !isSeedMode, statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let img = NSImage(systemSymbolName: "externaldrive.badge.icloud", accessibilityDescription: AppConstants.appName)
            img?.isTemplate = true
            button.image = img
            button.target = self
            button.action = #selector(toggleStatusPopover(_:))
        }
        self.statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let hosting = NSHostingController(rootView: MenuBarRootView(viewModel: viewModel))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
    }

    @objc private func toggleStatusPopover(_ sender: AnyObject?) {
        if popover.isShown {
            closeStatusPopover()
        } else if let button = statusItem?.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            if eventMonitor == nil {
                eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                    Task { @MainActor in
                        self?.closeStatusPopover()
                    }
                }
            }
        }
    }

    public func closeStatusPopover() {
        if popover.isShown {
            popover.performClose(nil)
        }
        removeEventMonitor()
    }

    public func popoverDidClose(_ notification: Notification) {
        removeEventMonitor()
    }

    private func removeEventMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    public func registerMainWindow(_ window: NSWindow) {
        self.mainWindow = window
        attachCloseInterceptorIfNeeded(to: window)
    }

    private func attachCloseInterceptorIfNeeded(to window: NSWindow) {
        guard !isSeedMode else { return }
        guard !(window is NSPanel), window.styleMask.contains(.titled), window.className != "NSStatusBarWindow" else { return }
        window.isReleasedWhenClosed = false
        if let closeButton = window.standardWindowButton(.closeButton) {
            closeButton.target = self
            closeButton.action = #selector(handleTitlebarCloseButton(_:))
        }
    }

    @objc private func handleTitlebarCloseButton(_ sender: AnyObject?) {
        let win = (sender as? NSButton)?.window ?? mainWindow ?? NSApp.keyWindow
        guard let window = win else { return }
        hideWindowToMenuBar(window)
    }

    public func hideWindowToMenuBar(_ window: NSWindow) {
        if let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }
        window.orderOut(nil)
        syncDockVisibility(excluding: window)
    }

    public func showMainWindow() {
        closeStatusPopover()
        prepareForWindowPresentation()
        let existingWin = mainWindow ?? NSApp.windows.first(where: {
            !($0 is NSPanel)
                && $0.styleMask.contains(.titled)
                && $0.className != "NSStatusBarWindow"
                && ($0.identifier?.rawValue.contains("Settings") != true)
        })
        if let win = existingWin {
            self.mainWindow = win
            attachCloseInterceptorIfNeeded(to: win)
            win.makeKeyAndOrderFront(nil)
        } else {
            openMainWindowAction?()
        }
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.mainWindow?.makeKeyAndOrderFront(nil)
            self?.syncDockVisibility()
        }
    }

    public func showSettingsWindow() {
        closeStatusPopover()
        prepareForWindowPresentation()
        openSettingsWindowAction?()
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            if let settingsWin = NSApp.windows.first(where: {
                !($0 is NSPanel)
                    && $0 !== self?.mainWindow
                    && $0.styleMask.contains(.titled)
                    && $0.className != "NSStatusBarWindow"
                    && ($0.identifier?.rawValue.contains("Settings") == true || !$0.title.isEmpty)
            }) {
                self?.attachCloseInterceptorIfNeeded(to: settingsWin)
                settingsWin.makeKeyAndOrderFront(nil)
            }
            self?.syncDockVisibility()
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep the menu-bar status item and hotkey active even after closing the main window.
        false
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isSeedMode else { return .terminateNow }
        let manager = mountManager ?? Self.pendingMountManager

        if MountManager.hasActiveUploadsSync() {
            prepareForWindowPresentation()
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Uploads Are Still in Progress"
            alert.informativeText = "Quitting now will pause active Google Drive uploads until you reopen Open Drive."
            alert.addButton(withTitle: "Keep Uploading")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertFirstButtonReturn {
                syncDockVisibility()
                return .terminateCancel
            }
        }

        manager?.unmountSynchronouslyForTermination()
        return .terminateNow
    }

    @objc private func handleQuitAppleEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        if shouldIgnoreExternalAutoQuit(event) {
            return
        }
        NSApp.terminate(nil)
    }

    // shortcut: ignores bare aevt/quit from non-/System non-/usr processes while hidden in menu-bar-only .accessory mode; remove if third-party automation tools ever need to quit the headless menu-bar process via AppleEvents
    private func shouldIgnoreExternalAutoQuit(_ event: NSAppleEventDescriptor) -> Bool {
        guard SharedSettings.shared.hideDockIconWhenClosed,
              statusItem != nil,
              NSApp.activationPolicy() == .accessory,
              !NSApp.windows.contains(where: { Self.isStandardAppWindow($0) })
        else {
            return false
        }

        // Always honor macOS logout, restart, and shutdown quit reasons ('why?').
        let quitReasonKey = AEKeyword(0x7768793F)
        if let reason = event.attributeDescriptor(forKeyword: quitReasonKey)
            ?? event.paramDescriptor(forKeyword: quitReasonKey),
           reason.typeCodeValue != 0 {
            return false
        }

        // Always honor in-process quits, system daemons/apps (/System/), and CLI scripts (/usr/, e.g., osascript).
        guard let senderPID = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
              senderPID > 0,
              senderPID != getpid()
        else {
            return false
        }

        var pathBuffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(senderPID, &pathBuffer, UInt32(pathBuffer.count))
        guard length > 0 else { return false }
        let senderPath = String(cString: pathBuffer)
        if senderPath.hasPrefix("/System/") || senderPath.hasPrefix("/usr/") {
            return false
        }

        return true
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    public func prepareForWindowPresentation() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    public func syncDockVisibility(excluding closingWindow: NSWindow? = nil) {
        guard !isSeedMode else { return }
        guard SharedSettings.shared.hideDockIconWhenClosed else {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            return
        }

        let hasOpenStandardWindow = NSApp.windows.contains { window in
            window !== closingWindow && Self.isStandardAppWindow(window)
        }
        if hasOpenStandardWindow {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
        } else {
            if NSApp.activationPolicy() != .accessory {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    private static func isStandardAppWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.styleMask.contains(.titled)
            && window.canBecomeKey
            && (window.isVisible || window.isMiniaturized)
            && window.className != "NSStatusBarWindow"
    }
}
