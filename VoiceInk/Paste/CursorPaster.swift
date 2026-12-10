import Foundation
import AppKit
import Carbon
import os

class CursorPaster {
    typealias ClipboardItemSnapshot = [(NSPasteboard.PasteboardType, Data)]
    typealias ClipboardSnapshot = [ClipboardItemSnapshot]
    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "CursorPaster")

    enum PasteResult: Equatable {
        case commandPosted
        case commandNotPosted
        case commandNotReceived
        case commandPartiallyPosted

        init(readVerdict: PasteReadWatcher.Verdict) {
            self = readVerdict == .read ? .commandPosted : .commandNotReceived
        }

        var didPostPasteCommand: Bool {
            self == .commandPosted
        }
    }

    struct PasteOutcome {
        let result: PasteResult
        let autoLearnGeneration: UInt64?
    }

    private static let prePasteDelay: TimeInterval = 0.10
    private static let pasteShortcutEventDelay: TimeInterval = 0.01
    private static let minimumClipboardRestoreDelay: TimeInterval = 0.25
    private static let lateReadWindow: TimeInterval = 3.0
    typealias PasteReadTracker = PasteReadWatcher

    // Delay between consecutive chunk pastes so the target app processes each
    // paste before the clipboard is replaced with the next chunk.
    private static let interChunkPasteDelay: TimeInterval = 0.12

    static func pasteAtCursor(_ text: String) {
        Task {
            let pasteTask = await MainActor.run {
                startPasteAtCursor(text)
            }
            _ = await pasteTask.value
        }
    }

    // Serialize the entire clipboard lifetime so queued pastes snapshot the user's restored data.
    @MainActor
    private static var queuedPasteSession: Task<Void, Never>?
    @MainActor
    private static var pendingPasteCount = 0

    @MainActor
    @discardableResult
    static func startPasteAtCursor(_ text: String, replacing expectedSelection: String? = nil) -> Task<PasteOutcome, Never> {
        let targetProcessID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        pendingPasteCount += 1
        let previous = queuedPasteSession
        let session = Task { @MainActor in
            await previous?.value
            return await performPasteSession(text, targetProcessID: targetProcessID, expectedSelection: expectedSelection)
        }
        queuedPasteSession = Task { @MainActor in
            let completed = await session.value
            await completed.restoreTask?.value
            pendingPasteCount -= 1
        }
        return Task { @MainActor in await session.value.outcome }
    }

    @MainActor
    static func pasteAtCursorAndWaitUntilPosted(_ text: String, replacing expectedSelection: String? = nil) async -> PasteResult {
        await startPasteAtCursor(text, replacing: expectedSelection).value.result
    }

    @MainActor
    private static func performPasteSession(
        _ text: String, targetProcessID: pid_t?, expectedSelection: String?
    ) async -> (outcome: PasteOutcome, restoreTask: Task<Void, Never>?) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil)
        }
        guard let targetProcessID,
              targetProcessID == NSWorkspace.shared.frontmostApplication?.processIdentifier,
              expectedSelection == nil || FocusedTextAccessibility.selectedText() == expectedSelection else {
            NotificationManager.shared.showNotification(
                title: String(localized: "Paste destination changed — paste cancelled"), type: .warning
            )
            return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil)
        }
        if IsSecureEventInputEnabled() {
            NotificationManager.shared.showNotification(
                title: String(localized: "Couldn't paste: the focused field is secure"), type: .error
            )
            return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil)
        }
        // Check before changing the clipboard: a denied paste must leave the user's data alone.
        guard AXIsProcessTrusted() else {
            NotificationManager.shared.showNotification(
                title: String(localized: "Accessibility permission is required to paste text"), type: .error
            )
            return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil)
        }

        let pasteboard = NSPasteboard.general
        let shouldRestore = UserDefaults.standard.bool(forKey: "restoreClipboardAfterPaste")
        let savedContents = shouldRestore ? snapshotClipboard(from: pasteboard) : []
        let sessionID = UUID().uuidString
        let application = NSWorkspace.shared.frontmostApplication
        let chunks = chunksForPaste(text)
        var result: PasteResult = .commandPosted
        var lastWatcher: PasteReadWatcher?
        var canCompleteLate = false

        for (index, chunk) in chunks.enumerated() {
            if let previous = lastWatcher,
               !ownsClipboard(pasteboard, changeCount: previous.writtenChangeCount, sessionID: sessionID) {
                NotificationManager.shared.showNotification(
                    title: String(localized: "Clipboard changed — paste cancelled"), type: .warning
                )
                return (PasteOutcome(result: .commandPartiallyPosted, autoLearnGeneration: nil), nil)
            }
            let watcher = PasteReadWatcher(text: chunk)
            guard watcher.write(to: pasteboard, transient: shouldRestore, sessionID: sessionID) else {
                // No await since the failed write: nobody can have started another queued paste.
                if shouldRestore { writeClipboardSnapshot(savedContents, on: pasteboard) }
                NotificationManager.shared.showNotification(
                    title: String(localized: "Couldn't copy text"), type: .error
                )
                return (PasteOutcome(result: index == 0 ? .commandNotPosted : .commandPartiallyPosted, autoLearnGeneration: nil), nil)
            }
            lastWatcher = watcher
            await wait(prePasteDelay)
            guard ownsClipboard(pasteboard, changeCount: watcher.writtenChangeCount, sessionID: sessionID) else {
                NotificationManager.shared.showNotification(
                    title: String(localized: "Clipboard changed — paste cancelled"), type: .warning
                )
                return (PasteOutcome(result: index == 0 ? .commandNotPosted : .commandPartiallyPosted, autoLearnGeneration: nil), nil)
            }
            guard targetProcessID == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  index != 0 || expectedSelection == nil || FocusedTextAccessibility.selectedText() == expectedSelection else {
                result = index == 0 ? .commandNotPosted : .commandPartiallyPosted
                break
            }
            watcher.commandWillPost()
            result = await postPasteCommand()
            if result.didPostPasteCommand {
                let verdict = await watcher.waitForVerdict(processID: application?.processIdentifier)
                result = PasteResult(readVerdict: verdict)
                // A cached read before Cmd+V cannot confirm delivery; never Auto Send or restore on it.
                canCompleteLate = chunks.count == 1 && verdict != .unknown && result == .commandNotReceived
            }
            if !result.didPostPasteCommand {
                if index > 0 { result = .commandPartiallyPosted }
                break
            }
            if index < chunks.count - 1 { await wait(interChunkPasteDelay) }
        }

        let generation = AutoLearnSettings.isEnabled
            ? await AutoLearnService.shared.pasteDidFinish(
                text: text, processID: application?.processIdentifier, commandPosted: result.didPostPasteCommand
            ) : nil
        guard let watcher = lastWatcher else {
            return (PasteOutcome(result: .commandNotPosted, autoLearnGeneration: nil), nil)
        }
        let restoreTask: Task<Void, Never>?
        if !result.didPostPasteCommand {
            restoreTask = keepFailedPaste(
                text, watcher: watcher, savedContents: savedContents, shouldRestore: shouldRestore,
                sessionID: sessionID, canCompleteLate: canCompleteLate, on: pasteboard
            )
        } else if shouldRestore {
            restoreTask = scheduleClipboardRestore(
                savedContents, expectedChangeCount: watcher.writtenChangeCount, sessionID: sessionID, on: pasteboard
            )
        } else {
            _ = preserveFailedPaste(text, expectedChangeCount: watcher.writtenChangeCount, sessionID: sessionID, on: pasteboard)
            restoreTask = nil
        }
        return (PasteOutcome(result: result, autoLearnGeneration: generation), restoreTask)
    }

    // MARK: - Chunking

    // Some destinations (notably terminal CLIs like Claude Code) collapse a
    // single large paste into a "[Pasted text]" placeholder. Pasting the text
    // in several smaller pieces keeps each paste below that threshold so the
    // full content stays visible inline. Disabled by default.
    private static func chunksForPaste(_ text: String) -> [String] {
        guard UserDefaults.standard.bool(forKey: "pasteInChunks") else { return [text] }
        let chunkSize = UserDefaults.standard.integer(forKey: "pasteChunkSize")
        guard chunkSize > 0 else { return [text] }
        return splitIntoChunks(text, maxLength: chunkSize)
    }

    // Splits on the last whitespace at or before maxLength so words and lines
    // are not torn apart; falls back to a hard split for a single oversized run.
    // Advances by index arithmetic rather than `remainder.count`, which is O(n)
    // per call on Swift strings (grapheme-cluster counting) and would otherwise
    // make splitting O(n^2) for large transcriptions.
    static func splitIntoChunks(_ text: String, maxLength: Int) -> [String] {
        guard maxLength > 0 else { return [text] }

        var chunks: [String] = []
        var remainder = Substring(text)

        while let hardEnd = remainder.index(remainder.startIndex, offsetBy: maxLength, limitedBy: remainder.endIndex),
              hardEnd != remainder.endIndex {
            var breakIndex = hardEnd
            if let whitespace = remainder[..<hardEnd].lastIndex(where: { $0 == " " || $0 == "\n" || $0 == "\t" }) {
                // Keep the whitespace with the preceding chunk.
                breakIndex = remainder.index(after: whitespace)
            }
            chunks.append(String(remainder[..<breakIndex]))
            remainder = remainder[breakIndex...]
        }

        if !remainder.isEmpty {
            chunks.append(String(remainder))
        }

        return chunks.isEmpty ? [text] : chunks
    }

    private static func snapshotClipboard(from pasteboard: NSPasteboard) -> ClipboardSnapshot {
        (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                if let data = item.data(forType: type) {
                    return (type, data)
                }
                return nil
            }
        }
    }

    @MainActor
    private static func postPasteCommand() async -> PasteResult {
        if PasteMethod.current() == .appleScript {
            return pasteUsingAppleScript() ? .commandPosted : .commandNotPosted
        } else {
            return await pasteFromClipboard()
        }
    }

    @MainActor
    private static func scheduleClipboardRestore(
        _ savedContents: ClipboardSnapshot,
        expectedChangeCount: Int?,
        sessionID: String,
        on pasteboard: NSPasteboard
    ) -> Task<Void, Never> {
        let configuredDelay = UserDefaults.standard.double(forKey: "clipboardRestoreDelay")
        let delay = configuredDelay.isFinite ? min(max(configuredDelay, minimumClipboardRestoreDelay), 5) : minimumClipboardRestoreDelay
        return Task { @MainActor in
            let started = ProcessInfo.processInfo.systemUptime
            while ProcessInfo.processInfo.systemUptime - started < delay {
                // A waiting paste needs the original clipboard, not the previous transient text.
                if pendingPasteCount > 1,
                   ProcessInfo.processInfo.systemUptime - started >= minimumClipboardRestoreDelay { break }
                await wait(0.05)
            }
            _ = restoreClipboard(savedContents, expectedChangeCount: expectedChangeCount, sessionID: sessionID, on: pasteboard)
        }
    }

    @MainActor
    private static func keepFailedPaste(
        _ text: String,
        watcher: PasteReadWatcher,
        savedContents: ClipboardSnapshot,
        shouldRestore: Bool,
        sessionID: String,
        canCompleteLate: Bool,
        on pasteboard: NSPasteboard
    ) -> Task<Void, Never> {
        guard ownsClipboard(pasteboard, changeCount: watcher.writtenChangeCount, sessionID: sessionID) else {
            return Task {}
        }
        if !canCompleteLate {
            let kept = preserveFailedPaste(text, expectedChangeCount: watcher.writtenChangeCount, sessionID: sessionID, on: pasteboard)
            NotificationManager.shared.showNotification(
                title: kept ? String(localized: "Couldn't confirm paste — full text kept on clipboard")
                    : String(localized: "Couldn't copy text"), type: .warning, duration: 6
            )
            return Task {}
        }
        let noticeID = NotificationManager.shared.showNotification(
            title: String(localized: "Couldn't confirm paste — full text kept on clipboard"), type: .warning, duration: 6
        )
        return Task { @MainActor in
            if canCompleteLate {
                let deadline = ProcessInfo.processInfo.systemUptime + lateReadWindow
                while ProcessInfo.processInfo.systemUptime < deadline {
                    guard ownsClipboard(pasteboard, changeCount: watcher.writtenChangeCount, sessionID: sessionID) else { return }
                    if watcher.wasReadAfterCommand {
                        NotificationManager.shared.dismissNotification(id: noticeID)
                        if shouldRestore {
                            await scheduleClipboardRestore(
                                savedContents, expectedChangeCount: watcher.writtenChangeCount,
                                sessionID: sessionID, on: pasteboard
                            ).value
                        } else {
                            _ = preserveFailedPaste(text, expectedChangeCount: watcher.writtenChangeCount, sessionID: sessionID, on: pasteboard)
                        }
                        return
                    }
                    await wait(0.05)
                }
            }
            _ = preserveFailedPaste(text, expectedChangeCount: watcher.writtenChangeCount, sessionID: sessionID, on: pasteboard)
        }
    }

    // Never read .string for ownership: doing so would answer our own promised paste.
    static func ownsClipboard(_ pasteboard: NSPasteboard, changeCount: Int?, sessionID: String) -> Bool {
        pasteboard.changeCount == changeCount && pasteboard.string(forType: ClipboardManager.pasteSessionType) == sessionID
    }

    @discardableResult
    static func restoreClipboard(
        _ savedContents: ClipboardSnapshot, expectedChangeCount: Int?, sessionID: String, on pasteboard: NSPasteboard
    ) -> Bool {
        guard ownsClipboard(pasteboard, changeCount: expectedChangeCount, sessionID: sessionID) else { return false }
        return writeClipboardSnapshot(savedContents, on: pasteboard)
    }

    @discardableResult
    static func preserveFailedPaste(
        _ text: String, expectedChangeCount: Int?, sessionID: String, on pasteboard: NSPasteboard
    ) -> Bool {
        guard ownsClipboard(pasteboard, changeCount: expectedChangeCount, sessionID: sessionID) else { return false }
        return ClipboardManager.setClipboard(text, on: pasteboard)
    }

    @discardableResult
    private static func writeClipboardSnapshot(_ savedContents: ClipboardSnapshot, on pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return savedContents.isEmpty || pasteboard.writeObjects(pasteboardItems(from: savedContents))
    }

    private static func pasteboardItems(from snapshot: ClipboardSnapshot) -> [NSPasteboardItem] {
        snapshot.map { itemSnapshot in
            let item = NSPasteboardItem()
            for (type, data) in itemSnapshot {
                item.setData(data, forType: type)
            }
            return item
        }
    }

    // MARK: - AppleScript paste

    // "X – QWERTY ⌘" layouts remap to QWERTY when Command is held, so keystroke "v" resolves
    // the wrong key code. key code 9 (physical V) bypasses layout translation for those layouts.
    private static func makeScript(_ source: String) -> NSAppleScript? {
        let script = NSAppleScript(source: source)
        var error: NSDictionary?
        script?.compileAndReturnError(&error)
        return script
    }

    private static let pasteScriptKeystroke = makeScript("tell application \"System Events\" to keystroke \"v\" using command down")
    private static let pasteScriptKeyCode   = makeScript("tell application \"System Events\" to key code 9 using command down")

    @MainActor
    private static var layoutSwitchesToQWERTYOnCommand: Bool {
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let nameRef = TISGetInputSourceProperty(source, kTISPropertyLocalizedName) else { return false }
        return (Unmanaged<CFString>.fromOpaque(nameRef).takeUnretainedValue() as String).hasSuffix("⌘")
    }

    @MainActor
    private static func pasteUsingAppleScript() -> Bool {
        guard let script = layoutSwitchesToQWERTYOnCommand ? pasteScriptKeyCode : pasteScriptKeystroke else {
            logger.error("AppleScript paste script is unavailable")
            return false
        }

        var error: NSDictionary?
        script.executeAndReturnError(&error)
        if let error {
            logger.error("AppleScript paste failed: \(String(describing: error), privacy: .public)")
        }
        return error == nil
    }

    // MARK: - CGEvent paste

    // Posts Cmd+V via CGEvent without modifying the active input source.
    @MainActor
    private static func pasteFromClipboard() async -> PasteResult {
        guard AXIsProcessTrusted() else {
            logger.error("Accessibility permission is required to paste with simulated key events")
            return .commandNotPosted
        }

        let source = CGEventSource(stateID: .privateState)

        guard let cmdDown = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: true),
              let vDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
              let vUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false),
              let cmdUp = CGEvent(keyboardEventSource: source, virtualKey: 0x37, keyDown: false) else {
            logger.error("Failed to create Cmd+V keyboard events")
            return .commandNotPosted
        }

        cmdDown.flags = .maskCommand
        vDown.flags   = .maskCommand
        vUp.flags     = .maskCommand

        cmdDown.post(tap: .cghidEventTap)
        await wait(pasteShortcutEventDelay)
        vDown.post(tap: .cghidEventTap)
        await wait(pasteShortcutEventDelay)
        vUp.post(tap: .cghidEventTap)
        await wait(pasteShortcutEventDelay)
        cmdUp.post(tap: .cghidEventTap)

        return .commandPosted
    }

    private static func wait(_ seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        let nanoseconds = UInt64(seconds * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    // MARK: - Auto Send Keys

    static func performAutoSend(_ key: AutoSendKey) {
        guard key.isEnabled else { return }
        guard AXIsProcessTrusted() else { return }

        let source = CGEventSource(stateID: .privateState)
        guard let enterDown = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: true),
              let enterUp = CGEvent(keyboardEventSource: source, virtualKey: 0x24, keyDown: false) else {
            logger.error("Failed to create keyboard events for auto-send")
            return
        }

        switch key {
        case .none: return
        case .enter: break
        case .shiftEnter:
            enterDown.flags = .maskShift
            enterUp.flags   = .maskShift
        case .commandEnter:
            enterDown.flags = .maskCommand
            enterUp.flags   = .maskCommand
        }

        enterDown.post(tap: .cghidEventTap)
        enterUp.post(tap: .cghidEventTap)
    }

    // MARK: - Selection (for safe re-transcribe replace)

    /// Selects `count` characters backward from the caret by posting Shift+Left `count` times.
    /// Paced with `pasteShortcutEventDelay` so events aren't coalesced/dropped. Returns `false`
    /// (and selects nothing) without Accessibility permission, so callers must not proceed to a
    /// destructive paste when this fails.
    @MainActor
    @discardableResult
    static func selectBackward(count: Int) async -> Bool {
        guard count > 0 else { return true }
        guard AXIsProcessTrusted() else {
            logger.error("Accessibility permission is required to select text with simulated key events")
            return false
        }

        let source = CGEventSource(stateID: .privateState)
        for _ in 0..<count {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0x7B, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0x7B, keyDown: false) else {
                logger.error("Failed to create Shift+Left keyboard events")
                return false
            }
            down.flags = .maskShift
            up.flags = .maskShift
            down.post(tap: .cghidEventTap)
            await wait(pasteShortcutEventDelay)
            up.post(tap: .cghidEventTap)
            await wait(pasteShortcutEventDelay)
        }
        return true
    }

    /// Collapses the current selection by posting Right arrow (caret moves to the selection end),
    /// so aborting a replace leaves the user's text untouched rather than selected.
    @MainActor
    static func collapseSelectionForward() {
        guard AXIsProcessTrusted() else { return }
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0x7C, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0x7C, keyDown: false) else {
            return
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}
