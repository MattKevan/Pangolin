import Foundation
import Testing
@testable import Pangolin

/// Guards the fractional-vs-percent normalisation: iCloud reports download
/// progress either as 0–1 or as 0–100 depending on the resource key.
@Suite("Ubiquitous file store")
struct UbiquitousFileStoreTests {
    @Test("Fractional values pass through unchanged")
    func fractionalValuesPassThrough() {
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(0.0) == 0.0)
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(0.25) == 0.25)
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(1.0) == 1.0)
    }

    @Test("Percentage values are divided by 100")
    func percentageValuesAreScaled() {
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(50.0) == 0.5)
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(100.0) == 1.0)
    }

    @Test("Out-of-range values clamp to zero and one")
    func outOfRangeValuesClamp() {
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(-25.0) == 0.0)
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(250.0) == 1.0)
    }

    @Test("Numeric boxed and float values are understood")
    func boxedValuesAreUnderstood() {
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(NSNumber(value: 0.4)) == 0.4)
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(Float(0.25)) == 0.25)
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(NSNumber(value: 40)) == 0.4)
    }

    @Test("Missing or non-numeric values produce no progress")
    func nonNumericValuesProduceNil() {
        #expect(UbiquitousFileStore.normalizedPercentDownloaded(nil) == nil)
        #expect(UbiquitousFileStore.normalizedPercentDownloaded("half") == nil)
    }
}
