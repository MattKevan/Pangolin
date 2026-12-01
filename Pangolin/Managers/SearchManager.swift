import os
//
//  SearchManager.swift
//  Pangolin
//
//  Created by Matt Kevan on 12/09/2025.
//

import Foundation
import CoreData
import SwiftUI
import Combine
import Observation

@MainActor
@Observable
class SearchManager {
    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            scheduleSearch(query: searchText)
        }
    }
    var isSearchActive = false
    var presentedResults: [SearchResultRowModel] = []
    var answerPanel: SearchAnswerPanelModel?
    var searchScope: SearchScope = .all {
        didSet {
            guard searchScope != oldValue else { return }
            scheduleSearch(query: searchText)
        }
    }
    var isSearching = false
    var hasSearched = false // Track if search has been performed

    // Improved search configuration
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var evidenceBuildTask: Task<SearchPresentationData, Never>?
    @ObservationIgnored private var libraryObservationTask: Task<Void, Never>?
    @ObservationIgnored private var searchRequestID: UInt64 = 0
    private let debounceDelay: TimeInterval = 0.5  // Increased for better performance
    private let minimumQueryLength = 2  // Don't search until 2+ characters

    private enum SearchError: Error {
        case libraryUnavailable
    }

    init() {
        observeLibraryChanges()
    }

    /// Results hold managed objects from the open library. When that library is
    /// closed or replaced, the rows would keep objects alive against a stack that
    /// is being torn down, so drop them.
    private func observeLibraryChanges() {
        let libraryManager = LibraryManager.shared
        libraryObservationTask = Task { [weak self] in
            let libraryIDs = Observations { libraryManager.currentLibrary?.objectID }
            var isInitialValue = true
            for await _ in libraryIDs {
                if isInitialValue {
                    isInitialValue = false
                    continue
                }
                guard let self else { return }
                self.resetSearchState()
            }
        }
    }

    enum SearchScope: String, CaseIterable, Identifiable {
        case all = "All"
        case titles = "Titles"
        case transcripts = "Transcripts"
        case translations = "Translations"
        case summaries = "Summaries"
        
        var id: String { rawValue }
        
        var systemImage: String {
            switch self {
            case .all: return "magnifyingglass"
            case .titles: return "textformat"
            case .transcripts: return "doc.text"
            case .translations: return "globe"
            case .summaries: return "doc.text.below.ecg"
            }
        }
    }
    
    private func resetSearchState(isSearching: Bool = false, hasSearched: Bool = false) {
        if !presentedResults.isEmpty {
            presentedResults = []
        }
        if answerPanel != nil {
            answerPanel = nil
        }

        if self.isSearching != isSearching {
            self.isSearching = isSearching
        }

        if self.hasSearched != hasSearched {
            self.hasSearched = hasSearched
        }
    }
    
    private func scheduleSearch(query: String) {
        // Cancel any existing search task
        searchTask?.cancel()
        searchRequestID &+= 1
        let requestID = searchRequestID

        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)

        // Handle empty queries immediately
        if trimmedQuery.isEmpty {
            Task { @MainActor in
                resetSearchState()
            }
            return
        }

        // Don't search until minimum length reached
        if trimmedQuery.count < minimumQueryLength {
            Task { @MainActor in
                resetSearchState()
            }
            return
        }

        // Clear stale results immediately when the query changes, then fetch new ones after debounce.
        if !presentedResults.isEmpty {
            presentedResults = []
        }
        if answerPanel != nil {
            answerPanel = nil
        }
        if hasSearched {
            hasSearched = false
        }
        if isSearching {
            isSearching = false
        }

        // Create new search task with proper cancellation
        searchTask = Task { @MainActor [weak self] in
            do {
                guard let self else { return }
                try await Task.sleep(for: .milliseconds(max(1, Int(self.debounceDelay * 1000))))

                guard !Task.isCancelled,
                      self.searchRequestID == requestID else {
                    return
                }

                if !self.isSearching {
                    self.isSearching = true
                }

                await self.performSearch(query: trimmedQuery, requestID: requestID)
            } catch {
                await MainActor.run {
                    guard self?.searchRequestID == requestID else { return }
                    self?.isSearching = false
                }
            }
        }
    }
    
    /// Runs one search now and publishes the results.
    ///
    /// Called through the debounce in `scheduleSearch`, and directly by tests.
    /// `requestID` is the stale-result guard: pass nil to skip it.
    func performSearch(query: String, requestID: UInt64? = nil) async {
        guard let context = LibraryManager.shared.viewContext,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            resetSearchState()
            return
        }

        let scopeAtQueryTime = searchScope

        do {
            let videoIDs = try await matchingVideoIDs(query: query, scope: scopeAtQueryTime)
            if let requestID, requestID != searchRequestID {
                return
            }

            let videos = videos(withIDs: videoIDs, in: context)
            if let requestID, requestID != searchRequestID {
                return
            }

            let snapshots = videos.compactMap { makeSnapshot(for: $0) }
            evidenceBuildTask?.cancel()
            let buildTask = Task.detached(priority: .userInitiated) {
                SearchEvidenceBuilder.build(
                    videos: snapshots,
                    query: query,
                    scope: scopeAtQueryTime
                )
            }
            evidenceBuildTask = buildTask
            let presentation = await buildTask.value
            if let requestID, requestID != searchRequestID {
                return
            }

            presentedResults = Self.makeRows(from: presentation.rows, videos: videos)
            answerPanel = presentation.answerPanel
            hasSearched = true
        } catch {
            if let requestID, requestID != searchRequestID {
                return
            }
            Logger.search.info("Search error: \(error)")
            presentedResults = []
            answerPanel = nil
            hasSearched = true
        }

        if let requestID, requestID != searchRequestID {
            return
        }
        if isSearching {
            isSearching = false
        }
    }
    
    /// Runs the predicate scan on a private-queue context.
    ///
    /// `CONTAINS` over the transcript and summary columns is a full table scan with
    /// Unicode folding on every row. Running it on the view context meant it ran on
    /// the main queue, once per debounce window, and stalled the UI while typing.
    private func matchingVideoIDs(query: String, scope: SearchScope) async throws -> [UUID] {
        guard let stack = LibraryManager.shared.currentCoreDataStack else {
            throw SearchError.libraryUnavailable
        }

        return try await stack.performBackgroundTask { context in
            let request: NSFetchRequest<Video> = Video.fetchRequest()
            request.predicate = Self.buildSearchPredicate(query: query, scope: scope)
            request.sortDescriptors = [
                NSSortDescriptor(keyPath: \Video.title, ascending: true)
            ]
            request.fetchLimit = 100 // Limit results for performance
            return try context.fetch(request).compactMap(\.id)
        }
    }

    /// Resolves matched IDs on the view context; this is a primary-key lookup.
    private func videos(withIDs ids: [UUID], in context: NSManagedObjectContext) -> [Video] {
        guard !ids.isEmpty else { return [] }

        let request: NSFetchRequest<Video> = Video.fetchRequest()
        request.predicate = NSPredicate(format: "id IN %@", ids)

        guard let fetched = try? context.fetch(request) else {
            Logger.search.error("Search: Could not resolve \(ids.count) matched videos.")
            return []
        }

        let byID = Dictionary(
            fetched.compactMap { video in video.id.map { ($0, video) } },
            uniquingKeysWith: { first, _ in first }
        )
        return ids.compactMap { byID[$0] }
    }

    /// Copies the fields the evidence builder needs. Artifact URLs are resolved
    /// here because `TextArtifactStore` reads per-device storage configuration.
    private func makeSnapshot(for video: Video) -> SearchVideoSnapshot? {
        guard let id = video.id else { return nil }

        let artifacts = LibraryManager.shared.textArtifacts
        let translationLanguage = video.translatedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let timedTranslationURL = translationLanguage.flatMap { language in
            language.isEmpty
                ? nil
                : artifacts.existingTimedTranslationURL(for: video, languageCode: language)
        }

        return SearchVideoSnapshot(
            id: id,
            title: video.title,
            fileName: video.fileName,
            summary: video.transcriptSummary,
            transcriptText: video.transcriptText,
            transcriptLanguage: video.transcriptLanguage,
            translatedText: video.translatedText,
            translatedLanguage: video.translatedLanguage,
            timedTranscriptURL: artifacts.existingTimedTranscriptURL(for: video),
            timedTranslationURL: timedTranslationURL
        )
    }

    private static func makeRows(
        from data: [SearchRowData],
        videos: [Video]
    ) -> [SearchResultRowModel] {
        let videosByID = Dictionary(
            videos.compactMap { video in video.id.map { ($0, video) } },
            uniquingKeysWith: { first, _ in first }
        )

        return data.compactMap { row in
            guard let video = videosByID[row.videoID] else { return nil }
            return SearchResultRowModel(
                id: row.id,
                video: video,
                title: row.title,
                snippet: row.snippet,
                bestSource: row.bestSource,
                bestTimestampStart: row.bestTimestampStart,
                bestTimestampEnd: row.bestTimestampEnd,
                bestScore: row.bestScore,
                citations: row.citations,
                sourceBadges: row.sourceBadges
            )
        }
    }
    
    nonisolated private static func buildSearchPredicate(query: String, scope: SearchScope) -> NSPredicate {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        
        switch scope {
        case .all:
            return NSPredicate(format:
                "title CONTAINS[cd] %@ OR " +
                "fileName CONTAINS[cd] %@ OR " +
                "transcriptText CONTAINS[cd] %@ OR " +
                "translatedText CONTAINS[cd] %@ OR " +
                "transcriptSummary CONTAINS[cd] %@",
                trimmedQuery, trimmedQuery, trimmedQuery, trimmedQuery, trimmedQuery
            )
        case .titles:
            return NSPredicate(format:
                "title CONTAINS[cd] %@ OR fileName CONTAINS[cd] %@",
                trimmedQuery, trimmedQuery
            )
        case .transcripts:
            return NSPredicate(format:
                "transcriptText CONTAINS[cd] %@",
                trimmedQuery
            )
        case .translations:
            return NSPredicate(format:
                "translatedText CONTAINS[cd] %@",
                trimmedQuery
            )
        case .summaries:
            return NSPredicate(format:
                "transcriptSummary CONTAINS[cd] %@",
                trimmedQuery
            )
        }
    }
    
    func clearSearch() {
        searchTask?.cancel()
        evidenceBuildTask?.cancel()
        evidenceBuildTask = nil
        Task { @MainActor in
            searchRequestID &+= 1
            if !searchText.isEmpty {
                searchText = ""
            }
            resetSearchState()
            if isSearchActive {
                isSearchActive = false
            }
        }
    }
    
    func activateSearch() {
        Task { @MainActor in
            isSearchActive = true
        }
    }

    func deactivateSearch() {
        Task { @MainActor in
            isSearchActive = false
        }
        clearSearch()
    }
    
    // Manual search trigger (called on Return key press)
    func performManualSearch() {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return }

        // Cancel any existing search and perform immediately
        searchTask?.cancel()
        searchRequestID &+= 1
        let requestID = searchRequestID
        Task { @MainActor in
            if !isSearching {
                isSearching = true
            }
            await performSearch(query: trimmedQuery, requestID: requestID)
        }
    }
    
    // Get highlighted text for search results
    func highlightedText(for text: String, query: String) -> AttributedString {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return AttributedString(text)
        }
        
        var attributedString = AttributedString(text)
        let range = text.range(of: query, options: [.caseInsensitive])
        
        if let range = range {
            let start = text.distance(from: text.startIndex, to: range.lowerBound)
            let length = text.distance(from: range.lowerBound, to: range.upperBound)
            
            if let attributedRange = Range(NSRange(location: start, length: length), in: attributedString) {
                attributedString[attributedRange].font = .system(.body, design: .default, weight: .bold)
                attributedString[attributedRange].backgroundColor = .yellow.opacity(0.3)
            }
        }
        
        return attributedString
    }
}
