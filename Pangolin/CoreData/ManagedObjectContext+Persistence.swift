//
//  ManagedObjectContext+Persistence.swift
//  Pangolin
//
//  Durable writes for state that has no user-facing failure path.
//

import CoreData
import Foundation
import os

extension NSManagedObjectContext {
    /// Saves pending changes for state that must survive a quit but has no
    /// user-facing failure path: playback position, iCloud file state, and the
    /// cloud path written during an import.
    ///
    /// Unlike `LibraryManager.save()` this neither surfaces an alert nor rolls
    /// back. The changes are additive (a position, a path, a status), so leaving
    /// them pending after a failure lets a later save retry instead of
    /// discarding unrelated in-flight edits such as a rename.
    @discardableResult
    func persistPendingChanges(_ label: String) -> Bool {
        guard hasChanges else { return true }

        do {
            try save()
            Logger.coredata.debug("STATE: Persisted pending changes (\(label))")
            return true
        } catch {
            Logger.coredata.error(
                "STATE: Failed to persist changes (\(label)): \(error.localizedDescription)"
            )
            return false
        }
    }
}
