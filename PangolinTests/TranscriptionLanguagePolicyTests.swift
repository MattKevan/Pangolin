import Foundation
import Testing
@testable import Pangolin

@Suite("Transcription language policy")
struct TranscriptionLanguagePolicyTests {
    @Test("A transcript in another language needs translating")
    func differentLanguageNeedsTranslation() {
        #expect(TranscriptionLanguagePolicy.shouldAutoTranslate(
            transcriptLanguageCode: "en", systemLanguageCode: "de"
        ))
    }

    @Test("A transcript already in the system language does not")
    func sameLanguageDoesNotNeedTranslation() {
        #expect(!TranscriptionLanguagePolicy.shouldAutoTranslate(
            transcriptLanguageCode: "en", systemLanguageCode: "en"
        ))
    }

    @Test("Missing language metadata never triggers translation")
    func missingMetadataDoesNotTranslate() {
        #expect(!TranscriptionLanguagePolicy.shouldAutoTranslate(
            transcriptLanguageCode: nil, systemLanguageCode: "en"
        ))
        #expect(!TranscriptionLanguagePolicy.shouldAutoTranslate(
            transcriptLanguageCode: "en", systemLanguageCode: nil
        ))
        #expect(!TranscriptionLanguagePolicy.shouldAutoTranslate(
            transcriptLanguageCode: nil, systemLanguageCode: nil
        ))
    }

    @Test("A stored transcript language wins over the timed transcript")
    func storedLanguageWins() {
        #expect(TranscriptionLanguagePolicy.transcriptLocaleIdentifier(
            stored: "en-GB", timedTranscriptLocaleIdentifier: "fr-FR"
        ) == "en-GB")
    }

    @Test("The timed transcript locale is used when nothing is stored")
    func timedTranscriptIsTheFallback() {
        #expect(TranscriptionLanguagePolicy.transcriptLocaleIdentifier(
            stored: nil, timedTranscriptLocaleIdentifier: "fr-FR"
        ) == "fr-FR")
        #expect(TranscriptionLanguagePolicy.transcriptLocaleIdentifier(
            stored: "", timedTranscriptLocaleIdentifier: "fr-FR"
        ) == "fr-FR")
    }

    @Test("No usable identifier means no locale")
    func noIdentifierMeansNoLocale() {
        #expect(TranscriptionLanguagePolicy.transcriptLocaleIdentifier(
            stored: nil, timedTranscriptLocaleIdentifier: nil
        ) == nil)
        #expect(TranscriptionLanguagePolicy.transcriptLocaleIdentifier(
            stored: "", timedTranscriptLocaleIdentifier: ""
        ) == nil)
    }
}
