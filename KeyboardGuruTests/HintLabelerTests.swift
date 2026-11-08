import XCTest
@testable import KeyboardGuru

final class HintLabelerTests: XCTestCase {
    let alphabet26 = Array("asdfghjklqwertyuiopzxcvbnm")

    func testLabelLengthGrowsOnlyWhenNeeded() {
        XCTAssertEqual(HintLabeler.labelLength(count: 1, alphabetSize: 26, minimum: 1), 1)
        XCTAssertEqual(HintLabeler.labelLength(count: 26, alphabetSize: 26, minimum: 1), 1)
        XCTAssertEqual(HintLabeler.labelLength(count: 27, alphabetSize: 26, minimum: 1), 2)
        XCTAssertEqual(HintLabeler.labelLength(count: 50, alphabetSize: 26, minimum: 1), 2)
        XCTAssertEqual(HintLabeler.labelLength(count: 676, alphabetSize: 26, minimum: 1), 2)
        XCTAssertEqual(HintLabeler.labelLength(count: 677, alphabetSize: 26, minimum: 1), 3)
        XCTAssertEqual(HintLabeler.labelLength(count: 17_577, alphabetSize: 26, minimum: 1), 4)
    }

    func testMinimumLengthRespected() {
        XCTAssertEqual(HintLabeler.labelLength(count: 3, alphabetSize: 26, minimum: 2), 2)
        let labels = HintLabeler.labels(count: 5, alphabet: alphabet26, minimumLength: 3)
        XCTAssertTrue(labels.allSatisfy { $0.count == 3 })
    }

    func testZeroCount() {
        XCTAssertEqual(HintLabeler.labels(count: 0, alphabet: alphabet26, minimumLength: 1), [])
    }

    func testLabelsUniqueAndPrefixFree() {
        for count in [1, 9, 26, 27, 50, 300, 676, 677, 2000] {
            let labels = HintLabeler.labels(count: count, alphabet: alphabet26, minimumLength: 1)
            XCTAssertEqual(labels.count, count)
            XCTAssertEqual(Set(labels).count, count, "duplicates for \(count)")
            let lengths = Set(labels.map(\.count))
            XCTAssertEqual(lengths.count, 1, "equal-length labels are prefix-free")
            for a in labels.prefix(200) {
                for b in labels.prefix(200) where a != b {
                    XCTAssertFalse(b.hasPrefix(a))
                }
            }
        }
    }

    func testAlphabetOrderRespected() {
        let labels = HintLabeler.labels(count: 3, alphabet: Array("jkl"), minimumLength: 1)
        XCTAssertEqual(labels, ["j", "k", "l"])
        let two = HintLabeler.labels(count: 5, alphabet: Array("jkl"), minimumLength: 1)
        XCTAssertEqual(two, ["jj", "jk", "jl", "kj", "kk"])
    }

    func testOnlyAlphabetCharactersUsed() {
        let alphabet = Array("abc")
        let labels = HintLabeler.labels(count: 20, alphabet: alphabet, minimumLength: 1)
        XCTAssertTrue(labels.allSatisfy { $0.allSatisfy(alphabet.contains) })
    }
}
