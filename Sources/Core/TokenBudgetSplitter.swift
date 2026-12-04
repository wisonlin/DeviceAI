import Foundation

enum TokenBudgetSplitter {
    /// Split at Character boundaries, never inside the bytes of a BPE token.
    /// Concatenating the pieces reproduces the exact original input.
    static func split(_ text: String, budget: Int, tokenCount: (String) -> Int) -> [String] {
        guard !text.isEmpty else { return [] }
        guard budget > 0 else { return [text] }
        if tokenCount(text) <= budget { return [text] }
        let characters = Array(text)
        var start = 0
        var result: [String] = []
        while start < characters.count {
            var low = 1
            var high = min(characters.count - start, budget * 6)
            var best = 1
            while low <= high {
                let middle = (low + high) / 2
                if tokenCount(String(characters[start..<start + middle])) <= budget {
                    best = middle; low = middle + 1
                } else { high = middle - 1 }
            }
            if start + best < characters.count {
                let preferredStart = start + best * 3 / 4
                if let boundary = (preferredStart..<start + best).last(where: { "\n。！？.!?".contains(characters[$0]) }) {
                    let preferred = boundary - start + 1
                    if tokenCount(String(characters[start..<start + preferred])) <= budget { best = preferred }
                }
            }
            result.append(String(characters[start..<start + best]))
            start += best
        }
        return result
    }
}
