import AppKit

/// Window actions, menu validation, save/open completions and model edge cases.
/// The controller's window is created offscreen and never shown; sheets are never presented.
public enum WindowActionTests {
    private static func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("diffr-actions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func writeFile(_ text: String, named name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func makeController() -> MainWindowController {
        let controller = MainWindowController()
        controller.window?.layoutIfNeeded()
        return controller
    }

    private static func menuItem(_ action: Selector) -> NSMenuItem {
        return NSMenuItem(title: "", action: action, keyEquivalent: "")
    }

    private static func keyDown(_ characters: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        return NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0
        )!
    }

    public static func run(testRunner: (String, () throws -> Void) -> Void) {
        // MARK: Menu validation

        testRunner("Menu items are enabled only when their action can do something") {
            let controller = makeController()
            defer { controller.window?.close() }
            let changeActions: [Selector] = [
                #selector(MainWindowController.nextChangeClicked), #selector(MainWindowController.prevChangeClicked),
                #selector(MainWindowController.copyChangeToRight(_:)), #selector(MainWindowController.copyChangeToLeft(_:)),
                #selector(MainWindowController.copyAllRightClicked), #selector(MainWindowController.copyAllLeftClicked)
            ]
            let contentActions: [Selector] = [
                #selector(MainWindowController.flipSidesClicked), #selector(MainWindowController.clearAllClicked),
                #selector(MainWindowController.saveBothPanes(_:))
            ]
            for action in changeActions + contentActions {
                try expect(!controller.validateMenuItem(menuItem(action)), "\(action) must be disabled for empty panes")
            }
            try expect(controller.validateMenuItem(menuItem(#selector(NSText.selectAll(_:)))), "Unknown actions stay enabled")

            controller.diffCoordinator.setInitialTexts(left: "a\n", right: "b\n")
            for action in changeActions + contentActions {
                try expect(controller.validateMenuItem(menuItem(action)), "\(action) must be enabled with changes")
            }
            controller.diffCoordinator.setInitialTexts(left: "same", right: "same")
            for action in changeActions {
                try expect(!controller.validateMenuItem(menuItem(action)), "\(action) needs a change")
            }
        }

        testRunner("Save Pane menu items name the focused pane and are disabled without focus") {
            let controller = makeController()
            defer { controller.window?.close() }
            let save = menuItem(#selector(MainWindowController.savePane(_:)))
            let saveAs = menuItem(#selector(MainWindowController.savePaneAs(_:)))
            controller.window?.makeFirstResponder(nil)
            try expect(!controller.validateMenuItem(save) && save.title == "Save Pane")
            try expect(!controller.validateMenuItem(saveAs) && saveAs.title == "Save Pane As…")
            controller.window?.makeFirstResponder(controller.containerView.rightEditor.textView)
            try expect(controller.validateMenuItem(save) && save.title == "Save Right Pane", save.title)
            controller.window?.makeFirstResponder(controller.containerView.leftEditor.textView)
            try expect(controller.validateMenuItem(saveAs) && saveAs.title == "Save Left Pane As…", saveAs.title)
        }

        testRunner("Word wrap and invisibles menu items mirror their toolbar toggles") {
            let controller = makeController()
            defer { controller.window?.close() }
            let wrap = menuItem(#selector(MainWindowController.toggleWordWrapFromMenu(_:)))
            let invisibles = menuItem(#selector(MainWindowController.toggleInvisiblesFromMenu(_:)))
            try expect(controller.validateMenuItem(wrap) && wrap.state == .on)
            try expect(controller.validateMenuItem(invisibles) && invisibles.state == .off)
            controller.toggleInvisiblesFromMenu(nil)
            try expect(controller.validateMenuItem(invisibles) && invisibles.state == .on)
            try expect(controller.containerView.leftEditor.layoutManager.showsInvisibles)
        }

        // MARK: Actions

        testRunner("Diff stats show each side's count and hide for identical or empty panes") {
            let controller = makeController()
            defer { controller.window?.close() }
            let coord = controller.diffCoordinator!
            coord.setInitialTexts(left: "a\nb\nc\n", right: "a\n")
            coord.ensureDiffCurrent()
            try expect(!controller.leftStatLabel.isHidden && controller.leftStatLabel.stringValue == "-2", controller.leftStatLabel.stringValue)
            try expect(controller.rightStatLabel.isHidden, "No additions")
            coord.setInitialTexts(left: "a\n", right: "a\nb\n")
            try expect(controller.leftStatLabel.isHidden && controller.rightStatLabel.stringValue == "+1")
            coord.setInitialTexts(left: "same", right: "same")
            try expect(controller.leftStatLabel.isHidden && controller.rightStatLabel.isHidden)
        }

        testRunner("Flip Sides swaps texts and files, keeps focus, and undoes as one step") {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let controller = makeController()
            defer { controller.window?.close() }
            controller.flipSidesClicked() // empty panes: nothing to flip
            controller.loadFile(at: try writeFile("left\n", named: "l.txt", in: dir), into: .left)
            controller.diffCoordinator.loadText("right\n", into: .right)
            controller.window?.makeFirstResponder(controller.containerView.rightEditor.textView)
            controller.window?.undoManager?.removeAllActions()

            controller.flipSidesClicked()
            try expect(controller.containerView.leftEditor.text == "right\n" && controller.containerView.rightEditor.text == "left\n")
            try expect(controller.documents[.right]?.url.lastPathComponent == "l.txt" && controller.documents[.left] == nil)
            try expect(controller.window?.firstResponder === controller.containerView.rightEditor.textView, "Focus stays on the same pane")

            controller.window?.undoManager?.undo()
            try expect(controller.containerView.leftEditor.text == "left\n", "Undo restores the texts")
            try expect(controller.documents[.left]?.url.lastPathComponent == "l.txt", "Undo restores the files")
        }

        testRunner("Copy-all, copy-change and clear-all toolbar actions edit the panes") {
            let controller = makeController()
            defer { controller.window?.close() }
            let left = controller.containerView.leftEditor
            let right = controller.containerView.rightEditor
            controller.diffCoordinator.setInitialTexts(left: "a\nb\n", right: "x\ny\n")
            controller.copyAllRightClicked()
            try expect(right.text == "a\nb\n" && !controller.diffCoordinator.hasChanges)
            controller.diffCoordinator.setInitialTexts(left: "a\nb\n", right: "x\ny\n")
            controller.copyAllLeftClicked()
            try expect(left.text == "x\ny\n")

            controller.diffCoordinator.setInitialTexts(left: "1\nold\n3\n", right: "1\nnew\n3\n")
            controller.window?.makeFirstResponder(right.textView)
            right.textView.setSelectedRange(NSRange(location: 3, length: 0)) // caret in line 2
            controller.copyChangeToLeft(nil)
            try expect(left.text == "1\nnew\n3\n", "Copies the change under the caret, got \(left.text.debugDescription)")

            controller.diffCoordinator.setInitialTexts(left: "1\nold\n", right: "1\nnew\n")
            controller.nextChangeClicked()
            controller.prevChangeClicked()
            controller.copyChangeToRight(nil)
            try expect(right.text == "1\nold\n", "Copies the active change")

            controller.clearAllClicked()
            try expect(left.text.isEmpty && right.text.isEmpty && controller.documents.isEmpty)
        }

        testRunner("Copy-change with no active change and no caret on a change beeps without editing") {
            let left = DiffEditorView(side: .left)
            let right = DiffEditorView(side: .right)
            let coord = DiffCoordinator(leftEditor: left, rightEditor: right)
            coord.setInitialTexts(left: "same\nold", right: "same\nnew")
            coord.copyCurrentHunk(direction: .leftToRight, focusedEditor: nil)
            try expect(right.text == "same\nnew")
            left.textView.setSelectedRange(NSRange(location: 1, length: 0)) // on the unchanged line
            coord.copyCurrentHunk(direction: .leftToRight, focusedEditor: left)
            try expect(right.text == "same\nnew")
            left.textView.setSelectedRange(NSRange(location: 8, length: 0)) // end of text, last line
            coord.copyCurrentHunk(direction: .leftToRight, focusedEditor: left)
            try expect(right.text == "same\nold", "Caret at the very end belongs to the last line")
        }

        testRunner("Replacing the text of a read-only editor still applies and notifies") {
            let left = DiffEditorView(side: .left)
            let right = DiffEditorView(side: .right)
            let coord = DiffCoordinator(leftEditor: left, rightEditor: right)
            coord.setInitialTexts(left: "a", right: "b")
            left.textView.isEditable = false
            var changes = 0
            let token = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: left.textView, queue: nil) { _ in
                changes += 1
            }
            defer { NotificationCenter.default.removeObserver(token) }
            left.text = "changed"
            try expect(left.text == "changed" && changes == 1)
        }

        testRunner("commonAffixLengths never splits a surrogate pair") {
            try expect(DiffEditorView.commonAffixLengths("abcX", "abcY" as NSString) == (3, 0))
            try expect(DiffEditorView.commonAffixLengths("", "abc" as NSString) == (0, 0))
            // Same lead surrogate, different trail surrogate: the shared lead unit must not stay behind.
            try expect(DiffEditorView.commonAffixLengths("a😀", "a😁" as NSString) == (1, 0))
            try expect(DiffEditorView.commonAffixLengths("😀b", "🙀b" as NSString).suffix == 1)
        }

        testRunner("Scrolling one pane scrolls the other to the same row") {
            let controller = makeController()
            defer { controller.window?.close() }
            let text = (1...200).map { "line \($0)" }.joined(separator: "\n")
            controller.diffCoordinator.setInitialTexts(left: text, right: text)
            controller.window?.layoutIfNeeded()
            let left = controller.containerView.leftEditor
            let right = controller.containerView.rightEditor
            left.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 300))
            try expect(right.scrollView.contentView.bounds.origin.y == 300, "Right followed to \(right.scrollView.contentView.bounds.origin.y)")
        }

        // MARK: Saving and opening

        testRunner("Save writes a file-backed pane in place and clears its edited state") {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let controller = makeController()
            defer { controller.window?.close() }
            let url = try writeFile("one\n", named: "doc.txt", in: dir)
            controller.loadFile(at: url, into: .left)
            controller.containerView.leftEditor.text = "two\n"
            try expect(controller.isDirty(.left))
            var saved: Bool?
            controller.save(side: .left, chooseLocation: false) { saved = $0 }
            try expect(saved == true && !controller.isDirty(.left))
            try expect(try String(contentsOf: url, encoding: .utf8) == "two\n")

            let noWindow = MainWindowController(window: nil)
            noWindow.save(side: .left, chooseLocation: false) { saved = $0 }
            try expect(saved == false, "Saving needs a window for its sheets")
        }

        testRunner("Save panel and UTF-8 fallback completions write only when confirmed") {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let controller = makeController()
            defer { controller.window?.close() }
            controller.diffCoordinator.loadText("hello\n", into: .right)
            var result: Bool?
            controller.savePanelEnded(choosing: nil, side: .right) { result = $0 }
            try expect(result == false && controller.documents[.right] == nil, "Cancelled panel")

            let url = dir.appendingPathComponent("new.txt")
            controller.savePanelEnded(choosing: url, side: .right) { result = $0 }
            try expect(result == true && controller.documents[.right]?.url == url)
            try expect(try String(contentsOf: url, encoding: .utf8) == "hello\n")

            controller.containerView.rightEditor.text = "€uro\n"
            controller.utf8FallbackEnded(saving: false, side: .right, to: url) { result = $0 }
            try expect(result == false && (try String(contentsOf: url, encoding: .utf8)) == "hello\n", "Cancelled fallback")
            controller.utf8FallbackEnded(saving: true, side: .right, to: url) { result = $0 }
            try expect(result == true && (try String(contentsOf: url, encoding: .utf8)) == "€uro\n")
        }

        testRunner("Save panel suggests the pane's own file, else the other pane's folder") {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let controller = makeController()
            defer { controller.window?.close() }
            let untitled = controller.suggestedSaveLocation(for: .left)
            try expect(untitled.name == "Original.txt" && untitled.directory == nil && untitled.message.contains("left"))

            controller.loadFile(at: try writeFile("x", named: "mod.txt", in: dir), into: .right)
            let own = controller.suggestedSaveLocation(for: .right)
            try expect(own.name == "mod.txt" && own.directory?.standardizedFileURL == dir.standardizedFileURL)
            let other = controller.suggestedSaveLocation(for: .left)
            try expect(other.name == "Original.txt" && other.directory?.standardizedFileURL == dir.standardizedFileURL)
        }

        testRunner("Open panel completion loads the chosen file and ignores a cancel") {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let controller = makeController()
            defer { controller.window?.close() }
            controller.openPanelEnded(choosing: nil, for: .left)
            try expect(controller.documents.isEmpty)
            controller.openPanelEnded(choosing: try writeFile("abc", named: "a.txt", in: dir), for: .left)
            try expect(controller.containerView.leftEditor.text == "abc" && controller.documents[.left] != nil)
            try expect(MainWindowController.openPanelMessage(for: .left) != MainWindowController.openPanelMessage(for: .right))
        }

        testRunner("Unsaved-changes alert: Save saves first, Don’t Save proceeds, Cancel stops") {
            let dir = try tempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let controller = makeController()
            defer { controller.window?.close() }
            let url = try writeFile("v1", named: "d.txt", in: dir)
            controller.loadFile(at: url, into: .left)
            controller.containerView.leftEditor.text = "v2"

            var proceed: Bool?
            controller.unsavedChangesAlertEnded(.alertSecondButtonReturn, dirtySides: [.left]) { proceed = $0 }
            try expect(proceed == false && controller.isDirty(.left), "Cancel")
            controller.unsavedChangesAlertEnded(.alertThirdButtonReturn, dirtySides: [.left]) { proceed = $0 }
            try expect(proceed == true && controller.isDirty(.left), "Don’t Save leaves the file alone")
            controller.unsavedChangesAlertEnded(.alertFirstButtonReturn, dirtySides: [.left]) { proceed = $0 }
            try expect(proceed == true && !controller.isDirty(.left), "Save")
            try expect(try String(contentsOf: url, encoding: .utf8) == "v2")
        }

        testRunner("Closing: a clean window closes at once; a confirmed close is not asked again") {
            let controller = makeController()
            try expect(controller.windowShouldClose(controller.window!))
            controller.closeWindow(confirmed: false)
            try expect(!controller.hasUnsavedChanges)
            controller.closeWindow(confirmed: true)
            try expect(AppDelegate().applicationShouldTerminate(NSApplication.shared) == .terminateNow,
                       "No window controller: nothing to save")
        }

        // MARK: Quit HUD

        testRunner("Quit HUD: a second ⌘Q keeps it, any other key cancels, Escape and dismiss remove it") {
            let controller = makeController()
            defer { controller.window?.close() }
            var cancels = 0
            controller.showQuitHUD(timeout: 60) { cancels += 1 }
            try expect(controller.isQuitHUDVisible)
            controller.quitHUDReceived(keyDown("q", .command)) { cancels += 1 }
            try expect(controller.isQuitHUDVisible && cancels == 0, "⌘Q is the confirming press")
            controller.quitHUDReceived(keyDown("a", [])) { cancels += 1 }
            try expect(!controller.isQuitHUDVisible && cancels == 1, "Another key cancels")

            controller.showQuitHUD(timeout: 60) {}
            controller.cancelOperation(nil)
            try expect(!controller.isQuitHUDVisible, "Escape dismisses")
            controller.showQuitHUD(timeout: 60) {}
            controller.dismissQuitHUD(animated: false)
            controller.dismissQuitHUD(animated: false)
            try expect(!controller.isQuitHUDVisible)

            try expect(MainWindowController.isQuitShortcut(keyDown("Q", .command)))
            try expect(!MainWindowController.isQuitShortcut(keyDown("q", [])))
            try expect(!MainWindowController.isQuitShortcut(keyDown("w", .command)))
        }

        // MARK: Models

        testRunner("Load errors and encodings have readable names") {
            let errors: [TextFileLoadError] = [
                .notARegularFile, .tooLarge(bytes: 2_000_000, limit: 1_000_000), .binary, .undecodable,
                .unencodable(encodingName: "ISO Latin-1")
            ]
            let messages = errors.compactMap { $0.errorDescription }
            try expect(messages.count == errors.count && Set(messages).count == errors.count, "\(messages)")
            try expect(messages[4].contains("ISO Latin-1"))
            let encodings: [TextFileEncoding] = [.utf8, .utf16LittleEndianBOM, .utf16BigEndianBOM, .windowsCP1252, .isoLatin1, .macOSRoman]
            try expect(Set(encodings.map { $0.displayName }).count == encodings.count)
        }

        testRunner("Decoding: empty, invalid UTF-16 and legacy bytes") {
            try expect(try TextFileLoader.decodeWithEncoding(Data()).encoding == .utf8)
            var utf16Error: TextFileLoadError?
            do { _ = try TextFileLoader.decodeWithEncoding(Data([0xFF, 0xFE, 0x41])) } catch let e as TextFileLoadError { utf16Error = e }
            try expect(utf16Error == .undecodable, "Odd-length UTF-16 must not decode, got \(String(describing: utf16Error))")
            try expect(try TextFileLoader.decodeWithEncoding(Data([0x63, 0x80])).encoding == .windowsCP1252)
        }

        testRunner("Word tokenizer treats a lone surrogate as a single other-class token") {
            let units: [UInt16] = [0xD800, 0x61, 0x62]
            let tokens = units.withUnsafeBufferPointer { WordDiffEngine.tokens(in: $0) }
            try expect(tokens.map { $0.length } == [1, 2], "\(tokens.map { ($0.start, $0.length) })")
        }

        testRunner("UTF-16 to UTF-8 transcoding covers every encoded length and replaces lone surrogates") {
            let units: [UInt16] = [0x41, 0xE9, 0x20AC, 0xD83D, 0xDE00, 0xDC00, 0xD800]
            let text = units.withUnsafeBufferPointer { TextBuffers.string(fromUTF16: $0) }
            try expect(text == "Aé€😀\u{FFFD}\u{FFFD}", text.debugDescription)
        }
    }
}
