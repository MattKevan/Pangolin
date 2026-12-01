import Foundation
import Testing
@testable import Pangolin

/// Guards the search evidence pipeline, which now runs off the main actor on
/// value snapshots. These cover the behaviour the refactor had to preserve:
/// which sources contribute for each scope, and how rows and the answer panel
/// are assembled.
@Suite("Search evidence builder")
struct SearchEvidenceBuilderTests {
    private func snapshot(
        id: UUID = UUID(),
        title: String? = nil,
        fileName: String? = nil,
        summary: String? = nil,
        transcriptText: String? = nil,
        transcriptLanguage: String? = nil,
        translatedText: String? = nil,
        translatedLanguage: String? = nil
    ) -> SearchVideoSnapshot {
        SearchVideoSnapshot(
            id: id,
            title: title,
            fileName: fileName,
            summary: summary,
            transcriptText: transcriptText,
            transcriptLanguage: transcriptLanguage,
            translatedText: translatedText,
            translatedLanguage: translatedLanguage,
            timedTranscriptURL: nil,
            timedTranslationURL: nil
        )
    }

    @Test("A title match produces one row carrying the video's ID")
    func titleMatchProducesRow() {
        let video = snapshot(title: "Honey bee foraging")
        let output = SearchEvidenceBuilder.build(videos: [video], query: "honey", scope: .all)

        #expect(output.rows.count == 1)
        #expect(output.rows.first?.videoID == video.id)
        #expect(output.rows.first?.bestSource == .title)
        #expect(output.answerPanel != nil)
    }

    @Test("A query that matches nothing produces no rows and no answer panel")
    func noMatchProducesNothing() {
        let output = SearchEvidenceBuilder.build(
            videos: [snapshot(title: "Beekeeping")],
            query: "quantum chromodynamics",
            scope: .all
        )

        #expect(output.rows.isEmpty)
        #expect(output.answerPanel == nil)
    }

    @Test("The scope decides which sources contribute")
    func scopeDecidesSources() {
        let video = snapshot(title: "Beekeeping", summary: "Varroa mite treatment")

        let summaries = SearchEvidenceBuilder.build(videos: [video], query: "varroa", scope: .summaries)
        #expect(summaries.rows.first?.bestSource == .summary)

        let titles = SearchEvidenceBuilder.build(videos: [video], query: "varroa", scope: .titles)
        #expect(titles.rows.isEmpty)
    }

    @Test("Transcript text is searchable when no timed transcript file exists")
    func transcriptTextFallbackIsSearchable() {
        let output = SearchEvidenceBuilder.build(
            videos: [snapshot(title: "Beekeeping", transcriptText: "The queen lays eggs in the brood chamber.")],
            query: "brood chamber",
            scope: .transcripts
        )

        #expect(output.rows.count == 1)
        #expect(output.rows.first?.bestSource == .transcript)
    }

    @Test("Translated text is searchable and reports its source")
    func translatedTextIsSearchable() {
        let output = SearchEvidenceBuilder.build(
            videos: [snapshot(title: "Beekeeping", translatedText: "Die Königin legt Eier.", translatedLanguage: "de")],
            query: "Königin",
            scope: .translations
        )

        #expect(output.rows.count == 1)
        #expect(output.rows.first?.bestSource == .translation)
    }

    @Test("Every matching video yields exactly one row")
    func everyMatchingVideoYieldsOneRow() {
        let first = snapshot(title: "Varroa destructor lifecycle")
        let second = snapshot(title: "Beekeeping notes", summary: "A long note about varroa treatment timing.")
        let output = SearchEvidenceBuilder.build(videos: [first, second], query: "varroa", scope: .all)

        #expect(output.rows.count == 2)
        #expect(Set(output.rows.map(\.videoID)) == Set([first.id, second.id]))
        #expect(Set(output.rows.map(\.id)).count == 2)
    }

    @Test("An empty query produces no work")
    func emptyQueryProducesNothing() {
        let output = SearchEvidenceBuilder.build(videos: [snapshot(title: "Anything")], query: "   ", scope: .all)
        #expect(output.rows.isEmpty)
        #expect(output.answerPanel == nil)
    }
}
