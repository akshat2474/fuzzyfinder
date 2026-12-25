import AppKit
import FuzzyFinderCore
import SwiftUI

struct SidebarLocation: Identifiable, Hashable {
    let id: String
    let name: String
    let path: String
    let symbol: String

    static func finderFavorites() -> [SidebarLocation] {
        let home = NSHomeDirectory()
        let userName = URL(fileURLWithPath: home).lastPathComponent
        let candidates: [(String, String, String)] = [
            ("Applications", "/Applications", "app.badge"),
            ("Desktop", "\(home)/Desktop", "menubar.dock.rectangle"),
            ("Documents", "\(home)/Documents", "doc"),
            ("Downloads", "\(home)/Downloads", "arrow.down.circle"),
            (userName, home, "house"),
            ("Pictures", "\(home)/Pictures", "photo"),
            ("Music", "\(home)/Music", "music.note"),
            ("Movies", "\(home)/Movies", "film"),
            ("Trash", "\(home)/.Trash", "trash")
        ]
        return candidates.compactMap { name, path, symbol in
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            return SidebarLocation(id: path, name: name, path: path, symbol: symbol)
        }
    }

    static func iCloudLocation() -> SidebarLocation? {
        let path = "\(NSHomeDirectory())/Library/Mobile Documents/com~apple~CloudDocs"
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return SidebarLocation(id: path, name: "iCloud Drive", path: path, symbol: "icloud")
    }

    static func mountedLocations() -> [SidebarLocation] {
        var result = [SidebarLocation(id: "/", name: "Macintosh HD", path: "/", symbol: "internaldrive")]
        let volumesDir = URL(fileURLWithPath: "/Volumes")
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: volumesDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in urls where url.path != "/Volumes/Macintosh HD" {
                result.append(SidebarLocation(
                    id: url.path,
                    name: url.lastPathComponent,
                    path: url.path,
                    symbol: "externaldrive"
                ))
            }
        }
        return result
    }
}

struct BrowserWindowView: View {
    @Bindable var viewModel: SearchViewModel
    @Bindable var settings: AppSettings = AppSettings.shared
    var onVisibilityChanged: (Bool) -> Void = { _ in }
    @FocusState private var isSearchFieldFocused: Bool

    @State private var showRenameSheet = false
    @State private var renameDraft = ""
    @State private var showNewFolderSheet = false
    @State private var newFolderDraft = "Untitled Folder"
    @State private var favorites = SidebarLocation.finderFavorites()
    @State private var iCloud = SidebarLocation.iCloudLocation()
    @State private var locations = SidebarLocation.mountedLocations()

    var body: some View {
        NavigationSplitView {
            sidebarView
                .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 250)
        } detail: {
            detailContent
        }
        .inspector(isPresented: $viewModel.showInspector) {
            FinderInspectorView(viewModel: viewModel, onRenameRequested: beginRename)
                .inspectorColumnWidth(min: 230, ideal: 270, max: 340)
        }
        .navigationTitle(viewModel.currentFolderName)
        .toolbar {
            finderToolbar
        }
        .frame(minWidth: 820, minHeight: 520)
        .sheet(isPresented: $showRenameSheet) {
            NamePromptSheet(
                title: "Rename Item",
                prompt: "New name",
                confirmLabel: "Rename",
                text: $renameDraft,
                onConfirm: { name in
                    viewModel.renameSelected(to: name)
                }
            )
        }
        .sheet(isPresented: $showNewFolderSheet) {
            NamePromptSheet(
                title: "New Folder",
                prompt: "Folder name",
                confirmLabel: "Create",
                text: $newFolderDraft,
                onConfirm: { name in
                    viewModel.createNewFolder(named: name)
                }
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusSearchField)) { _ in
            isSearchFieldFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .triggerRename)) { _ in
            beginRename()
        }
        .onReceive(NotificationCenter.default.publisher(for: .triggerNewFolder)) { _ in
            newFolderDraft = "Untitled Folder"
            showNewFolderSheet = true
        }
        .onAppear {
            viewModel.setSurfaceVisible(true)
            onVisibilityChanged(true)
        }
        .onDisappear {
            viewModel.setSurfaceVisible(false)
            onVisibilityChanged(false)
        }
    }

    private var sidebarView: some View {
        List {
            Section("Favorites") {
                ForEach(favorites) { loc in
                    sidebarRow(loc, removable: false)
                }
            }

            if let iCloud {
                Section("iCloud") {
                    sidebarRow(iCloud, removable: false)
                }
            }

            if !settings.pinnedPaths.isEmpty {
                Section("Pinned") {
                    ForEach(settings.pinnedPaths, id: \.self) { path in
                        let loc = SidebarLocation(
                            id: path,
                            name: URL(fileURLWithPath: path).lastPathComponent,
                            path: path,
                            symbol: "folder"
                        )
                        sidebarRow(loc, removable: true)
                    }
                }
            }

            Section("Locations") {
                ForEach(locations) { loc in
                    sidebarRow(loc, removable: false)
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func sidebarRow(_ loc: SidebarLocation, removable: Bool) -> some View {
        let active = viewModel.query.rootPath == loc.path
        return Button {
            viewModel.openSidebarFolder(loc.path)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: loc.symbol)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 18)
                Text(loc.name)
                    .font(.system(size: 13, weight: active ? .medium : .regular))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            active ? Color.accentColor.opacity(0.18) : Color.clear
        )
        .contextMenu {
            Button("Open Folder") { viewModel.openSidebarFolder(loc.path) }
            Button("Reveal in Finder") { FileOperations.revealInFinder([URL(fileURLWithPath: loc.path)]) }
            if removable {
                Divider()
                Button("Remove from Sidebar", role: .destructive) {
                    settings.unpinFolder(loc.path)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var finderToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { viewModel.goBack() } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!viewModel.canGoBack)
            .help("Back (⌘[)")

            Button { viewModel.goForward() } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!viewModel.canGoForward)
            .help("Forward (⌘])")
        }

        ToolbarItemGroup(placement: .principal) {
            Picker("View", selection: $settings.viewMode) {
                ForEach(FinderViewMode.allCases) { mode in
                    Image(systemName: mode.symbol)
                        .help(mode.rawValue)
                        .tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 108)

            Menu {
                ForEach(FinderSortField.allCases) { field in
                    Button {
                        viewModel.setSort(field: field)
                    } label: {
                        HStack {
                            Text(field.rawValue)
                            if viewModel.sortField == field {
                                Image(systemName: viewModel.sortAscending ? "chevron.up" : "chevron.down")
                            }
                        }
                    }
                }
                Divider()
                Toggle("Show Hidden Files (⇧⌘.)", isOn: $viewModel.query.includeHidden)
                    .onChange(of: viewModel.query.includeHidden) { _, _ in
                        viewModel.scheduleSearch(debounceMs: 0)
                    }
                Toggle("Recursive fd Listing", isOn: $viewModel.forceRecursiveBrowse)
                    .onChange(of: viewModel.forceRecursiveBrowse) { _, _ in
                        viewModel.scheduleSearch(debounceMs: 0)
                    }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .help("Sort & Display Options")

            Button {
                newFolderDraft = "Untitled Folder"
                showNewFolderSheet = true
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .help("New Folder (⇧⌘N)")

            Button {
                settings.pinFolder(viewModel.query.rootPath)
                viewModel.showToast("Added to Sidebar")
            } label: {
                Image(systemName: "pin")
            }
            .help("Pin current folder to Sidebar")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            toolbarSearchField

            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    viewModel.showFilters.toggle()
                }
            } label: {
                Image(systemName: viewModel.showFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            .help("Toggle fd Search Filters")

            Button {
                viewModel.showInspector.toggle()
            } label: {
                Image(systemName: "sidebar.right")
            }
            .help("Show / Hide Preview Inspector")
        }
    }

    private var toolbarSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            TextField(
                "Search \(viewModel.currentFolderName) (fd + fuzzy)",
                text: Binding(
                    get: { viewModel.query.pattern },
                    set: { viewModel.updatePattern($0, debounceMs: 16) }
                )
            )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .frame(width: 190)
                .focused($isSearchFieldFocused)
                .onSubmit {
                    viewModel.enterSelectedOrOpen()
                }
                .onKeyPress(.downArrow) {
                    viewModel.moveSelection(delta: 1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    viewModel.moveSelection(delta: -1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    if !viewModel.query.pattern.isEmpty {
                        viewModel.query.pattern = ""
                        viewModel.scheduleSearch(debounceMs: 0)
                        return .handled
                    }
                    return .ignored
                }

            if !viewModel.query.pattern.isEmpty {
                Button {
                    viewModel.query.pattern = ""
                    viewModel.scheduleSearch(debounceMs: 0)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Menu(viewModel.query.mode.shortBadge) {
                ForEach(SearchMode.allCases) { mode in
                    Button(mode.rawValue) {
                        viewModel.query.mode = mode
                        viewModel.scheduleSearch(debounceMs: 0)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .fixedSize()
            .help("Search Mode: \(viewModel.query.mode.rawValue)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
    }

    private var detailContent: some View {
        VStack(spacing: 0) {
            if viewModel.showFilters || viewModel.isRecursiveSearchActive {
                searchScopeRibbon
                Divider()
            }
            if viewModel.showFilters {
                FilterStripView(viewModel: viewModel)
                Divider()
            }
            contentDisplayView
            Divider()
            finderPathBar
            Divider()
            finderStatusBar
        }
        .overlay(alignment: .bottom) {
            if let toast = viewModel.toastMessage {
                Text(toast)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 4)
                    .padding(.bottom, 54)
            }
        }
    }

    private var searchScopeRibbon: some View {
        HStack(spacing: 8) {
            Text("Search:")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)

            Text("\"\(viewModel.currentFolderName)\"")
                .font(.system(size: 11.5, weight: .semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))

            Picker("Mode", selection: $viewModel.query.mode) {
                ForEach(SearchMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 245)
            .onChange(of: viewModel.query.mode) { _, _ in
                viewModel.scheduleSearch(debounceMs: 0)
            }

            flagPill("-H", isOn: $viewModel.query.includeHidden, help: "Hidden files (--hidden)")
            flagPill("-I", isOn: $viewModel.query.noIgnore, help: "No ignore rules (--no-ignore)")
            flagPill("-p", isOn: $viewModel.query.fullPath, help: "Match full path (--full-path)")
            flagPill("-L", isOn: $viewModel.query.followLinks, help: "Follow symlinks (--follow)")

            Button {
                viewModel.cycleCaseMode()
            } label: {
                Text(caseBadge)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        viewModel.query.caseMode == .smart
                            ? Color.secondary.opacity(0.12)
                            : Color.accentColor.opacity(0.22),
                        in: RoundedRectangle(cornerRadius: 4)
                    )
            }
            .buttonStyle(.plain)
            .help("Case matching: \(viewModel.query.caseMode.rawValue)")

            Spacer()

            if viewModel.isRecursiveSearchActive {
                Button("Exit Search") {
                    viewModel.query.pattern = ""
                    viewModel.query.mode = .fuzzy
                    viewModel.resetFilters()
                }
                .font(.system(size: 11))
                .buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func flagPill(_ label: String, isOn: Binding<Bool>, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
            viewModel.scheduleSearch(debounceMs: 0)
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    isOn.wrappedValue ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 4)
                )
                .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder
    private var contentDisplayView: some View {
        if let error = viewModel.errorMessage {
            ContentUnavailableView(
                "Unable to Open Folder",
                systemImage: "exclamationmark.triangle",
                description: Text(error)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.rows.isEmpty && !viewModel.isSearching {
            ContentUnavailableView(
                viewModel.isRecursiveSearchActive ? "No Matching Items" : "Empty Folder",
                systemImage: viewModel.isRecursiveSearchActive ? "doc.text.magnifyingglass" : "folder",
                description: Text(
                    viewModel.isRecursiveSearchActive
                        ? "Try clearing filters or toggling -H (hidden) / -I (no-ignore)."
                        : "This folder contains no visible items."
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.isRecursiveSearchActive {
            // Recursive fd/fuzzy matches always render in Finder List or Icon Grid
            if settings.viewMode == .icons {
                FinderIconGridView(viewModel: viewModel, onRename: beginRename)
            } else {
                FinderListView(viewModel: viewModel, onRename: beginRename)
            }
        } else {
            switch settings.viewMode {
            case .icons:
                FinderIconGridView(viewModel: viewModel, onRename: beginRename)
            case .list:
                FinderListView(viewModel: viewModel, onRename: beginRename)
            case .columns:
                FinderColumnView(viewModel: viewModel, onRename: beginRename)
            }
        }
    }

    private var finderPathBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(viewModel.breadcrumbComponents.enumerated()), id: \.offset) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        viewModel.navigateTo(path: crumb.path)
                    } label: {
                        HStack(spacing: 4) {
                            FileIconView(path: crumb.path, isDirectory: true, isAppBundle: false, size: 14)
                            Text(crumb.name)
                                .font(.system(size: 11.5, weight: idx == viewModel.breadcrumbComponents.count - 1 ? .medium : .regular))
                                .foregroundStyle(idx == viewModel.breadcrumbComponents.count - 1 ? .primary : .secondary)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var finderStatusBar: some View {
        HStack(spacing: 10) {
            if viewModel.isSearching || viewModel.isIndexing {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.65)
            }

            if viewModel.isRecursiveSearchActive {
                Text(searchStatusSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Spacer()

                Text(viewModel.effectiveCommand)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Button {
                    viewModel.copyCommandPreview()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.borderless)
                .help("Copy equivalent fd command")
            } else {
                Spacer()
                Text(browseStatusSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            Text(viewModel.fdVersionText)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var browseStatusSummary: String {
        let count = viewModel.rows.count
        let itemWord = count == 1 ? "item" : "items"
        if viewModel.availableDiskSpace.isEmpty {
            return "\(count.formatted()) \(itemWord)"
        }
        return "\(count.formatted()) \(itemWord), \(viewModel.availableDiskSpace)"
    }

    private var searchStatusSummary: String {
        let shown = viewModel.rows.count
        let total = viewModel.totalMatchCount
        let countText = shown < total ? "\(shown) of \(total.formatted()) matches" : "\(total.formatted()) matches"
        let timing = String(format: "%.1f ms", viewModel.lastElapsedMs)
        let source = viewModel.usedInMemoryIndex ? "index (\(viewModel.indexedEntryCount.formatted()))" : "live fd"
        return "\(countText) · \(timing) · \(source)"
    }

    private var caseBadge: String {
        switch viewModel.query.caseMode {
        case .smart: return "Smart"
        case .sensitive: return "Aa"
        case .insensitive: return "aa"
        }
    }

    private func beginRename() {
        guard let item = viewModel.selectedItem else { return }
        renameDraft = item.name
        showRenameSheet = true
    }
}

private struct FilterStripView: View {
    @Bindable var viewModel: SearchViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Type (-t):")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                ForEach(FDFileType.allCases) { type in
                    let active = viewModel.query.fileTypes.contains(type)
                    Button {
                        viewModel.toggleFileType(type)
                    } label: {
                        Text(type.displayName)
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                active ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12),
                                in: Capsule()
                            )
                            .foregroundStyle(active ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button("Reset Filters") {
                    viewModel.resetFilters()
                }
                .font(.system(size: 11))
                .buttonStyle(.borderless)
            }

            HStack(spacing: 10) {
                filterField("Extensions (-e)", placeholder: "swift, pdf", text: $viewModel.extensionInput)
                filterField("Max Depth (-d)", placeholder: "e.g. 3", text: $viewModel.maxDepthInput)
                filterField("Size (-S)", placeholder: "+10m / -500k", text: $viewModel.sizeFilterInput)
                filterField("Modified", placeholder: "1d / 2weeks", text: $viewModel.changedWithinInput)
                filterField("Exclude (-E)", placeholder: "node_modules, *.log", text: $viewModel.excludeInput)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private func filterField(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .onChange(of: text.wrappedValue) { _, _ in
                    viewModel.syncFilterInputsAndSearch()
                }
        }
    }
}

private struct NamePromptSheet: View {
    let title: String
    let prompt: String
    let confirmLabel: String
    @Binding var text: String
    let onConfirm: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            TextField(prompt, text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submit() }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirmLabel) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    private func submit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onConfirm(trimmed)
        dismiss()
    }
}

extension Notification.Name {
    static let focusSearchField = Notification.Name("FuzzyFinder.focusSearchField")
    static let triggerRename = Notification.Name("FuzzyFinder.triggerRename")
    static let triggerNewFolder = Notification.Name("FuzzyFinder.triggerNewFolder")
    static let openPathInMainWindow = Notification.Name("FuzzyFinder.openPathInMainWindow")
}
