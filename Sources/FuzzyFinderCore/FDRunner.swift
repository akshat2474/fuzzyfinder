import Foundation

public enum FDRunnerError: Error, LocalizedError, Sendable {
    case binaryNotFound
    case executionFailed(exitCode: Int32, stderr: String)
    case invalidRootPath(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "Bundled 'fd' engine could not be found."
        case .executionFailed(let code, let stderr):
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return message.isEmpty ? "fd exited with code \(code)." : message
        case .invalidRootPath(let path):
            return "Search directory does not exist: \(path)"
        }
    }
}

public struct FDRunResult: Sendable {
    public let paths: [String]
    public let elapsedMs: Double
    public let exitCode: Int32
    public let stderr: String

    public init(paths: [String], elapsedMs: Double, exitCode: Int32, stderr: String) {
        self.paths = paths
        self.elapsedMs = elapsedMs
        self.exitCode = exitCode
        self.stderr = stderr
    }
}

public enum FDLocator {
    public static func resolveExecutableURL() -> URL? {
        for candidate in candidatePaths() {
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    public static func candidatePaths() -> [URL] {
        var urls: [URL] = []

        if let envPath = ProcessInfo.processInfo.environment["FUZZYFINDER_FD_PATH"], !envPath.isEmpty {
            urls.append(URL(fileURLWithPath: envPath))
        }

        let bundleHelpers = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("fd")
        urls.append(bundleHelpers)

        if let execURL = Bundle.main.executableURL {
            let macOSDir = execURL.deletingLastPathComponent()
            urls.append(macOSDir.appendingPathComponent("../Helpers/fd").standardizedFileURL)
            urls.append(macOSDir.appendingPathComponent("fd"))
        }

        let fallbackPaths = [
            "/opt/homebrew/bin/fd",
            "/usr/local/bin/fd",
            "/usr/bin/fd"
        ]
        urls.append(contentsOf: fallbackPaths.map { URL(fileURLWithPath: $0) })
        return urls
    }
}

public final class FDRunner: Sendable {
    public let executableURL: URL?

    public init(executableURL: URL? = nil) {
        self.executableURL = executableURL ?? FDLocator.resolveExecutableURL()
    }

    public func version() async -> String? {
        guard let binary = executableURL else { return nil }
        do {
            let output = try await runRaw(binary: binary, arguments: ["--version"])
            return String(data: output.stdout, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    public func executeRaw(query: FDQuery, forIndexSeeding: Bool = false) async throws -> (stdout: Data, elapsedMs: Double, exitCode: Int32, stderr: String) {
        guard let binary = executableURL else {
            throw FDRunnerError.binaryNotFound
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: query.rootPath, isDirectory: &isDir), isDir.boolValue else {
            throw FDRunnerError.invalidRootPath(query.rootPath)
        }

        let args = query.buildFDArguments(forIndexSeeding: forIndexSeeding)
        let started = CFAbsoluteTimeGetCurrent()
        let raw = try await runRaw(binary: binary, arguments: args)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
        let stderrText = String(data: raw.stderr, encoding: .utf8) ?? ""

        if raw.exitCode != 0 && raw.stdout.isEmpty && !stderrText.isEmpty {
            throw FDRunnerError.executionFailed(exitCode: raw.exitCode, stderr: stderrText)
        }
        return (raw.stdout, elapsedMs, raw.exitCode, stderrText)
    }

    /// Streams `fd -0` stdout directly into `CompactIndexArenaBuilder` using a fixed 64 KB buffer
    /// so indexing never allocates a giant intermediate `Data` blob in `Malloc Large`.
    public func streamArena(
        query: FDQuery,
        rootPrefix: String,
        maxEntries: Int = Int.max,
        forIndexSeeding: Bool = false
    ) async throws -> (arena: CompactIndexArena, elapsedMs: Double) {
        guard let binary = executableURL else {
            throw FDRunnerError.binaryNotFound
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: query.rootPath, isDirectory: &isDir), isDir.boolValue else {
            throw FDRunnerError.invalidRootPath(query.rootPath)
        }

        let args = query.buildFDArguments(forIndexSeeding: forIndexSeeding)
        let started = CFAbsoluteTimeGetCurrent()
        let result = try await runStreaming(
            binary: binary,
            arguments: args,
            rootPrefix: rootPrefix,
            maxEntries: maxEntries
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
        if result.exitCode != 0 && result.arena.count == 0 && !result.stderr.isEmpty {
            throw FDRunnerError.executionFailed(exitCode: result.exitCode, stderr: result.stderr)
        }
        return (result.arena, elapsedMs)
    }

    public func execute(query: FDQuery, forIndexSeeding: Bool = false) async throws -> FDRunResult {
        let raw = try await executeRaw(query: query, forIndexSeeding: forIndexSeeding)
        let paths = Self.parseNullDelimitedPaths(raw.stdout)
        return FDRunResult(paths: paths, elapsedMs: raw.elapsedMs, exitCode: raw.exitCode, stderr: raw.stderr)
    }

    public static func parseNullDelimitedPaths(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        var results: [String] = []
        results.reserveCapacity(max(16, data.count / 48))

        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = rawBuffer.count
            var start = 0
            for index in 0..<count where base[index] == 0 {
                if index > start {
                    let slice = UnsafeBufferPointer(start: base + start, count: index - start)
                    if let path = String(bytes: slice, encoding: .utf8) {
                        results.append(path)
                    }
                }
                start = index + 1
            }
            if start < count {
                let slice = UnsafeBufferPointer(start: base + start, count: count - start)
                if let path = String(bytes: slice, encoding: .utf8) {
                    results.append(path)
                }
            }
        }
        return results
    }

    private struct RawProcessOutput: Sendable {
        let stdout: Data
        let stderr: Data
        let exitCode: Int32
    }

    private struct StreamedArenaOutput: Sendable {
        let arena: CompactIndexArena
        let stderr: String
        let exitCode: Int32
    }

    private func runStreaming(
        binary: URL,
        arguments: [String],
        rootPrefix: String,
        maxEntries: Int
    ) async throws -> StreamedArenaOutput {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let state = ProcessCancellationBox(process: process)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        try process.run()
                        let group = DispatchGroup()
                        let errBox = DataBox()

                        group.enter()
                        DispatchQueue.global(qos: .utility).async {
                            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                            group.leave()
                        }

                        var builder = CompactIndexArenaBuilder(rootPrefix: rootPrefix, maxEntries: maxEntries)
                        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
                        let hitCap = Self.readPipeIntoBuilder(fd: fd, state: state, builder: &builder)

                        try? stdoutPipe.fileHandleForReading.close()
                        group.wait()
                        process.waitUntilExit()

                        if !hitCap && (Task.isCancelled || state.wasCancelled) {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            let arena = builder.finish()
                            let stderrText = String(data: errBox.data, encoding: .utf8) ?? ""
                            continuation.resume(returning: StreamedArenaOutput(
                                arena: arena,
                                stderr: stderrText,
                                exitCode: hitCap ? 0 : process.terminationStatus
                            ))
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private static func readPipeIntoBuilder(
        fd: Int32,
        state: ProcessCancellationBox,
        builder: inout CompactIndexArenaBuilder
    ) -> Bool {
        let chunkSize = 65_536
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { buffer.deallocate() }

        while !state.wasCancelled {
            let bytesRead = Darwin.read(fd, buffer, chunkSize)
            if bytesRead > 0 {
                let slice = UnsafeBufferPointer(start: buffer, count: bytesRead)
                if !builder.ingest(slice) {
                    state.cancel()
                    return true
                }
            } else if bytesRead == 0 || errno != EINTR {
                return false
            }
        }
        return false
    }

    private func runRaw(binary: URL, arguments: [String]) async throws -> RawProcessOutput {
        let process = Process()
        process.executableURL = binary
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let state = ProcessCancellationBox(process: process)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try process.run()
                        let group = DispatchGroup()
                        let outBox = DataBox()
                        let errBox = DataBox()

                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                            group.leave()
                        }

                        group.enter()
                        DispatchQueue.global(qos: .utility).async {
                            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                            group.leave()
                        }

                        group.wait()
                        process.waitUntilExit()

                        if Task.isCancelled || state.wasCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(returning: RawProcessOutput(
                                stdout: outBox.data,
                                stderr: errBox.data,
                                exitCode: process.terminationStatus
                            ))
                        }
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            state.cancel()
        }
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

private final class ProcessCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var cancelled = false

    init(process: Process) {
        self.process = process
    }

    var wasCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        let shouldTerminate: Bool = lock.withLock {
            if cancelled { return false }
            cancelled = true
            return true
        }
        if shouldTerminate && process.isRunning {
            process.terminate()
        }
    }
}
