import AppKit
import Testing
@testable import VoiceInk

@MainActor
struct PasteRecoveryTests {
    private let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private func withClipboard(_ body: (NSPasteboard) async throws -> Void) async rethrows {
        let board = NSPasteboard(name: .init("VoiceInkTests.recovery.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        try await body(board)
    }

    @Test(arguments: [true, false])
    func onlyTemporaryClipboardWritesAreConcealed(transient: Bool) async {
        await withClipboard { board in
            let watcher = PasteReadWatcher(text: "текст")
            #expect(watcher.write(to: board, transient: transient, sessionID: "test"))
            #expect(board.types?.contains(concealed) == transient)
            #expect(!watcher.didRead)
            #expect(ClipboardManager.setClipboard("копия", transient: transient, on: board))
            #expect(board.types?.contains(concealed) == transient)
        }
    }

    @Test func unreadPartialPasteKeepsFullTextWithoutTransientMarkers() async {
        await withClipboard { board in
            let watcher = PasteReadWatcher(text: "первый чанк")
            #expect(watcher.write(to: board, transient: true, sessionID: "paste"))
            #expect(CursorPaster.ownsClipboard(board, changeCount: watcher.writtenChangeCount, sessionID: "paste"))
            #expect(!watcher.didRead)
            #expect(CursorPaster.preserveFailedPaste("первый чанк и оставшийся текст", expectedChangeCount: watcher.writtenChangeCount, sessionID: "paste", on: board))
            #expect(board.string(forType: .string) == "первый чанк и оставшийся текст")
            #expect(board.string(forType: ClipboardManager.pasteSessionType) == nil)
            #expect(board.data(forType: ClipboardManager.transientType) == nil)
            #expect(board.data(forType: concealed) == nil)
        }
    }

    @Test func changedClipboardIsNeverOverwrittenByRecoveryOrRestore() async {
        await withClipboard { board in
            let watcher = PasteReadWatcher(text: "диктовка")
            #expect(watcher.write(to: board, transient: true, sessionID: "old"))
            #expect(ClipboardManager.setClipboard("новый буфер пользователя", on: board))
            #expect(!CursorPaster.preserveFailedPaste("диктовка", expectedChangeCount: watcher.writtenChangeCount, sessionID: "old", on: board))
            #expect(!CursorPaster.restoreClipboard([], expectedChangeCount: watcher.writtenChangeCount, sessionID: "old", on: board))
            #expect(board.string(forType: .string) == "новый буфер пользователя")
        }
    }

    @Test func lateReadAllowsRestoringEveryOriginalClipboardType() async {
        await withClipboard { board in
            let watcher = PasteReadWatcher(text: "диктовка")
            #expect(watcher.write(to: board, transient: true, sessionID: "paste"))
            watcher.commandWillPost()
            #expect(board.string(forType: .string) == "диктовка")
            #expect(watcher.wasReadAfterCommand)
            #expect(await watcher.waitForVerdict(processID: nil) == .read)
            let saved: CursorPaster.ClipboardSnapshot = [[(.string, Data("старый текст".utf8)), (.rtf, Data([1, 2, 3]))]]
            #expect(CursorPaster.restoreClipboard(saved, expectedChangeCount: watcher.writtenChangeCount, sessionID: "paste", on: board))
            #expect(board.data(forType: .rtf) == Data([1, 2, 3]))
            #expect(board.string(forType: ClipboardManager.pasteSessionType) == nil)
        }
    }

    @Test func clipboardManagerReadBeforeCommandStaysUnknown() async {
        await withClipboard { board in
            let watcher = PasteReadWatcher(text: "текст")
            #expect(watcher.write(to: board, transient: true, sessionID: "paste"))
            #expect(board.string(forType: .string) == "текст")
            watcher.commandWillPost()
            #expect(await watcher.waitForVerdict(processID: nil) == .unknown)
            #expect(!watcher.wasReadAfterCommand)
        }
    }

    @Test func onlyConfirmedReadsPermitAutoSendAndClipboardRestore() {
        #expect(CursorPaster.PasteResult(readVerdict: .read).didPostPasteCommand)
        #expect(!CursorPaster.PasteResult(readVerdict: .unknown).didPostPasteCommand)
        #expect(!CursorPaster.PasteResult(readVerdict: .notRead).didPostPasteCommand)
        #expect(!CursorPaster.PasteResult(readVerdict: .appNotResponding).didPostPasteCommand)
    }

    @Test func blankPasteDoesNotTouchClipboardOrPostCommand() async {
        let count = NSPasteboard.general.changeCount
        let outcome = await CursorPaster.startPasteAtCursor(" \n\t ").value
        #expect(outcome.result == .commandNotPosted)
        #expect(outcome.autoLearnGeneration == nil)
        #expect(NSPasteboard.general.changeCount == count)
    }
}
