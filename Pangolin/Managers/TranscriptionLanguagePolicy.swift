//
//  TranscriptionLanguagePolicy.swift
//  Pangolin
//
//  Pure language decisions for auto-translation.
//

import Foundation

/// Rules for deciding whether a transcript needs translating, and which locale
/// to trust when a video has more than one source of language metadata.
///
/// Kept out of `ProcessingQueueManager` so they can be tested without a library,
/// a context or a scheduler.
enum TranscriptionLanguagePolicy {
    /// True when the transcript is in a different language from the system.
    /// Missing metadata on either side means "don't translate".
    static func shouldAutoTranslate(
        transcriptLanguageCode: String?,
        systemLanguageCode: String?
    ) -> Bool {
        guard let transcriptLanguageCode, let systemLanguageCode else { return false }
        return transcriptLanguageCode != systemLanguageCode
    }

    /// An explicit transcript language wins; the timed transcript's own locale is
    /// the fallback for records that predate the stored language.
    static func transcriptLocaleIdentifier(
        stored: String?,
        timedTranscriptLocaleIdentifier: String?
    ) -> String? {
        if let stored, !stored.isEmpty { return stored }
        guard let timedTranscriptLocaleIdentifier, !timedTranscriptLocaleIdentifier.isEmpty else {
            return nil
        }
        return timedTranscriptLocaleIdentifier
    }
}
