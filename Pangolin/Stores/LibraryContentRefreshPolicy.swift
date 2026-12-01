//
//  LibraryContentRefreshPolicy.swift
//  Pangolin
//
//  Decides whether a context save changes what the library lists show.
//

import Foundation

/// Folder content is rebuilt from scratch on every relevant save, so the
/// question is which saves are relevant.
///
/// Playback writes land in the same context as imports and renames, and they
/// fire on every pause and seek. None of them can add, remove or reorder a
/// folder's contents, so they do not justify a rebuild.
enum LibraryContentRefreshPolicy {
    /// Fields written while a video plays. `lastPlayed` is here so the
    /// "recently played" collection does not reorder underneath the cursor
    /// mid-playback.
    static let playbackOnlyKeys: Set<String> = [
        "playbackPosition",
        "playCount",
        "lastPlayed"
    ]

    /// - Parameters:
    ///   - insertedCount: objects inserted by the save.
    ///   - deletedCount: objects deleted by the save.
    ///   - updatedChangeSets: the changed keys of each updated object.
    static func requiresRefresh(
        insertedCount: Int,
        deletedCount: Int,
        updatedChangeSets: [Set<String>]
    ) -> Bool {
        if insertedCount > 0 || deletedCount > 0 { return true }
        if updatedChangeSets.isEmpty { return false }

        return updatedChangeSets.contains { changes in
            !changes.isSubset(of: playbackOnlyKeys)
        }
    }
}
