//
//  LanguageCode.swift
//  Pangolin
//
//  One normalisation for language identifiers.
//

import Foundation

/// Reduces a locale or language identifier to its bare, lower-cased language
/// code, so `en-GB`, `en_GB` and `en` all compare equal.
///
/// This logic previously existed five times: once in the processing queue, once
/// in the transcription service, and three times in views and models.
enum LanguageCode {
    static func normalized(_ locale: Locale) -> String? {
        normalized(locale.identifier)
    }

    static func normalized(_ identifier: String) -> String? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let code = Locale(identifier: trimmed).language.languageCode?.identifier,
           !code.isEmpty {
            return code.lowercased()
        }

        // `Locale` gives up on some malformed or underscore-separated values;
        // fall back to the leading component.
        return trimmed
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { $0.lowercased() }
    }
}
