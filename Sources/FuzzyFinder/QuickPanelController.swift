import AppKit
import FuzzyFinderCore
import Observation
import SwiftUI

private final class FloatingSearchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
private final class QuickPanelFocusState {
    var focusNonce: Int = 0
}

/// Manages the Spotlight-style floating launcher panel toggled by the global hotkey (default ⌃ Space).
/// Stays completely standalone (never raises the main Finder window), supports in-panel folder browsing
/// with Back/Forward/Up navigation and clickable breadcrumbs, and remembers its current directory across toggles.
@MainActor
public final class QuickPanelController: NSObject, NSWindowDelegate {
    private var panel: FloatingSearchPanel?
    private let viewModel: SearchViewModel
    private let focusState = QuickPanelFocusState()
    private let onOpenInBrowser: (String) -> Void
    private let onOpenSettings: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onShowOnboarding: () -> Void
    private let onQuit: () -> Void
    private let onVisibilityChanged: (Bool) -> Void
    private var lastShownAt: CFAbsoluteTime = 0
    private var hasInitializedRoot = false

    public init(
        fileIndex: FileIndex,
        onOpenInBrowser: @escaping (String) -> Void,
        onOpenSettings: @escaping () -> Void = {},
        onCheckForUpdates: @escaping () -> Void = {},
        onShowOnboarding: @escaping () -> Void = {},
        onQuit: @escaping () -> Void = {},
        onVisibilityChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.viewModel = SearchViewModel(
            fileIndex: fileIndex,
            alwaysRecursive: false,
            includeApplications: true
        )
        self.onOpenInBrowser = onOpenInBrowser
        self.onOpenSettings = onOpenSettings
        self.onCheckForUpdates = onCheckForUpdates
        self.onShowOnboarding = onShowOnboarding
        self.onQuit = onQuit
        self.onVisibilityChanged = onVisibilityChanged
        super.init()
    }

    public func toggle(initialFallbackRoot: String? = nil) {
        if let panel, panel.isVisible {
            hide()
        } else {
            show(rootPath: hasInitializedRoot ? nil : initialFallbackRoot)
        }
    }

    public func show(rootPath: String? = nil, initialQuery: String? = nil) {
        let settings = AppSettings.shared
        viewModel.query.includeHidden = settings.defaultIncludeHidden
        viewModel.query.noIgnore = settings.defaultNoIgnore

        onVisibilityChanged(true)
        viewModel.setSurfaceVisible(true)
        if let rootPath {
            viewModel.navigateTo(path: rootPath, pushHistory: false, clearPattern: initialQuery == nil)
            hasInitializedRoot = true
        } else if !hasInitializedRoot {
            hasInitializedRoot = true
        }
        if let initialQuery {
            viewModel.query.pattern = initialQuery
        }

        let targetPanel = ensurePanel()
        positionOnActiveScreen(targetPanel)
        lastShownAt = CFAbsoluteTimeGetCurrent()

        // Activate only for key input (without `.activateAllWindows`) so ONLY the floating
        // search rectangle appears and immediately accepts keystrokes without raising main windows.
        NSApp.activate()
        targetPanel.orderFrontRegardless()
        targetPanel.makeKeyAndOrderFront(nil)

        focusState.focusNonce &+= 1
        DispatchQueue.main.async { [weak self, weak targetPanel] in
            targetPanel?.makeKey()
            self?.focusState.focusNonce &+= 1
        }
        viewModel.scheduleSearch(debounceMs: 0)
    }

    public func hide() {
        let wasVisible = panel?.isVisible == true
        panel?.orderOut(nil)
        viewModel.setSurfaceVisible(false)
        if wasVisible {
            onVisibilityChanged(false)
        }
    }

    /// Releases the hidden SwiftUI hosting view and row buffers after prolonged idle.
    public func trimForIdle() {
        guard panel?.isVisible != true else { return }
        viewModel.trimTransientMemoryForIdle()
        panel?.contentView = nil
        panel = nil
    }

    public func windowDidResignKey(_ notification: Notification) {
        if CFAbsoluteTimeGetCurrent() - lastShownAt < 0.2 { return }
        hide()
    }

    private func ensurePanel() -> FloatingSearchPanel {
        if let panel { return panel }

        let newPanel = FloatingSearchPanel(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 480),
            // Borderless: a hidden titlebar still reserves a 28pt safe area, which showed as an empty strip above the panel.
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        newPanel.isFloatingPanel = true
        newPanel.hidesOnDeactivate = false
        newPanel.becomesKeyOnlyIfNeeded = false
        newPanel.level = .floating
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        newPanel.isMovableByWindowBackground = true
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.delegate = self

        let contentView = QuickPanelView(
            viewModel: viewModel,
            focusState: focusState,
            onDismiss: { [weak self] in self?.hide() },
            onOpenInBrowser: { [weak self] path in
                self?.hide()
                self?.onOpenInBrowser(path)
            },
            onOpenSettings: { [weak self] in
                self?.hide()
                self?.onOpenSettings()
            },
            onCheckForUpdates: { [weak self] in
                self?.hide()
                self?.onCheckForUpdates()
            },
            onShowOnboarding: { [weak self] in
                self?.hide()
                self?.onShowOnboarding()
            },
            onQuit: { [weak self] in
                self?.hide()
                self?.onQuit()
            }
        )
        let hostingView = NSHostingView(rootView: contentView)
        hostingView.layoutSubtreeIfNeeded()
        newPanel.contentView = hostingView
        let fitted = hostingView.fittingSize
        if fitted.width > 0 && fitted.height > 0 {
            newPanel.setContentSize(fitted)
        }
        self.panel = newPanel
        return newPanel
    }

    private func positionOnActiveScreen(_ panel: NSPanel) {
        let mouseLocation = NSEvent.mouseLocation
        let activeScreen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let frame = activeScreen?.visibleFrame else { return }
        let x = frame.midX - panel.frame.width / 2
        let y = frame.maxY - panel.frame.height - (frame.height * 0.14)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private struct QuickPanelView: View {
    private static let resultRowHeight: CGFloat = 45
    private static let visibleResultRows: CGFloat = 8

    @Bindable var viewModel: SearchViewModel
    var focusState: QuickPanelFocusState
    let onDismiss: () -> Void
    let onOpenInBrowser: (String) -> Void
    let onOpenSettings: () -> Void
    let onCheckForUpdates: () -> Void
    let onShowOnboarding: () -> Void
    let onQuit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            directoryHeaderBar
            Divider()
            searchBar
            Divider()
            resultsBody
                // Leave the footer's divider as the only line at the bottom of the list.
                .frame(height: Self.resultRowHeight * Self.visibleResultRows - 2)
                .clipped()
            Divider()
            footerBar
        }
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .frame(width: 700)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            isFocused = true
        }
        .onChange(of: focusState.focusNonce) { _, _ in
            isFocused = true
        }
    }

    private var directoryHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                Button {
                    viewModel.goBack()
                    refocusSearch()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(!viewModel.canGoBack)
                .help("Go Back (⌘[)")

                Button {
                    viewModel.goForward()
                    refocusSearch()
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(!viewModel.canGoForward)
                .help("Go Forward (⌘])")

                Button {
                    viewModel.goUp()
                    refocusSearch()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(!viewModel.canGoUp)
                .help("Parent Folder (⌘↑)")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    let crumbs = viewModel.breadcrumbComponents
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { idx, crumb in
                        let isCurrent = idx == crumbs.count - 1
                        if idx > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        Button {
                            viewModel.navigateTo(path: crumb.path)
                            refocusSearch()
                        } label: {
                            HStack(spacing: 4) {
                                FileIconView(path: crumb.path, isDirectory: true, isAppBundle: false, size: 13)
                                Text(crumb.name)
                                    .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                                    .foregroundStyle(isCurrent ? Color.white : Color.secondary)
                            }
                            .padding(.horizontal, isCurrent ? 7 : 4)
                            .padding(.vertical, 2.5)
                            .background(
                                isCurrent ? Color.accentColor : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Menu {
                Button("Home") { jumpTo(NSHomeDirectory()) }
                Button("Desktop") { jumpTo("\(NSHomeDirectory())/Desktop") }
                Button("Documents") { jumpTo("\(NSHomeDirectory())/Documents") }
                Button("Downloads") { jumpTo("\(NSHomeDirectory())/Downloads") }
                Button("Applications") { jumpTo("/Applications") }
                Divider()
                Button("Macintosh HD") { jumpTo("/") }
            } label: {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Jump to Folder")

            Menu {
                Button("Settings… (⌘,)") { onOpenSettings() }
                Button("Check for Updates…") { onCheckForUpdates() }
                Button("Open Finder Window") { onOpenInBrowser(viewModel.query.rootPath) }
                Button("Welcome Guide…") { onShowOnboarding() }
                Divider()
                Button("Quit FuzzyFinder") { onQuit() }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("FuzzyFinder Settings & Actions (⌘,)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04))
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            if viewModel.isSearching {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }

            TextField(
                "Search apps & files in \"\(viewModel.currentFolderName)\"…",
                text: Binding(
                    get: { viewModel.query.pattern },
                    set: { viewModel.updatePattern($0, debounceMs: 15) }
                )
            )
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .focused($isFocused)
                .onSubmit {
                    activateSelectedItem()
                }
                .onKeyPress(.escape) {
                    if !viewModel.query.pattern.isEmpty {
                        viewModel.updatePattern("", debounceMs: 0)
                    } else {
                        onDismiss()
                    }
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    viewModel.moveSelection(delta: 1)
                    return .handled
                }
                .onKeyPress(keys: [.upArrow]) { press in
                    if press.modifiers.contains(.command) && viewModel.canGoUp {
                        viewModel.goUp()
                        refocusSearch()
                    } else {
                        viewModel.moveSelection(delta: -1)
                    }
                    return .handled
                }
                .onKeyPress(.tab) {
                    if let item = viewModel.selectedItem, item.isDirectory && !item.isAppBundle {
                        viewModel.navigateTo(path: item.fullPath)
                        refocusSearch()
                        return .handled
                    }
                    return .ignored
                }
                .onKeyPress(characters: CharacterSet(charactersIn: "[")) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    viewModel.goBack()
                    refocusSearch()
                    return .handled
                }
                .onKeyPress(characters: CharacterSet(charactersIn: "]")) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    viewModel.goForward()
                    refocusSearch()
                    return .handled
                }
                .onKeyPress(characters: CharacterSet(charactersIn: ",")) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    onOpenSettings()
                    return .handled
                }
                .onKeyPress(.delete) {
                    if viewModel.query.pattern.isEmpty && viewModel.canGoUp {
                        viewModel.goUp()
                        refocusSearch()
                        return .handled
                    }
                    return .ignored
                }

            if !viewModel.query.pattern.isEmpty {
                Button {
                    viewModel.updatePattern("", debounceMs: 0)
                    refocusSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text(scopeBadgeText)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(viewModel.isRecursiveSearchActive ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    viewModel.isRecursiveSearchActive
                        ? Color.accentColor.opacity(0.16)
                        : Color.secondary.opacity(0.12),
                    in: Capsule()
                )

            Menu(viewModel.query.mode.rawValue) {
                ForEach(SearchMode.allCases) { mode in
                    Button(mode.rawValue) {
                        viewModel.query.mode = mode
                        viewModel.scheduleSearch(debounceMs: 0)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var resultsBody: some View {
        if let err = viewModel.errorMessage {
            ContentUnavailableView("Search Error", systemImage: "exclamationmark.triangle", description: Text(err))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.rows.isEmpty && !viewModel.isSearching {
            ContentUnavailableView(
                viewModel.isRecursiveSearchActive ? "No Matches in \"\(viewModel.currentFolderName)\"" : "Empty Folder",
                systemImage: viewModel.isRecursiveSearchActive ? "doc.text.magnifyingglass" : "folder",
                description: Text(
                    viewModel.isRecursiveSearchActive
                        ? "Try another query or click a parent folder in the bar above."
                        : "Press ⌫ or click ↑ to go back to the parent folder."
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                List(viewModel.rows.prefix(80), selection: $viewModel.selectedID) { item in
                    quickResultRow(item)
                        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                        .tag(item.id)
                        .draggable(item.url)
                        .onTapGesture(count: 2) {
                            viewModel.select(id: item.id)
                            activateSelectedItem()
                        }
                        .onTapGesture(count: 1) {
                            viewModel.select(id: item.id)
                        }
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, Self.resultRowHeight)
                .contentMargins(.vertical, 0, for: .scrollContent)
                .onChange(of: viewModel.selectedID) { _, newValue in
                    if let newValue { proxy.scrollTo(newValue) }
                }
            }
        }
    }

    private func quickResultRow(_ item: FinderRowItem) -> some View {
        HStack(spacing: 10) {
            FileIconView(
                path: item.fullPath,
                isDirectory: item.isDirectory,
                isAppBundle: item.isAppBundle,
                size: 24
            )
            VStack(alignment: .leading, spacing: 1) {
                HighlightedText(
                    text: item.name,
                    matchedIndices: item.matchedNameIndices,
                    font: .system(size: 13.5, weight: item.isDirectory ? .semibold : .regular)
                )
                Text(item.isAppBundle ? "Application" : (viewModel.isRecursiveSearchActive ? item.parentRelativePath : item.kindDescription))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if item.isAppBundle {
                Text("↩ Open App")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
            } else if item.isDirectory {
                Text("↩ Enter Folder")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            } else {
                Text(item.formattedSize)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(height: Self.resultRowHeight)
        .contentShape(Rectangle())
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if viewModel.isSearching {
                Text("Searching \"\(viewModel.currentFolderName)\"…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            } else {
                Text(footerSummaryText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Open in Finder Window") {
                if let item = viewModel.selectedItem, item.isDirectory && !item.isAppBundle {
                    onOpenInBrowser(item.fullPath)
                } else {
                    onOpenInBrowser(viewModel.query.rootPath)
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))

            Button("Quick Look") {
                viewModel.quickLookSelected()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))

            Text("↩ Enter/Open · ⌫ Up · Esc Close")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var scopeBadgeText: String {
        viewModel.isRecursiveSearchActive
            ? "Searching \(viewModel.currentFolderName)"
            : "Browsing \(viewModel.currentFolderName)"
    }

    private var footerSummaryText: String {
        if viewModel.isRecursiveSearchActive {
            return String(
                format: "%d matches in \"%@\" · %.1f ms",
                viewModel.totalMatchCount,
                viewModel.currentFolderName,
                viewModel.lastElapsedMs
            )
        }
        return "\(viewModel.rows.count) items in \"\(viewModel.currentFolderName)\""
    }

    private func activateSelectedItem() {
        guard let item = viewModel.selectedItem else { return }
        if item.isDirectory && !item.isAppBundle {
            // Stay right inside the small rectangle and drill into the folder!
            viewModel.navigateTo(path: item.fullPath)
            refocusSearch()
        } else {
            FileOperations.openItem(item.url)
            onDismiss()
        }
    }

    private func jumpTo(_ path: String) {
        viewModel.navigateTo(path: path)
        refocusSearch()
    }

    private func refocusSearch() {
        isFocused = true
    }
}
