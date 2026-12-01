import os
import Foundation
#if os(macOS)
import Darwin
#endif

enum RemoteVideoProvider: String, Codable {
    case youtube

    static func detect(from url: URL) -> RemoteVideoProvider? {
        guard let host = url.host?.lowercased() else { return nil }
        let supportedHosts = [
            "youtube.com",
            "www.youtube.com",
            "m.youtube.com",
            "youtu.be"
        ]
        return supportedHosts.contains(host) ? .youtube : nil
    }
}

enum RemoteVideoDownloadError: LocalizedError {
    case invalidURL
    case unsupportedProvider
    case playlistNotSupported
    case toolNotFound(String)
    case processLaunchFailed(String)
    case processControlFailed(String)
    case downloadFailed(String)
    case outputFileNotFound
    case unsupportedOniOS
    case notAvailableInThisBuild
    case processTimedOut(TimeInterval)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL."
        case .unsupportedProvider:
            return "This URL is not supported yet. v1 supports YouTube video URLs only."
        case .playlistNotSupported:
            return "Playlists are not supported yet. Please paste a single video URL."
        case .toolNotFound(let tool):
            return "Required downloader tool not found: \(tool)."
        case .processLaunchFailed(let details):
            return "Failed to launch downloader: \(details)"
        case .processControlFailed(let details):
            return "Could not control downloader process: \(details)"
        case .downloadFailed(let details):
            return "Download failed: \(details)"
        case .outputFileNotFound:
            return "Download completed but the output file could not be located."
        case .unsupportedOniOS:
            return "Remote video downloads are not available on iOS."
        case .notAvailableInThisBuild:
            return "This build does not include remote video downloads. Download the direct version from the Pangolin website to use it."
        case .processTimedOut(let seconds):
            let minutes = Int((seconds / 60).rounded())
            let limit = minutes >= 1 ? "\(minutes) minutes" : "\(Int(seconds)) seconds"
            return "The downloader did not finish within \(limit) and was stopped."
        }
    }
}

struct RemoteVideoProbeResult {
    let provider: RemoteVideoProvider
    let title: String?
    let videoIdentifier: String?
}

struct RemoteVideoDownloadResult {
    let provider: RemoteVideoProvider
    let localFileURL: URL
    let title: String?
    let originalURL: URL
    let videoIdentifier: String?
}

/// Whether this build can download remote video.
///
/// Only the direct-download target defines `REMOTE_DOWNLOAD`. The App Store build
/// ships neither the bundled runtime nor a sandbox exception for running an
/// external downloader, so it must never attempt one — including the Homebrew
/// fallbacks in `resolveYtDlp()`.
enum RemoteDownloadBuild {
    #if REMOTE_DOWNLOAD
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif
}

final class RemoteVideoDownloadService {

    struct ProgressUpdate {
        let fractionCompleted: Double?
        let message: String
    }

    private let fileManager = FileManager.default

    // MARK: - Public API

    func probe(url: URL) async throws -> RemoteVideoProbeResult {
        #if os(macOS)
        guard RemoteDownloadBuild.isEnabled else {
            throw RemoteVideoDownloadError.notAvailableInThisBuild
        }
        guard let provider = RemoteVideoProvider.detect(from: url) else {
            throw RemoteVideoDownloadError.unsupportedProvider
        }
        if isPlaylistURL(url) {
            throw RemoteVideoDownloadError.playlistNotSupported
        }

        let downloader = try resolveDownloaderCommand()
        let ffmpegURL = resolveFFmpeg()
        Logger.download.info("DOWNLOAD: Using downloader command \(downloader.displayName)")

        let output = try await runProcess(
            executableURL: downloader.executableURL,
            arguments: downloader.baseArguments + [
                "--skip-download",
                "--no-playlist",
                "--no-warnings",
                "--print", "TITLE:%(title)s",
                "--print", "VIDEO_ID:%(id)s",
                url.absoluteString
            ],
            environment: downloader.environment,
            currentDirectoryURL: nil,
            ffmpegURL: ffmpegURL,
            timeout: 60,
            progressHandler: nil
        )

        if output.terminationStatus != 0 {
            let details = output.stderr.nonEmpty
                ?? output.stdout.nonEmpty
                ?? "yt-dlp probe exited with status \(output.terminationStatus)"
            throw RemoteVideoDownloadError.downloadFailed(details)
        }

        let title = extractTaggedLine(prefix: "TITLE:", from: output.stdout)
        let videoIdentifier = extractTaggedLine(prefix: "VIDEO_ID:", from: output.stdout)
        return RemoteVideoProbeResult(provider: provider, title: title, videoIdentifier: videoIdentifier)
        #else
        throw RemoteVideoDownloadError.unsupportedOniOS
        #endif
    }

    func downloadVideo(
        from url: URL,
        progressHandler: (@Sendable (ProgressUpdate) -> Void)? = nil
    ) async throws -> RemoteVideoDownloadResult {
        #if os(macOS)
        guard RemoteDownloadBuild.isEnabled else {
            throw RemoteVideoDownloadError.notAvailableInThisBuild
        }
        let probeResult = try await probe(url: url)

        let downloader = try resolveDownloaderCommand()
        let ffmpegURL = resolveFFmpeg()
        let stagingDirectory = try makeTaskStagingDirectory()

        let outputTemplate = "%(title).200B.%(ext)s"
        let output = try await runProcess(
            executableURL: downloader.executableURL,
            arguments: downloader.baseArguments + [
                "--newline",
                "--no-playlist",
                "--progress",
                "--no-warnings",
                "--no-color",
                "--merge-output-format", "mp4",
                "-o", outputTemplate,
                "--print", "after_move:FILEPATH:%(filepath)s",
                url.absoluteString
            ],
            environment: downloader.environment,
            currentDirectoryURL: stagingDirectory,
            ffmpegURL: ffmpegURL,
            timeout: 30 * 60,
            progressHandler: progressHandler
        )

        if output.terminationStatus != 0 {
            let details = output.stderr.nonEmpty ?? output.stdout.nonEmpty ?? "Unknown yt-dlp error"
            throw RemoteVideoDownloadError.downloadFailed(details)
        }

        let finalPath = output.stdout
            .split(separator: "\n")
            .map(String.init)
            .compactMap { line -> String? in
                guard line.hasPrefix("FILEPATH:") else { return nil }
                return String(line.dropFirst("FILEPATH:".count))
            }
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let finalURL: URL?
        if let finalPath, !finalPath.isEmpty {
            finalURL = URL(fileURLWithPath: finalPath)
        } else {
            finalURL = try? fileManager.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil)
                .first(where: { $0.hasDirectoryPath == false })
        }

        guard let localFileURL = finalURL,
              fileManager.fileExists(atPath: localFileURL.path) else {
            throw RemoteVideoDownloadError.outputFileNotFound
        }

        return RemoteVideoDownloadResult(
            provider: probeResult.provider,
            localFileURL: localFileURL,
            title: probeResult.title,
            originalURL: url,
            videoIdentifier: probeResult.videoIdentifier
        )
        #else
        throw RemoteVideoDownloadError.unsupportedOniOS
        #endif
    }

    func pauseCurrentDownload() throws {
        #if os(macOS)
        guard let process = currentProcess else {
            throw RemoteVideoDownloadError.processControlFailed("No active download.")
        }
        guard !currentProcessPaused else { return }
        let pid = process.processIdentifier
        guard pid > 0 else {
            throw RemoteVideoDownloadError.processControlFailed("Invalid process identifier.")
        }
        guard Darwin.kill(pid, SIGSTOP) == 0 else {
            throw RemoteVideoDownloadError.processControlFailed(String(cString: strerror(errno)))
        }
        currentProcessPaused = true
        #endif
    }

    func resumeCurrentDownload() throws {
        #if os(macOS)
        guard let process = currentProcess else {
            throw RemoteVideoDownloadError.processControlFailed("No paused download.")
        }
        guard currentProcessPaused else { return }
        let pid = process.processIdentifier
        guard pid > 0 else {
            throw RemoteVideoDownloadError.processControlFailed("Invalid process identifier.")
        }
        guard Darwin.kill(pid, SIGCONT) == 0 else {
            throw RemoteVideoDownloadError.processControlFailed(String(cString: strerror(errno)))
        }
        currentProcessPaused = false
        #endif
    }

    func stopCurrentDownload() {
        #if os(macOS)
        currentProcessPaused = false
        currentProcess?.terminate()
        #endif
    }

    func isRemoteStagingURL(_ url: URL) -> Bool {
        url.path.hasPrefix(Self.stagingRootDirectory().path)
    }

    func cleanupStagingArtifacts(for fileURL: URL) {
        guard isRemoteStagingURL(fileURL) else { return }
        do {
            if fileManager.fileExists(atPath: fileURL.path) {
                try fileManager.removeItem(at: fileURL)
            }
            let parent = fileURL.deletingLastPathComponent()
            if fileManager.fileExists(atPath: parent.path),
               (try? fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).isEmpty) == true {
                try fileManager.removeItem(at: parent)
            }
        } catch {
            Logger.download.warning("REMOTE DOWNLOAD: Failed cleaning staging artifacts for \(fileURL.path): \(error)")
        }
    }

    // MARK: - macOS Helpers

    #if os(macOS)
    private var currentProcess: Process?
    private var currentProcessPaused = false
    private let progressRegex = try? NSRegularExpression(pattern: #"^\[download\]\s+(\d+(?:\.\d+)?)%"#)

    struct ProcessOutput: Sendable {
        let stdout: String
        let stderr: String
        let terminationStatus: Int32
    }

    /// Holds a running process and its continuation, so exactly one result is
    /// delivered whether the child finishes, is cancelled, or times out.
    private final class ProcessRunState: @unchecked Sendable {
        typealias Continuation = CheckedContinuation<ProcessOutput, Error>

        private let lock = NSLock()
        private var process: Process?
        private var continuation: Continuation?
        private var pendingResult: Result<ProcessOutput, Error>?
        private var isResolved = false

        func attach(_ process: Process) {
            lock.lock()
            self.process = process
            lock.unlock()
        }

        func install(_ continuation: Continuation) {
            var immediate: Result<ProcessOutput, Error>?
            lock.lock()
            if let pendingResult {
                immediate = pendingResult
                self.pendingResult = nil
            } else if !isResolved {
                self.continuation = continuation
            } else {
                immediate = .failure(CancellationError())
            }
            lock.unlock()

            if let immediate {
                continuation.resume(with: immediate)
            }
        }

        func resolve(_ result: Result<ProcessOutput, Error>) {
            var target: Continuation?
            lock.lock()
            if !isResolved {
                isResolved = true
                if let continuation {
                    target = continuation
                    self.continuation = nil
                } else {
                    pendingResult = result
                }
            }
            lock.unlock()

            target?.resume(with: result)
        }

        func terminate() {
            lock.lock()
            let process = self.process
            lock.unlock()
            guard let process, process.isRunning else { return }
            process.terminate()
        }

        func cancel() {
            terminate()
            resolve(.failure(CancellationError()))
        }
    }

    private final class ProcessOutputAccumulator {
        private let lock = NSLock()
        private var stdout = Data()
        private var stderr = Data()

        func appendStdout(_ data: Data) {
            lock.lock()
            stdout.append(data)
            lock.unlock()
        }

        func appendStderr(_ data: Data) {
            lock.lock()
            stderr.append(data)
            lock.unlock()
        }

        func snapshot() -> (stdout: Data, stderr: Data) {
            lock.lock()
            let out = stdout
            let err = stderr
            lock.unlock()
            return (out, err)
        }
    }

    /// Runs a downloader process and returns its accumulated output.
    ///
    /// The child is terminated when the calling task is cancelled or `timeout`
    /// elapses, so a hung yt-dlp cannot outlive the task that started it.
    func runProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]?,
        currentDirectoryURL: URL?,
        ffmpegURL: URL?,
        timeout: TimeInterval? = nil,
        progressHandler: (@Sendable (ProgressUpdate) -> Void)? = nil
    ) async throws -> ProcessOutput {
        let state = ProcessRunState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.install(continuation)

                guard !Task.isCancelled else {
                    state.cancel()
                    return
                }

                let process = Process()
                process.executableURL = executableURL
                var resolvedArgs = arguments
                if let ffmpegURL {
                    let ffmpegArgs = ["--ffmpeg-location", ffmpegURL.deletingLastPathComponent().path]
                    let insertionIndex = ytDlpOptionInsertionIndex(in: resolvedArgs)
                    resolvedArgs.insert(contentsOf: ffmpegArgs, at: insertionIndex)
                }
                process.arguments = resolvedArgs
                process.currentDirectoryURL = currentDirectoryURL
                if let environment {
                    process.environment = environment
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let accumulator = ProcessOutputAccumulator()

                stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    accumulator.appendStdout(data)
                    if let progressHandler, let chunk = String(data: data, encoding: .utf8) {
                        self?.emitProgress(from: chunk, handler: progressHandler)
                    }
                }

                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    accumulator.appendStderr(data)
                }

                let timeoutTask: Task<Void, Never>? = timeout.map { seconds in
                    Task {
                        try? await Task.sleep(for: .seconds(seconds))
                        guard !Task.isCancelled else { return }
                        state.terminate()
                        state.resolve(.failure(RemoteVideoDownloadError.processTimedOut(seconds)))
                    }
                }

                process.terminationHandler = { [weak self] proc in
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil

                    let remainingOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    if !remainingOut.isEmpty { accumulator.appendStdout(remainingOut) }
                    let remainingErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    if !remainingErr.isEmpty { accumulator.appendStderr(remainingErr) }

                    timeoutTask?.cancel()

                    let snapshot = accumulator.snapshot()
                    let stdout = String(data: snapshot.stdout, encoding: .utf8) ?? ""
                    let stderr = String(data: snapshot.stderr, encoding: .utf8) ?? ""

                    Task { @MainActor in
                        if self?.currentProcess?.processIdentifier == proc.processIdentifier {
                            self?.currentProcess = nil
                            self?.currentProcessPaused = false
                        }
                    }

                    state.resolve(.success(ProcessOutput(
                        stdout: stdout,
                        stderr: stderr,
                        terminationStatus: proc.terminationStatus
                    )))
                }

                state.attach(process)

                do {
                    try process.run()
                    Task { @MainActor in
                        self.currentProcess = process
                        self.currentProcessPaused = false
                    }
                    // Closes the window where cancellation arrived between the
                    // guard above and the child actually starting.
                    if Task.isCancelled {
                        state.cancel()
                    }
                } catch {
                    timeoutTask?.cancel()
                    state.resolve(.failure(RemoteVideoDownloadError.processLaunchFailed(error.localizedDescription)))
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private func ytDlpOptionInsertionIndex(in arguments: [String]) -> Int {
        guard let moduleFlagIndex = arguments.firstIndex(of: "-m"),
              moduleFlagIndex + 1 < arguments.count,
              arguments[moduleFlagIndex + 1] == "yt_dlp" else {
            return 0
        }
        return moduleFlagIndex + 2
    }

    private func emitProgress(from chunk: String, handler: @Sendable (ProgressUpdate) -> Void) {
        for line in chunk.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard text.hasPrefix("[download]") else { continue }

            if let fraction = parseDownloadProgress(line: text) {
                handler(.init(fractionCompleted: fraction, message: text))
            } else {
                handler(.init(fractionCompleted: nil, message: text))
            }
        }
    }

    private func parseDownloadProgress(line: String) -> Double? {
        guard let progressRegex,
              let match = progressRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line),
              let percent = Double(line[range]) else {
            return nil
        }
        return max(0.0, min(1.0, percent / 100.0))
    }

    private func resolveDownloaderCommand() throws -> DownloaderCommand {
        if let embedded = resolveEmbeddedPythonDownloader() {
            return embedded
        }
        let ytDlpURL = try resolveYtDlp()
        return DownloaderCommand(
            executableURL: ytDlpURL,
            baseArguments: [],
            environment: nil,
            displayName: ytDlpURL.lastPathComponent
        )
    }

    private func resolveEmbeddedPythonDownloader() -> DownloaderCommand? {
        guard let toolsRoot = toolsRootURL() else { return nil }
        guard let pythonURL = bundledPythonExecutable(in: toolsRoot) else { return nil }

        let sitePackages = toolsRoot.appendingPathComponent("site-packages", isDirectory: true)
        let ytDlpPackage = sitePackages.appendingPathComponent("yt_dlp", isDirectory: true)
        guard fileManager.fileExists(atPath: ytDlpPackage.path) else { return nil }

        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONNOUSERSITE"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["PYTHONUTF8"] = "1"

        let pythonHome = toolsRoot.appendingPathComponent("python", isDirectory: true)
        if fileManager.fileExists(atPath: pythonHome.path) {
            environment["PYTHONHOME"] = pythonHome.path
        }

        let existingPythonPath = environment["PYTHONPATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existingPythonPath, !existingPythonPath.isEmpty {
            environment["PYTHONPATH"] = "\(sitePackages.path):\(existingPythonPath)"
        } else {
            environment["PYTHONPATH"] = sitePackages.path
        }

        let certifiPem = sitePackages
            .appendingPathComponent("certifi", isDirectory: true)
            .appendingPathComponent("cacert.pem")
        if fileManager.fileExists(atPath: certifiPem.path) {
            environment["SSL_CERT_FILE"] = certifiPem.path
            environment["REQUESTS_CA_BUNDLE"] = certifiPem.path
        }

        return DownloaderCommand(
            executableURL: pythonURL,
            baseArguments: ["-m", "yt_dlp"],
            environment: environment,
            displayName: "python -m yt_dlp"
        )
    }

    private func bundledPythonExecutable(in toolsRoot: URL) -> URL? {
        let candidates = [
            toolsRoot.appendingPathComponent("python/bin/python3"),
            toolsRoot.appendingPathComponent("python/bin/python"),
            toolsRoot.appendingPathComponent("python3"),
            toolsRoot.appendingPathComponent("python")
        ]

        if let explicit = candidates.first(where: { fileManager.isExecutableFile(atPath: $0.path) }) {
            return explicit
        }

        let pythonBinDir = toolsRoot.appendingPathComponent("python/bin", isDirectory: true)
        if let files = try? fileManager.contentsOfDirectory(at: pythonBinDir, includingPropertiesForKeys: nil),
           let discovered = files
            .filter({ fileManager.isExecutableFile(atPath: $0.path) })
            .first(where: { $0.lastPathComponent.hasPrefix("python3") }) {
            return discovered
        }
        return nil
    }

    private func resolveYtDlp() throws -> URL {
        if let bundled = bundledTool(named: "yt-dlp") { return bundled }

        let fallbackPaths = [
            "/opt/homebrew/bin/yt-dlp",
            "/usr/local/bin/yt-dlp",
            "/usr/bin/yt-dlp"
        ]

        if let path = fallbackPaths.first(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: path)
        }

        throw RemoteVideoDownloadError.toolNotFound("yt-dlp")
    }

    private func resolveFFmpeg() -> URL? {
        if let bundled = bundledTool(named: "ffmpeg") { return bundled }

        let fallbackPaths = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/usr/bin/ffmpeg"
        ]

        guard let path = fallbackPaths.first(where: { fileManager.isExecutableFile(atPath: $0) }) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private func bundledTool(named name: String) -> URL? {
        let candidates: [URL?] = [
            toolsRootURL()?.appendingPathComponent(name),
            Bundle.main.resourceURL?.appendingPathComponent(name)
        ]

        for candidate in candidates.compactMap({ $0 }) where fileManager.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    private func toolsRootURL() -> URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Tools", isDirectory: true)
    }

    private struct DownloaderCommand {
        let executableURL: URL
        let baseArguments: [String]
        let environment: [String: String]?
        let displayName: String
    }
    #endif

    // MARK: - Shared Helpers

    private func extractTaggedLine(prefix: String, from text: String) -> String? {
        text
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .reversed()
            .first(where: { $0.hasPrefix(prefix) })?
            .dropFirst(prefix.count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
    }

    private func isPlaylistURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }

        if components.path.lowercased() == "/playlist" {
            return true
        }

        return components.queryItems?.contains(where: { item in
            item.name.caseInsensitiveCompare("list") == .orderedSame &&
            (item.value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        }) == true
    }

    private func makeTaskStagingDirectory() throws -> URL {
        let root = Self.stagingRootDirectory()
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func stagingRootDirectory() -> URL {
        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("Pangolin", isDirectory: true)
                .appendingPathComponent("RemoteDownloads", isDirectory: true)
        }
        return fm.temporaryDirectory.appendingPathComponent("PangolinRemoteDownloads", isDirectory: true)
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
