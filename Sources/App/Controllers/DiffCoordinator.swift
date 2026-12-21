import AppKit

public final class DiffCoordinator: NSObject {
    public let leftEditor: DiffEditorView
    public let rightEditor: DiffEditorView

    /// The latest applied diff. Only trust it for edits when `isDiffCurrent` is true.
    public private(set) var diffResult: DiffResult = .empty
    public var onDiffUpdated: ((DiffResult) -> Void)?

    public var leftCleanText: String { return leftEditor.text }
    public var rightCleanText: String { return rightEditor.text }

    private var debounceTimer: Timer?
    private let debounceInterval: TimeInterval = 0.10 // 100ms
    /// Bumped on every text change; a diff is only applied if computed for the current generation.
    private var textGeneration = 0
    private var computedGeneration = -1
    private var isComputingInBackground = false
    private let diffQueue = DispatchQueue(label: "Diffr.diff", qos: .userInitiated)

    public private(set) var activeHunkIndex: Int?
    private var hoveredHunkIndex: Int?
    private var lastLayoutLeftWidth: CGFloat = -1
    private var lastLayoutRightWidth: CGFloat = -1

    /// True when `diffResult` reflects exactly what is in both editors right now.
    public var isDiffCurrent: Bool { return computedGeneration == textGeneration }
    public var hasChanges: Bool { return !diffResult.hunks.isEmpty }

    public init(leftEditor: DiffEditorView, rightEditor: DiffEditorView) {
        self.leftEditor = leftEditor
        self.rightEditor = rightEditor
        super.init()
        setupBindings()
    }

    private func setupBindings() {
        for editor in [leftEditor, rightEditor] {
            editor.onTextChange = { [weak self] in
                guard let self = self else { return }
                self.textGeneration &+= 1
                self.syncDocumentSizes()
                self.scheduleDiffRecalculation(immediate: false)
            }
            editor.onHoverRow = { [weak self] row in
                self?.handleHoverAtRow(row)
            }
            editor.onLayout = { [weak self] in
                self?.handleEditorLayout()
            }
        }

        leftEditor.onMoveHunk = { [weak self] hunkIndex in
            self?.handleHunkMove(hunkIndex: hunkIndex, direction: .leftToRight)
        }
        rightEditor.onMoveHunk = { [weak self] hunkIndex in
            self?.handleHunkMove(hunkIndex: hunkIndex, direction: .rightToLeft)
        }
    }

    // MARK: - Hover & active hunk

    private func handleHoverAtRow(_ row: Int?) {
        guard let r = row, r >= 0 && r < diffResult.alignedRows.count else {
            setHoveredHunkIndex(nil)
            return
        }
        setHoveredHunkIndex(diffResult.alignedRows[r].hunkIndex)
    }

    private func setHoveredHunkIndex(_ index: Int?) {
        hoveredHunkIndex = index
        refreshHunkHighlight()
    }

    /// The hovered hunk wins; otherwise the active (navigated-to) hunk keeps its arrows visible.
    private func refreshHunkHighlight() {
        let shown = hoveredHunkIndex ?? activeHunkIndex
        leftEditor.gutterView.hoveredHunkIndex = shown
        rightEditor.gutterView.hoveredHunkIndex = shown
        leftEditor.setHoveredHunkIndex(shown)
        rightEditor.setHoveredHunkIndex(shown)
    }

    private func handleHunkMove(hunkIndex: Int, direction: MergeDirection) {
        // The arrow was positioned for the last applied diff. If text changed since,
        // the id may now name a different hunk: refresh instead of guessing.
        guard isDiffCurrent else {
            recalculateDiff()
            NSSound.beep()
            return
        }
        if let hunk = diffResult.hunk(withId: hunkIndex) {
            copyHunk(hunk, direction: direction)
        }
    }

    // MARK: - Change Navigation & Cursor Placement

    public func jumpToNextHunk() {
        ensureDiffCurrent()
        guard !diffResult.hunks.isEmpty else { return }
        let nextIdx: Int
        if let current = activeHunkIndex, let pos = diffResult.hunks.firstIndex(where: { $0.id == current }) {
            nextIdx = (pos + 1) % diffResult.hunks.count
        } else {
            nextIdx = 0
        }
        selectAndScrollToHunk(diffResult.hunks[nextIdx])
    }

    public func jumpToPreviousHunk() {
        ensureDiffCurrent()
        guard !diffResult.hunks.isEmpty else { return }
        let prevIdx: Int
        if let current = activeHunkIndex, let pos = diffResult.hunks.firstIndex(where: { $0.id == current }) {
            prevIdx = (pos - 1 + diffResult.hunks.count) % diffResult.hunks.count
        } else {
            prevIdx = diffResult.hunks.count - 1
        }
        selectAndScrollToHunk(diffResult.hunks[prevIdx])
    }

    public func selectAndScrollToHunk(_ hunk: DiffHunk) {
        activeHunkIndex = hunk.id
        hoveredHunkIndex = nil
        placeCursorAtHunk(hunk)
        scrollToHunk(hunk)
        refreshHunkHighlight()
    }

    private func placeCursorAtHunk(_ hunk: DiffHunk) {
        leftEditor.textView.setSelectedRange(NSRange(location: characterOffset(forLine: hunk.leftLineRange.lowerBound, in: leftEditor), length: 0))
        rightEditor.textView.setSelectedRange(NSRange(location: characterOffset(forLine: hunk.rightLineRange.lowerBound, in: rightEditor), length: 0))
    }

    /// UTF-16 offset of the start of a 0-based line (same line semantics as the diff model).
    private func characterOffset(forLine targetLine: Int, in editor: DiffEditorView) -> Int {
        let ranges = DiffEngine.lineRanges(in: editor.textStorage.mutableString)
        guard targetLine >= 0 else { return 0 }
        return targetLine < ranges.count ? ranges[targetLine].location : editor.textStorage.length
    }

    private func scrollToHunk(_ hunk: DiffHunk) {
        let rowY = rowTopY(forRow: hunk.alignedRowRange.lowerBound, rowOffsets: leftEditor.rowOffsets)
        let clip = leftEditor.scrollView.contentView
        let visibleHeight = clip.bounds.height
        let maxY = max(0, leftEditor.textView.frame.height - visibleHeight)
        let targetY = min(max(0, rowY - visibleHeight / 3.0), maxY)
        // The scroll coordinator mirrors this onto the right pane (find-bar aware).
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        leftEditor.scrollView.reflectScrolledClipView(clip)
    }

    // MARK: - Diff computation

    public func setInitialTexts(left: String, right: String) {
        leftEditor.text = left
        rightEditor.text = right
        recalculateDiff()
    }

    public func scheduleDiffRecalculation(immediate: Bool = false) {
        debounceTimer?.invalidate()
        debounceTimer = nil
        if immediate {
            recalculateDiff()
            return
        }
        let timer = Timer(timeInterval: debounceInterval, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.debounceTimer = nil
            self.startBackgroundDiff()
        }
        // .common so the diff keeps updating during scroll/drag tracking.
        RunLoop.main.add(timer, forMode: .common)
        debounceTimer = timer
    }

    /// Computes the diff off the main thread; the result is dropped if the text changed meanwhile.
    private func startBackgroundDiff() {
        guard !isDiffCurrent, !isComputingInBackground else { return }
        isComputingInBackground = true

        let generation = textGeneration
        // UTF-16 snapshots are a bulk memcpy; the UTF-8 transcode happens off the main thread.
        let leftUnits = DiffEngine.utf16Units(of: leftEditor.textStorage.mutableString)
        let rightUnits = DiffEngine.utf16Units(of: rightEditor.textStorage.mutableString)

        diffQueue.async { [weak self] in
            let result = DiffEngine.computeDiff(
                leftText: DiffEngine.nativeString(fromUTF16: leftUnits),
                rightText: DiffEngine.nativeString(fromUTF16: rightUnits),
                includeWordDiff: true
            )
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isComputingInBackground = false
                if generation == self.textGeneration {
                    if !self.isDiffCurrent {
                        self.apply(result, generation: generation)
                    }
                } else if self.debounceTimer == nil {
                    self.startBackgroundDiff()
                }
            }
        }
    }

    /// Synchronously brings the diff up to date (used before any action that edits by hunk).
    public func ensureDiffCurrent() {
        if !isDiffCurrent {
            recalculateDiff()
        }
    }

    public func recalculateDiff() {
        debounceTimer?.invalidate()
        debounceTimer = nil
        let generation = textGeneration
        let result = DiffEngine.computeDiff(
            leftText: leftEditor.diffText,
            rightText: rightEditor.diffText,
            includeWordDiff: true
        )
        apply(result, generation: generation)
    }

    private func apply(_ result: DiffResult, generation: Int) {
        diffResult = result
        computedGeneration = generation
        leftEditor.estimatedMaxColumns = result.leftMaxColumns
        rightEditor.estimatedMaxColumns = result.rightMaxColumns
        leftEditor.diffedLineCount = leftEditor.lineCount
        rightEditor.diffedLineCount = rightEditor.lineCount
        if let active = activeHunkIndex, result.hunk(withId: active) == nil {
            activeHunkIndex = nil
        }

        let leftLineRanges = DiffEngine.lineRanges(in: leftEditor.textStorage.mutableString)
        let rightLineRanges = DiffEngine.lineRanges(in: rightEditor.textStorage.mutableString)

        // Align real lines via paragraph spacing (including wrapped line height matching)
        applyRowLayout(leftLineRanges: leftLineRanges, rightLineRanges: rightLineRanges)

        let left = Self.sideRows(of: result.alignedRows, side: .left, lineRanges: leftLineRanges)
        let right = Self.sideRows(of: result.alignedRows, side: .right, lineRanges: rightLineRanges)

        leftEditor.layoutManager.lineKinds = left.kinds
        leftEditor.layoutManager.lineCharacterRanges = left.charRanges
        leftEditor.layoutManager.lineWordHighlights = left.words

        rightEditor.layoutManager.lineKinds = right.kinds
        rightEditor.layoutManager.lineCharacterRanges = right.charRanges
        rightEditor.layoutManager.lineWordHighlights = right.words

        let leftRowInfos = left.infos
        let rightRowInfos = right.infos
        leftEditor.gutterView.rowInfos = leftRowInfos
        leftEditor.actionMarginView?.rowInfos = leftRowInfos
        rightEditor.gutterView.rowInfos = rightRowInfos
        rightEditor.actionMarginView?.rowInfos = rightRowInfos

        let maxLeft = leftRowInfos.compactMap { $0.lineNumber }.max() ?? 1
        let maxRight = rightRowInfos.compactMap { $0.lineNumber }.max() ?? 1
        let maxLine = max(maxLeft, maxRight, 1)
        leftEditor.gutterView.currentMaxLineNumber = maxLine
        rightEditor.gutterView.currentMaxLineNumber = maxLine
        let commonGutterWidth = LineNumberRulerView.requiredWidth(forMaxLineNumber: maxLine)
        leftEditor.setGutterWidth(commonGutterWidth)
        rightEditor.setGutterWidth(commonGutterWidth)

        syncDocumentSizes()

        leftEditor.textView.needsDisplay = true
        rightEditor.textView.needsDisplay = true


        leftEditor.allHunks = result.hunks
        rightEditor.allHunks = result.hunks
        refreshHunkHighlight()

        onDiffUpdated?(result)
    }

    /// One side of the aligned rows: row kinds, character ranges (`NSNotFound` for spacers),
    /// word highlights by row, and gutter infos.
    private static func sideRows(
        of rows: [AlignedDiffRow],
        side: EditorSide,
        lineRanges: [NSRange]
    ) -> (kinds: [DiffLineKind], charRanges: [NSRange], words: [Int: [WordHighlightSpan]], infos: [RulerRowInfo]) {
        var kinds: [DiffLineKind] = []
        var charRanges: [NSRange] = []
        var words: [Int: [WordHighlightSpan]] = [:]
        var infos: [RulerRowInfo] = []
        kinds.reserveCapacity(rows.count)
        charRanges.reserveCapacity(rows.count)
        infos.reserveCapacity(rows.count)

        let notFound = NSRange(location: NSNotFound, length: 0)
        var realLineIdx = 0
        for (rowIdx, row) in rows.enumerated() {
            let (lineNumber, kind, highlights) = side == .left
                ? (row.leftLineNumber, row.leftKind, row.leftWordHighlights)
                : (row.rightLineNumber, row.rightKind, row.rightWordHighlights)
            kinds.append(kind)
            infos.append(RulerRowInfo(lineNumber: lineNumber, kind: kind, hunkIndex: row.hunkIndex))
            guard kind != .spacer else {
                charRanges.append(notFound)
                continue
            }
            charRanges.append(realLineIdx < lineRanges.count ? lineRanges[realLineIdx] : notFound)
            if !highlights.isEmpty {
                words[rowIdx] = highlights
            }
            realLineIdx += 1
        }
        return (kinds, charRanges, words, infos)
    }

    private func handleEditorLayout() {
        syncDocumentSizes()
        guard isWordWrapEnabled, isDiffCurrent else { return }
        let leftW = leftEditor.usableWrapWidth
        let rightW = rightEditor.usableWrapWidth
        if leftW != lastLayoutLeftWidth || rightW != lastLayoutRightWidth {
            let leftLineRanges = DiffEngine.lineRanges(in: leftEditor.textStorage.mutableString)
            let rightLineRanges = DiffEngine.lineRanges(in: rightEditor.textStorage.mutableString)
            applyRowLayout(leftLineRanges: leftLineRanges, rightLineRanges: rightLineRanges)
            refreshHunkHighlight()
        }
    }

    private func applyRowLayout(leftLineRanges: [NSRange], rightLineRanges: [NSRange]) {
        lastLayoutLeftWidth = leftEditor.usableWrapWidth
        lastLayoutRightWidth = rightEditor.usableWrapWidth

        let leftVisualCounts = leftLineRanges.map { leftEditor.visualLineCount(forLineRange: $0) }
        let rightVisualCounts = rightLineRanges.map { rightEditor.visualLineCount(forLineRange: $0) }

        var rowOffsets: [Int] = []
        rowOffsets.reserveCapacity(diffResult.alignedRows.count + 1)
        rowOffsets.append(0)

        var leftIdx = 0
        var rightIdx = 0
        var leftLineRows: [Int] = []
        var rightLineRows: [Int] = []
        leftLineRows.reserveCapacity(leftLineRanges.count)
        rightLineRows.reserveCapacity(rightLineRanges.count)

        var totalVisual = 0
        for (rowIdx, row) in diffResult.alignedRows.enumerated() {
            let leftVisual: Int
            if row.leftKind != .spacer {
                leftLineRows.append(rowIdx)
                leftVisual = leftIdx < leftVisualCounts.count ? leftVisualCounts[leftIdx] : 1
                leftIdx += 1
            } else {
                leftVisual = 1
            }
            let rightVisual: Int
            if row.rightKind != .spacer {
                rightLineRows.append(rowIdx)
                rightVisual = rightIdx < rightVisualCounts.count ? rightVisualCounts[rightIdx] : 1
                rightIdx += 1
            } else {
                rightVisual = 1
            }
            totalVisual += max(leftVisual, rightVisual, 1)
            rowOffsets.append(totalVisual)
        }

        leftEditor.setRowOffsets(rowOffsets)
        rightEditor.setRowOffsets(rowOffsets)

        applyParagraphSpacings(
            to: leftEditor,
            lineRanges: leftLineRanges,
            lineRows: leftLineRows,
            visualCounts: leftVisualCounts,
            rowOffsets: rowOffsets
        )
        applyParagraphSpacings(
            to: rightEditor,
            lineRanges: rightLineRanges,
            lineRows: rightLineRows,
            visualCounts: rightVisualCounts,
            rowOffsets: rowOffsets
        )
        syncDocumentSizes()
    }

    /// Gives both documents the same height (and width when unwrapped) so scrolling stays in lockstep.
    public func syncDocumentSizes() {
        let rows = diffResult.alignedRows.count
        let leftSize = leftEditor.naturalDocumentSize(rowCount: rows)
        let rightSize = rightEditor.naturalDocumentSize(rowCount: rows)
        let commonHeight = max(leftSize.height, rightSize.height)
        if leftEditor.isWordWrapEnabled || rightEditor.isWordWrapEnabled {
            leftEditor.setDocumentSize(NSSize(width: leftSize.width, height: commonHeight))
            rightEditor.setDocumentSize(NSSize(width: rightSize.width, height: commonHeight))
        } else {
            let common = NSSize(width: max(leftSize.width, rightSize.width), height: commonHeight)
            leftEditor.setDocumentSize(common)
            rightEditor.setDocumentSize(common)
        }
    }

    /// Inserts spacer gaps above lines via `paragraphSpacingBefore`. Only lines whose spacing
    /// actually changed are touched, so typing in a large file does not re-layout the whole document.
    private func applyParagraphSpacings(
        to editor: DiffEditorView,
        lineRanges: [NSRange],
        lineRows: [Int],
        visualCounts: [Int],
        rowOffsets: [Int]
    ) {
        let storage = editor.textStorage
        guard storage.length > 0 else {
            editor.setLeadingSpacerRows(0)
            return
        }

        // TextKit ignores spacing before the first paragraph: offset it via the container inset.
        editor.setLeadingSpacerRows(lineRows.first.map { Self.visualStart(ofRow: $0, rowOffsets: rowOffsets) } ?? 0)

        var isEditing = false
        for (i, range) in lineRanges.enumerated() where range.length > 0 {
            let rows = Self.spacingRows(beforeLine: i, lineRows: lineRows, visualCounts: visualCounts, rowOffsets: rowOffsets)
            let wanted = CGFloat(rows) * DiffTheme.editorLineHeight
            guard !Self.hasEditorParagraphStyle(storage, at: range.location, spacingBefore: wanted, in: editor) else { continue }
            if !isEditing {
                storage.beginEditing()
                isEditing = true
            }
            storage.addAttribute(.paragraphStyle, value: editor.makeEditorParagraphStyle(spacingBefore: wanted), range: range)
        }
        if isEditing {
            storage.endEditing()
        }
    }

    /// First visual line of aligned row `row` (rows past the offsets count one visual line each).
    private static func visualStart(ofRow row: Int, rowOffsets: [Int]) -> Int {
        return row < rowOffsets.count ? rowOffsets[row] : row
    }

    /// Blank visual rows needed before real line `i` so it starts on its aligned row.
    private static func spacingRows(beforeLine i: Int, lineRows: [Int], visualCounts: [Int], rowOffsets: [Int]) -> Int {
        guard i > 0 && i < lineRows.count else { return 0 }
        let prevVisual = (i - 1) < visualCounts.count ? visualCounts[i - 1] : 1
        let naturalEnd = visualStart(ofRow: lineRows[i - 1], rowOffsets: rowOffsets) + prevVisual
        return max(0, visualStart(ofRow: lineRows[i], rowOffsets: rowOffsets) - naturalEnd)
    }

    /// The paragraph at `location` already has the editor's style with `spacingBefore`.
    private static func hasEditorParagraphStyle(_ storage: NSTextStorage, at location: Int, spacingBefore: CGFloat, in editor: DiffEditorView) -> Bool {
        guard let current = storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle else {
            return false
        }
        let lineHeight = DiffTheme.editorLineHeight
        let breakMode: NSLineBreakMode = editor.isWordWrapEnabled ? .byWordWrapping : .byClipping
        return current.paragraphSpacingBefore == spacingBefore
            && current.minimumLineHeight == lineHeight
            && current.maximumLineHeight == lineHeight
            && current.lineBreakMode == breakMode
    }

    // MARK: - Copying changes

    private func targetEditor(for direction: MergeDirection) -> DiffEditorView {
        return direction == .leftToRight ? rightEditor : leftEditor
    }

    public func copyAll(direction: MergeDirection) {
        let source = direction == .leftToRight ? leftEditor : rightEditor
        let name = direction == .leftToRight ? "Copy All to Right" : "Copy All to Left"
        targetEditor(for: direction).replaceText(with: source.text, actionName: name)
        recalculateDiff()
    }

    public func copyHunk(_ hunk: DiffHunk, direction: MergeDirection) {
        ensureDiffCurrent()
        // Only act on a hunk that is part of the diff of the text as it is right now.
        guard let current = diffResult.hunk(withId: hunk.id), current == hunk else {
            NSSound.beep()
            return
        }

        let outcome = DiffEngine.applyHunk(
            current,
            leftText: leftEditor.diffText,
            rightText: rightEditor.diffText,
            direction: direction
        )
        let name = direction == .leftToRight ? "Copy Change to Right" : "Copy Change to Left"
        switch direction {
        case .leftToRight:
            rightEditor.replaceText(with: outcome.newRightText, actionName: name)
        case .rightToLeft:
            leftEditor.replaceText(with: outcome.newLeftText, actionName: name)
        }
        recalculateDiff()
    }

    /// Keyboard/menu variant: copies the active hunk (or the one at the cursor), then moves on to the next.
    public func copyCurrentHunk(direction: MergeDirection, focusedEditor: DiffEditorView?) {
        ensureDiffCurrent()
        guard let hunk = hunkForCommand(focusedEditor: focusedEditor),
              let position = diffResult.hunks.firstIndex(of: hunk) else {
            NSSound.beep()
            return
        }
        copyHunk(hunk, direction: direction)
        if diffResult.hunks.isEmpty {
            activeHunkIndex = nil
            refreshHunkHighlight()
        } else {
            selectAndScrollToHunk(diffResult.hunks[min(position, diffResult.hunks.count - 1)])
        }
    }

    private func hunkForCommand(focusedEditor: DiffEditorView?) -> DiffHunk? {
        if let active = activeHunkIndex, let hunk = diffResult.hunk(withId: active) {
            return hunk
        }
        guard let editor = focusedEditor else { return nil }
        let caret = editor.textView.selectedRange().location
        let ranges = DiffEngine.lineRanges(in: editor.textStorage.mutableString)
        var line = ranges.count
        for (idx, range) in ranges.enumerated() where caret < NSMaxRange(range) || (caret == NSMaxRange(range) && idx == ranges.count - 1) {
            line = idx
            break
        }
        let isLeft = (editor === leftEditor)
        return diffResult.hunks.first { hunk in
            let range = isLeft ? hunk.leftLineRange : hunk.rightLineRange
            return range.contains(line) || (range.isEmpty && range.lowerBound == line)
        }
    }

    public func clearAll() {
        let undoManager = leftEditor.textView.undoManager
        undoManager?.beginUndoGrouping()
        leftEditor.replaceText(with: "", actionName: nil)
        rightEditor.replaceText(with: "", actionName: nil)
        undoManager?.setActionName("Clear")
        undoManager?.endUndoGrouping()
        activeHunkIndex = nil
        hoveredHunkIndex = nil
        recalculateDiff()
    }

    /// Swaps the text of both panes as a single undoable step.
    public func flipSides() {
        let leftText = leftEditor.text
        let rightText = rightEditor.text
        let undoManager = leftEditor.textView.undoManager
        undoManager?.beginUndoGrouping()
        leftEditor.replaceText(with: rightText, actionName: nil)
        rightEditor.replaceText(with: leftText, actionName: nil)
        undoManager?.setActionName("Flip Sides")
        undoManager?.endUndoGrouping()
        activeHunkIndex = nil
        hoveredHunkIndex = nil
        recalculateDiff()
    }

    /// Replaces one pane's contents (e.g. from an opened file) as a single undoable step.
    public func loadText(_ text: String, into side: EditorSide) {
        let editor = (side == .left) ? leftEditor : rightEditor
        editor.replaceText(with: text, actionName: "Open File")
        activeHunkIndex = nil
        recalculateDiff()
    }

    public var isWordWrapEnabled: Bool {
        return leftEditor.isWordWrapEnabled && rightEditor.isWordWrapEnabled
    }

    public func setWordWrap(_ enabled: Bool) {
        leftEditor.isWordWrapEnabled = enabled
        rightEditor.isWordWrapEnabled = enabled
        if isDiffCurrent {
            let leftLineRanges = DiffEngine.lineRanges(in: leftEditor.textStorage.mutableString)
            let rightLineRanges = DiffEngine.lineRanges(in: rightEditor.textStorage.mutableString)
            applyRowLayout(leftLineRanges: leftLineRanges, rightLineRanges: rightLineRanges)
            leftEditor.textView.needsDisplay = true
            rightEditor.textView.needsDisplay = true
            refreshHunkHighlight()
        } else {
            recalculateDiff()
        }
    }

    public func setShowsInvisibles(_ shows: Bool) {
        leftEditor.layoutManager.showsInvisibles = shows
        rightEditor.layoutManager.showsInvisibles = shows
    }
}
