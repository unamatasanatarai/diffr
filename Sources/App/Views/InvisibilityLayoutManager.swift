import AppKit

public final class InvisibilityLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    public var showsInvisibles: Bool = false {
        didSet {
            guard showsInvisibles != oldValue else { return }
            firstTextView?.needsDisplay = true
        }
    }

    /// Per-row diff styling, indexed by aligned row (0-based).
    public var lineKinds: [DiffLineKind] = []

    /// Prefix-sum visual line offsets per aligned row (length `lineKinds.count + 1`).
    public var rowOffsets: [Int] = []

    /// Word-level highlight spans: alignedRowIndex (0-based) -> [WordHighlightSpan]
    public var lineWordHighlights: [Int: [WordHighlightSpan]] = [:]

    /// Line character ranges in textStorage, indexed by aligned row. Spacer rows hold `NSNotFound`.
    public var lineCharacterRanges: [NSRange] = []

    public override init() {
        super.init()
        delegate = self
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    // MARK: - Line breaking

    /// Only "\n" starts a new line, matching `DiffEngine.splitLines`. Other paragraph/line
    /// separators (lone CR, U+2028, U+2029, NEL, VT, FF) would otherwise create extra visual
    /// lines that the diff model does not know about and break row alignment.
    public func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldUse action: NSLayoutManager.ControlCharacterAction,
        forControlCharacterAt charIndex: Int
    ) -> NSLayoutManager.ControlCharacterAction {
        guard let storage = textStorage, charIndex < storage.length else { return action }
        switch storage.mutableString.character(at: charIndex) {
        case 0x0D, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
            return .zeroAdvancement
        default:
            return action
        }
    }

    // MARK: - Diff Backgrounds (called by DiffTextView before selection/glyphs are drawn)

    /// - Parameters:
    ///   - rowOriginY: y of aligned row 0 in view coordinates (the fixed row grid).
    ///   - containerOrigin: text container origin, for converting glyph rects to view coordinates.
    public func drawDiffBackground(in dirtyRect: NSRect, rowOriginY: CGFloat, containerOrigin origin: NSPoint, viewWidth: CGFloat) {
        guard let rows = visibleRowRange(
            in: dirtyRect,
            scrollOffset: DiffTheme.editorTextInsetY - rowOriginY,
            rowCount: lineKinds.count,
            rowOffsets: rowOffsets
        ) else { return }

        let fillWidth = max(viewWidth, dirtyRect.maxX)
        for rowIdx in rows where lineKinds[rowIdx] != .unchanged {
            let lineRect = NSRect(
                x: 0,
                y: rowTopY(forRow: rowIdx, rowOffsets: rowOffsets, originY: rowOriginY),
                width: fillWidth,
                height: rowHeight(forRow: rowIdx, rowOffsets: rowOffsets)
            )
            drawChangedRow(rowIdx, in: lineRect, dirtyRect: dirtyRect, containerOrigin: origin)
        }
    }

    private func drawChangedRow(_ rowIdx: Int, in lineRect: NSRect, dirtyRect: NSRect, containerOrigin origin: NSPoint) {
        let kind = lineKinds[rowIdx]
        guard kind != .spacer else {
            DiffTheme.drawSpacer(in: lineRect, dirtyRect: dirtyRect)
            return
        }
        let isAddition = kind == .addition
        (isAddition ? DiffTheme.additionBackground : DiffTheme.deletionBackground).setFill()
        lineRect.intersection(dirtyRect).fill()

        (isAddition ? DiffTheme.additionBorder : DiffTheme.deletionBorder).setFill()
        NSRect(x: 0, y: lineRect.origin.y, width: 3, height: lineRect.height).fill()

        (isAddition ? DiffTheme.additionWordHighlight : DiffTheme.deletionWordHighlight).setFill()
        drawWordHighlights(ofRow: rowIdx, containerOrigin: origin)
    }

    /// Word-level highlights inside a modified line, in the current fill color.
    private func drawWordHighlights(ofRow rowIdx: Int, containerOrigin origin: NSPoint) {
        guard let words = lineWordHighlights[rowIdx], let range = characterRange(ofRow: rowIdx) else { return }
        let storageLength = textStorage?.length ?? 0
        for wordSpan in words {
            let absolute = NSRange(location: range.location + wordSpan.range.location, length: wordSpan.range.length)
            if NSMaxRange(absolute) <= storageLength {
                fillWordHighlight(characterRange: absolute, containerOrigin: origin)
            }
        }
    }

    /// Character range of aligned row `rowIdx` in the text storage, or nil for spacer / unknown rows.
    private func characterRange(ofRow rowIdx: Int) -> NSRange? {
        guard rowIdx < lineCharacterRanges.count else { return nil }
        let range = lineCharacterRanges[rowIdx]
        return range.location == NSNotFound ? nil : range
    }

    private func fillWordHighlight(characterRange: NSRange, containerOrigin origin: NSPoint) {
        let glyphs = glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
        guard glyphs.length > 0, let container = textContainers.first else { return }
        let lineHeight = DiffTheme.editorLineHeight
        // Horizontal extent from glyph positions: enclosing rects of control glyphs
        // (e.g. a trailing "\r") stretch to the end of the line fragment.
        enumerateLineFragments(forGlyphRange: glyphs) { fragRect, _, _, fragGlyphRange, _ in
            let sub = NSIntersectionRange(glyphs, fragGlyphRange)
            guard sub.length > 0 else { return }
            let startX = self.location(forGlyphAt: sub.location).x
            let lastGlyph = NSMaxRange(sub) - 1
            let lastBounds = self.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: container)
            let endX = min(
                lastBounds.maxX - fragRect.minX,
                self.location(forGlyphAt: lastGlyph).x + 2 * DiffTheme.editorFont.maximumAdvancement.width
            )
            // Clamp vertically to the text line so paragraph spacing above the line is not tinted.
            let highlight = NSRect(
                x: origin.x + fragRect.minX + startX,
                y: origin.y + fragRect.maxY - lineHeight + 2,
                width: max(2, endX - startX), // zero-width chars stay visible
                height: lineHeight - 4
            )
            NSBezierPath(roundedRect: highlight, xRadius: 2, yRadius: 2).fill()
        }
    }

    // MARK: - Glyph Drawing (Invisibles)

    /// Marker drawn for an invisible character and its horizontal nudge; nil for visible characters.
    static func invisibleMarker(for ch: unichar, afterCR: Bool) -> (symbol: String, xNudge: CGFloat)? {
        switch ch {
        case 0x20: return ("·", 0)
        case 0x09: return ("→", 0)
        case 0x0A: return ("↵", afterCR ? 12 : 2)
        case 0x0D: return ("␍", 0)
        case 0xA0, 0x202F, 0x2007: return ("⍽", 0) // non-breaking spaces
        case 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0x0B, 0x0C, 0x85, 0x2028, 0x2029:
            return ("¦", -2) // zero-width / unusual separators: the classic "identical-looking" diff trap
        default:
            return nil
        }
    }

    public override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)

        guard showsInvisibles, let string = textStorage?.mutableString else { return }

        let charRange = self.characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let maxCharIndex = min(string.length, NSMaxRange(charRange))
        guard charRange.location < maxCharIndex else { return }

        for charIdx in charRange.location..<maxCharIndex {
            let afterCR = charIdx > 0 && string.character(at: charIdx - 1) == 0x0D
            if let marker = Self.invisibleMarker(for: string.character(at: charIdx), afterCR: afterCR) {
                drawInvisibleMarker(marker.symbol, xNudge: marker.xNudge, forCharacterAt: charIdx, origin: origin)
            }
        }
    }

    private static let invisibleAttributes: [NSAttributedString.Key: Any] = [
        .font: DiffTheme.editorFont,
        .foregroundColor: DiffTheme.invisibleCharacterColor
    ]

    private func drawInvisibleMarker(_ symbol: String, xNudge: CGFloat, forCharacterAt charIdx: Int, origin: NSPoint) {
        let glyphIdx = glyphIndexForCharacter(at: charIdx)
        guard glyphIdx < numberOfGlyphs else { return }
        let glyphLocation = location(forGlyphAt: glyphIdx)
        let lineRect = lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        // location(forGlyphAt:) is the baseline; NSString.draw(at:) takes the top-left in a flipped view.
        let point = NSPoint(
            x: origin.x + lineRect.origin.x + glyphLocation.x + xNudge,
            y: origin.y + lineRect.origin.y + glyphLocation.y - DiffTheme.editorFont.ascender
        )
        (symbol as NSString).draw(at: point, withAttributes: Self.invisibleAttributes)
    }
}

/// Text view that paints diff row backgrounds beneath the selection and the glyphs,
/// and lets the owner handle dropped files.
public final class DiffTextView: NSTextView {
    public var onFileDropped: ((URL) -> Void)?
    private var isHandlingFileDrop = false

    public override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        (layoutManager as? InvisibilityLayoutManager)?.drawDiffBackground(
            in: rect,
            rowOriginY: DiffTheme.editorTextInsetY,
            containerOrigin: textContainerOrigin,
            viewWidth: bounds.width
        )
    }

    // MARK: File drop

    private func droppedFileURL(_ info: NSDraggingInfo) -> URL? {
        guard onFileDropped != nil else { return nil }
        let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        return urls?.first
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if droppedFileURL(sender) != nil { return .copy }
        return super.draggingEntered(sender)
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if droppedFileURL(sender) != nil { return .copy }
        return super.draggingUpdated(sender)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // A URL only comes back while `onFileDropped` is set.
        guard let url = droppedFileURL(sender) else { return super.performDragOperation(sender) }
        isHandlingFileDrop = true
        onFileDropped?(url)
        return true
    }

    public override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if isHandlingFileDrop {
            isHandlingFileDrop = false
            return
        }
        super.concludeDragOperation(sender)
    }
}
