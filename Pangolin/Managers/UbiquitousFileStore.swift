//
//  UbiquitousFileStore.swift
//  Pangolin
//
//  iCloud Drive file primitives.
//

import Foundation
import os

/// Moving files into the iCloud container, confirming uploads, evicting local
/// copies and reading ubiquity metadata.
///
/// Deliberately knows nothing about Core Data or transfer state: it takes URLs
/// and returns values, so it can be reasoned about and tested on its own.
enum UbiquitousFileStore {
    static func removeIfExists(at url: URL) async {
        await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                Logger.files.warning("FILES: Could not remove \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }.value
    }

    /// Moves a file into the iCloud container, falling back to a plain move when
    /// the destination is not a ubiquitous item.
    static func moveIntoCloud(localURL: URL, destinationURL: URL) async throws {
        try await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            try fileManager.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }

            guard localURL.standardizedFileURL != destinationURL.standardizedFileURL else {
                return
            }

            let sourceValues = try? localURL.resourceValues(forKeys: [.isUbiquitousItemKey])
            if sourceValues?.isUbiquitousItem == true {
                try fileManager.moveItem(at: localURL, to: destinationURL)
                return
            }

            do {
                _ = try fileManager.setUbiquitous(true, itemAt: localURL, destinationURL: destinationURL)
            } catch {
                try fileManager.moveItem(at: localURL, to: destinationURL)
            }
        }.value
    }

    static func isUploaded(at url: URL) async -> Bool {
        await Task.detached(priority: .utility) {
            let keys: Set<URLResourceKey> = [
                .isUbiquitousItemKey,
                .ubiquitousItemIsUploadedKey
            ]
            guard let values = try? url.resourceValues(forKeys: keys) else {
                return false
            }

            let allValues = values.allValues
            return (allValues[.isUbiquitousItemKey] as? Bool) == true
                && (allValues[.ubiquitousItemIsUploadedKey] as? Bool) == true
        }.value
    }

    /// Evicts the local copy, but only once iCloud has confirmed the upload.
    static func offload(at url: URL) async throws -> LocalCopyOffloadResult {
        try await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            guard fileManager.fileExists(atPath: url.path) else {
                return .alreadyCloudOnly
            }

            let keys: Set<URLResourceKey> = [
                .isUbiquitousItemKey,
                .ubiquitousItemIsUploadedKey,
                .ubiquitousItemDownloadingStatusKey
            ]
            let values = try url.resourceValues(forKeys: keys)
            let allValues = values.allValues
            guard (allValues[.isUbiquitousItemKey] as? Bool) == true,
                  (allValues[.ubiquitousItemIsUploadedKey] as? Bool) == true else {
                return .waitingForUpload
            }

            let status = allValues[.ubiquitousItemDownloadingStatusKey]
                as? URLUbiquitousItemDownloadingStatus
            guard status == .current || status == .downloaded else {
                return .alreadyCloudOnly
            }

            try fileManager.evictUbiquitousItem(at: url)
            return .evicted
        }.value
    }

    static func metadata(for url: URL) -> UbiquityMetadata? {
        let percentDownloadedKey = URLResourceKey(rawValue: "NSURLUbiquitousItemPercentDownloadedKey")
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemIsUploadedKey,
            percentDownloadedKey
        ]

        guard let values = try? url.resourceValues(forKeys: keys) else {
            return nil
        }

        let allValues = values.allValues

        return UbiquityMetadata(
            isUbiquitous: (allValues[.isUbiquitousItemKey] as? Bool) ?? false,
            downloadingStatus: allValues[.ubiquitousItemDownloadingStatusKey] as? URLUbiquitousItemDownloadingStatus,
            isDownloading: (allValues[.ubiquitousItemIsDownloadingKey] as? Bool) ?? false,
            isUploading: (allValues[.ubiquitousItemIsUploadingKey] as? Bool) ?? false,
            isUploaded: allValues[.ubiquitousItemIsUploadedKey] as? Bool,
            percentDownloaded: normalizedPercentDownloaded(allValues[percentDownloadedKey])
        )
    }

    /// iCloud reports the percentage as either a fraction or a 0–100 value
    /// depending on the key path, so normalise both.
    static func normalizedPercentDownloaded(_ rawValue: Any?) -> Double? {
        let numericValue: Double? = {
            if let number = rawValue as? NSNumber {
                return number.doubleValue
            }
            if let value = rawValue as? Double {
                return value
            }
            if let value = rawValue as? Float {
                return Double(value)
            }
            return nil
        }()

        guard let numericValue else { return nil }
        if numericValue > 1.0 {
            return min(max(numericValue / 100.0, 0.0), 1.0)
        }
        return min(max(numericValue, 0.0), 1.0)
    }
}
