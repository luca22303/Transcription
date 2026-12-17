import Foundation

/// Port of Python's difflib.SequenceMatcher (no junk, autojunk=False), so word
/// matching behaves exactly like the Python app.
struct SequenceMatcher<T: Hashable> {
    let a: [T]
    let b: [T]
    private let b2j: [T: [Int]]

    init(a: [T], b: [T]) {
        self.a = a
        self.b = b
        var map: [T: [Int]] = [:]
        for (j, x) in b.enumerated() { map[x, default: []].append(j) }
        b2j = map
    }

    func findLongestMatch(_ alo: Int, _ ahi: Int, _ blo: Int, _ bhi: Int) -> (Int, Int, Int) {
        var besti = alo, bestj = blo, bestsize = 0
        var j2len: [Int: Int] = [:]
        for i in alo..<ahi {
            var newj2len: [Int: Int] = [:]
            for j in b2j[a[i]] ?? [] {
                if j < blo { continue }
                if j >= bhi { break }
                let k = (j2len[j - 1] ?? 0) + 1
                newj2len[j] = k
                if k > bestsize { besti = i - k + 1; bestj = j - k + 1; bestsize = k }
            }
            j2len = newj2len
        }
        while besti > alo && bestj > blo && a[besti - 1] == b[bestj - 1] {
            besti -= 1; bestj -= 1; bestsize += 1
        }
        while besti + bestsize < ahi && bestj + bestsize < bhi && a[besti + bestsize] == b[bestj + bestsize] {
            bestsize += 1
        }
        return (besti, bestj, bestsize)
    }

    /// [(i, j, n)] with a[i..<i+n] == b[j..<j+n], ending with (len(a), len(b), 0).
    func matchingBlocks() -> [(Int, Int, Int)] {
        var queue = [(0, a.count, 0, b.count)]
        var blocks: [(Int, Int, Int)] = []
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let (i, j, k) = findLongestMatch(alo, ahi, blo, bhi)
            if k > 0 {
                blocks.append((i, j, k))
                if alo < i && blo < j { queue.append((alo, i, blo, j)) }
                if i + k < ahi && j + k < bhi { queue.append((i + k, ahi, j + k, bhi)) }
            }
        }
        blocks.sort { $0.0 != $1.0 ? $0.0 < $1.0 : ($0.1 != $1.1 ? $0.1 < $1.1 : $0.2 < $1.2) }
        var out: [(Int, Int, Int)] = []
        var (i1, j1, k1) = (0, 0, 0)
        for (i2, j2, k2) in blocks {
            if i1 + k1 == i2 && j1 + k1 == j2 {
                k1 += k2
            } else {
                if k1 > 0 { out.append((i1, j1, k1)) }
                (i1, j1, k1) = (i2, j2, k2)
            }
        }
        if k1 > 0 { out.append((i1, j1, k1)) }
        out.append((a.count, b.count, 0))
        return out
    }

    enum Tag { case equal, replace, delete, insert }

    func opcodes() -> [(Tag, Int, Int, Int, Int)] {
        var i = 0, j = 0
        var out: [(Tag, Int, Int, Int, Int)] = []
        for (ai, bj, size) in matchingBlocks() {
            var tag: Tag?
            if i < ai && j < bj { tag = .replace } else if i < ai { tag = .delete } else if j < bj { tag = .insert }
            if let tag { out.append((tag, i, ai, j, bj)) }
            i = ai + size
            j = bj + size
            if size > 0 { out.append((.equal, ai, i, bj, j)) }
        }
        return out
    }
}

// MARK: - Word timing for the text shown in the app (port of align.py)
//
// When a paragraph is played back, Whisper recognizes that piece of audio again
// with word timestamps. The recognized words are matched to the displayed
// (possibly edited) words; words without a match - e.g. "§" for spoken
// "Paragraf" or words typed by hand - get times in between their neighbours.

private let keyRx = Regex(#"[^\w§]"#)

private func key(_ word: String) -> String {
    keyRx.replace(word.lowercased()) { _, _ in "" }
}

private func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

/// [start, end] for every whitespace-separated word of `display`.
public func mapWordTimes(_ display: String, recognized: [WordTime], span: (Double, Double)) -> [[Double]] {
    let words = display.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    if words.isEmpty { return [] }
    let rec = recognized.filter { !key($0.word).isEmpty }
    var times = [[Double]?](repeating: nil, count: words.count)
    let sm = SequenceMatcher(a: words.map(key), b: rec.map { key($0.word) })
    for (ia, ib, size) in sm.matchingBlocks() {
        for k in 0..<size {
            times[ia + k] = [rec[ib + k].start, rec[ib + k].end]
        }
    }
    // Fill gaps between known words, proportional to word length.
    let (lo, hi) = span
    var i = 0
    while i < words.count {
        if times[i] != nil { i += 1; continue }
        var j = i
        while j < words.count && times[j] == nil { j += 1 }
        let n = Double(j - i)
        var a: Double, b: Double
        if i > 0 && j < words.count {        // between two known words
            a = times[i - 1]![1]; b = times[j]![0]
        } else if j < words.count {          // at the start: right before the first known word
            b = times[j]![0]; a = max(lo, b - 0.35 * n)
        } else if i > 0 {                    // at the end: right after the last known word
            a = times[i - 1]![1]; b = min(hi, a + 0.35 * n)
        } else {                             // nothing recognized: spread over the span
            a = lo; b = hi
        }
        if b < a { b = a }
        let total = words[i..<j].reduce(0) { $0 + $1.count + 1 }
        var t = a
        for k in i..<j {
            let d = total > 0 ? (b - a) * Double(words[k].count + 1) / Double(total) : 0
            times[k] = [t, t + d]
            t += d
        }
        i = j
    }
    // Monotonic and sane.
    var last = lo
    var out: [[Double]] = []
    for t in times {
        var s = t![0], e = t![1]
        s = max(s, last)
        e = max(e, s)
        last = s
        out.append([round3(s), round3(e)])
    }
    return out
}
