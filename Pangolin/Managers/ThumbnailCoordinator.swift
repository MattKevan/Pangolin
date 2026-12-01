import CoreData
import Foundation

@MainActor
protocol ThumbnailVideoAccessing: AnyObject {
    func thumbnailStatus(for video: Video) async -> VideoFileStatus
    func thumbnailLocalURL(for video: Video) async throws -> URL
    func evictThumbnailSource(for video: Video) async throws
}

extension VideoFileManager: ThumbnailVideoAccessing {
    func thumbnailStatus(for video: Video) async -> VideoFileStatus {
        await isVideoFileAccessible(video)
    }

    func thumbnailLocalURL(for video: Video) async throws -> URL {
        try await getVideoFileURL(for: video, downloadIfNeeded: true)
    }

    func evictThumbnailSource(for video: Video) async throws {
        try await evictLocalCopy(for: video)
    }
}

enum ThumbnailStage: Equatable, Sendable {
    case preparing
    case downloadingVideo
    case generating
    case saving
    case restoringStorage
}

enum ThumbnailCoordinatorError: LocalizedError {
    case missingVideoID
    case invalidGeneratedData
    case missingManagedObjectContext
    case existingVideoNotPersisted
    case thumbnailSaveNotificationMissing

    var errorDescription: String? {
        switch self {
        case .missingVideoID:
            return "The video does not have an identifier, so its thumbnail cannot be generated."
        case .invalidGeneratedData:
            return "The generated thumbnail is not valid JPEG data."
        case .missingManagedObjectContext:
            return "The video is not attached to a library context, so its thumbnail cannot be saved."
        case .existingVideoNotPersisted:
            return "The existing video is not stored persistently, so its thumbnail cannot be saved safely."
        case .thumbnailSaveNotificationMissing:
            return "The thumbnail was saved, but its library update could not be merged."
        }
    }
}

@MainActor
final class ThumbnailCoordinator {
    typealias Sleep = @MainActor @Sendable (TimeInterval) async throws -> Void
    typealias StageHandler = @MainActor (ThumbnailStage) -> Void
    typealias BackgroundContextFactory = @MainActor (NSPersistentStoreCoordinator) -> NSManagedObjectContext

    static let retryDelays: [TimeInterval] = [5, 15, 45]
    static let shared = ThumbnailCoordinator(
        generator: ThumbnailGenerator(),
        videoAccess: VideoFileManager.shared
    )

    private let generator: any ThumbnailGenerating
    private let videoAccess: any ThumbnailVideoAccessing
    private let sleep: Sleep
    private let backgroundContextFactory: BackgroundContextFactory
    private var inFlight: [UUID: Task<Void, Error>] = [:]
    private struct OperationIdentity {
        let generation: UUID
        let libraryID: UUID?
    }

    private var operationIdentities: [UUID: OperationIdentity] = [:]
    private var waiterGroups: [UUID: ThumbnailWaiterGroup] = [:]
    private var serialTail: Task<Void, Never>?

    init(
        generator: any ThumbnailGenerating,
        videoAccess: any ThumbnailVideoAccessing,
        sleep: @escaping Sleep = { delay in
            try await Task.sleep(for: .seconds(delay))
        },
        backgroundContextFactory: @escaping BackgroundContextFactory = { coordinator in
            let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            return context
        }
    ) {
        self.generator = generator
        self.videoAccess = videoAccess
        self.sleep = sleep
        self.backgroundContextFactory = backgroundContextFactory
    }

    func generateThumbnail(
        for video: Video,
        force: Bool = false,
        onStage: @escaping StageHandler = { _ in }
    ) async throws {
        if !ThumbnailWorkPolicy.needsGeneration(
            data: video.thumbnailData,
            version: video.thumbnailGenerationVersion,
            force: force
        ) {
            return
        }
        guard let videoID = video.id else {
            throw ThumbnailCoordinatorError.missingVideoID
        }

        if inFlight[videoID] != nil {
            guard let waiterGroup = waiterGroups[videoID] else {
                throw ThumbnailCoordinatorError.existingVideoNotPersisted
            }
            try await awaitTask(waiterGroup: waiterGroup)
            return
        }

        let generation = UUID()
        let predecessor = serialTail
        let backgroundContextFactory = self.backgroundContextFactory
        let task = Task { @MainActor [generator, videoAccess, sleep] in
            if let predecessor {
                try await Self.waitForPredecessor(predecessor)
            }
            try Task.checkCancellation()
            onStage(.preparing)
            let originalStatus = await videoAccess.thumbnailStatus(for: video)
            onStage(.downloadingVideo)
            let localURL = try await Self.acquireLocalURL(
                for: video,
                videoAccess: videoAccess,
                sleep: sleep
            )
            try Task.checkCancellation()
            onStage(.generating)
            let data = try await generator.generate(from: localURL)
            guard ThumbnailGenerator.isValidJPEG(data) else {
                throw ThumbnailCoordinatorError.invalidGeneratedData
            }
            try Task.checkCancellation()
            onStage(.saving)
            try await Self.saveExisting(
                data,
                for: video,
                backgroundContextFactory: backgroundContextFactory
            )
            try Task.checkCancellation()

            if originalStatus == .cloudOnly,
               video.library?.storagePreference == .optimizeStorage {
                onStage(.restoringStorage)
                try Task.checkCancellation()
                try await videoAccess.evictThumbnailSource(for: video)
            }
        }
        let waiterGroup = ThumbnailWaiterGroup {
            task.cancel()
        }
        inFlight[videoID] = task
        operationIdentities[videoID] = OperationIdentity(
            generation: generation,
            libraryID: video.library?.id
        )
        waiterGroups[videoID] = waiterGroup
        serialTail = Task { @MainActor in
            if let predecessor {
                await predecessor.value
            }
            _ = try? await task.value
        }
        Task { @MainActor [weak self] in
            let result = await task.result
            self?.cleanInFlight(videoID: videoID, generation: generation)
            waiterGroup.complete(with: result)
        }
        try await awaitTask(waiterGroup: waiterGroup)
    }

    func generateNewImportThumbnail(for video: Video, sourceURL: URL) async throws {
        let data = try await generator.generate(from: sourceURL)
        guard ThumbnailGenerator.isValidJPEG(data) else {
            throw ThumbnailCoordinatorError.invalidGeneratedData
        }
        try Task.checkCancellation()
        try Self.saveNewImport(data, for: video)
    }

    func reconcile(videos: [Video]) async {
        for video in videos {
            guard !Task.isCancelled else { return }
            do {
                try await generateThumbnail(for: video)
            } catch is CancellationError {
                return
            } catch {
                continue
            }
        }
    }

    func cancel(videoID: UUID) {
        inFlight[videoID]?.cancel()
    }

    func cancelAndWait(videoID: UUID) async {
        guard let task = inFlight[videoID],
              let identity = operationIdentities[videoID] else { return }
        task.cancel()
        _ = await task.result
        cleanInFlight(videoID: videoID, generation: identity.generation)
    }

    func hasOperation(videoID: UUID) -> Bool {
        inFlight[videoID] != nil
    }

    func activeVideoIDs(for libraryID: UUID) -> Set<UUID> {
        Set(operationIdentities.compactMap { videoID, identity in
            identity.libraryID == libraryID ? videoID : nil
        })
    }

    #if DEBUG
    func debugWaiterCounts(for videoID: UUID) -> (leases: Int, observers: Int) {
        waiterGroups[videoID]?.debugCounts ?? (0, 0)
    }
    #endif

    private func awaitTask(waiterGroup: ThumbnailWaiterGroup) async throws {
        let waiter = ThumbnailWaiter(waiterGroup: waiterGroup)
        waiter.observeCompletion()
        try await waiter.wait()
        try Task.checkCancellation()
    }

    private func cleanInFlight(videoID: UUID, generation: UUID?) {
        guard operationIdentities[videoID]?.generation == generation else { return }
        inFlight.removeValue(forKey: videoID)
        operationIdentities.removeValue(forKey: videoID)
        waiterGroups.removeValue(forKey: videoID)
    }

    private static func waitForPredecessor(_ predecessor: Task<Void, Never>) async throws {
        let signal = ThumbnailCancellationSignal()
        Task {
            await predecessor.value
            signal.complete()
        }
        try await signal.wait()
        try Task.checkCancellation()
    }

    private static func acquireLocalURL(
        for video: Video,
        videoAccess: any ThumbnailVideoAccessing,
        sleep: Sleep
    ) async throws -> URL {
        for delay in retryDelays {
            do {
                return try await videoAccess.thumbnailLocalURL(for: video)
            } catch {
                if error is CancellationError { throw error }
                guard isTransientDownloadError(error) else { throw error }
                try await sleep(delay)
            }
        }
        return try await videoAccess.thumbnailLocalURL(for: video)
    }

    private static func isTransientDownloadError(_ error: Error) -> Bool {
        guard let videoError = error as? VideoFileError else { return false }
        switch videoError {
        case .cloudContainerUnavailable, .downloadFailed:
            return true
        case .invalidVideoPath, .fileNotFound, .fileNotDownloaded, .downloadCancelled, .uploadFailed, .offloadFailed:
            return false
        }
    }

    private static func saveExisting(
        _ data: Data,
        for video: Video,
        backgroundContextFactory: BackgroundContextFactory
    ) async throws {
        guard let sourceContext = video.managedObjectContext else {
            throw ThumbnailCoordinatorError.missingManagedObjectContext
        }
        guard let coordinator = sourceContext.persistentStoreCoordinator,
              !coordinator.persistentStores.isEmpty,
              !video.objectID.isTemporaryID,
              !video.isInserted,
              !video.isDeleted else {
            throw ThumbnailCoordinatorError.existingVideoNotPersisted
        }

        let objectID = video.objectID
        let generatedAt = Date()
        let backgroundContext = backgroundContextFactory(coordinator)
        let notification = try await backgroundContext.perform {
            guard let backgroundVideo = try backgroundContext.existingObject(with: objectID) as? Video else {
                throw ThumbnailCoordinatorError.existingVideoNotPersisted
            }
            let notificationBox = ThumbnailSaveNotificationBox()
            let observer = NotificationCenter.default.addObserver(
                forName: NSManagedObjectContext.didSaveObjectsNotification,
                object: backgroundContext,
                queue: nil
            ) { notification in
                notificationBox.notification = notification
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            backgroundVideo.thumbnailData = data
            backgroundVideo.thumbnailGenerationVersion = ThumbnailGenerator.currentVersion
            backgroundVideo.thumbnailGeneratedAt = generatedAt
            try backgroundContext.save()
            guard let notification = notificationBox.notification else {
                throw ThumbnailCoordinatorError.thumbnailSaveNotificationMissing
            }
            return notification
        }

        sourceContext.mergeChanges(fromContextDidSave: notification)
    }

    private static func saveNewImport(_ data: Data, for video: Video) throws {
        guard let context = video.managedObjectContext else {
            throw ThumbnailCoordinatorError.missingManagedObjectContext
        }

        let previousData = video.thumbnailData
        let previousVersion = video.thumbnailGenerationVersion
        let previousDate = video.thumbnailGeneratedAt
        video.thumbnailData = data
        video.thumbnailGenerationVersion = ThumbnailGenerator.currentVersion
        video.thumbnailGeneratedAt = Date()

        do {
            try context.save()
        } catch {
            video.thumbnailData = previousData
            video.thumbnailGenerationVersion = previousVersion
            video.thumbnailGeneratedAt = previousDate
            throw error
        }
    }
}
