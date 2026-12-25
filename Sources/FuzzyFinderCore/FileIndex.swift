import CoreServices
import Foundation

public struct SearchResponse: Sendable {
    public let items: [SearchResultItem]
    public let totalMatchCount: Int
    public let indexedEntryCount: Int
    public let elapsedMs: Double
    public let usedInMemoryIndex: Bool
    public let effectiveCommand: String

    public init(
        items: [SearchResultItem],
        totalMatchCount: Int,
        indexedEntryCount: Int,
        elapsedMs: Double,
        usedInMemoryIndex: Bool,
        effectiveCommand: String
    ) {
        self.items = items
        self.totalMatchCount = totalMatchCount
        self.indexedEntryCount = indexedEntryCount
        self.elapsedMs = elapsedMs
        self.usedInMemoryIndex = usedInMemoryIndex
        self.effectiveCommand = effectiveCommand
    }
}

public struct IndexStats: Sendable, Equatable {
    public let rootPath: String
    public let entryCount: Int
    public let seedElapsedMs: Double
    public let lastUpdated: Date
    public let approximateMemoryBytes: Int

    public init(
        rootPath: String,
        entryCount: Int,
        seedElapsedMs: Double,
        lastUpdated: Date,
        approximateMemoryBytes: Int = 0
    ) {
        self.rootPath = rootPath
        self.entryCount = entryCount
        self.seedElapsedMs = seedElapsedMs
        self.lastUpdated = lastUpdated
        self.approximateMemoryBytes = approximateMemoryBytes
    }
}

/// Watches a root directory via macOS FSEvents, filtering noisy macOS cache/log churn so
/// watching `~` never triggers constant re-indexing storms.
public final class FSEventsWatcher: @unchecked Sendable {
    private static let ignoredSubstrings = [
        "/Library/",
        "/.zsh_sessions/",
        "/.Trash/",
        "/.git/objects/",
        "/.DS_Store",
        "/.gemini/",
        "/.claude/",
        "/.antigravity/",
        "/.cache/",
        "/.local/",
        "/node_modules/",
        "/.build/",
        "/DerivedData/",
        "/.gradle/",
        "/__pycache__/"
    ]

    private let queue = DispatchQueue(label: "com.akshat2474.fuzzyfinder.fsevents", qos: .utility)
    private var stream: FSEventStreamRef?
    private var debounceWorkItem: DispatchWorkItem?
    private let debounceSeconds: TimeInterval
    private let onChange: @Sendable () -> Void

    public init(
        rootPath: String,
        debounceSeconds: TimeInterval = 0.35,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.debounceSeconds = debounceSeconds
        self.onChange = onChange
        startStream(rootPath: rootPath)
    }

    deinit {
        stop()
    }

    public func stop() {
        queue.sync {
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                self.stream = nil
            }
        }
    }

    public static func isNoisyPath(_ path: String) -> Bool {
        for needle in ignoredSubstrings where path.contains(needle) {
            return true
        }
        return false
    }

    private func startStream(rootPath: String) {
        let pathsToWatch = [rootPath] as CFArray
        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()
        var context = FSEventStreamContext(
            version: 0,
            info: unmanagedSelf,
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)

        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            FSEventsWatcher.eventCallback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.35,
            flags
        ) else {
            return
        }

        self.stream = created
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
    }

    fileprivate func scheduleNotification() {
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onChange()
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
    }

    private static let eventCallback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
        guard numEvents > 0, let info else { return }
        let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
        let hasRelevantEvent = paths.isEmpty || paths.contains { !FSEventsWatcher.isNoisyPath($0) }
        guard hasRelevantEvent else { return }
        let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(info).takeUnretainedValue()
        watcher.scheduleNotification()
    }
}

/// Memory-bounded, LRU-evicting, stale-while-revalidate search index seeded by `sharkdp/fd`.
/// Uses `CompactIndexArena` (~65 bytes/entry) with strict snapshot & total-entry caps so memory stays < 60 MB.
public actor FileIndex {
    private struct CachedSnapshot {
        var arena: CompactIndexArena
        var stats: IndexStats
        var isDirty: Bool
        var lastAccessed: Date
    }

    public static let maxCachedSnapshots = 2
    public static let maxEntriesPerSnapshot = 250_000
    public static let maxTotalCachedEntries = 300_000

    private static let defaultHomeFuzzyExcludes = [
        "Library",
        ".git",
        ".conda",
        ".zsh_sessions",
        ".npm",
        ".Trash",
        ".cache",
        ".gemini",
        ".claude",
        ".antigravity",
        ".local",
        ".cargo",
        ".rustup",
        ".gradle",
        ".m2",
        ".venv",
        "DerivedData",
        "node_modules"
    ]

    private let runner: FDRunner
    private let enableWatcher: Bool
    private var isIdleSuspended = false
    private var snapshots: [IndexKey: CachedSnapshot] = [:]
    private var inFlightSeeds: [IndexKey: Task<CachedSnapshot, Error>] = [:]
    private var watchers: [String: FSEventsWatcher] = [:]
    private var invalidationHandlers: [UUID: @Sendable (String) -> Void] = [:]

    public init(runner: FDRunner = FDRunner(), enableWatcher: Bool = true) {
        self.runner = runner
        self.enableWatcher = enableWatcher
    }

    public func setInvalidationHandler(_ handler: (@Sendable (String) -> Void)?) {
        invalidationHandlers.removeAll()
        if let handler {
            invalidationHandlers[UUID()] = handler
        }
    }

    @discardableResult
    public func addInvalidationHandler(_ handler: @escaping @Sendable (String) -> Void) -> UUID {
        let id = UUID()
        invalidationHandlers[id] = handler
        return id
    }

    public func removeInvalidationHandler(_ id: UUID) {
        invalidationHandlers.removeValue(forKey: id)
    }

    public func activeWatcherCount() -> Int {
        watchers.count
    }

    /// Suspends all FSEvents watchers and cancels in-flight background seeds while all UI surfaces
    /// are hidden so FuzzyFinder uses 0% CPU and 0 idle wakeups in the background.
    public func setIdleSuspended(_ suspended: Bool) {
        isIdleSuspended = suspended
        if suspended {
            for task in inFlightSeeds.values {
                task.cancel()
            }
            inFlightSeeds.removeAll()
            for watcher in watchers.values {
                watcher.stop()
            }
            watchers.removeAll()
            for key in snapshots.keys {
                snapshots[key]?.isDirty = true
            }
        }
    }

    /// Releases cached in-memory arenas after prolonged background idle so physical RAM stays minimal.
    public func trimForIdle() {
        setIdleSuspended(true)
        snapshots.removeAll()
    }

    public func stats(for key: IndexKey) -> IndexStats? {
        snapshots[key]?.stats
    }

    public func cachedSnapshotCount() -> Int {
        snapshots.count
    }

    public func totalCachedMemoryBytes() -> Int {
        snapshots.values.reduce(0) { $0 + $1.arena.approximateMemoryBytes }
    }

    /// Returns true if `rootPath` is safe to index in RAM (excludes `/` and mounted volumes which use live `fd`).
    public static func shouldAllowInMemoryIndex(for rootPath: String) -> Bool {
        let normalized = IndexKey.normalizeRoot(rootPath)
        if normalized == "/" || normalized == "/System" || normalized == "/Volumes" {
            return false
        }
        if normalized.hasPrefix("/Volumes/") {
            return false
        }
        return true
    }

    public func invalidate(rootPath: String) {
        let normalized = IndexKey.normalizeRoot(rootPath)
        for key in snapshots.keys where key.rootPath == normalized {
            snapshots[key]?.isDirty = true
        }
        guard !isIdleSuspended else { return }
        for handler in invalidationHandlers.values {
            handler(normalized)
        }
    }

    public func invalidateAll() {
        for key in snapshots.keys {
            snapshots[key]?.isDirty = true
        }
    }

    public func clearCache() {
        for task in inFlightSeeds.values {
            task.cancel()
        }
        inFlightSeeds.removeAll()
        snapshots.removeAll()
        for watcher in watchers.values {
            watcher.stop()
        }
        watchers.removeAll()
    }

    @discardableResult
    public func ensureIndexed(key: IndexKey, forceRefresh: Bool = false) async throws -> IndexStats {
        guard Self.shouldAllowInMemoryIndex(for: key.rootPath) else {
            return IndexStats(rootPath: key.rootPath, entryCount: 0, seedElapsedMs: 0, lastUpdated: Date())
        }
        if !forceRefresh, let existing = snapshots[key], !existing.isDirty {
            snapshots[key]?.lastAccessed = Date()
            return existing.stats
        }
        let task = startOrJoinSeed(key: key, forceNew: forceRefresh)
        let snapshot = try await task.value
        return snapshot.stats
    }

    public func search(query: FDQuery, limit: Int = 500) async throws -> SearchResponse {
        try Task.checkCancellation()
        let effectiveCommand = query.shellCommandPreview()

        if query.canUseInMemoryFuzzyIndex && Self.shouldAllowInMemoryIndex(for: query.rootPath) {
            return try await searchInMemoryFuzzy(query: query, limit: limit, command: effectiveCommand)
        }
        if query.mode == .fuzzy && !query.pattern.trimmingCharacters(in: .whitespaces).isEmpty {
            let tokens = FuzzyMatcher.tokenize(query.pattern)
            return try await coldStartLiveFuzzyFallback(query: query, tokens: tokens, limit: limit, command: effectiveCommand)
        }
        return try await searchViaDirectFD(query: query, limit: limit, command: effectiveCommand)
    }

    private func effectiveFuzzyExcludes(for key: IndexKey) -> [String] {
        guard !key.noIgnore && key.rootPath == IndexKey.normalizeRoot(NSHomeDirectory()) else {
            return key.excludes
        }
        return key.excludes + Self.defaultHomeFuzzyExcludes
    }

    private func startBackgroundSeed(key: IndexKey) {
        guard Self.shouldAllowInMemoryIndex(for: key.rootPath) else { return }
        _ = startOrJoinSeed(key: key, forceNew: false)
    }

    private func startOrJoinSeed(key: IndexKey, forceNew: Bool) -> Task<CachedSnapshot, Error> {
        if !forceNew, let running = inFlightSeeds[key] {
            return running
        }
        if forceNew, let running = inFlightSeeds[key] {
            running.cancel()
            inFlightSeeds.removeValue(forKey: key)
        }

        let localRunner = runner
        let prefix = rootPrefix(for: key.rootPath)
        let seedExcludes = effectiveFuzzyExcludes(for: key)
        let seedTask = Task.detached(priority: .utility) { () throws -> CachedSnapshot in
            let seedQuery = FDQuery(
                pattern: "",
                rootPath: key.rootPath,
                mode: .regex,
                includeHidden: key.includeHidden,
                noIgnore: key.noIgnore,
                noIgnoreVCS: key.noIgnoreVCS,
                followLinks: key.followLinks,
                excludes: seedExcludes,
                maxResults: Self.maxEntriesPerSnapshot
            )
            let streamed = try await localRunner.streamArena(
                query: seedQuery,
                rootPrefix: prefix,
                maxEntries: Self.maxEntriesPerSnapshot,
                forIndexSeeding: true
            )
            try Task.checkCancellation()

            let arena = streamed.arena
            let elapsedMs = streamed.elapsedMs
            let now = Date()
            let stats = IndexStats(
                rootPath: key.rootPath,
                entryCount: arena.count,
                seedElapsedMs: elapsedMs,
                lastUpdated: now,
                approximateMemoryBytes: arena.approximateMemoryBytes
            )
            return CachedSnapshot(arena: arena, stats: stats, isDirty: false, lastAccessed: now)
        }

        inFlightSeeds[key] = seedTask
        Task { [weak self] in
            do {
                let snapshot = try await seedTask.value
                await self?.storeSeedResult(key: key, snapshot: snapshot)
            } catch {
                await self?.clearInFlightSeed(key: key)
            }
        }
        return seedTask
    }

    private func storeSeedResult(key: IndexKey, snapshot: CachedSnapshot) {
        snapshots[key] = snapshot
        inFlightSeeds.removeValue(forKey: key)
        enforceMemoryBudget(preserving: key)
        ensureWatcher(for: key.rootPath)
        pruneUnusedWatchers()
    }

    private func enforceMemoryBudget(preserving protectedKey: IndexKey) {
        while snapshots.count > Self.maxCachedSnapshots || totalEntryCount() > Self.maxTotalCachedEntries {
            let candidates = snapshots.filter { $0.key != protectedKey }
            guard let oldest = candidates.min(by: { $0.value.lastAccessed < $1.value.lastAccessed }) else {
                break
            }
            snapshots.removeValue(forKey: oldest.key)
        }
    }

    private func totalEntryCount() -> Int {
        snapshots.values.reduce(0) { $0 + $1.arena.count }
    }

    private func pruneUnusedWatchers() {
        let activeRoots = Set(snapshots.keys.map(\.rootPath))
        for root in watchers.keys where !activeRoots.contains(root) {
            watchers[root]?.stop()
            watchers.removeValue(forKey: root)
        }
    }

    private func clearInFlightSeed(key: IndexKey) {
        inFlightSeeds.removeValue(forKey: key)
    }

    private func searchInMemoryFuzzy(
        query: FDQuery,
        limit: Int,
        command: String
    ) async throws -> SearchResponse {
        let key = query.indexKey
        let tokens = FuzzyMatcher.tokenize(query.pattern)

        if let existing = snapshots[key] {
            snapshots[key]?.lastAccessed = Date()
            if !isIdleSuspended {
                ensureWatcher(for: key.rootPath)
                if existing.isDirty {
                    let age = Date().timeIntervalSince(existing.stats.lastUpdated)
                    if existing.stats.entryCount < 50_000 || age >= 20.0 {
                        startBackgroundSeed(key: key)
                    }
                }
            }
            return try runFuzzyOverArena(existing.arena, query: query, tokens: tokens, limit: limit, command: command)
        }

        if !tokens.isEmpty {
            let response = try await coldStartLiveFuzzyFallback(query: query, tokens: tokens, limit: limit, command: command)
            startBackgroundSeed(key: key)
            return response
        }

        let seedTask = startOrJoinSeed(key: key, forceNew: false)
        let fresh = try await seedTask.value
        return try runFuzzyOverArena(fresh.arena, query: query, tokens: tokens, limit: limit, command: command)
    }

    private func runFuzzyOverArena(
        _ arena: CompactIndexArena,
        query: FDQuery,
        tokens: [String],
        limit: Int,
        command: String
    ) throws -> SearchResponse {
        let started = CFAbsoluteTimeGetCurrent()
        let extSet = Set(query.normalizedExtensions)

        if tokens.isEmpty {
            let filtered = filterEmptyPattern(arena: arena, query: query, extSet: extSet, limit: limit)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
            return SearchResponse(
                items: filtered.items,
                totalMatchCount: filtered.total,
                indexedEntryCount: arena.count,
                elapsedMs: elapsedMs,
                usedInMemoryIndex: true,
                effectiveCommand: command
            )
        }

        let ranked = try rankArena(arena: arena, query: query, tokens: tokens, extSet: extSet, limit: limit)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
        return SearchResponse(
            items: ranked.items,
            totalMatchCount: ranked.total,
            indexedEntryCount: arena.count,
            elapsedMs: elapsedMs,
            usedInMemoryIndex: true,
            effectiveCommand: command
        )
    }

    private func coldStartLiveFuzzyFallback(
        query: FDQuery,
        tokens: [String],
        limit: Int,
        command: String
    ) async throws -> SearchResponse {
        let started = CFAbsoluteTimeGetCurrent()
        var liveQuery = query
        liveQuery.mode = .regex
        liveQuery.pattern = Self.buildSubsequenceRegex(from: tokens[0])
        liveQuery.excludes = effectiveFuzzyExcludes(for: query.indexKey)
        liveQuery.maxResults = 2_000

        let streamed = try await runner.streamArena(
            query: liveQuery,
            rootPrefix: rootPrefix(for: query.rootPath),
            maxEntries: 2_000,
            forIndexSeeding: false
        )
        try Task.checkCancellation()

        let arena = streamed.arena
        let ranked = try rankArena(arena: arena, query: query, tokens: tokens, extSet: Set(query.normalizedExtensions), limit: limit)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
        return SearchResponse(
            items: ranked.items,
            totalMatchCount: ranked.total,
            indexedEntryCount: arena.count,
            elapsedMs: elapsedMs,
            usedInMemoryIndex: false,
            effectiveCommand: command
        )
    }

    private static func buildSubsequenceRegex(from token: String) -> String {
        Array(token.prefix(24))
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: ".*")
    }

    private func searchViaDirectFD(
        query: FDQuery,
        limit: Int,
        command: String
    ) async throws -> SearchResponse {
        let started = CFAbsoluteTimeGetCurrent()
        let streamed = try await runner.streamArena(
            query: query,
            rootPrefix: rootPrefix(for: query.rootPath),
            maxEntries: Self.maxEntriesPerSnapshot,
            forIndexSeeding: false
        )
        try Task.checkCancellation()

        let arena = streamed.arena
        if query.mode == .fuzzy && !query.pattern.trimmingCharacters(in: .whitespaces).isEmpty {
            let tokens = FuzzyMatcher.tokenize(query.pattern)
            let ranked = try rankArena(arena: arena, query: query, tokens: tokens, extSet: [], limit: limit)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
            return SearchResponse(
                items: ranked.items,
                totalMatchCount: ranked.total,
                indexedEntryCount: arena.count,
                elapsedMs: elapsedMs,
                usedInMemoryIndex: false,
                effectiveCommand: command
            )
        }

        let count = min(limit, arena.count)
        var items: [SearchResultItem] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let full = arena.fullPath(at: i)
            let kind = FileMetadata.quickClassify(path: full)
            items.append(SearchResultItem(
                fullPath: full,
                relativePath: arena.relativePath(at: i),
                name: arena.name(at: i),
                score: 0,
                isDirectory: kind.isDirectory,
                isSymlink: kind.isSymlink,
                isAppBundle: kind.isAppBundle
            ))
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
        return SearchResponse(
            items: items,
            totalMatchCount: arena.count,
            indexedEntryCount: arena.count,
            elapsedMs: elapsedMs,
            usedInMemoryIndex: false,
            effectiveCommand: command
        )
    }

    private func filterEmptyPattern(
        arena: CompactIndexArena,
        query: FDQuery,
        extSet: Set<String>,
        limit: Int
    ) -> (items: [SearchResultItem], total: Int) {
        var total = 0
        var chosenIndices: [Int] = []
        chosenIndices.reserveCapacity(min(limit, arena.count))

        for i in 0..<arena.count where passesFastFilters(arena: arena, index: i, query: query, extSet: extSet) {
            total += 1
            if chosenIndices.count < limit {
                chosenIndices.append(i)
            }
        }

        let items = chosenIndices.map { i -> SearchResultItem in
            let full = arena.fullPath(at: i)
            let kind = FileMetadata.quickClassify(path: full)
            return SearchResultItem(
                fullPath: full,
                relativePath: arena.relativePath(at: i),
                name: arena.name(at: i),
                score: 0,
                isDirectory: kind.isDirectory,
                isSymlink: kind.isSymlink,
                isAppBundle: kind.isAppBundle
            )
        }
        return (items, total)
    }

    private func rankArena(
        arena: CompactIndexArena,
        query: FDQuery,
        tokens: [String],
        extSet: Set<String>,
        limit: Int
    ) throws -> (items: [SearchResultItem], total: Int) {
        let caseSensitive = FuzzyMatcher.isCaseSensitive(pattern: query.pattern, caseMode: query.caseMode)
        let prefersDotFiles = query.pattern.hasPrefix(".")
        let foldedTokenBytes: [[UInt8]] = tokens.map { FuzzyMatcher.fastFoldUTF8($0) }

        var scored: [(score: Int, index: Int)] = []
        scored.reserveCapacity(min(2048, arena.count))

        try arena.pathBytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<arena.count {
                if (i & 4095) == 0 {
                    try Task.checkCancellation()
                }
                if let score = evaluateRecordScore(
                    arena: arena,
                    base: base,
                    index: i,
                    query: query,
                    extSet: extSet,
                    foldedTokenBytes: foldedTokenBytes,
                    caseSensitive: caseSensitive,
                    prefersDotFiles: prefersDotFiles
                ) {
                    scored.append((score, i))
                }
            }
        }

        let totalMatches = scored.count
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return arena.relativePath(at: lhs.index) < arena.relativePath(at: rhs.index)
        }

        let topSlice = scored.prefix(limit)
        let items = topSlice.map { pair -> SearchResultItem in
            buildDetailedResultItem(arena: arena, index: pair.index, roughScore: pair.score, query: query)
        }
        return (items, totalMatches)
    }

    private func evaluateRecordScore(
        arena: CompactIndexArena,
        base: UnsafePointer<UInt8>,
        index: Int,
        query: FDQuery,
        extSet: Set<String>,
        foldedTokenBytes: [[UInt8]],
        caseSensitive: Bool,
        prefersDotFiles: Bool
    ) -> Int? {
        guard passesFastFilters(arena: arena, index: index, query: query, extSet: extSet) else { return nil }
        let rec = arena.records[index]
        guard var roughScore = fastScoreRecord(
            rec: rec,
            base: base,
            tokenBytes: foldedTokenBytes,
            fullPath: query.fullPath
        ) else {
            return nil
        }
        if !prefersDotFiles && rec.isHiddenPath { roughScore -= 65 }
        if rec.isSystemOrCachePath { roughScore -= 85 }
        guard caseSensitive else { return roughScore }

        let target = query.fullPath ? arena.relativePath(at: index) : arena.name(at: index)
        guard let exact = FuzzyMatcher.match(query: query.pattern, target: target, caseMode: .sensitive) else {
            return nil
        }
        return exact.score - (rec.isSystemOrCachePath ? 85 : 0)
    }

    private func fastScoreRecord(
        rec: CompactRecord,
        base: UnsafePointer<UInt8>,
        tokenBytes: [[UInt8]],
        fullPath: Bool
    ) -> Int? {
        let pathStart = Int(rec.pathOffset)
        let pathLen = Int(rec.pathLength)
        let nameStart = pathStart + Int(rec.nameOffset)
        let nameLen = pathLen - Int(rec.nameOffset)

        var totalScore = 0
        for needle in tokenBytes {
            if let nameScore = FuzzyMatcher.fastScoreArenaSlice(needle: needle, arena: base, offset: nameStart, length: nameLen) {
                totalScore += nameScore + 50
            } else if fullPath, let pathScore = FuzzyMatcher.fastScoreArenaSlice(needle: needle, arena: base, offset: pathStart, length: pathLen) {
                totalScore += pathScore
            } else {
                return nil
            }
        }
        return totalScore - (Int(rec.depth) * 3)
    }

    private func buildDetailedResultItem(
        arena: CompactIndexArena,
        index: Int,
        roughScore: Int,
        query: FDQuery
    ) -> SearchResultItem {
        let rel = arena.relativePath(at: index)
        let name = arena.name(at: index)
        let full = arena.fullPath(at: index)
        let nameMatch = FuzzyMatcher.match(query: query.pattern, target: name, caseMode: query.caseMode)
        let pathMatch = query.fullPath
            ? FuzzyMatcher.match(query: query.pattern, target: rel, caseMode: query.caseMode)
            : nil
        let kind = FileMetadata.quickClassify(path: full)

        return SearchResultItem(
            fullPath: full,
            relativePath: rel,
            name: name,
            score: roughScore,
            matchedNameIndices: nameMatch?.matchedIndices ?? [],
            matchedPathIndices: pathMatch?.matchedIndices ?? [],
            isDirectory: kind.isDirectory,
            isSymlink: kind.isSymlink,
            isAppBundle: kind.isAppBundle
        )
    }

    private func passesFastFilters(
        arena: CompactIndexArena,
        index: Int,
        query: FDQuery,
        extSet: Set<String>
    ) -> Bool {
        let depth = Int(arena.records[index].depth)
        if let maxD = query.maxDepth, maxD > 0, depth > maxD { return false }
        if let minD = query.minDepth, minD > 0, depth < minD { return false }
        if !extSet.isEmpty && !arena.extensionMatches(at: index, allowedLower: extSet) { return false }
        return true
    }

    private func ensureWatcher(for rootPath: String) {
        guard enableWatcher, !isIdleSuspended else { return }
        guard watchers[rootPath] == nil else { return }
        watchers[rootPath] = FSEventsWatcher(rootPath: rootPath) { [weak self] in
            guard let self else { return }
            Task {
                await self.invalidate(rootPath: rootPath)
            }
        }
    }

    private func rootPrefix(for rootPath: String) -> String {
        rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
    }
}
