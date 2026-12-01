import Foundation
import Testing
@testable import Pangolin

/// Guards the launch-time sweep: leftover audio, optimised video and remote
/// download staging must not accumulate across runs.
@Suite("Scratch storage")
struct ScratchStorageTests {
    @Test("The launch sweep clears leftover scratch files")
    func sweepClearsLeftovers() throws {
        let fileManager = FileManager.default
        let leftover = ScratchStorage.audioFileURL(pathExtension: "caf")
        try Data([0x00]).write(to: leftover)
        #expect(fileManager.fileExists(atPath: leftover.path))

        ScratchStorage.sweepLeftovers()

        #expect(!fileManager.fileExists(atPath: leftover.path))
        // The directory itself survives so a concurrent writer sees a missing
        // file, not a missing parent.
        #expect(fileManager.fileExists(atPath: leftover.deletingLastPathComponent().path))
    }

    @Test("Audio scratch URLs are unique and keep their extension")
    func audioURLsAreUnique() {
        let first = ScratchStorage.audioFileURL(pathExtension: "m4a")
        let second = ScratchStorage.audioFileURL(pathExtension: "m4a")

        #expect(first != second)
        #expect(first.pathExtension == "m4a")
        #expect(first.deletingLastPathComponent() == second.deletingLastPathComponent())
    }
}
