import Foundation

/// Linear-space Myers diff (bisection / middle snake) with a per-step cost cap.
///
/// When a sub-problem would cost more than `costBudget` comparisons, it is reported as a
/// full replacement instead of searching further. This bounds time and memory for
/// pathological inputs (e.g. two unrelated large files) where the exact answer is
/// "everything changed" anyway.
enum MyersDiff {
    static func diff(_ a: [Int], _ b: [Int], costBudget: Int = 60_000_000) -> (deleted: [Bool], inserted: [Bool]) {
        var deleted = [Bool](repeating: false, count: a.count)
        var inserted = [Bool](repeating: false, count: b.count)

        let vSize = 2 * ((a.count + b.count + 1) / 2) + 4
        var v1 = [Int](repeating: -1, count: vSize)
        var v2 = [Int](repeating: -1, count: vSize)

        // Raw buffers: the bisection's inner loops run without bounds, uniqueness or exclusivity checks.
        a.withUnsafeBufferPointer { aBuf in
            b.withUnsafeBufferPointer { bBuf in
                v1.withUnsafeMutableBufferPointer { v1Buf in
                    v2.withUnsafeMutableBufferPointer { v2Buf in
                        diff(aBuf, bBuf, costBudget: costBudget, deleted: &deleted, inserted: &inserted, v1: v1Buf, v2: v2Buf)
                    }
                }
            }
        }
        return (deleted, inserted)
    }

    private static func diff(
        _ a: UnsafeBufferPointer<Int>, _ b: UnsafeBufferPointer<Int>, costBudget: Int,
        deleted: inout [Bool], inserted: inout [Bool],
        v1: UnsafeMutableBufferPointer<Int>, v2: UnsafeMutableBufferPointer<Int>
    ) {
        var stack: [(Int, Int, Int, Int)] = [(0, a.count, 0, b.count)]
        while let box = stack.popLast() {
            let (aLo, aHi, bLo, bHi) = trimCommonEnds(a, b, box)
            if let (x, y) = innerSplit(a, aLo, aHi, b, bLo, bHi, v1, v2, costBudget: costBudget) {
                stack.append((x, aHi, y, bHi))
                stack.append((aLo, x, bLo, y))
            } else {
                for i in aLo..<aHi { deleted[i] = true }
                for j in bLo..<bHi { inserted[j] = true }
            }
        }
    }

    /// Shrinks the box `(aLo, aHi, bLo, bHi)` past its common leading and trailing elements.
    private static func trimCommonEnds(
        _ a: UnsafeBufferPointer<Int>, _ b: UnsafeBufferPointer<Int>, _ box: (Int, Int, Int, Int)
    ) -> (Int, Int, Int, Int) {
        var (aLo, aHi, bLo, bHi) = box
        while aLo < aHi && bLo < bHi && a[aLo] == b[bLo] { aLo += 1; bLo += 1 }
        while aLo < aHi && bLo < bHi && a[aHi - 1] == b[bHi - 1] { aHi -= 1; bHi -= 1 }
        return (aLo, aHi, bLo, bHi)
    }

    /// A split point strictly inside the box, or nil when the box is reported as a full replacement
    /// (one side empty, over the cost budget, or no useful split).
    private static func innerSplit(
        _ a: UnsafeBufferPointer<Int>, _ aLo: Int, _ aHi: Int,
        _ b: UnsafeBufferPointer<Int>, _ bLo: Int, _ bHi: Int,
        _ v1: UnsafeMutableBufferPointer<Int>, _ v2: UnsafeMutableBufferPointer<Int>,
        costBudget: Int
    ) -> (Int, Int)? {
        guard aLo < aHi, bLo < bHi else { return nil }
        let dLimit = max(64, costBudget / ((aHi - aLo) + (bHi - bLo)))
        guard let (x, y) = bisect(a, aLo, aHi, b, bLo, bHi, v1, v2, dLimit) else { return nil }
        return isCorner(x, y, aLo, aHi, bLo, bHi) ? nil : (x, y)
    }

    /// A split at a corner of the box would not make it smaller.
    private static func isCorner(_ x: Int, _ y: Int, _ aLo: Int, _ aHi: Int, _ bLo: Int, _ bHi: Int) -> Bool {
        return (x == aLo && y == bLo) || (x == aHi && y == bHi)
    }

    /// Finds a split point on an optimal edit path (after Myers 1986 / diff-match-patch bisect).
    private static func bisect(
        _ a: UnsafeBufferPointer<Int>, _ aLo: Int, _ aHi: Int,
        _ b: UnsafeBufferPointer<Int>, _ bLo: Int, _ bHi: Int,
        _ v1: UnsafeMutableBufferPointer<Int>, _ v2: UnsafeMutableBufferPointer<Int>,
        _ dLimit: Int
    ) -> (Int, Int)? {
        let n = aHi - aLo
        let m = bHi - bLo
        let maxD = (n + m + 1) / 2
        let vOffset = maxD
        let vLength = 2 * maxD + 2
        for i in 0..<vLength {
            v1[i] = -1
            v2[i] = -1
        }
        v1[vOffset + 1] = 0
        v2[vOffset + 1] = 0

        let delta = n - m
        let front = (delta & 1) != 0
        var k1start = 0, k1end = 0, k2start = 0, k2end = 0

        /// Start of the d-path on diagonal k: extend the neighbour that reached further.
        func startX(_ v: UnsafeMutableBufferPointer<Int>, _ ko: Int, _ k: Int, _ d: Int) -> Int {
            return (k == -d || (k != d && v[ko - 1] < v[ko + 1])) ? v[ko + 1] : v[ko - 1] + 1
        }

        func forwardSnake(_ x: Int, _ y: Int) -> (Int, Int) {
            var x = x, y = y
            while x < n && y < m && a[aLo + x] == b[bLo + y] { x += 1; y += 1 }
            return (x, y)
        }

        func reverseSnake(_ x: Int, _ y: Int) -> (Int, Int) {
            var x = x, y = y
            while x < n && y < m && a[aLo + n - x - 1] == b[bLo + m - y - 1] { x += 1; y += 1 }
            return (x, y)
        }

        /// The forward path ending at x1 on diagonal k1 overlaps a reverse path.
        func forwardOverlaps(_ k1: Int, _ x1: Int) -> Bool {
            let k2o = vOffset + delta - k1
            return k2o >= 0 && k2o < vLength && v2[k2o] != -1 && x1 >= n - v2[k2o]
        }

        /// The split point where the reverse path ending at x2 on diagonal k2 overlaps a forward path.
        func reverseOverlap(_ k2: Int, _ x2: Int) -> (Int, Int)? {
            let k1o = vOffset + delta - k2
            guard k1o >= 0 && k1o < vLength && v1[k1o] != -1 && v1[k1o] >= n - x2 else { return nil }
            return (aLo + v1[k1o], bLo + vOffset + v1[k1o] - k1o)
        }

        func forwardStep(_ d: Int) -> (Int, Int)? {
            var k1 = -d + k1start
            while k1 <= d - k1end {
                let k1o = vOffset + k1
                let start = startX(v1, k1o, k1, d)
                let (x1, y1) = forwardSnake(start, start - k1)
                v1[k1o] = x1
                if x1 > n {
                    k1end += 2
                } else if y1 > m {
                    k1start += 2
                } else if front && forwardOverlaps(k1, x1) {
                    return (aLo + x1, bLo + y1)
                }
                k1 += 2
            }
            return nil
        }

        func reverseStep(_ d: Int) -> (Int, Int)? {
            var k2 = -d + k2start
            while k2 <= d - k2end {
                let k2o = vOffset + k2
                let start = startX(v2, k2o, k2, d)
                let (x2, y2) = reverseSnake(start, start - k2)
                v2[k2o] = x2
                if x2 > n {
                    k2end += 2
                } else if y2 > m {
                    k2start += 2
                } else if !front, let split = reverseOverlap(k2, x2) {
                    return split
                }
                k2 += 2
            }
            return nil
        }

        for d in 0..<min(maxD, dLimit + 1) {
            if let split = forwardStep(d) {
                return split
            }
            if let split = reverseStep(d) {
                return split
            }
        }
        return nil
    }
}

public final class DiffEngine {
    /// Splits text into lines on "\n" only, keeping a trailing empty line when the text ends with "\n".
    /// "\r" stays part of the line so CRLF vs LF differences are detected.
    public static func splitLines(_ text: String) -> [String] {
        return splitLineSubstrings(text).map { String($0) }
    }

    static func splitLineSubstrings(_ text: String) -> [Substring] {
        if text.isEmpty { return [] }
        var native = text
        native.makeContiguousUTF8()
        return native.utf8
            .split(separator: 0x0A, omittingEmptySubsequences: false)
            .map { Substring($0) }
    }

    /// UTF-16 units of `string`, copied in one bulk call.
    public static func utf16Units(of string: NSString) -> [UInt16] {
        let length = string.length
        guard length > 0 else { return [] }
        return [UInt16](unsafeUninitializedCapacity: length) { buffer, count in
            string.getCharacters(buffer.baseAddress!, range: NSRange(location: 0, length: length))
            count = length
        }
    }

    /// Native, contiguous UTF-8 Swift string with the contents of `string` (lone surrogates
    /// become U+FFFD, exactly as Swift's own bridging would do).
    public static func nativeString(from string: NSString) -> String {
        return nativeString(fromUTF16: utf16Units(of: string))
    }

    public static func nativeString(fromUTF16 units: [UInt16]) -> String {
        return units.withUnsafeBufferPointer { TextBuffers.string(fromUTF16: $0) }
    }

    /// Number of lines with the same semantics as `lineRanges(in:)`, without allocating per line.
    public static func lineCount(in string: NSString) -> Int {
        let length = string.length
        if length == 0 { return 0 }
        let chunk = 16_384
        var buffer = [unichar](repeating: 0, count: chunk)
        var count = 1
        var location = 0
        while location < length {
            let n = min(chunk, length - location)
            buffer.withUnsafeMutableBufferPointer { buf in
                string.getCharacters(buf.baseAddress!, range: NSRange(location: location, length: n))
                for i in 0..<n where buf[i] == 0x0A { count += 1 }
            }
            location += n
        }
        return count
    }

    /// Reconstructs text from lines
    public static func joinLines(_ lines: [String]) -> String {
        return lines.joined(separator: "\n")
    }

    /// UTF-16 ranges of each line (including its trailing "\n"), using exactly the same
    /// line semantics as `splitLines`, so model rows and editor text always agree.
    public static func lineRanges(in string: NSString) -> [NSRange] {
        let length = string.length
        if length == 0 { return [] }

        var ranges: [NSRange] = []
        let buffer = UnsafeMutablePointer<unichar>.allocate(capacity: length)
        defer { buffer.deallocate() }
        string.getCharacters(buffer, range: NSRange(location: 0, length: length))

        var start = 0
        for i in 0..<length where buffer[i] == 0x0A {
            ranges.append(NSRange(location: start, length: i + 1 - start))
            start = i + 1
        }
        ranges.append(NSRange(location: start, length: length - start))
        return ranges
    }

    /// Byte-exact comparison of two line arrays (no Unicode normalization).
    static func literallyEqual<S: StringProtocol>(_ lhs: [S], _ rhs: [S]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (l, r) in zip(lhs, rhs) where !l.utf8.elementsEqual(r.utf8) {
            return false
        }
        return true
    }

    /// Computes full two-pass diff between left and right texts
    public static func computeDiff(
        leftText: String,
        rightText: String,
        includeWordDiff: Bool = true
    ) -> DiffResult {
        // Native contiguous UTF-8 (a no-op for strings that already are), then work on raw bytes.
        var left = leftText
        var right = rightText
        left.makeContiguousUTF8()
        right.makeContiguousUTF8()
        return left.withUTF8 { l in
            right.withUTF8 { r in
                computeDiff(left: l, right: r, includeWordDiff: includeWordDiff)
            }
        }
    }

    private static func computeDiff(
        left lb: UnsafeBufferPointer<UInt8>,
        right rb: UnsafeBufferPointer<UInt8>,
        includeWordDiff: Bool
    ) -> DiffResult {
        let leftLines = TextBuffers.lineRanges(utf8: lb)
        let rightLines = TextBuffers.lineRanges(utf8: rb)

        // Byte equality, never `String ==`: canonical equivalence ("é" == "e\u{301}") would hide
        // exactly the kind of invisible difference a diff tool must reveal.
        var result = bytesEqual(lb, rb)
            ? DiffResult(hunks: [], alignedRows: leftLines.indices.map(identicalRow), additionsCount: 0, deletionsCount: 0)
            : changedResult(left: lb, leftLines: leftLines, right: rb, rightLines: rightLines, includeWordDiff: includeWordDiff)
        result.leftMaxColumns = TextBuffers.maxColumns(utf8: lb)
        result.rightMaxColumns = TextBuffers.maxColumns(utf8: rb)
        return result
    }

    private static func bytesEqual(_ l: UnsafeBufferPointer<UInt8>, _ r: UnsafeBufferPointer<UInt8>) -> Bool {
        return l.count == r.count && (l.count == 0 || memcmp(l.baseAddress!, r.baseAddress!, l.count) == 0)
    }

    /// Row for line `i` on the left that equals line `j` on the right (0-based).
    private static func unchangedRow(_ i: Int, _ j: Int) -> AlignedDiffRow {
        return AlignedDiffRow(leftLineNumber: i + 1, leftKind: .unchanged, rightLineNumber: j + 1, rightKind: .unchanged, hunkIndex: nil)
    }

    private static func identicalRow(_ i: Int) -> AlignedDiffRow {
        return unchangedRow(i, i)
    }

    private static func string(_ buffer: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> String {
        return String(decoding: UnsafeBufferPointer(rebasing: buffer[range]), as: UTF8.self)
    }

    private static func changedResult(
        left lb: UnsafeBufferPointer<UInt8>, leftLines: [Range<Int>],
        right rb: UnsafeBufferPointer<UInt8>, rightLines: [Range<Int>],
        includeWordDiff: Bool
    ) -> DiffResult {
        // Intern lines to dense ids so Myers compares ints, not strings.
        var interner = ByteInterner(capacity: leftLines.count + rightLines.count)
        let leftBase = lb.baseAddress.map { UnsafeRawPointer($0) }
        let rightBase = rb.baseAddress.map { UnsafeRawPointer($0) }
        let leftIds = leftLines.map { interner.id(for: leftBase?.advanced(by: $0.lowerBound), count: $0.count) }
        let rightIds = rightLines.map { interner.id(for: rightBase?.advanced(by: $0.lowerBound), count: $0.count) }
        let (removed, inserted) = MyersDiff.diff(leftIds, rightIds)

        var hunks: [DiffHunk] = []
        var alignedRows: [AlignedDiffRow] = []
        alignedRows.reserveCapacity(max(leftLines.count, rightLines.count))
        /// (row, left line, right line) pairs that need intra-line highlighting.
        var wordDiffJobs: [(row: Int, left: Int, right: Int)] = []

        var i = 0
        var j = 0
        while i < leftLines.count || j < rightLines.count {
            if isCommonLine(i, j, removed: removed, inserted: inserted) {
                alignedRows.append(unchangedRow(i, j))
                i += 1
                j += 1
                continue
            }
            let (leftRange, rightRange) = changeRanges(from: i, j, removed: removed, inserted: inserted)
            // Myers marks equally many common lines on both sides, so a step always makes progress.
            guard leftRange.count + rightRange.count > 0 else {
                assertionFailure("Inconsistent line diff")
                break
            }
            let hunk = DiffHunk(
                id: hunks.count,
                leftLineRange: leftRange,
                rightLineRange: rightRange,
                alignedRowRange: alignedRows.count..<(alignedRows.count + max(leftRange.count, rightRange.count)),
                leftLines: leftLines[leftRange].map { string(lb, $0) },
                rightLines: rightLines[rightRange].map { string(rb, $0) },
                kind: hunkKind(leftCount: leftRange.count, rightCount: rightRange.count)
            )
            for k in 0..<hunk.alignedRowRange.count {
                alignedRows.append(changedRow(k, leftRange, rightRange, hunkId: hunk.id))
            }
            appendWordDiffJobs(of: hunk, to: &wordDiffJobs, enabled: includeWordDiff)
            hunks.append(hunk)
            i = leftRange.upperBound
            j = rightRange.upperBound
        }

        applyWordHighlights(jobs: wordDiffJobs, to: &alignedRows, left: lb, leftLines: leftLines, right: rb, rightLines: rightLines)
        return DiffResult(
            hunks: hunks,
            alignedRows: alignedRows,
            additionsCount: hunks.reduce(0) { $0 + $1.rightLineRange.count },
            deletionsCount: hunks.reduce(0) { $0 + $1.leftLineRange.count }
        )
    }

    /// Line pairs of a modification that get intra-line (word) highlighting.
    private static func appendWordDiffJobs(of hunk: DiffHunk, to jobs: inout [(row: Int, left: Int, right: Int)], enabled: Bool) {
        guard enabled else { return }
        for k in 0..<min(hunk.leftLineRange.count, hunk.rightLineRange.count) {
            jobs.append((hunk.alignedRowRange.lowerBound + k, hunk.leftLineRange.lowerBound + k, hunk.rightLineRange.lowerBound + k))
        }
    }

    private static func applyWordHighlights(
        jobs: [(row: Int, left: Int, right: Int)],
        to rows: inout [AlignedDiffRow],
        left lb: UnsafeBufferPointer<UInt8>, leftLines: [Range<Int>],
        right rb: UnsafeBufferPointer<UInt8>, rightLines: [Range<Int>]
    ) {
        let highlights = computeWordHighlights(jobs: jobs, left: lb, leftLines: leftLines, right: rb, rightLines: rightLines)
        for (index, job) in jobs.enumerated() {
            rows[job.row].leftWordHighlights = highlights[index].0
            rows[job.row].rightWordHighlights = highlights[index].1
        }
    }

    /// Left line i and right line j are both unchanged (so they pair up as one row).
    private static func isCommonLine(_ i: Int, _ j: Int, removed: [Bool], inserted: [Bool]) -> Bool {
        return i < removed.count && j < inserted.count && !removed[i] && !inserted[j]
    }

    /// The next hunk starting at lines (i, j): every removed line on the left and inserted line
    /// on the right up to the next common line. Both ranges are empty at a common line.
    private static func changeRanges(from i: Int, _ j: Int, removed: [Bool], inserted: [Bool]) -> (Range<Int>, Range<Int>) {
        var leftEnd = i
        var rightEnd = j
        while leftEnd < removed.count && removed[leftEnd] { leftEnd += 1 }
        while rightEnd < inserted.count && inserted[rightEnd] { rightEnd += 1 }
        return (i..<leftEnd, j..<rightEnd)
    }

    /// Row `k` of a hunk: a deleted line on the left and/or an added line on the right, spacers elsewhere.
    private static func changedRow(_ k: Int, _ leftRange: Range<Int>, _ rightRange: Range<Int>, hunkId: Int) -> AlignedDiffRow {
        let hasLeft = k < leftRange.count
        let hasRight = k < rightRange.count
        return AlignedDiffRow(
            leftLineNumber: hasLeft ? leftRange.lowerBound + k + 1 : nil,
            leftKind: hasLeft ? .deletion : .spacer,
            rightLineNumber: hasRight ? rightRange.lowerBound + k + 1 : nil,
            rightKind: hasRight ? .addition : .spacer,
            hunkIndex: hunkId
        )
    }

    private static func hunkKind(leftCount: Int, rightCount: Int) -> HunkKind {
        if leftCount > 0 && rightCount > 0 { return .modification }
        return leftCount > 0 ? .deletion : .addition
    }

    /// Word diffs of independent line pairs, spread across all cores.
    private static func computeWordHighlights(
        jobs: [(row: Int, left: Int, right: Int)],
        left lb: UnsafeBufferPointer<UInt8>, leftLines: [Range<Int>],
        right rb: UnsafeBufferPointer<UInt8>, rightLines: [Range<Int>]
    ) -> [([WordHighlightSpan], [WordHighlightSpan])] {
        guard !jobs.isEmpty else { return [] }
        var output = [([WordHighlightSpan], [WordHighlightSpan])](repeating: ([], []), count: jobs.count)
        let chunkSize = 64
        let chunkCount = (jobs.count + chunkSize - 1) / chunkSize
        // A UTF-8 length over 3x the UTF-16 limit is over the limit for sure; the exact UTF-16
        // check happens in the word diff.
        let byteLimit = WordDiffEngine.maxLineLength * 3
        output.withUnsafeMutableBufferPointer { out in
            let outBase = out.baseAddress!
            let work: (Int) -> Void = { chunk in
                var leftUnits: [UInt16] = []
                var rightUnits: [UInt16] = []
                for index in (chunk * chunkSize)..<min(jobs.count, (chunk + 1) * chunkSize) {
                    let job = jobs[index]
                    let l = UnsafeBufferPointer(rebasing: lb[leftLines[job.left]])
                    let r = UnsafeBufferPointer(rebasing: rb[rightLines[job.right]])
                    // Over-long lines get no word spans; nor do byte-identical lines (cannot normally pair up, but be safe).
                    if l.count > byteLimit || r.count > byteLimit || bytesEqual(l, r) { continue }
                    leftUnits.removeAll(keepingCapacity: true)
                    rightUnits.removeAll(keepingCapacity: true)
                    TextBuffers.appendUTF16(fromUTF8: l, to: &leftUnits)
                    TextBuffers.appendUTF16(fromUTF8: r, to: &rightUnits)
                    let spans = leftUnits.withUnsafeBufferPointer { lu in
                        rightUnits.withUnsafeBufferPointer { ru in
                            WordDiffEngine.computeWordDiff(left: lu, right: ru)
                        }
                    }
                    (outBase + index).pointee = spans
                }
            }
            if chunkCount == 1 {
                work(0)
            } else {
                DispatchQueue.concurrentPerform(iterations: chunkCount, execute: work)
            }
        }
        return output
    }

    /// Applies a single hunk copy from source text into target text.
    ///
    /// The hunk is validated against the current texts first: if it no longer matches
    /// (stale diff, concurrent edit), both texts are returned unchanged. Never guesses.
    public static func applyHunk(
        _ hunk: DiffHunk,
        leftText: String,
        rightText: String,
        direction: MergeDirection
    ) -> (newLeftText: String, newRightText: String) {
        var leftLines = splitLines(leftText)
        var rightLines = splitLines(rightText)

        guard hunk.matches(leftLines, hunk.leftLineRange, hunk.leftLines),
              hunk.matches(rightLines, hunk.rightLineRange, hunk.rightLines) else {
            return (leftText, rightText)
        }

        switch direction {
        case .leftToRight:
            rightLines.replaceSubrange(hunk.rightLineRange, with: hunk.leftLines)
            return (leftText, joinLines(rightLines))

        case .rightToLeft:
            leftLines.replaceSubrange(hunk.leftLineRange, with: hunk.rightLines)
            return (joinLines(leftLines), rightText)
        }
    }
}

private extension DiffHunk {
    /// `lines[range]` exists and is byte-identical to `expected`.
    func matches(_ lines: [String], _ range: Range<Int>, _ expected: [String]) -> Bool {
        return range.lowerBound >= 0 && range.upperBound <= lines.count
            && DiffEngine.literallyEqual(Array(lines[range]), expected)
    }
}
