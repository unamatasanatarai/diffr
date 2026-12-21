import AppKit

/// Row geometry helpers and offscreen drawing of the diff views (bitmaps only, no windows on screen).
public enum ViewRenderingTests {
    private static let rowH = Int(DiffTheme.editorLineHeight)
    private static let insetY = Int(DiffTheme.editorTextInsetY)

    /// Renders `view` into a bitmap the way AppKit would, without putting it on screen.
    private static func snapshot(_ view: NSView) throws -> NSBitmapImageRep {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw TestFailure(message: "No bitmap for \(type(of: view))", location: #fileID)
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// RGBA of the pixel at view point (x, y) (top-left origin, like the flipped views under test).
    private static func pixel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int, viewWidth: CGFloat) -> [Int] {
        let scale = CGFloat(rep.pixelsWide) / viewWidth
        var samples = [Int](repeating: 0, count: rep.samplesPerPixel)
        rep.getPixel(&samples, atX: Int(CGFloat(x) * scale), y: Int(CGFloat(y) * scale))
        return samples
    }

    /// y in the middle of aligned row `row` when every row is one visual line.
    private static func midY(ofRow row: Int) -> Int {
        return insetY + row * rowH + rowH / 2
    }

    private static func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView) -> NSEvent {
        return NSEvent.mouseEvent(
            with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        )!
    }

    public static func run(testRunner: (String, () throws -> Void) -> Void) {
        // MARK: Row geometry

        testRunner("alignedRowIndex maps visual rows through prefix-sum offsets and rejects out-of-range rows") {
            let offsets = [0, 2, 3, 6] // row 0: 2 visual lines, row 1: 1, row 2: 3
            try expect(alignedRowIndex(forVisualRow: 0, rowOffsets: offsets, rowCount: 3) == 0)
            try expect(alignedRowIndex(forVisualRow: 1, rowOffsets: offsets, rowCount: 3) == 0)
            try expect(alignedRowIndex(forVisualRow: 2, rowOffsets: offsets, rowCount: 3) == 1)
            try expect(alignedRowIndex(forVisualRow: 5, rowOffsets: offsets, rowCount: 3) == 2)
            try expect(alignedRowIndex(forVisualRow: 6, rowOffsets: offsets, rowCount: 3) == nil, "Past the last visual row")
            try expect(alignedRowIndex(forVisualRow: -1, rowOffsets: offsets, rowCount: 3) == nil)
            try expect(alignedRowIndex(forVisualRow: 0, rowOffsets: [1, 2], rowCount: 1) == nil, "Before the first row's start")
            try expect(alignedRowIndex(forVisualRow: 0, rowOffsets: offsets, rowCount: 0) == nil, "No rows")
            // Offsets that do not match the row count: one visual line per row.
            try expect(alignedRowIndex(forVisualRow: 1, rowOffsets: [], rowCount: 3) == 1)
            try expect(alignedRowIndex(forVisualRow: 3, rowOffsets: [], rowCount: 3) == nil)
        }

        testRunner("lastIndex(in:notAbove:) is an upper-bound binary search") {
            try expect(lastIndex(in: [], notAbove: 5) == -1)
            try expect(lastIndex(in: [0, 2, 2, 7], notAbove: 2) == 2)
            try expect(lastIndex(in: [0, 2, 2, 7], notAbove: 100) == 3)
            try expect(lastIndex(in: [3], notAbove: 1) == -1)
        }

        testRunner("rowHeight and rowTopY follow wrapped row offsets, one line per row otherwise") {
            let lh = DiffTheme.editorLineHeight
            try expect(rowHeight(forRow: 0, rowOffsets: [0, 3, 4]) == 3 * lh)
            try expect(rowHeight(forRow: 1, rowOffsets: [0, 3, 4]) == lh)
            try expect(rowHeight(forRow: 1, rowOffsets: [0, 3, 3]) == lh, "Empty rows still get one line")
            try expect(rowHeight(forRow: 2, rowOffsets: [0, 3, 4]) == lh, "Past the offsets")
            try expect(rowHeight(forRow: -1, rowOffsets: [0, 3, 4]) == lh)
            try expect(rowTopY(forRow: 1, rowOffsets: [0, 3, 4], originY: 0) == 3 * lh)
            try expect(rowTopY(forRow: 5, rowOffsets: [], originY: 0) == 5 * lh)
        }

        testRunner("visibleRowRange covers the rows intersecting a rect, with and without wrap offsets") {
            let lh = DiffTheme.editorLineHeight
            let inset = DiffTheme.editorTextInsetY
            let firstTwo = NSRect(x: 0, y: inset, width: 10, height: lh * 2 - 1)
            // The range rounds outwards, so it includes the row the rect's bottom edge touches.
            try expect(visibleRowRange(in: firstTwo, scrollOffset: 0, rowCount: 10) == 0...2)
            try expect(visibleRowRange(in: firstTwo, scrollOffset: lh * 3, rowCount: 10) == 3...5, "Scrolled down three rows")
            try expect(visibleRowRange(in: firstTwo, scrollOffset: lh * 8, rowCount: 10) == 8...9, "Clamped to the last row")
            try expect(visibleRowRange(in: firstTwo, scrollOffset: 0, rowCount: 0) == nil)
            try expect(visibleRowRange(in: firstTwo, scrollOffset: lh * 20, rowCount: 10) == nil, "Below the last row")
            // Row 0 spans visual lines 0-3: the first two visual lines are all row 0.
            try expect(visibleRowRange(in: firstTwo, scrollOffset: 0, rowCount: 2, rowOffsets: [0, 4, 5]) == 0...0)
            let all = NSRect(x: 0, y: 0, width: 10, height: lh * 50)
            try expect(visibleRowRange(in: all, scrollOffset: 0, rowCount: 2, rowOffsets: [0, 4, 5]) == 0...1)
            try expect(visibleRowRange(in: firstTwo, scrollOffset: lh * 9, rowCount: 2, rowOffsets: [0, 4, 5]) == nil)
        }

        testRunner("rowIndex maps a y position to its row, honouring scroll and wrap offsets") {
            let lh = DiffTheme.editorLineHeight
            let inset = DiffTheme.editorTextInsetY
            try expect(rowIndex(atY: inset + lh * 2 + 1, scrollOffset: 0) == 2)
            try expect(rowIndex(atY: inset + 1, scrollOffset: lh) == 1)
            try expect(rowIndex(atY: inset - 1, scrollOffset: 0) == nil, "Above the first row")
            try expect(rowIndex(atY: inset + lh * 2 + 1, scrollOffset: 0, rowOffsets: [0, 3, 4], rowCount: 2) == 0)
            try expect(rowIndex(atY: inset + lh * 3 + 1, scrollOffset: 0, rowOffsets: [0, 3, 4], rowCount: 2) == 1)
        }

        // MARK: Line-number gutter

        testRunner("Gutter tints changed rows on their own side only, and hatches spacer rows") {
            let rows = [
                RulerRowInfo(lineNumber: 1, kind: .deletion, hunkIndex: 0),
                RulerRowInfo(lineNumber: 2, kind: .unchanged, hunkIndex: nil),
                RulerRowInfo(lineNumber: nil, kind: .spacer, hunkIndex: 0),
                RulerRowInfo(lineNumber: 3, kind: .addition, hunkIndex: 1)
            ]
            for side in EditorSide.allCases {
                let ruler = LineNumberRulerView(side: side)
                ruler.frame = NSRect(x: 0, y: 0, width: 60, height: 120)
                ruler.rowInfos = rows
                let snap = try snapshot(ruler)
                let px = { (row: Int) in pixel(snap, 3, midY(ofRow: row), viewWidth: 60) }
                let unchanged = px(1)
                let tintedRow = side == .left ? 0 : 3
                let plainRow = side == .left ? 3 : 0
                try expect(px(tintedRow) != unchanged, "\(side): own change must be tinted")
                try expect(px(plainRow) == unchanged, "\(side): the other side's change must not be tinted")
                let spacerRow = (0..<20).map { pixel(snap, $0, midY(ofRow: 2), viewWidth: 60) }
                try expect(spacerRow.contains { $0 != unchanged }, "\(side): spacer rows are hatched")
            }
        }

        testRunner("Gutter tints every visual line of a wrapped row, and draws a placeholder row when empty") {
            let ruler = LineNumberRulerView(side: .left)
            ruler.frame = NSRect(x: 0, y: 0, width: 60, height: 120)
            ruler.rowInfos = [
                RulerRowInfo(lineNumber: 1, kind: .deletion, hunkIndex: 0),
                RulerRowInfo(lineNumber: 2, kind: .unchanged, hunkIndex: nil)
            ]
            ruler.rowOffsets = [0, 2, 3]
            let snap = try snapshot(ruler)
            try expect(pixel(snap, 3, midY(ofRow: 1), viewWidth: 60) == pixel(snap, 3, midY(ofRow: 0), viewWidth: 60),
                       "Second visual line of the wrapped deletion is tinted too")
            try expect(pixel(snap, 3, midY(ofRow: 2), viewWidth: 60) != pixel(snap, 3, midY(ofRow: 0), viewWidth: 60))

            let empty = LineNumberRulerView(side: .right)
            empty.frame = NSRect(x: 0, y: 0, width: 60, height: 40)
            _ = try snapshot(empty)
        }

        testRunner("Hovering the gutter reports the row and its hunk; leaving clears them") {
            let ruler = LineNumberRulerView(side: .left)
            ruler.frame = NSRect(x: 0, y: 0, width: 60, height: 120)
            ruler.rowInfos = [
                RulerRowInfo(lineNumber: 1, kind: .unchanged, hunkIndex: nil),
                RulerRowInfo(lineNumber: 2, kind: .deletion, hunkIndex: 4)
            ]
            var hovered: [Int?] = []
            ruler.onHoverRow = { hovered.append($0) }

            ruler.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 5, y: midY(ofRow: 1)), in: ruler))
            try expect(ruler.hoveredHunkIndex == 4 && hovered.last == 1, "Hunk row: \(hovered)")
            ruler.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 5, y: midY(ofRow: 0)), in: ruler))
            try expect(ruler.hoveredHunkIndex == nil && hovered.last == .some(nil), "Unchanged row has no hunk")
            ruler.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 5, y: midY(ofRow: 1)), in: ruler))
            ruler.mouseExited(with: mouseEvent(.mouseMoved, at: .zero, in: ruler))
            try expect(ruler.hoveredHunkIndex == nil && hovered.last == .some(nil))
        }

        // MARK: Action margin

        testRunner("Action margin tints its side's changes, hatches spacers, and reports the hovered row") {
            let rows = [
                RulerRowInfo(lineNumber: 1, kind: .deletion, hunkIndex: 0),
                RulerRowInfo(lineNumber: 2, kind: .unchanged, hunkIndex: nil),
                RulerRowInfo(lineNumber: nil, kind: .spacer, hunkIndex: 0),
                RulerRowInfo(lineNumber: 3, kind: .addition, hunkIndex: 1)
            ]
            for side in EditorSide.allCases {
                let margin = DiffActionMarginView(frame: NSRect(x: 0, y: 0, width: DiffActionMarginView.width, height: 120))
                margin.side = side
                margin.rowInfos = rows
                let snap = try snapshot(margin)
                let width = DiffActionMarginView.width
                let px = { (row: Int) in pixel(snap, 3, midY(ofRow: row), viewWidth: width) }
                let unchanged = px(1)
                try expect(px(side == .left ? 0 : 3) != unchanged, "\(side): own change must be tinted")
                try expect(px(side == .left ? 3 : 0) == unchanged, "\(side): other side's change stays plain")
                let spacerRow = (0..<Int(width)).map { pixel(snap, $0, midY(ofRow: 2), viewWidth: width) }
                try expect(spacerRow.contains { $0 != unchanged }, "\(side): spacer rows are hatched")

                var hovered: [Int?] = []
                margin.onHoverRow = { hovered.append($0) }
                margin.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 5, y: midY(ofRow: 3)), in: margin))
                margin.mouseMoved(with: mouseEvent(.mouseMoved, at: NSPoint(x: 5, y: midY(ofRow: 4)), in: margin))
                try expect(hovered == [3, nil], "\(side): \(hovered)")
            }
        }

        // MARK: Text view backgrounds and invisibles

        testRunner("Text view paints change backgrounds, word highlights and spacers beneath the text") {
            let left = DiffEditorView(side: .left)
            let right = DiffEditorView(side: .right)
            left.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            right.frame = left.frame
            let coord = DiffCoordinator(leftEditor: left, rightEditor: right)
            coord.setInitialTexts(left: "same\nold word here\nsame\nonly left\n", right: "same\nnew word here\nsame\n")
            left.layoutSubtreeIfNeeded()
            right.layoutSubtreeIfNeeded()
            try expect(!left.layoutManager.lineWordHighlights.isEmpty, "Modified line must carry word highlights")

            for editor in [left, right] {
                let textView = editor.textView
                let snap = try snapshot(textView)
                let width = textView.bounds.width
                let x = Int(width) - 5 // right of the text: background only
                let unchanged = pixel(snap, x, midY(ofRow: 0), viewWidth: width)
                try expect(pixel(snap, x, midY(ofRow: 1), viewWidth: width) != unchanged, "\(editor.side): changed row is tinted")
                try expect(pixel(snap, 1, midY(ofRow: 1), viewWidth: width) != pixel(snap, x, midY(ofRow: 1), viewWidth: width),
                           "\(editor.side): changed row has a left border")
            }
            // Left row 3 is a deletion; the right pane shows a hatched spacer there.
            let snap = try snapshot(right.textView)
            let width = right.textView.bounds.width
            let plain = pixel(snap, Int(width) - 5, midY(ofRow: 0), viewWidth: width)
            let spacerRow = (0..<60).map { pixel(snap, Int(width) - 70 + $0, midY(ofRow: 3), viewWidth: width) }
            try expect(spacerRow.contains { $0 != plain }, "Spacer row is hatched")
        }

        testRunner("Show invisibles draws markers for spaces, tabs, CR, NBSP and zero-width characters") {
            let left = DiffEditorView(side: .left)
            let right = DiffEditorView(side: .right)
            left.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
            right.frame = left.frame
            let coord = DiffCoordinator(leftEditor: left, rightEditor: right)
            let text = "a b\tc\r\nd\u{00A0}e\u{200B}f\n"
            coord.setInitialTexts(left: text, right: text)
            left.layoutSubtreeIfNeeded()
            let hidden = try snapshot(left.textView)
            coord.setShowsInvisibles(true)
            let shown = try snapshot(left.textView)
            try expect(hidden.bitmapData.map { Data(bytes: $0, count: hidden.bytesPerPlane) }
                       != shown.bitmapData.map { Data(bytes: $0, count: shown.bytesPerPlane) },
                       "Turning invisibles on must change what is drawn")
        }

        testRunner("Invisible markers: one symbol per kind of hidden character, nothing for visible text") {
            let marker = InvisibilityLayoutManager.invisibleMarker
            try expect(marker(0x20, false)?.symbol == "·")
            try expect(marker(0x09, false)?.symbol == "→")
            try expect(marker(0x0A, false)?.xNudge == 2 && marker(0x0A, true)?.xNudge == 12, "↵ moves right after a ␍")
            try expect(marker(0x0D, false)?.symbol == "␍")
            try expect(marker(0xA0, false)?.symbol == "⍽" && marker(0x202F, false)?.symbol == "⍽")
            try expect(marker(0x200B, false)?.symbol == "¦" && marker(0xFEFF, false)?.symbol == "¦" && marker(0x2028, false)?.symbol == "¦")
            try expect(marker(0x61, false) == nil)
        }

        // MARK: Buttons

        testRunner("Hunk arrow draws differently while hovered") {
            let button = HunkActionButton(frame: NSRect(x: 0, y: 0, width: 24, height: 22))
            let idle = try snapshot(button)
            button.mouseEntered(with: mouseEvent(.mouseMoved, at: .zero, in: button))
            let hovered = try snapshot(button)
            button.mouseExited(with: mouseEvent(.mouseMoved, at: .zero, in: button))
            try expect(idle.bitmapData.map { Data(bytes: $0, count: idle.bytesPerPlane) }
                       != hovered.bitmapData.map { Data(bytes: $0, count: hovered.bytesPerPlane) }, "Hover adds the accent disc")
            button.title = "⬅"
            _ = try snapshot(button)
        }

        testRunner("Pill button colors: disabled, pressed, hovered, active toggle and resting states") {
            let button = ModernPillButton(symbol: "chevron.up", accessibilityLabel: "Test", isToggle: true, target: nil, action: nil)
            try expect(button.stateColors(isDark: false) == (.clear, .secondaryLabelColor), "Resting")
            button.accentTintWhenActive = true
            button.state = .on
            try expect(button.stateColors(isDark: false) == (.clear, .labelColor), "Active toggle: bright glyph, no plate")
            button.isHovered = true
            try expect(button.stateColors(isDark: true).fill != .clear && button.stateColors(isDark: true).tint == .labelColor)
            button.isPressed = true
            try expect(button.stateColors(isDark: false).fill != button.stateColors(isDark: true).fill, "Plate depends on appearance")
            button.isEnabled = false
            try expect(button.stateColors(isDark: false).fill == .clear && !button.isHovered, "Disabling clears hover")
        }

        testRunner("Pill button animates its plate only when it is in a window") {
            let button = ModernPillButton(title: "Go", isToggle: false, target: nil, action: nil)
            button.updateColors(animated: true)
            try expect(button.layer?.animation(forKey: "backgroundColor") == nil, "No window: no animation")

            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView?.addSubview(button)
            button.isHovered = true
            button.updateColors(animated: true)
            try expect(button.layer?.animation(forKey: "backgroundColor") != nil, "In a window the plate fades")
            try expect(button.intrinsicContentSize.width > 20)
        }

        testRunner("Status capsule shows waiting, identical and diff states") {
            let capsule = ModernStatusCapsuleView(frame: NSRect(x: 0, y: 0, width: 200, height: 28))
            capsule.setWaitingForInput()
            try expect(capsule.accessibilityValue() as? String == "Ready for input")
            capsule.setIdentical()
            try expect(capsule.accessibilityValue() as? String == "Files identical")
            capsule.setDiff(hunksCount: 2, additions: 3, deletions: 1)
            try expect((capsule.accessibilityValue() as? String)?.isEmpty == false)
            capsule.viewDidChangeEffectiveAppearance()
            try expect(capsule.layer?.backgroundColor != nil)
        }
    }
}
