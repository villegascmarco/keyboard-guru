import Foundation

/// Generates equal-length (therefore prefix-free) labels.
/// With a 26-letter alphabet: ≤26 targets → 1 char, ≤676 → 2 chars, ≤17 576 → 3 chars…
enum HintLabeler {
    static func labelLength(count: Int, alphabetSize k: Int, minimum: Int) -> Int {
        guard count > 0, k > 1 else { return max(1, minimum) }
        var length = 1
        var capacity = k
        while capacity < count {
            length += 1
            capacity *= k
        }
        return max(length, minimum)
    }

    static func labels(count: Int, alphabet: [Character], minimumLength: Int) -> [String] {
        let k = alphabet.count
        let length = labelLength(count: count, alphabetSize: k, minimum: minimumLength)
        var result: [String] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            var n = i
            var chars = [Character](repeating: alphabet[0], count: length)
            for pos in stride(from: length - 1, through: 0, by: -1) {
                chars[pos] = alphabet[n % k]
                n /= k
            }
            result.append(String(chars))
        }
        return result
    }
}
