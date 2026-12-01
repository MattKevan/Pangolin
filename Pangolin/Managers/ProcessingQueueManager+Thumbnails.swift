//
//  ProcessingQueueManager+Thumbnails.swift
//  Pangolin
//
//  Thumbnail queue orchestration: enqueue policy, reconciliation gating and
//  the library scoped scan/drain lifecycle.
//

import os
import Foundation
import CoreData
import Combine

extension ProcessingQueueManager {
    func enqueueThumbnails(for videos: [Video], force: Bool = false) {
        let videoIDs = videos.compactMap { $0.id }
        for video in videos {
            enqueueThumbnailTask(for: video, force: force)
        }
        if !videoIDs.isEmpty {
            startProcessingIfNeeded()
        }
    }

    func requestThumbnailReconciliation(for libraryID: UUID) {
        guard !closingThumbnailLibraryIDs.contains(libraryID) else { return }
        if let readyLibraryID = thumbnailReconciliationGate.request(libraryID: libraryID) {
            startThumbnailReconciliationScan(for: readyLibraryID)
        }
    }

    func activateThumbnailWork(for libraryID: UUID, sourceID: UUID) {
        cloudEventSourceLifecycle.activate(sourceID, libraryID: libraryID)
        bindUnscopedCloudImports(from: sourceID, to: libraryID)
        thumbnailLibraryLifecycle.activate(libraryID)
    }

    func cancelThumbnailWork(for libraryID: UUID?, sourceID: UUID) async {
        cloudEventSourceLifecycle.abandon(sourceID)
        if let libraryID {
            thumbnailLibraryLifecycle.beginClosing(libraryID)
            bindUnscopedCloudImports(from: sourceID, to: libraryID)
            let readyLibraryIDs = [
                thumbnailReconciliationGate.abandon(sourceID: sourceID),
                thumbnailReconciliationGate.abandon(libraryID: libraryID),
            ].compactMap { $0 }
            for readyLibraryID in readyLibraryIDs
                where LibraryManager.shared.currentLibrary?.id == readyLibraryID {
                startThumbnailReconciliationScan(for: readyLibraryID)
            }
        } else if let readyLibraryID = thumbnailReconciliationGate.abandon(sourceID: sourceID),
                  LibraryManager.shared.currentLibrary?.id == readyLibraryID {
            startThumbnailReconciliationScan(for: readyLibraryID)
        }
        activeCloudSyncEvents = activeCloudSyncEvents.filter { $0.value.sourceID != sourceID }
        cloudSyncHideTask?.cancel()
        cloudSyncHideTask = nil
        recomputeCloudSyncQueueStatus()

        if thumbnailReconciliationRescanLibraryID == libraryID {
            thumbnailReconciliationRescanLibraryID = nil
        }

        var drainedVideoIDs: Set<UUID> = []
        while true {
            let scanTask: Task<Void, Never>?
            if thumbnailReconciliationScanLibraryID == libraryID {
                scanTask = thumbnailReconciliationScanTask
                thumbnailReconciliationScanTask?.cancel()
            } else {
                scanTask = nil
            }

            let thumbnailTasks = processingQueue.tasks.filter {
                $0.type == .generateThumbnail
                    && (libraryID == nil ? $0.libraryID == nil : ($0.libraryID == libraryID || $0.libraryID == nil))
            }
            drainedVideoIDs.formUnion(thumbnailTasks.compactMap(\.videoID))
            if let libraryID {
                drainedVideoIDs.formUnion(ThumbnailCoordinator.shared.activeVideoIDs(for: libraryID))
            }
            for task in thumbnailTasks {
                if task.status.isActive, let videoID = task.videoID {
                    ThumbnailCoordinator.shared.cancel(videoID: videoID)
                    processingQueue.cancelTask(task)
                }
                processingQueue.removeTask(task)
            }

            if let scanTask {
                await scanTask.value
            }
            for videoID in drainedVideoIDs {
                await ThumbnailCoordinator.shared.cancelAndWait(videoID: videoID)
            }

            let scanSurvives = thumbnailReconciliationScanLibraryID == libraryID
                && thumbnailReconciliationScanTask != nil
            let taskSurvives = processingQueue.tasks.contains {
                $0.type == .generateThumbnail
                    && (libraryID == nil ? $0.libraryID == nil : ($0.libraryID == libraryID || $0.libraryID == nil))
            }
            let operationSurvives = libraryID.map {
                !ThumbnailCoordinator.shared.activeVideoIDs(for: $0).isEmpty
            } ?? drainedVideoIDs.contains {
                ThumbnailCoordinator.shared.hasOperation(videoID: $0)
            }
            if !scanSurvives, !taskSurvives, !operationSurvives {
                break
            }
            await Task.yield()
        }
    }

    func enqueueThumbnailTask(for video: Video, force: Bool) {
        guard let id = video.id,
              let libraryID = video.library?.id,
              !closingThumbnailLibraryIDs.contains(libraryID),
              ThumbnailWorkPolicy.needsGeneration(
                  data: video.thumbnailData,
                  version: video.thumbnailGenerationVersion,
                  force: force
              ) else { return }

        enqueueValidatedThumbnailTask(
            videoID: id,
            libraryID: libraryID,
            itemName: video.title ?? video.fileName,
            force: force
        )
    }

    func enqueueValidatedThumbnailTask(
        videoID: UUID,
        libraryID: UUID,
        itemName: String?,
        force: Bool
    ) {
        guard !closingThumbnailLibraryIDs.contains(libraryID) else { return }
        let existingTasks = thumbnailTasks(for: videoID, libraryID: libraryID)
        let existing = existingTasks.first(where: { $0.status.isActive }) ?? existingTasks.first
        switch ThumbnailTaskEnqueuePolicy.action(existingStatus: existing?.status, force: force) {
        case .coalesce:
            return
        case .replace:
            if existingTasks.contains(where: { $0.status.isActive }) {
                ThumbnailCoordinator.shared.cancel(videoID: videoID)
            }
            for existingTask in existingTasks {
                removeTask(existingTask)
            }
        case .enqueue:
            break
        }

        let task = ProcessingTask(
            videoID: videoID,
            libraryID: libraryID,
            type: .generateThumbnail,
            itemName: itemName,
            force: force
        )
        processingQueue.addTask(task)
    }

    func thumbnailTasks(for videoID: UUID, libraryID: UUID) -> [ProcessingTask] {
        processingQueue.tasks.filter {
            $0.videoID == videoID
                && $0.type == .generateThumbnail
                && ($0.libraryID == libraryID || $0.libraryID == nil)
        }
    }

    func startThumbnailReconciliationScan(for libraryID: UUID) {
        guard !closingThumbnailLibraryIDs.contains(libraryID),
              LibraryManager.shared.isLibraryOpen,
              LibraryManager.shared.currentLibrary?.id == libraryID,
              let persistentStoreCoordinator = LibraryManager.shared.viewContext?.persistentStoreCoordinator else { return }

        if thumbnailReconciliationScanTask != nil {
            thumbnailReconciliationRescanLibraryID = libraryID
            if thumbnailReconciliationScanLibraryID != libraryID {
                thumbnailReconciliationScanTask?.cancel()
            }
            return
        }

        let token = UUID()
        thumbnailReconciliationScanLibraryID = libraryID
        thumbnailReconciliationScanToken = token
        thumbnailReconciliationScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let ids = (try? await ThumbnailReconciliationScanner().videoIDsNeedingGeneration(
                libraryID: libraryID,
                persistentStoreCoordinator: persistentStoreCoordinator
            )) ?? []
            guard !Task.isCancelled,
                  !self.closingThumbnailLibraryIDs.contains(libraryID),
                  LibraryManager.shared.isLibraryOpen,
                  LibraryManager.shared.currentLibrary?.id == libraryID else {
                self.finishThumbnailReconciliationScan(libraryID: libraryID, token: token)
                return
            }
            self.enqueueValidatedThumbnailIDs(ids, libraryID: libraryID)
            self.finishThumbnailReconciliationScan(libraryID: libraryID, token: token)
        }
    }

    func enqueueValidatedThumbnailIDs(_ videoIDs: [UUID], libraryID: UUID) {
        guard !closingThumbnailLibraryIDs.contains(libraryID),
              !videoIDs.isEmpty,
              let context = LibraryManager.shared.viewContext else { return }
        let request = Video.fetchRequest()
        request.predicate = NSPredicate(
            format: "id IN %@ AND library.id == %@",
            videoIDs,
            libraryID as CVarArg
        )
        let videos = fetchOrLog(request, in: context)
        for video in videos {
            guard let videoID = video.id else { continue }
            enqueueValidatedThumbnailTask(
                videoID: videoID,
                libraryID: libraryID,
                itemName: video.title ?? video.fileName,
                force: false
            )
        }
        startProcessingIfNeeded()
    }

    func finishThumbnailReconciliationScan(libraryID: UUID, token: UUID) {
        guard thumbnailReconciliationScanToken == token else { return }
        thumbnailReconciliationScanTask = nil
        thumbnailReconciliationScanLibraryID = nil
        thumbnailReconciliationScanToken = nil
        let pendingLibraryID = thumbnailReconciliationRescanLibraryID
        thumbnailReconciliationRescanLibraryID = nil
        if let pendingLibraryID {
            startThumbnailReconciliationScan(for: pendingLibraryID)
        }
    }
}
