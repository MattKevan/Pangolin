import os
import Foundation
import CoreData
import Combine
// MARK: - Enqueue helpers

extension ProcessingQueueManager {
    // MARK: - Enqueue Helpers

    func enqueueImport(urls: [URL], library: Library, context: NSManagedObjectContext) async {
        if library.id == nil {
            library.id = UUID()
        }
        let plan = await importer.prepareImportPlan(
            from: urls,
            library: library,
            context: context,
            existingRecords: existingImportRecords(in: library, context: context)
        )
        let libraryID = library.id
        if let libraryID {
            var mergedFolderMap = importFolderMaps[libraryID] ?? [:]
            mergedFolderMap.merge(plan.createdFolders) { _, new in new }
            importFolderMaps[libraryID] = mergedFolderMap
        }

        if context.hasChanges {
            do {
                try context.save()
            } catch {
                Logger.queue.warning("QUEUE: Failed to save pending folder changes before enqueueing import tasks: \(error)")
            }
        }

        for fileURL in plan.videoFiles {
            let task = ProcessingTask(
                sourceURL: fileURL,
                libraryID: libraryID,
                type: .importVideo,
                itemName: fileURL.lastPathComponent
            )

            switch processingQueue.addTask(task) {
            case .added:
                break
            case .duplicate(let existing):
                // A finished attempt for the same file must not block a fresh
                // import; an in-flight one already covers this drop.
                guard !existing.status.isActive else {
                    Logger.queue.debug("QUEUE: Import already queued for \(fileURL.lastPathComponent)")
                    continue
                }
                removeTask(existing)
                processingQueue.addTask(task)
            }
        }

        if plan.videoFiles.isEmpty {
            Logger.queue.warning("QUEUE: No importable video files discovered in dropped items.")
        }
        startProcessingIfNeeded()
    }

    func enqueueRemoteImport(url: URL, library: Library, context: NSManagedObjectContext) async throws {
        guard let provider = RemoteVideoProvider.detect(from: url) else {
            throw TaskFailure(message: RemoteVideoDownloadError.unsupportedProvider.localizedDescription)
        }
        Logger.queue.info("QUEUE: enqueueRemoteImport requested for \(url.absoluteString)")

        if library.id == nil {
            library.id = UUID()
        }

        if let existing = queue.first(where: { $0.type == .downloadRemoteVideo && $0.remoteURLString == url.absoluteString }) {
            switch existing.status {
            case .failed, .cancelled, .completed:
                Logger.queue.info("QUEUE: Removing previous \(existing.status.rawValue) remote download task for same URL")
                removeTask(existing)
            case .pending, .waitingForDependencies, .processing, .paused:
                throw TaskFailure(message: "This URL is already in the download queue.")
            }
        }

        let task = ProcessingTask(
            remoteURL: url,
            provider: provider,
            libraryID: library.id,
            destinationFolderID: nil,
            itemName: url.host ?? "Remote URL",
            followUpTypes: [.transcribe]
        )
        processingQueue.addTask(task)
        Logger.queue.info("QUEUE: Added remote download task \(task.id.uuidString) for \(url.absoluteString)")

        if context.hasChanges {
            do {
                try context.save()
            } catch {
                // The download is already queued; report the unrelated pending save instead of hiding it.
                Logger.queue.error("QUEUE: Saving pending changes after enqueueing a download failed: \(error.localizedDescription)")
                LibraryManager.shared.error = .saveFailed(error)
            }
        }

        startProcessingIfNeeded()
    }

    func enqueueTranscription(for videos: [Video], preferredLocale: Locale? = nil, force: Bool = false) {
        enqueueVideoTasks(for: videos, types: [.transcribe], force: force, preferredLocale: preferredLocale)
    }

    func enqueueTranslation(for videos: [Video], targetLocale: Locale? = nil, force: Bool = false) {
        enqueueVideoTasks(for: videos, types: [.translate], force: force, targetLocale: targetLocale)
    }

    func enqueueSummarization(
        for videos: [Video],
        force: Bool = false,
        customPrompt: String? = nil
    ) {
        let trimmedPrompt = customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedPrompt = trimmedPrompt.isEmpty ? nil : trimmedPrompt
        enqueueVideoTasks(
            for: videos,
            types: [.summarize],
            force: force,
            summaryCustomPrompt: normalizedPrompt
        )
    }

    func enqueueFlashcards(
        for videos: [Video],
        force: Bool = false,
        count: Int = 12,
        sourceMode: FlashcardsSourceMode = .autoSystemLanguage,
        customPrompt: String? = nil
    ) {
        if sourceMode == .autoSystemLanguage {
            let videosNeedingTranslation = videos.filter { shouldAutoTranslateToSystemLanguage(for: $0) && !hasSystemLanguageTranslation(for: $0) }
            if !videosNeedingTranslation.isEmpty {
                enqueueTranslation(for: videosNeedingTranslation, targetLocale: .autoupdatingCurrent, force: false)
            }
        }

        let trimmedPrompt = customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedPrompt = trimmedPrompt.isEmpty ? nil : trimmedPrompt
        let normalizedCount = max(1, count)
        enqueueVideoTasks(
            for: videos,
            types: [.generateFlashcards],
            force: force,
            flashcardsCustomPrompt: normalizedPrompt,
            flashcardsCount: normalizedCount,
            flashcardsSourceMode: sourceMode
        )
    }
    func enqueueEnsureLocalAvailability(for videos: [Video], force: Bool = false) {
        enqueueVideoTasks(for: videos, types: [.ensureLocalAvailability], force: force)
    }

    func enqueueVideoTasks(
        for videos: [Video],
        types: [ProcessingTaskType],
        force: Bool,
        preferredLocale: Locale? = nil,
        targetLocale: Locale? = nil,
        summaryCustomPrompt: String? = nil,
        flashcardsCustomPrompt: String? = nil,
        flashcardsCount: Int? = nil,
        flashcardsSourceMode: FlashcardsSourceMode? = nil
    ) {
        let videoIDs = videos.compactMap { $0.id }
        for video in videos {
            guard let id = video.id else { continue }
            for type in types {
                if type == .generateThumbnail {
                    enqueueThumbnailTask(for: video, force: force)
                    continue
                }
                ensureDependencies(for: video, type: type)
                if let existing = processingQueue.taskForVideo(id, type: type) {
                    if force {
                        removeTask(existing)
                    } else if shouldKeepExistingTask(existing, videoID: id, type: type) {
                        continue
                    } else {
                        // Remove stale/non-blocking historical task and enqueue a fresh one.
                        removeTask(existing)
                    }
                }
                let task = ProcessingTask(
                    videoID: id,
                    type: type,
                    itemName: video.title ?? video.fileName,
                    force: force,
                    preferredLocaleIdentifier: preferredLocale?.identifier,
                    targetLocaleIdentifier: targetLocale?.identifier,
                    summaryCustomPrompt: type == .summarize ? summaryCustomPrompt : nil,
                    flashcardsCustomPrompt: type == .generateFlashcards ? flashcardsCustomPrompt : nil,
                    flashcardsCount: type == .generateFlashcards ? flashcardsCount : nil,
                    flashcardsSourceModeRawValue: type == .generateFlashcards ? flashcardsSourceMode?.rawValue : nil
                )
                processingQueue.addTask(task)
            }
        }
        if !videoIDs.isEmpty {
            startProcessingIfNeeded()
        }
    }
}
