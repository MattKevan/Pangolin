import Foundation
import CoreData
import Testing
@testable import Pangolin

// Drives LibraryManager.shared; serialize to avoid racing the singleton's
// library lifecycle across parallel tests.
@Suite(.serialized)
struct LibraryManagerTests {
    @Test("Cloud-imported libraries replace an empty bootstrap library")
    @MainActor
    func cloudImportedLibraryReplacesEmptyBootstrapLibrary() async throws {
        let manager = LibraryManager.shared
        let fileManager = FileManager.default
        let tempRoot = fileManager.temporaryDirectory.appendingPathComponent("PangolinCloudRestore-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: tempRoot)
        }

        let libraryURL = tempRoot.appendingPathComponent("RestoredLibrary", isDirectory: true)
        let bootstrapLibrary = try await manager.loadLibrary(at: libraryURL)
        guard let context = manager.viewContext,
              let libraryEntity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Library"],
              let folderEntity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Folder"] else {
            #expect(false)
            return
        }

        let cloudLibrary = Library(entity: libraryEntity, insertInto: context)
        cloudLibrary.id = UUID()
        cloudLibrary.name = "Pangolin Library"
        cloudLibrary.createdDate = Date().addingTimeInterval(-60)
        cloudLibrary.lastOpenedDate = Date().addingTimeInterval(-60)
        cloudLibrary.version = "1.1.0"
        cloudLibrary.copyFilesOnImport = true
        cloudLibrary.organizeByDate = true
        cloudLibrary.autoMatchSubtitles = true
        cloudLibrary.defaultPlaybackSpeed = 1.0
        cloudLibrary.rememberPlaybackPosition = true
        cloudLibrary.videoStorageType = LibraryStoragePreference.optimizeStorage.rawValue

        let restoredProject = Folder(entity: folderEntity, insertInto: context)
        restoredProject.id = UUID()
        restoredProject.name = "Restored Project"
        restoredProject.isTopLevel = true
        restoredProject.isSmartFolder = false
        restoredProject.dateCreated = Date()
        restoredProject.dateModified = Date()
        restoredProject.library = cloudLibrary
        try context.save()

        await manager.reconcileCloudImportedLibrariesIfNeeded()

        #expect(manager.currentLibrary?.objectID == cloudLibrary.objectID)
        #expect(manager.currentLibrary?.objectID != bootstrapLibrary.objectID)

        let libraries = try context.fetch(Library.fetchRequest())
        #expect(libraries.count == 1)
        #expect(restoredProject.library?.objectID == cloudLibrary.objectID)

        await manager.closeCurrentLibrary()
    }

    @Test("Open library consolidates duplicate library records")
    @MainActor
    func openLibraryConsolidatesDuplicateLibraryRecords() async throws {
        let manager = LibraryManager.shared
        let fileManager = FileManager.default
        let tempRoot = fileManager.temporaryDirectory.appendingPathComponent("PangolinLibraryMerge-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: tempRoot)
        }

        let libraryURL = tempRoot.appendingPathComponent("CanonicalLibrary", isDirectory: true)
        let library = try await manager.loadLibrary(at: libraryURL)

        guard let context = manager.viewContext else {
            #expect(false)
            return
        }

        guard let libraryEntity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Library"],
              let folderEntity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Folder"] else {
            #expect(false)
            return
        }

        let duplicate = Library(entity: libraryEntity, insertInto: context)
        duplicate.id = UUID()
        duplicate.name = "Pangolin Library"
        duplicate.createdDate = Date().addingTimeInterval(10)
        duplicate.lastOpenedDate = Date().addingTimeInterval(10)
        duplicate.version = "1.1.0"
        duplicate.copyFilesOnImport = true
        duplicate.organizeByDate = true
        duplicate.autoMatchSubtitles = true
        duplicate.defaultPlaybackSpeed = 1.0
        duplicate.rememberPlaybackPosition = true
        duplicate.videoStorageType = LibraryStoragePreference.optimizeStorage.rawValue

        let macFolder = Folder(entity: folderEntity, insertInto: context)
        macFolder.id = UUID()
        macFolder.name = "Mac Folder"
        macFolder.isTopLevel = true
        macFolder.isSmartFolder = false
        macFolder.dateCreated = Date()
        macFolder.dateModified = Date()
        macFolder.library = library

        let phoneFolder = Folder(entity: folderEntity, insertInto: context)
        phoneFolder.id = UUID()
        phoneFolder.name = "Phone Folder"
        phoneFolder.isTopLevel = true
        phoneFolder.isSmartFolder = false
        phoneFolder.dateCreated = Date()
        phoneFolder.dateModified = Date()
        phoneFolder.library = duplicate

        try context.save()
        await manager.closeCurrentLibrary()

        let reopenedLibrary = try await manager.loadLibrary(at: libraryURL)
        guard let reopenedContext = manager.viewContext else {
            #expect(false)
            return
        }

        let libraryRequest = Library.fetchRequest()
        let libraries = try reopenedContext.fetch(libraryRequest)
        #expect(libraries.count == 1)
        #expect(libraries.first?.objectID == reopenedLibrary.objectID)

        let folderRequest = Folder.fetchRequest()
        folderRequest.predicate = NSPredicate(format: "library == %@", reopenedLibrary)
        let folders = try reopenedContext.fetch(folderRequest)
        let names = Set(folders.compactMap(\.name))
        #expect(names == Set(["Mac Folder", "Phone Folder"]))

        await manager.closeCurrentLibrary()
    }

    @Test("Playback state reaches the store when the player flushes it")
    @MainActor
    func playbackStateIsPersistedOnFlush() async throws {
        let manager = LibraryManager.shared
        let fileManager = FileManager.default
        let tempRoot = fileManager.temporaryDirectory.appendingPathComponent("PangolinPlayback-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: tempRoot)
        }

        let libraryURL = tempRoot.appendingPathComponent("PlaybackLibrary", isDirectory: true)
        let library = try await manager.loadLibrary(at: libraryURL)

        guard let context = manager.viewContext,
              let videoEntity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Video"] else {
            #expect(false)
            return
        }

        let video = Video(entity: videoEntity, insertInto: context)
        video.id = UUID()
        video.title = "Persisted"
        video.fileName = "persisted.mp4"
        video.duration = 100
        video.library = library
        try context.save()

        let player = VideoPlayerViewModel()
        player.currentVideo = video
        player.currentTime = 42
        player.persistPlaybackStateNow()

        // Refresh from the store so a position that only lived in memory reverts.
        context.refresh(video, mergeChanges: false)
        #expect(video.playbackPosition == 42)

        // Drop registered objects before the stack is released; Core Data's KVO
        // subclass cache otherwise outlives the model when the next test loads one.
        context.reset()
        await manager.closeCurrentLibrary()
    }

    @Test("Search resolves matches from both the title and the transcript columns")
    @MainActor
    func searchFindsMatchesThroughTheBackgroundPipeline() async throws {
        let manager = LibraryManager.shared
        let fileManager = FileManager.default
        let tempRoot = fileManager.temporaryDirectory.appendingPathComponent("PangolinSearch-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: tempRoot)
        }

        let libraryURL = tempRoot.appendingPathComponent("SearchLibrary", isDirectory: true)
        let library = try await manager.loadLibrary(at: libraryURL)

        guard let context = manager.viewContext,
              let videoEntity = context.persistentStoreCoordinator?.managedObjectModel.entitiesByName["Video"] else {
            #expect(false)
            return
        }

        let video = Video(entity: videoEntity, insertInto: context)
        video.id = UUID()
        video.title = "Honey bee foraging"
        video.fileName = "bees.mp4"
        video.duration = 60
        video.transcriptText = "The colony swarms in spring."
        video.library = library
        try context.save()

        let search = SearchManager()

        await search.performSearch(query: "honey", requestID: nil)
        #expect(search.presentedResults.count == 1)
        #expect(search.presentedResults.first?.video.objectID == video.objectID)
        #expect(search.presentedResults.first?.bestSource == .title)

        // The transcript column is matched by the case- and diacritic-insensitive
        // predicate, then scored by the evidence builder.
        await search.performSearch(query: "swarms", requestID: nil)
        #expect(search.presentedResults.count == 1)
        #expect(search.presentedResults.first?.bestSource == .transcript)

        await search.performSearch(query: "nothing matches this", requestID: nil)
        #expect(search.presentedResults.isEmpty)
        #expect(search.hasSearched)

        // Drop the published rows before the stack is released: they hold managed
        // objects, and the library-change observer only clears them asynchronously.
        await search.performSearch(query: "", requestID: nil)
        context.reset()

        await manager.closeCurrentLibrary()
    }
}
