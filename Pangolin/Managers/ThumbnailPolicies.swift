//
//  ThumbnailPolicies.swift
//  Pangolin
//
//  Pure decisions and small state machines used by thumbnail generation.
//

import CoreData
import Foundation

enum ThumbnailWorkPolicy {
    static func needsGeneration(data: Data?, version: Int16, force: Bool) -> Bool {
        if force { return true }
        guard version == ThumbnailGenerator.currentVersion,
              let data else { return true }
        return !ThumbnailValidityCache.shared.isValidJPEG(data)
    }
}

enum ThumbnailTaskEnqueueAction: Equatable {
    case enqueue
    case coalesce
    case replace
}

enum ThumbnailTaskEnqueuePolicy {
    static func action(
        existingStatus: ProcessingTaskStatus?,
        force: Bool
    ) -> ThumbnailTaskEnqueueAction {
        guard let existingStatus else { return .enqueue }
        if force { return .replace }
        return existingStatus.isActive ? .coalesce : .replace
    }
}

enum ThumbnailTaskScope {
    static func canRun(taskLibraryID: UUID?, currentLibraryID: UUID?) -> Bool {
        guard let taskLibraryID else { return true }
        return taskLibraryID == currentLibraryID
    }
}

struct ThumbnailReconciliationGate {
    private struct ImportScope: Equatable {
        let sourceID: UUID
        var libraryID: UUID?
    }

    private var activeImportScopes: [UUID: ImportScope] = [:]
    private var pendingLibraryIDs: [UUID] = []

    mutating func eventStarted(id: UUID, sourceID: UUID, isImport: Bool, libraryID: UUID?) {
        if isImport {
            activeImportScopes[id] = ImportScope(sourceID: sourceID, libraryID: libraryID)
        }
    }

    mutating func bindUnscopedImports(from sourceID: UUID, to libraryID: UUID) {
        for (eventID, scope) in activeImportScopes
            where scope.sourceID == sourceID && scope.libraryID == nil {
            activeImportScopes[eventID]?.libraryID = libraryID
        }
    }

    mutating func eventCompleted(
        id: UUID,
        sourceID: UUID,
        isImport: Bool,
        succeeded: Bool,
        libraryID: UUID?
    ) -> UUID? {
        guard isImport,
              activeImportScopes[id]?.sourceID == sourceID,
              let scope = activeImportScopes.removeValue(forKey: id) else { return nil }
        if succeeded,
           let capturedLibraryID = scope.libraryID,
           capturedLibraryID == libraryID {
            appendPending(capturedLibraryID)
        }
        return flushNextReady()
    }

    mutating func request(libraryID: UUID) -> UUID? {
        appendPending(libraryID)
        return flushNextReady()
    }

    mutating func abandon(sourceID: UUID) -> UUID? {
        activeImportScopes = activeImportScopes.filter { $0.value.sourceID != sourceID }
        return flushNextReady()
    }

    mutating func abandon(libraryID: UUID) -> UUID? {
        activeImportScopes = activeImportScopes.filter { $0.value.libraryID != libraryID }
        pendingLibraryIDs.removeAll { $0 == libraryID }
        return flushNextReady()
    }

    private mutating func appendPending(_ libraryID: UUID) {
        if !pendingLibraryIDs.contains(libraryID) {
            pendingLibraryIDs.append(libraryID)
        }
    }

    private mutating func flushNextReady() -> UUID? {
        guard let index = pendingLibraryIDs.firstIndex(where: { libraryID in
            !activeImportScopes.values.contains(where: { $0.libraryID == libraryID })
        }) else { return nil }
        return pendingLibraryIDs.remove(at: index)
    }
}

enum CloudEventSourceScope: Equatable {
    case closed
    case unbound
    case library(UUID)
}

struct CloudEventSourceLifecycle {
    private var scopes: [UUID: CloudEventSourceScope] = [:]

    mutating func abandon(_ sourceID: UUID) {
        scopes[sourceID] = .closed
    }

    mutating func activate(_ sourceID: UUID, libraryID: UUID) {
        scopes[sourceID] = .library(libraryID)
    }

    func scope(for sourceID: UUID) -> CloudEventSourceScope {
        scopes[sourceID] ?? .unbound
    }
}

struct ThumbnailLibraryLifecycle {
    private(set) var closingLibraryIDs: Set<UUID> = []

    mutating func beginClosing(_ libraryID: UUID) {
        closingLibraryIDs.insert(libraryID)
    }

    mutating func activate(_ libraryID: UUID) {
        closingLibraryIDs.remove(libraryID)
    }

    func allowsWork(for libraryID: UUID) -> Bool {
        !closingLibraryIDs.contains(libraryID)
    }
}

struct ThumbnailReconciliationScanner {
    func videoIDsNeedingGeneration(
        libraryID: UUID,
        persistentStoreCoordinator: NSPersistentStoreCoordinator
    ) async throws -> [UUID] {
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = persistentStoreCoordinator
        return try await context.perform {
            try Task.checkCancellation()
            let request = Video.fetchRequest()
            request.predicate = NSPredicate(format: "library.id == %@", libraryID as CVarArg)
            var videoIDs: [UUID] = []
            for video in try context.fetch(request) {
                try Task.checkCancellation()
                if ThumbnailWorkPolicy.needsGeneration(
                    data: video.thumbnailData,
                    version: video.thumbnailGenerationVersion,
                    force: false
                ), let videoID = video.id {
                    videoIDs.append(videoID)
                }
            }
            return videoIDs
        }
    }
}

struct ThumbnailTaskPresentation: Equatable {
    let progress: Double
    let message: String

    static func update(for stage: ThumbnailStage) -> ThumbnailTaskPresentation {
        switch stage {
        case .preparing:
            return ThumbnailTaskPresentation(progress: 0.05, message: "Preparing thumbnail…")
        case .downloadingVideo:
            return ThumbnailTaskPresentation(progress: 0.20, message: "Downloading video for thumbnail…")
        case .generating:
            return ThumbnailTaskPresentation(progress: 0.45, message: "Generating thumbnail…")
        case .saving:
            return ThumbnailTaskPresentation(progress: 0.75, message: "Saving thumbnail…")
        case .restoringStorage:
            return ThumbnailTaskPresentation(progress: 0.90, message: "Restoring cloud-only video…")
        }
    }
}