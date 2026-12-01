//
//  ScratchStorage.swift
//  Pangolin
//
//  Transient work files and the launch-time sweep that bounds them.
//

import Foundation
import os

/// Locations for disposable work files, plus the sweep that stops them
/// accumulating.
///
/// Audio extraction, audio transcoding and video optimisation write into the
/// system temp directory; remote downloads stage in Application Support because
/// they can be very large. None of it survives a relaunch by design, so a crash
/// or a failed export would otherwise leave it behind permanently.
enum ScratchStorage {
    /// Temp subdirectory names. `PangolinOptimized` matches what
    /// `VideoUploadOptimizer` already writes; `PangolinAudio` is new.
    private enum Area: String, CaseIterable {
        case audio = "PangolinAudio"
        case optimizedVideo = "PangolinOptimized"
    }

    /// A fresh, unused URL inside the audio scratch directory.
    ///
    /// Not failable: if the directory cannot be created the write that follows
    /// reports the real error, which is more useful than a second failure here.
    static func audioFileURL(pathExtension: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(Area.audio.rawValue, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(pathExtension)
    }

    /// Deletes everything a previous run left behind.
    ///
    /// Safe to call once at launch before any work is queued. It only removes
    /// contents, never the directories themselves, so a concurrent reader sees
    /// a missing file rather than a missing directory.
    static func sweepLeftovers() {
        let fileManager = FileManager.default

        for area in Area.allCases {
            removeContents(
                of: fileManager.temporaryDirectory.appendingPathComponent(area.rawValue, isDirectory: true)
            )
        }

        removeContents(of: RemoteVideoDownloadService.stagingRootDirectory())
    }

    private static func removeContents(of directory: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: directory.path) else { return }

        do {
            let entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for entry in entries {
                try fileManager.removeItem(at: entry)
            }
            if !entries.isEmpty {
                Logger.files.info(
                    "SCRATCH: Cleared \(entries.count) leftover item(s) from \(directory.lastPathComponent)"
                )
            }
        } catch {
            Logger.files.warning(
                "SCRATCH: Could not clear \(directory.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }
}
