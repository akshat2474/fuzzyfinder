import AppKit
import Darwin
import FuzzyFinderCore
import SwiftUI

@MainActor
final class AppCoordinator: NSObject, NSApplicationDelegate {
    let sharedIndex = FileIndex()
    let mainViewModel: SearchViewModel
    let hotKeyManager = GlobalHotKeyManager()
    let updater = AppUpdater()
    var openMainWindowHandler: (() -> Void)?

    private var isMainWindowVisible = false
    private var isQuickPanelVisible = false
    private var idleTrimTask: Task<Void, Never>?

    lazy var settingsWindowController = SettingsWindowController(updater: updater)

    lazy var quickPanelController = QuickPanelController(
        fileIndex: sharedIndex,
        onOpenInBrowser: { [weak self] path in
            self?.openMainWindow(at: path)
        },
        onOpenSettings: { [weak self] in
            self?.openSettings()
        },
        onCheckForUpdates: { [weak self] in
            self?.updater.checkForUpdates()
        },
        onShowOnboarding: { [weak self] in
            self?.showOnboarding()
        },
        onQuit: {
            NSApp.terminate(nil)
        },
        onVisibilityChanged: { [weak self] visible in
            self?.setQuickPanelVisible(visible)
        }
    )

    lazy var onboardingController = OnboardingWindowController(
        onTryQuickSearch: { [weak self] in
            self?.toggleQuickPanel()
        },
        onComplete: { [weak self] in
            self?.openMainWindow()
        }
    )

    override init() {
        self.mainViewModel = SearchViewModel(fileIndex: sharedIndex)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let settings = AppSettings.shared
        applyActivationPolicy(showInDock: settings.showInDock)
        settings.ensureDefaultLoginItemIfNeeded()
        registerHotKey(settings.hotKeyPreset)
        settings.onHotKeyChanged = { [weak self] preset in
            self?.registerHotKey(preset)
        }
        settings.onDockVisibilityChanged = { [weak self] showInDock in
            self?.applyActivationPolicy(showInDock: showInDock)
        }

        let env = ProcessInfo.processInfo.environment
        let launchAction = BackgroundPresencePolicy.launchAction(
            isLoginLaunch: CommandLine.arguments.contains("--login-launch"),
            hasCompletedOnboarding: settings.hasCompletedOnboarding,
            showInDock: settings.showInDock,
            openPathEnv: !(env["FUZZYFINDER_OPEN_PATH"] ?? "").isEmpty,
            openQuickPanelEnv: env["FUZZYFINDER_OPEN_QUICK_PANEL"] == "1"
        )
        if launchAction != .showMainWindow {
            hideMainWindowsForBackgroundLaunch()
        }
        applyLaunchArguments()
        if launchAction == .showQuickPanel && env["FUZZYFINDER_OPEN_QUICK_PANEL"] != "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.quickPanelController.show(rootPath: nil)
            }
        }
        presentOnboardingIfNeeded()
        observeWindowLifecycleNotifications()
        updateIdlePowerState()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let action = BackgroundPresencePolicy.reopenAction(
            hasVisibleMainWindow: flag,
            showInDock: AppSettings.shared.showInDock
        )
        switch action {
        case .showQuickPanel:
            quickPanelController.show()
            return false
        case .showMainWindow:
            openMainWindow()
            return true
        case .staySilent:
            return false
        }
    }

    /// Handles folders/files handed to FuzzyFinder via NSFileViewer ("Reveal in Finder") or Dock drops.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir), isDir.boolValue {
            openMainWindow(at: first.path)
        } else {
            openMainWindow(at: first.deletingLastPathComponent().path)
            mainViewModel.select(id: first.path)
        }
    }

    func toggleQuickPanel() {
        quickPanelController.toggle(initialFallbackRoot: mainViewModel.query.rootPath)
    }

    func openMainWindow(at path: String? = nil) {
        setMainWindowVisible(true)
        mainViewModel.setSurfaceVisible(true)
        if let path {
            mainViewModel.navigateTo(path: path)
        }
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { !($0 is NSPanel) && $0.canBecomeMain }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindowHandler?()
        }
    }

    func setMainWindowVisible(_ visible: Bool) {
        guard isMainWindowVisible != visible else { return }
        isMainWindowVisible = visible
        updateIdlePowerState()
    }

    func setQuickPanelVisible(_ visible: Bool) {
        guard isQuickPanelVisible != visible else { return }
        isQuickPanelVisible = visible
        updateIdlePowerState()
    }

    private func updateIdlePowerState() {
        let anyVisible = isMainWindowVisible || isQuickPanelVisible
        idleTrimTask?.cancel()
        idleTrimTask = nil

        if anyVisible {
            Task { [sharedIndex] in
                await sharedIndex.setIdleSuspended(false)
            }
            return
        }

        // Immediately stop FSEvents watchers and in-flight seeds for 0% idle CPU & 0 wakeups.
        Task { [sharedIndex] in
            await sharedIndex.setIdleSuspended(true)
        }

        let envSeconds = Double(ProcessInfo.processInfo.environment["FUZZYFINDER_IDLE_TRIM_SECONDS"] ?? "")
        let trimDelay = max(1.0, envSeconds ?? 60.0)
        idleTrimTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(trimDelay))
            guard let self, !Task.isCancelled, !self.isMainWindowVisible, !self.isQuickPanelVisible else { return }
            await self.sharedIndex.trimForIdle()
            self.mainViewModel.trimTransientMemoryForIdle()
            self.quickPanelController.trimForIdle()
            IconCache.shared.clearTransientCache()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    func openSettings() {
        settingsWindowController.show()
    }

    func showOnboarding(initialStep: OnboardingStep = .welcome) {
        onboardingController.show(initialStep: initialStep)
    }

    private func applyActivationPolicy(showInDock: Bool) {
        let mode = BackgroundPresencePolicy.presenceMode(showInDock: showInDock)
        let targetPolicy: NSApplication.ActivationPolicy = (mode == .regularDockApp) ? .regular : .accessory
        if NSApp.activationPolicy() != targetPolicy {
            NSApp.setActivationPolicy(targetPolicy)
        }
    }

    private func presentOnboardingIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        let shouldShow = OnboardingPolicy.shouldAutoPresent(
            hasCompleted: AppSettings.shared.hasCompletedOnboarding,
            isLoginLaunch: CommandLine.arguments.contains("--login-launch"),
            openQuickPanelEnv: env["FUZZYFINDER_OPEN_QUICK_PANEL"] == "1",
            forceShowEnv: env["FUZZYFINDER_SHOW_ONBOARDING"] == "1"
        )
        guard shouldShow else { return }
        let initialStep = OnboardingPolicy.parseInitialStep(from: env["FUZZYFINDER_ONBOARDING_STEP"])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.showOnboarding(initialStep: initialStep)
        }
    }

    private func registerHotKey(_ preset: HotKeyPreset) {
        hotKeyManager.register(preset: preset) { [weak self] in
            self?.toggleQuickPanel()
        }
    }

    private func observeWindowLifecycleNotifications() {
        let nc = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncMainWindowVisibilityFromAppKit()
                }
            }
        }
        nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncMainWindowVisibilityFromAppKit()
            }
        }
    }

    private func syncMainWindowVisibilityFromAppKit() {
        let hasVisibleMain = NSApp.windows.contains {
            !($0 is NSPanel) && $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized
        }
        mainViewModel.setSurfaceVisible(hasVisibleMain)
        setMainWindowVisible(hasVisibleMain)
    }

    private func hideMainWindowsForBackgroundLaunch() {
        DispatchQueue.main.async { [weak self] in
            for window in NSApp.windows where !(window is NSPanel) {
                window.orderOut(nil)
            }
            self?.mainViewModel.setSurfaceVisible(false)
            self?.setMainWindowVisible(false)
        }
    }

    private func applyLaunchArguments() {
        let env = ProcessInfo.processInfo.environment
        if let root = env["FUZZYFINDER_OPEN_PATH"], !root.isEmpty {
            mainViewModel.navigateTo(path: root, pushHistory: false, clearPattern: true)
        }
        if let modeStr = env["FUZZYFINDER_VIEW_MODE"], let mode = FinderViewMode(rawValue: modeStr) {
            AppSettings.shared.viewMode = mode
        }
        if let query = env["FUZZYFINDER_INITIAL_QUERY"], !query.isEmpty {
            mainViewModel.query.pattern = query
            mainViewModel.scheduleSearch(debounceMs: 0)
        }
        if env["FUZZYFINDER_SHOW_INSPECTOR"] == "1" {
            mainViewModel.showInspector = true
        }
        if env["FUZZYFINDER_OPEN_SETTINGS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.openSettings()
            }
        }
        if env["FUZZYFINDER_OPEN_QUICK_PANEL"] == "1" {
            let panelRoot = env["FUZZYFINDER_OPEN_PATH"]
            let panelQuery = env["FUZZYFINDER_INITIAL_QUERY"]
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                self.quickPanelController.show(rootPath: panelRoot, initialQuery: panelQuery)
            }
        }
    }
}

private struct MenuBarControlsView: View {
    let coordinator: AppCoordinator
    @Bindable var settings = AppSettings.shared
    @Environment(\.openWindow) private var openWindow
    @State private var isDefaultViewer = NSFileViewerManager.isFuzzyFinderDefault()

    var body: some View {
        let count = coordinator.mainViewModel.indexedEntryCount
        let statusLine = count > 0
            ? "● FuzzyFinder Active · \(count.formatted()) indexed"
            : "● FuzzyFinder Active · \(coordinator.mainViewModel.fdVersionText)"

        Text(statusLine)

        Divider()

        Button("Quick Search (\(settings.hotKeyPreset.displayLabel))") {
            coordinator.toggleQuickPanel()
        }

        Button("Open Finder Window") {
            coordinator.openMainWindowHandler = { openWindow(id: "main") }
            coordinator.openMainWindow()
        }
        .keyboardShortcut("n")

        Menu("Go to Folder") {
            Button("Home") { openFolder(NSHomeDirectory()) }
            Button("Desktop") { openFolder("\(NSHomeDirectory())/Desktop") }
            Button("Documents") { openFolder("\(NSHomeDirectory())/Documents") }
            Button("Downloads") { openFolder("\(NSHomeDirectory())/Downloads") }
            Button("Applications") { openFolder("/Applications") }
            Button("Macintosh HD") { openFolder("/") }
        }

        Button("Refresh Search Index") {
            coordinator.mainViewModel.refreshIndex()
        }

        Divider()

        Toggle("Open Automatically at Login", isOn: $settings.launchAtLogin)

        Toggle("Default File Viewer (NSFileViewer)", isOn: $isDefaultViewer)
            .onChange(of: isDefaultViewer) { _, enabled in
                _ = NSFileViewerManager.setAsDefaultFileViewer(enabled)
            }

        Button("Welcome Guide…") {
            coordinator.showOnboarding()
        }

        Button("Check for Updates…") {
            coordinator.updater.checkForUpdates()
        }
        .disabled(!coordinator.updater.canCheckForUpdates)

        Button("Settings…") {
            coordinator.openSettings()
        }
        .keyboardShortcut(",")

        Divider()

        Button("Quit FuzzyFinder") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func openFolder(_ path: String) {
        coordinator.openMainWindowHandler = { openWindow(id: "main") }
        coordinator.openMainWindow(at: path)
    }
}

@main
struct FuzzyFinderApp: App {
    @NSApplicationDelegateAdaptor(AppCoordinator.self) private var coordinator
    @Bindable private var settings = AppSettings.shared
    private let menuBarIcon = MenuBarIconRenderer.makeMenuBarIcon()

    var body: some Scene {
        WindowGroup("FuzzyFinder", id: "main") {
            BrowserWindowView(
                viewModel: coordinator.mainViewModel,
                onVisibilityChanged: { visible in
                    coordinator.setMainWindowVisible(visible)
                }
            )
        }
        .windowToolbarStyle(.unified)
        .commands {
            appCommands
        }

        MenuBarExtra(isInserted: $settings.showInMenuBar) {
            MenuBarControlsView(coordinator: coordinator)
        } label: {
            Image(nsImage: menuBarIcon)
        }
    }

    @CommandsBuilder
    private var appCommands: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                coordinator.updater.checkForUpdates()
            }
            .disabled(!coordinator.updater.canCheckForUpdates)
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                coordinator.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandGroup(after: .newItem) {
            Button("Quick Search Panel") {
                coordinator.toggleQuickPanel()
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("New Folder…") {
                NotificationCenter.default.post(name: .triggerNewFolder, object: nil)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Divider()

            Button("Open Selected") {
                coordinator.mainViewModel.enterSelectedOrOpen()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Quick Look") {
                coordinator.mainViewModel.quickLookSelected()
            }
            .keyboardShortcut("y", modifiers: .command)

            Button("Rename…") {
                NotificationCenter.default.post(name: .triggerRename, object: nil)
            }
            .keyboardShortcut(.return, modifiers: .shift)

            Button("Duplicate") {
                coordinator.mainViewModel.duplicateSelected()
            }
            .keyboardShortcut("d", modifiers: .command)

            Button("Copy Pathname") {
                coordinator.mainViewModel.copySelectedPath()
            }
            .keyboardShortcut("c", modifiers: [.command, .option])

            Button("Move to Trash") {
                coordinator.mainViewModel.trashSelected()
            }
            .keyboardShortcut(.delete, modifiers: .command)
        }

        CommandMenu("View") {
            Button("as Icons") { AppSettings.shared.viewMode = .icons }
                .keyboardShortcut("1", modifiers: .command)

            Button("as List") { AppSettings.shared.viewMode = .list }
                .keyboardShortcut("2", modifiers: .command)

            Button("as Columns") { AppSettings.shared.viewMode = .columns }
                .keyboardShortcut("3", modifiers: .command)

            Divider()

            Button("Show / Hide Hidden Files") {
                coordinator.mainViewModel.query.includeHidden.toggle()
                coordinator.mainViewModel.scheduleSearch(debounceMs: 0)
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])

            Button("Show / Hide Preview Inspector") {
                coordinator.mainViewModel.showInspector.toggle()
            }
            .keyboardShortcut("p", modifiers: [.command, .option])

            Button("Show / Hide fd Filters") {
                coordinator.mainViewModel.showFilters.toggle()
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
        }

        CommandMenu("Go") {
            Button("Focus Search") {
                NotificationCenter.default.post(name: .focusSearchField, object: nil)
            }
            .keyboardShortcut("f", modifiers: .command)

            Divider()

            Button("Back") { coordinator.mainViewModel.goBack() }
                .keyboardShortcut("[", modifiers: .command)

            Button("Forward") { coordinator.mainViewModel.goForward() }
                .keyboardShortcut("]", modifiers: .command)

            Button("Enclosing Folder") { coordinator.mainViewModel.goUp() }
                .keyboardShortcut(.upArrow, modifiers: .command)

            Divider()

            Button("Home") { coordinator.mainViewModel.navigateTo(path: NSHomeDirectory()) }
                .keyboardShortcut("h", modifiers: [.command, .shift])

            Button("Desktop") { coordinator.mainViewModel.navigateTo(path: "\(NSHomeDirectory())/Desktop") }
                .keyboardShortcut("d", modifiers: [.command, .shift])

            Button("Documents") { coordinator.mainViewModel.navigateTo(path: "\(NSHomeDirectory())/Documents") }
                .keyboardShortcut("o", modifiers: [.command, .shift])

            Button("Downloads") { coordinator.mainViewModel.navigateTo(path: "\(NSHomeDirectory())/Downloads") }
                .keyboardShortcut("l", modifiers: [.command, .option])

            Button("Applications") { coordinator.mainViewModel.navigateTo(path: "/Applications") }
                .keyboardShortcut("a", modifiers: [.command, .shift])

            Divider()

            Button("Refresh Index") { coordinator.mainViewModel.refreshIndex() }
                .keyboardShortcut("r", modifiers: .command)
        }

        CommandGroup(replacing: .help) {
            Button("FuzzyFinder Welcome Guide…") {
                coordinator.showOnboarding()
            }
        }
    }
}
