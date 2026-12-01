#if os(macOS)
import Foundation
import Testing
@testable import Pangolin

/// Guards `runProcess`: a downloader that hangs or outlives its task must be
/// terminated rather than left running after the caller gave up.
@Suite("Remote downloader process control")
struct RemoteVideoDownloadProcessTests {
    @Test("A process that exceeds its timeout is stopped")
    func timeoutStopsProcess() async throws {
        let service = RemoteVideoDownloadService()
        let startedAt = Date()

        do {
            _ = try await service.runProcess(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["10"],
                environment: nil,
                currentDirectoryURL: nil,
                ffmpegURL: nil,
                timeout: 0.5,
                progressHandler: nil
            )
            Issue.record("Expected the process to time out.")
        } catch let error as RemoteVideoDownloadError {
            guard case .processTimedOut = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }

        #expect(Date().timeIntervalSince(startedAt) < 5)
    }

    @Test("Cancelling the calling task stops the child process")
    func cancellationStopsProcess() async throws {
        let startedAt = Date()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                let service = RemoteVideoDownloadService()
                _ = try await service.runProcess(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["30"],
                    environment: nil,
                    currentDirectoryURL: nil,
                    ffmpegURL: nil,
                    timeout: nil,
                    progressHandler: nil
                )
            }

            try await Task.sleep(for: .milliseconds(300))
            group.cancelAll()
            while (try? await group.next()) != nil {}
        }

        #expect(Date().timeIntervalSince(startedAt) < 5)
    }
}
#endif
