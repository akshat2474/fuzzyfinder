import AppKit
import Foundation
import FuzzyFinderCore
import Observation

public enum FinderViewMode: String, CaseIterable, Identifiable, Sendable {
    case icons = "Icons"
    case list = "List"
    case columns = "Columns"

    public var id: String { rawValue }

    public var symbol: String {
        switch self {
        case .icons: return "square.grid.2x2"
        case .list: return "list.bullet"
        case .columns: return "rectangle.split.3x1"
        }
    }
}

public struct ColumnPane: Identifiable, Sendable {
    public let id: String
    public let directoryPath: String
    public var items: [FinderRowItem]
    public var selectedPath: String?

    public init(directoryPath: String, items: [FinderRowItem], selectedPath: String? = nil) {
        self.id = directoryPath
        self.directoryPath = directoryPath
        self.items = items
        self.selectedPath = selectedPath
    }
}

@MainActor
@Observable
public final class AppSettings {
    public static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    public var hotKeyPreset: HotKeyPreset {
        didSet {
            defaults.set(hotKeyPreset.rawValue, forKey: "hotKeyPreset")
            onHotKeyChanged?(hotKeyPreset)
        }
    }

    public var defaultRootPath: String {
        didSet { defaults.set(defaultRootPath, forKey: "defaultRootPath") }
    }

    public var viewMode: FinderViewMode {
        didSet { defaults.set(viewMode.rawValue, forKey: "finderViewMode") }
    }

    public var defaultIncludeHidden: Bool {
        didSet { defaults.set(defaultIncludeHidden, forKey: "defaultIncludeHidden") }
    }

    public var defaultNoIgnore: Bool {
        didSet { defaults.set(defaultNoIgnore, forKey: "defaultNoIgnore") }
    }

    public var defaultFullPath: Bool {
        didSet { defaults.set(defaultFullPath, forKey: "defaultFullPath") }
    }

    public var pinnedPaths: [String] {
        didSet { defaults.set(pinnedPaths, forKey: "pinnedPaths") }
    }

    public var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            _ = LoginItemManager.setEnabled(launchAtLogin)
        }
    }

    public var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: OnboardingPolicy.completionDefaultsKey) }
    }

    public var showInDock: Bool {
        didSet {
            defaults.set(showInDock, forKey: BackgroundPresencePolicy.showInDockKey)
            onDockVisibilityChanged?(showInDock)
        }
    }

    public var showInMenuBar: Bool {
        didSet {
            defaults.set(showInMenuBar, forKey: BackgroundPresencePolicy.showInMenuBarKey)
        }
    }

    public var onHotKeyChanged: ((HotKeyPreset) -> Void)?
    public var onDockVisibilityChanged: ((Bool) -> Void)?

    private init() {
        let savedPreset = defaults.string(forKey: "hotKeyPreset").flatMap(HotKeyPreset.init(rawValue:))
        let savedView = defaults.string(forKey: "finderViewMode").flatMap(FinderViewMode.init(rawValue:))
        self.hotKeyPreset = savedPreset ?? .controlSpace
        self.defaultRootPath = defaults.string(forKey: "defaultRootPath") ?? NSHomeDirectory()
        self.viewMode = savedView ?? .list
        self.defaultIncludeHidden = defaults.bool(forKey: "defaultIncludeHidden")
        self.defaultNoIgnore = defaults.bool(forKey: "defaultNoIgnore")
        self.defaultFullPath = defaults.bool(forKey: "defaultFullPath")
        self.pinnedPaths = defaults.stringArray(forKey: "pinnedPaths") ?? []
        self.launchAtLogin = LoginItemManager.isEnabled
        self.hasCompletedOnboarding = defaults.bool(forKey: OnboardingPolicy.completionDefaultsKey)
        self.showInDock = defaults.object(forKey: BackgroundPresencePolicy.showInDockKey) as? Bool
            ?? BackgroundPresencePolicy.defaultShowInDock
        self.showInMenuBar = defaults.object(forKey: BackgroundPresencePolicy.showInMenuBarKey) as? Bool
            ?? BackgroundPresencePolicy.defaultShowInMenuBar
    }

    /// Automatically enables Launch at Login the first time the `.app` bundle runs,
    /// while respecting the user's preference if they later turn it off.
    public func ensureDefaultLoginItemIfNeeded() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let key = "hasConfiguredDefaultLoginItem"
        guard !defaults.bool(forKey: key) else { return }
        defaults.set(true, forKey: key)
        if !LoginItemManager.isEnabled {
            let ok = LoginItemManager.setEnabled(true)
            self.launchAtLogin = ok || LoginItemManager.isEnabled
        }
    }

    public func pinFolder(_ path: String) {
        let normalized = IndexKey.normalizeRoot(path)
        guard !pinnedPaths.contains(normalized) else { return }
        pinnedPaths.append(normalized)
    }

    public func unpinFolder(_ path: String) {
        pinnedPaths.removeAll { $0 == path }
    }
}

@MainActor
@Observable
public final class SearchViewModel {
    public var query: FDQuery
    public var rows: [FinderRowItem] = []
    public var columnPanes: [ColumnPane] = []
    public var selectedID: String?
    public var selectedMetadata: FileMetadata?
    public var selectedPreview: FilePreviewContent?

    public var sortField: FinderSortField = .name
    public var sortAscending: Bool = true
    public var forceRecursiveBrowse: Bool = false

    public var isSearching: Bool = false
    public var isIndexing: Bool = false
    public var totalMatchCount: Int = 0
    public var indexedEntryCount: Int = 0
    public var lastElapsedMs: Double = 0
    public var usedInMemoryIndex: Bool = true
    public var effectiveCommand: String = ""
    public var fdVersionText: String = "fd"
    public var availableDiskSpace: String = ""
    public var errorMessage: String?
    public var toastMessage: String?

    public var showFilters: Bool = false
    public var showInspector: Bool = false
    public var extensionInput: String = ""
    public var excludeInput: String = ""
    public var maxDepthInput: String = ""
    public var sizeFilterInput: String = ""
    public var changedWithinInput: String = ""

    public var backStack: [String] = []
    public var forwardStack: [String] = []

    public let fileIndex: FileIndex
    private let appCatalog: AppCatalog
    private let runner: FDRunner
    private let alwaysRecursive: Bool
    private let includeApplications: Bool
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var prewarmTask: Task<Void, Never>?
    private var browseCache: [BrowseKey: BrowseSnapshot] = [:]
    private var previewTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var isSurfaceVisible = false
    private var needsRefreshOnShow = true

    private struct BrowseKey: Hashable {
        let path: String
        let includeHidden: Bool
        let sort: FinderSortField
        let ascending: Bool
    }

    private struct BrowseSnapshot {
        let rows: [FinderRowItem]
        let loadedAt: ContinuousClock.Instant
    }

    public init(
        rootPath: String? = nil,
        fileIndex: FileIndex? = nil,
        appCatalog: AppCatalog = AppCatalog(),
        runner: FDRunner = FDRunner(),
        alwaysRecursive: Bool = false,
        includeApplications: Bool = false
    ) {
        let settings = AppSettings.shared
        let initialRoot = rootPath ?? settings.defaultRootPath
        self.runner = runner
        self.fileIndex = fileIndex ?? FileIndex(runner: runner)
        self.appCatalog = appCatalog
        self.alwaysRecursive = alwaysRecursive
        self.includeApplications = includeApplications
        self.query = FDQuery(
            pattern: "",
            rootPath: initialRoot,
            mode: .fuzzy,
            caseMode: .smart,
            includeHidden: settings.defaultIncludeHidden,
            noIgnore: settings.defaultNoIgnore,
            fullPath: settings.defaultFullPath
        )
        self.effectiveCommand = self.query.shellCommandPreview()

        Task { [weak self] in
            guard let self else { return }
            if let version = await runner.version() {
                self.fdVersionText = version
            }
            _ = await self.fileIndex.addInvalidationHandler { [weak self] invalidatedRoot in
                Task { @MainActor in
                    guard let self else { return }
                    self.discardBrowseSnapshots(for: invalidatedRoot)
                    guard self.query.rootPath == invalidatedRoot else { return }
                    guard self.isSurfaceVisible else {
                        self.needsRefreshOnShow = true
                        return
                    }
                    guard !self.isSearching else { return }
                    self.scheduleSearch(debounceMs: 300)
                }
            }
            if self.isSurfaceVisible && self.searchGeneration == 0 {
                self.needsRefreshOnShow = false
                self.scheduleSearch(debounceMs: 0)
            }
        }
    }

    /// Gates all background refreshes and index prewarming on whether this view model's window/panel
    /// is actually on screen so hidden views consume zero CPU, zero FSEvents wakeups, and zero CoreAnimation commits.
    public func setSurfaceVisible(_ visible: Bool) {
        guard isSurfaceVisible != visible else { return }
        isSurfaceVisible = visible
        if visible {
            if needsRefreshOnShow || searchGeneration == 0 {
                needsRefreshOnShow = false
                scheduleSearch(debounceMs: 0)
            }
        } else {
            searchTask?.cancel()
            searchTask = nil
            prewarmTask?.cancel()
            prewarmTask = nil
            previewTask?.cancel()
            previewTask = nil
            isSearching = false
        }
    }

    /// Releases transient browse/preview buffers when hidden in background idle.
    public func trimTransientMemoryForIdle() {
        browseCache.removeAll()
        selectedPreview = nil
        selectedMetadata = nil
        guard !isSurfaceVisible else { return }
        rows.removeAll(keepingCapacity: false)
        columnPanes.removeAll(keepingCapacity: false)
        needsRefreshOnShow = true
    }

    public var isRecursiveSearchActive: Bool {
        if alwaysRecursive || forceRecursiveBrowse { return true }
        if !query.pattern.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        if query.mode != .fuzzy { return true }
        if !query.fileTypes.isEmpty || !query.normalizedExtensions.isEmpty { return true }
        if query.maxDepth != nil || query.minDepth != nil { return true }
        if query.hasAdvancedFDFilters { return true }
        return false
    }

    public var currentFolderName: String {
        if query.rootPath == "/" { return "Macintosh HD" }
        return URL(fileURLWithPath: query.rootPath).lastPathComponent
    }

    public var selectedItem: FinderRowItem? {
        guard let selectedID else { return nil }
        if let row = rows.first(where: { $0.id == selectedID }) {
            return row
        }
        for pane in columnPanes {
            if let match = pane.items.first(where: { $0.id == selectedID }) {
                return match
            }
        }
        return nil
    }

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }
    public var canGoUp: Bool { query.rootPath != "/" }

    public var breadcrumbComponents: [(name: String, path: String)] {
        let url = URL(fileURLWithPath: query.rootPath).standardizedFileURL
        var crumbs: [(String, String)] = []
        var running = ""
        for part in url.pathComponents {
            if part == "/" {
                running = "/"
                crumbs.append(("Macintosh HD", "/"))
            } else {
                running = running == "/" ? "/\(part)" : "\(running)/\(part)"
                crumbs.append((part, running))
            }
        }
        return crumbs
    }

    public func setSort(field: FinderSortField) {
        if sortField == field {
            sortAscending.toggle()
        } else {
            sortField = field
            sortAscending = (field == .name || field == .kind)
        }
        if !isRecursiveSearchActive {
            rows = DirectoryListing.sort(rows, by: sortField, ascending: sortAscending)
            reloadColumnPanes()
        }
    }

    public func syncFilterInputsAndSearch() {
        query.extensions = splitFilterInput(extensionInput)
        query.excludes = splitFilterInput(excludeInput)
        query.maxDepth = Int(maxDepthInput.trimmingCharacters(in: .whitespaces))
        query.sizeFilter = sizeFilterInput.trimmingCharacters(in: .whitespaces)
        query.changedWithin = changedWithinInput.trimmingCharacters(in: .whitespaces)
        scheduleSearch(debounceMs: 40)
    }

    public func resetFilters() {
        query.includeHidden = false
        query.noIgnore = false
        query.noIgnoreVCS = false
        query.followLinks = false
        query.fullPath = false
        query.oneFileSystem = false
        query.prune = false
        query.caseMode = .smart
        query.fileTypes = []
        query.extensions = []
        query.excludes = []
        query.maxDepth = nil
        query.minDepth = nil
        query.sizeFilter = nil
        query.changedWithin = nil
        query.changedBefore = nil
        forceRecursiveBrowse = false
        extensionInput = ""
        excludeInput = ""
        maxDepthInput = ""
        sizeFilterInput = ""
        changedWithinInput = ""
        scheduleSearch(debounceMs: 0)
    }

    public func toggleFileType(_ type: FDFileType) {
        if query.fileTypes.contains(type) {
            query.fileTypes.remove(type)
        } else {
            query.fileTypes.insert(type)
        }
        scheduleSearch(debounceMs: 0)
    }

    public func cycleCaseMode() {
        switch query.caseMode {
        case .smart: query.caseMode = .sensitive
        case .sensitive: query.caseMode = .insensitive
        case .insensitive: query.caseMode = .smart
        }
        scheduleSearch(debounceMs: 0)
    }

    public func updatePattern(_ newPattern: String, debounceMs: UInt64 = 16) {
        guard query.pattern != newPattern else { return }
        query.pattern = newPattern
        scheduleSearch(debounceMs: debounceMs)
    }

    public func scheduleSearch(debounceMs: UInt64 = 16) {
        searchTask?.cancel()
        prewarmTask?.cancel()
        searchGeneration &+= 1
        let gen = searchGeneration
        let snapshotQuery = query
        let recursive = isRecursiveSearchActive
        let currentSort = sortField
        let currentAsc = sortAscending
        effectiveCommand = snapshotQuery.shellCommandPreview()

        searchTask = Task {
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled, gen == searchGeneration else { return }

            if recursive {
                await executeRecursiveSearch(for: snapshotQuery, generation: gen)
            } else {
                await executeDirectFolderBrowse(
                    for: snapshotQuery,
                    sortBy: currentSort,
                    ascending: currentAsc,
                    generation: gen
                )
            }
        }
    }

    public func selectInColumn(paneIndex: Int, item: FinderRowItem) {
        guard paneIndex < columnPanes.count else { return }
        columnPanes[paneIndex].selectedPath = item.fullPath
        if columnPanes.count > paneIndex + 1 {
            columnPanes.removeSubrange((paneIndex + 1)..<columnPanes.count)
        }
        select(id: item.id)

        guard item.isDirectory && !item.isAppBundle else { return }
        let includeHidden = query.includeHidden
        let field = sortField
        let asc = sortAscending
        let path = item.fullPath
        Task {
            let children = await Task.detached(priority: .userInitiated) {
                (try? DirectoryListing.listDirectChildren(
                    of: path,
                    includeHidden: includeHidden,
                    sortBy: field,
                    ascending: asc
                )) ?? []
            }.value
            guard !Task.isCancelled else { return }
            guard paneIndex < columnPanes.count, columnPanes[paneIndex].selectedPath == path else { return }
            columnPanes.append(ColumnPane(directoryPath: path, items: children))
        }
    }

    public func refreshIndex() {
        let key = query.indexKey
        isIndexing = true
        searchTask?.cancel()
        searchTask = Task {
            _ = await appCatalog.refresh()
            do {
                let stats = try await fileIndex.ensureIndexed(key: key, forceRefresh: true)
                guard !Task.isCancelled else { return }
                indexedEntryCount = stats.entryCount
                isIndexing = false
                showToast("Indexed \(stats.entryCount.formatted()) items in \(Int(stats.seedElapsedMs)) ms")
                scheduleSearch(debounceMs: 0)
            } catch is CancellationError {
                isIndexing = false
            } catch {
                isIndexing = false
                errorMessage = error.localizedDescription
            }
        }
    }

    public func navigateTo(path: String, pushHistory: Bool = true, clearPattern: Bool = true) {
        let normalized = IndexKey.normalizeRoot(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue else {
            errorMessage = "Folder does not exist: \(normalized)"
            return
        }
        navigateToFolder(normalized, pushHistory: pushHistory, clearPattern: clearPattern)
    }

    func openSidebarFolder(_ path: String) {
        // The background directory read reports missing folders and permission failures.
        navigateToFolder(IndexKey.normalizeRoot(path), pushHistory: true, clearPattern: true)
    }

    private func navigateToFolder(_ normalized: String, pushHistory: Bool, clearPattern: Bool) {
        let changedFolder = query.rootPath != normalized
        if pushHistory && changedFolder {
            backStack.append(query.rootPath)
            forwardStack.removeAll()
        }
        query.rootPath = normalized
        if clearPattern {
            query.pattern = ""
        }
        if selectedID != nil {
            select(id: nil)
        }
        if changedFolder {
            let key = BrowseKey(path: normalized, includeHidden: query.includeHidden, sort: sortField, ascending: sortAscending)
            let cached = isRecursiveSearchActive ? nil : browseCache[key]
            let recent = cached.flatMap { $0.loadedAt.duration(to: .now) < .seconds(10) ? $0.rows : nil }
            rows = recent ?? []
            reloadColumnPanes()
            totalMatchCount = rows.count
            availableDiskSpace = ""
            errorMessage = nil
            isSearching = true
        }
        scheduleSearch(debounceMs: 0)
    }

    public func goBack() {
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(query.rootPath)
        navigateTo(path: prev, pushHistory: false)
    }

    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(query.rootPath)
        navigateTo(path: next, pushHistory: false)
    }

    public func goUp() {
        guard canGoUp else { return }
        let parent = URL(fileURLWithPath: query.rootPath).deletingLastPathComponent().path
        navigateTo(path: parent, pushHistory: true)
    }

    public func select(id: String?) {
        selectedID = id
        loadSelectionDetails()
    }

    public func moveSelection(delta: Int) {
        guard !rows.isEmpty else { return }
        guard let currentID = selectedID, let idx = rows.firstIndex(where: { $0.id == currentID }) else {
            select(id: rows.first?.id)
            return
        }
        let nextIdx = max(0, min(rows.count - 1, idx + delta))
        select(id: rows[nextIdx].id)
    }

    public func openSelected() {
        guard let item = selectedItem else { return }
        FileOperations.openItem(item.url)
    }

    public func enterSelectedOrOpen() {
        guard let item = selectedItem else { return }
        if item.isDirectory && !item.isAppBundle {
            navigateTo(path: item.fullPath)
        } else {
            FileOperations.openItem(item.url)
        }
    }

    public func quickLookSelected() {
        guard let item = selectedItem else { return }
        QuickLookCoordinator.shared.togglePreview(for: [item.url])
    }

    public func revealSelectedInFinder() {
        guard let item = selectedItem else { return }
        FileOperations.revealInFinder([item.url])
    }

    public func copySelectedPath() {
        guard let item = selectedItem else { return }
        FileOperations.copyPathToPasteboard(item.url)
        showToast("Copied path")
    }

    public func copySelectedFile() {
        guard let item = selectedItem else { return }
        FileOperations.copyFilesToPasteboard([item.url])
        showToast("Copied file to clipboard")
    }

    public func copyCommandPreview() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(effectiveCommand, forType: .string)
        showToast("Copied fd command")
    }

    public func openSelectedInTerminal() {
        let target = selectedItem?.url ?? URL(fileURLWithPath: query.rootPath)
        FileOperations.openInTerminal(target)
    }

    public func duplicateSelected() {
        guard let item = selectedItem else { return }
        do {
            let copyURL = try FileOperations.duplicateItem(at: item.url)
            showToast("Duplicated to \(copyURL.lastPathComponent)")
            invalidateAndRefresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func trashSelected() {
        guard let item = selectedItem else { return }
        do {
            _ = try FileOperations.moveToTrash(item.url)
            showToast("Moved '\(item.name)' to Trash")
            selectedID = nil
            invalidateAndRefresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func renameSelected(to newName: String) {
        guard let item = selectedItem else { return }
        do {
            let renamed = try FileOperations.renameItem(at: item.url, to: newName)
            showToast("Renamed to '\(renamed.lastPathComponent)'")
            selectedID = renamed.path
            invalidateAndRefresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func createNewFolder(named name: String) {
        let targetDir: URL
        if let item = selectedItem, item.isDirectory && !item.isAppBundle {
            targetDir = item.url
        } else {
            targetDir = URL(fileURLWithPath: query.rootPath)
        }
        do {
            let created = try FileOperations.createFolder(in: targetDir, named: name)
            showToast("Created folder '\(created.lastPathComponent)'")
            invalidateAndRefresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }

    private func reloadColumnPanes() {
        columnPanes = [ColumnPane(directoryPath: query.rootPath, items: rows, selectedPath: selectedID)]
    }

    private func invalidateAndRefresh() {
        let root = query.rootPath
        discardBrowseSnapshots(for: root)
        Task {
            await fileIndex.invalidate(rootPath: root)
            scheduleSearch(debounceMs: 0)
        }
    }

    private func discardBrowseSnapshots(for path: String) {
        browseCache = browseCache.filter { $0.key.path != path }
    }

    private func executeDirectFolderBrowse(
        for targetQuery: FDQuery,
        sortBy: FinderSortField,
        ascending: Bool,
        generation: UInt64
    ) async {
        isSearching = true
        errorMessage = nil
        let rootPath = targetQuery.rootPath
        let includeHidden = targetQuery.includeHidden

        let started = CFAbsoluteTimeGetCurrent()
        let listingTask = Task.detached(priority: .userInitiated) {
            try DirectoryListing.listDirectChildren(
                of: rootPath,
                includeHidden: includeHidden,
                sortBy: sortBy,
                ascending: ascending
            )
        }
        let result = await withTaskCancellationHandler {
            await listingTask.result
        } onCancel: {
            listingTask.cancel()
        }

        guard !Task.isCancelled, generation == searchGeneration else { return }
        isSearching = false

        switch result {
        case .success(let listed):
            let key = BrowseKey(path: rootPath, includeHidden: includeHidden, sort: sortBy, ascending: ascending)
            storeBrowseSnapshot(listed, for: key)
            applyDirectBrowseRows(
                listed,
                sortBy: sortBy,
                ascending: ascending,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - started) * 1000.0
            )
            prewarmIndexInBackground(for: targetQuery.indexKey)

            let space = await Task.detached(priority: .utility) {
                DirectoryListing.availableDiskSpaceText(for: rootPath) ?? ""
            }.value
            guard !Task.isCancelled, generation == searchGeneration else { return }
            availableDiskSpace = space
        case .failure(let error):
            discardBrowseSnapshots(for: rootPath)
            errorMessage = error.localizedDescription
        }
    }

    private func storeBrowseSnapshot(_ listed: [FinderRowItem], for key: BrowseKey) {
        guard listed.count <= 2_000 else {
            browseCache.removeValue(forKey: key)
            return
        }
        if browseCache.count >= 8, browseCache[key] == nil,
           let oldest = browseCache.min(by: { $0.value.loadedAt < $1.value.loadedAt })?.key {
            browseCache.removeValue(forKey: oldest)
        }
        browseCache[key] = BrowseSnapshot(rows: listed, loadedAt: .now)
    }

    private func applyDirectBrowseRows(
        _ listed: [FinderRowItem],
        sortBy: FinderSortField,
        ascending: Bool,
        elapsedMs: Double
    ) {
        let displayed = (sortBy == sortField && ascending == sortAscending)
            ? listed
            : DirectoryListing.sort(listed, by: sortField, ascending: sortAscending)
        if rows != displayed {
            rows = displayed
            reloadColumnPanes()
        }
        totalMatchCount = listed.count
        lastElapsedMs = elapsedMs
        usedInMemoryIndex = false
        if let selectedID, rows.contains(where: { $0.id == selectedID }) {
            loadSelectionDetails()
        } else {
            select(id: nil)
        }
    }

    private func prewarmIndexInBackground(for key: IndexKey) {
        guard isSurfaceVisible, FileIndex.shouldAllowInMemoryIndex(for: key.rootPath) else { return }
        prewarmTask?.cancel()
        prewarmTask = Task.detached(priority: .utility) { [fileIndex] in
            do {
                try await Task.sleep(for: .milliseconds(450))
            } catch {
                return
            }
            guard let stats = try? await fileIndex.ensureIndexed(key: key) else { return }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.query.indexKey == key else { return }
                self.indexedEntryCount = stats.entryCount
            }
        }
    }

    private func executeRecursiveSearch(for targetQuery: FDQuery, generation: UInt64) async {
        isSearching = true
        errorMessage = nil

        let appMatches = await fetchAppMatches(for: targetQuery)
        guard !Task.isCancelled, generation == searchGeneration else { return }
        presentImmediateAppMatches(appMatches)

        do {
            let response = try await fileIndex.search(query: targetQuery, limit: 150)
            guard !Task.isCancelled, generation == searchGeneration else { return }

            let hydrated = await Task.detached(priority: .userInitiated) {
                DirectoryListing.hydrate(searchItems: response.items)
            }.value
            guard !Task.isCancelled, generation == searchGeneration else { return }

            applySearchResponse(response, hydratedFiles: hydrated, appMatches: appMatches)
        } catch is CancellationError {
            finishSearchIfCurrent(generation: generation, error: nil, hadApps: !appMatches.isEmpty)
        } catch {
            finishSearchIfCurrent(generation: generation, error: error, hadApps: !appMatches.isEmpty)
        }
    }

    private func fetchAppMatches(for targetQuery: FDQuery) async -> [FinderRowItem] {
        guard includeApplications else { return [] }
        guard !targetQuery.pattern.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        guard targetQuery.normalizedExtensions.isEmpty && targetQuery.fileTypes.isEmpty else { return [] }
        return await appCatalog.search(query: targetQuery.pattern, caseMode: targetQuery.caseMode, limit: 8)
    }

    private func presentImmediateAppMatches(_ appMatches: [FinderRowItem]) {
        guard !appMatches.isEmpty else { return }
        rows = appMatches
        totalMatchCount = appMatches.count
        if selectedID == nil || !rows.contains(where: { $0.id == selectedID }) {
            select(id: rows.first?.id)
        }
    }

    private func applySearchResponse(
        _ response: SearchResponse,
        hydratedFiles: [FinderRowItem],
        appMatches: [FinderRowItem]
    ) {
        rows = Self.mergeApplications(appMatches, withFiles: hydratedFiles)
        totalMatchCount = response.totalMatchCount + appMatches.count
        indexedEntryCount = response.indexedEntryCount
        lastElapsedMs = response.elapsedMs
        usedInMemoryIndex = response.usedInMemoryIndex
        effectiveCommand = response.effectiveCommand
        isSearching = false

        if let selectedID, rows.contains(where: { $0.id == selectedID }) {
            loadSelectionDetails()
        } else {
            select(id: rows.first?.id)
        }
    }

    private func finishSearchIfCurrent(generation: UInt64, error: Error?, hadApps: Bool) {
        guard generation == searchGeneration else { return }
        isSearching = false
        if let error, !hadApps {
            errorMessage = error.localizedDescription
        }
    }

    private static func mergeApplications(
        _ apps: [FinderRowItem],
        withFiles files: [FinderRowItem]
    ) -> [FinderRowItem] {
        guard !apps.isEmpty else { return files }
        var seen = Set<String>()
        var combined: [FinderRowItem] = []
        combined.reserveCapacity(apps.count + files.count)

        for app in apps where seen.insert(app.fullPath).inserted {
            combined.append(app)
        }
        for file in files where seen.insert(file.fullPath).inserted {
            combined.append(file)
        }

        combined.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.isAppBundle != rhs.isAppBundle { return lhs.isAppBundle }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return combined
    }

    private func loadSelectionDetails() {
        previewTask?.cancel()
        guard let item = selectedItem else {
            selectedMetadata = nil
            selectedPreview = nil
            QuickLookCoordinator.shared.updateSelection([])
            return
        }

        QuickLookCoordinator.shared.updateSelection([item.url])
        let url = item.url
        previewTask = Task {
            let meta = await Task.detached(priority: .userInitiated) {
                FileMetadata.inspect(url: url)
            }.value
            guard !Task.isCancelled else { return }
            selectedMetadata = meta

            let preview = await FilePreviewContent.load(
                for: url,
                isDirectory: meta.isDirectory,
                isCloudPlaceholder: meta.isCloudPlaceholder
            )
            guard !Task.isCancelled else { return }
            selectedPreview = preview
        }
    }

    private func splitFilterInput(_ input: String) -> [String] {
        input
            .split(whereSeparator: { $0 == "," || $0 == " " })
            .map(String.init)
            .filter { !$0.isEmpty }
    }
}
