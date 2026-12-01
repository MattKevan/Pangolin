import Foundation
import Testing
@testable import Pangolin

@Suite("Language code normalisation")
struct LanguageCodeTests {
    @Test("Locale and identifier forms reduce to the same code")
    func localeAndIdentifierAgree() {
        #expect(LanguageCode.normalized(Locale(identifier: "en-GB")) == "en")
        #expect(LanguageCode.normalized("en-GB") == "en")
        #expect(LanguageCode.normalized("en_GB") == "en")
        #expect(LanguageCode.normalized("en") == "en")
    }

    @Test("Region and script subtags are dropped")
    func subtagsAreDropped() {
        #expect(LanguageCode.normalized("pt-BR") == "pt")
        #expect(LanguageCode.normalized("zh-Hans-CN") == "zh")
        #expect(LanguageCode.normalized(Locale(identifier: "fr-CA")) == "fr")
    }

    @Test("Case is normalised")
    func caseIsNormalised() {
        #expect(LanguageCode.normalized("EN-gb") == "en")
        #expect(LanguageCode.normalized(Locale(identifier: "DE")) == "de")
    }

    @Test("Empty input has no code")
    func emptyInputHasNoCode() {
        #expect(LanguageCode.normalized("") == nil)
        #expect(LanguageCode.normalized("   ") == nil)
    }
}
