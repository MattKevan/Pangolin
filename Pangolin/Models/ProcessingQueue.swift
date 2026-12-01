import Foundation

@MainActor
@Observable
class ProcessingQueue {
    /// Outcome of `addTask`. The queue only ever holds one task per
    /// `ProcessingTask.uniqueKey`, so a second add is a no-op unless the caller
    /// explicitly clears the existing one first.
    enum EnqueueResult {
        case added
        case duplicate(ProcessingTask)
    }

    private(set) var tasks: [ProcessingTask] = []
    private(set) var isProcessing = false
    private(set) var isPaused = false
    
    @ObservationIgnored private let maxConcurrentTasks = 1 // Single worker for stability
    @ObservationIgnored private var processingTaskIDs: Set<UUID> = []
    @ObservationIgnored var hasRequiredDataProvider: ((UUID, ProcessingTaskType) -> Bool)?
    
    // MARK: - Queue Statistics
    
    var totalTasks: Int {
        tasks.count
    }
    
    var completedTasks: Int {
        tasks.filter { $0.status == .completed }.count
    }
    
    var failedTasks: Int {
        tasks.filter { $0.status == .failed }.count
    }
    
    var activeTasks: Int {
        tasks.filter { $0.status.isActive }.count
    }
    
    var overallProgress: Double {
        guard !tasks.isEmpty else { return 0.0 }
        let totalProgress = tasks.reduce(0.0) { $0 + $1.progress }
        return totalProgress / Double(tasks.count)
    }
    
    var currentlyProcessing: [ProcessingTask] {
        tasks.filter { $0.status == .processing }
    }
    
    var hasActiveTasks: Bool {
        activeTasks > 0
    }
    
    // MARK: - Task Management
    
    @discardableResult
    func addTask(_ task: ProcessingTask) -> EnqueueResult {
        // Check if task already exists for this video and type
        if let existing = tasks.first(where: { $0.uniqueKey == task.uniqueKey }) {
            return .duplicate(existing)
        }

        tasks.append(task)
        updateTaskDependencies()
        return .added
    }
    
    func removeTask(_ task: ProcessingTask) {
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            let removedTask = tasks[index]
            
            // Cancel if currently processing
            if removedTask.status == .processing {
                removedTask.markAsCancelled()
                processingTaskIDs.remove(removedTask.id)
            }
            
            tasks.remove(at: index)
            updateTaskDependencies()
        }
    }
    
    func cancelTask(_ task: ProcessingTask) {
        task.markAsCancelled()
        processingTaskIDs.remove(task.id)
        updateTaskDependencies()
    }
    
    func retryTask(_ task: ProcessingTask) {
        guard task.status == .failed || task.status == .cancelled else { return }
        task.reset()
        updateTaskDependencies()
    }
    
    func clearCompleted() {
        tasks.removeAll { $0.status == .completed }
    }
    
    func clearFailed() {
        tasks.removeAll { $0.status == .failed }
    }
    
    func clearAll() {
        // Cancel any processing tasks
        for task in currentlyProcessing {
            task.markAsCancelled()
        }
        processingTaskIDs.removeAll()
        tasks.removeAll()
        isProcessing = false
    }
    
    // MARK: - Queue Control
    
    func pauseProcessing() {
        isPaused = true
    }
    
    func resumeProcessing() {
        isPaused = false
        updateTaskDependencies()
    }
    
    func togglePause() {
        if isPaused {
            resumeProcessing()
        } else {
            pauseProcessing()
        }
    }
    
    // MARK: - Dependency Management
    
    private func updateTaskDependencies() {
        guard !isPaused else { return }
        
        for task in tasks {
            guard task.status == .pending || task.status == .waitingForDependencies else { continue }
            
            if areDependenciesSatisfied(for: task) {
                task.status = .pending
            } else {
                task.status = .waitingForDependencies
                task.statusMessage = "Waiting for dependencies..."
            }
        }
        
        updateProcessingState()
    }
    
    private func areDependenciesSatisfied(for task: ProcessingTask) -> Bool {
        guard let videoID = task.videoID else {
            return true
        }
        let dependencies = task.type.dependencies
        
        for dependencyType in dependencies {
            let dependencyTask = tasks.first { otherTask in
                otherTask.videoID == videoID && 
                otherTask.type == dependencyType
            }
            
            // If dependency task exists and is not completed, dependencies are not satisfied
            if let depTask = dependencyTask, depTask.status != .completed {
                return false
            }
            
            // If dependency task doesn't exist, check if the video already has the required data
            if dependencyTask == nil && !hasRequiredData(for: videoID, type: dependencyType) {
                return false
            }
        }
        
        return true
    }
    
    private func hasRequiredData(for videoID: UUID, type: ProcessingTaskType) -> Bool {
        return hasRequiredDataProvider?(videoID, type) ?? false
    }
    
    private func updateProcessingState() {
        isProcessing = hasActiveTasks && !isPaused
    }
    
    // MARK: - Task Retrieval
    
    func getReadyTasks() -> [ProcessingTask] {
        let availableSlots = max(0, maxConcurrentTasks - processingTaskIDs.count)
        guard availableSlots > 0, !isPaused else { return [] }
        
        return Array(tasks
            .filter { $0.status == .pending && areDependenciesSatisfied(for: $0) }
            .sorted { $0.createdAt < $1.createdAt }
            .prefix(availableSlots))
    }
    
    func markTaskAsProcessing(_ task: ProcessingTask) {
        processingTaskIDs.insert(task.id)
        task.markAsStarted()
        updateProcessingState()
    }
    
    func markTaskAsFinished(_ task: ProcessingTask) {
        processingTaskIDs.remove(task.id)
        updateTaskDependencies()
    }
}

// MARK: - Queue Extensions

extension ProcessingQueue {
    func tasksForVideo(_ videoID: UUID) -> [ProcessingTask] {
        tasks.filter { $0.videoID == videoID }
    }
    
    func taskForVideo(_ videoID: UUID, type: ProcessingTaskType) -> ProcessingTask? {
        tasks.first { $0.videoID == videoID && $0.type == type }
    }
    
    func hasTask(for videoID: UUID, type: ProcessingTaskType) -> Bool {
        taskForVideo(videoID, type: type) != nil
    }
}
