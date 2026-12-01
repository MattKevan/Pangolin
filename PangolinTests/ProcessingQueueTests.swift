import Foundation
import Testing
@testable import Pangolin

/// Guards the enqueue contract: the queue holds at most one task per
/// `ProcessingTask.uniqueKey`, and callers are told when an add was refused so a
/// dropped import can no longer disappear silently.
@Suite("Processing queue enqueue results")
@MainActor
struct ProcessingQueueTests {
    @Test("A duplicate task reports the existing task instead of growing the queue")
    func duplicateAddReportsExistingTask() {
        let queue = ProcessingQueue()
        let videoID = UUID()
        let first = ProcessingTask(videoID: videoID, type: .transcribe)
        let second = ProcessingTask(videoID: videoID, type: .transcribe)

        guard case .added = queue.addTask(first) else {
            Issue.record("The first task should have been added.")
            return
        }

        guard case .duplicate(let existing) = queue.addTask(second) else {
            Issue.record("The second task should report the existing task.")
            return
        }

        #expect(existing === first)
        #expect(queue.tasks.count == 1)
    }

    @Test("Tasks of different types for the same video are both added")
    func differentTypesDoNotCollide() {
        let queue = ProcessingQueue()
        let videoID = UUID()

        guard case .added = queue.addTask(ProcessingTask(videoID: videoID, type: .transcribe)),
              case .added = queue.addTask(ProcessingTask(videoID: videoID, type: .summarize)) else {
            Issue.record("Tasks of different types should both be added.")
            return
        }

        #expect(queue.tasks.count == 2)
    }

    @Test("Removing a finished task frees its key for a fresh attempt")
    func replacingTerminalTaskSucceeds() {
        let queue = ProcessingQueue()
        let videoID = UUID()
        let first = ProcessingTask(videoID: videoID, type: .transcribe)

        queue.addTask(first)
        queue.cancelTask(first)
        queue.removeTask(first)

        guard case .added = queue.addTask(ProcessingTask(videoID: videoID, type: .transcribe)) else {
            Issue.record("A fresh task should be accepted once the old one is removed.")
            return
        }

        #expect(queue.tasks.count == 1)
    }

    @Test("Removing a task that is processing cancels it")
    func removingProcessingTaskCancelsIt() {
        let queue = ProcessingQueue()
        let task = ProcessingTask(videoID: UUID(), type: .transcribe)

        queue.addTask(task)
        queue.markTaskAsProcessing(task)
        queue.removeTask(task)

        #expect(task.status == .cancelled)
        #expect(queue.tasks.isEmpty)
    }
}
