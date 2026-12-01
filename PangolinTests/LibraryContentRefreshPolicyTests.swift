import Foundation
import Testing
@testable import Pangolin

/// Guards the rule that playback writes do not rebuild folder content.
@Suite("Library content refresh policy")
struct LibraryContentRefreshPolicyTests {
    @Test("Inserts and deletes always refresh")
    func structuralChangesRefresh() {
        #expect(LibraryContentRefreshPolicy.requiresRefresh(
            insertedCount: 1, deletedCount: 0, updatedChangeSets: []
        ))
        #expect(LibraryContentRefreshPolicy.requiresRefresh(
            insertedCount: 0, deletedCount: 1, updatedChangeSets: []
        ))
    }

    @Test("A save with no updates does not refresh")
    func emptySaveDoesNotRefresh() {
        #expect(!LibraryContentRefreshPolicy.requiresRefresh(
            insertedCount: 0, deletedCount: 0, updatedChangeSets: []
        ))
    }

    @Test("Playback-only updates do not refresh")
    func playbackUpdatesDoNotRefresh() {
        #expect(!LibraryContentRefreshPolicy.requiresRefresh(
            insertedCount: 0,
            deletedCount: 0,
            updatedChangeSets: [["playbackPosition"], ["playCount", "lastPlayed"]]
        ))
    }

    @Test("Any other field refreshes")
    func contentUpdatesRefresh() {
        #expect(LibraryContentRefreshPolicy.requiresRefresh(
            insertedCount: 0,
            deletedCount: 0,
            updatedChangeSets: [["playbackPosition"], ["title"]]
        ))
        #expect(LibraryContentRefreshPolicy.requiresRefresh(
            insertedCount: 0,
            deletedCount: 0,
            updatedChangeSets: [["name"]]
        ))
    }
}
