import Foundation
import Testing
@testable import StetCore

struct CorrectionReaderTests {
    @Test(arguments: [
        ("pre old end", "pre word end", "pre Word end"), ("😀", "😀word", "😀Word"),
        ("word before ", "word before word", "word before Word"),
    ])
    func selectionless(before: String, pasted: String, edited: String) throws {
        var reader = try #require(CorrectionObservation(before: before, selection: nil, inserted: "word", startedAt: 0))
        #expect(reader.sample(before, at: 0.1) == .waiting)
        #expect(reader.sample(pasted, at: 0.2) == .waiting)
        #expect(reader.finish(currentField: edited, at: 1) == .evaluate(.init(original: "word", edited: "Word")))
    }

    @Test func selectionlessRejectsUnverifiedAndClearedPaste() throws {
        var reader = try #require(CorrectionObservation(before: "pre ", selection: nil, inserted: "word", startedAt: 0))
        var blind = reader
        #expect(blind.sample("other word", at: 2) == .finished)
        #expect(reader.sample("pre word", at: 0.2) == .waiting)
        #expect(reader.sample("pre Word", at: 0.3) == .waiting)
        #expect(reader.finish(currentField: "pre ", at: 0.4) == .finished)
    }

    @Test(arguments: [("herder", "Herdr"), ("aggie", "agy"), ("看歌迷你", "看 Gemini"), ("north phase", "The North Face")])
    func terminalOnlyReturnsInputRow(original: String, edited: String) throws {
        let old = String(repeating: "private history\n", count: 6000) + "$ " + original + "\nlast output\n$ "
        var reader = try #require(CorrectionObservation(terminalBefore: old, inserted: original, startedAt: 0))
        #expect(reader.sample(old + original, at: 0.2) == .waiting)
        let screen = "$ " + original + "\nlast output\n$ " + edited + "\n$ "
        #expect(reader.finish(currentField: screen, at: 1) == .evaluate(.init(original: original, edited: edited)))
    }

    @Test func wrappedTUIPasteAndEditsStayInsidePrompt() throws {
        var reader = try #require(
            CorrectionObservation(terminalBefore: "old log\n> \nmode: edit", inserted: "use herder", startedAt: 0))
        #expect(reader.sample("old log\n> use her\nder\nmode: edit", at: 0.1) == .waiting)
        #expect(
            reader.finish(currentField: "old log\n> use Her\ndr\nmode: edit", at: 1)
                == .evaluate(.init(original: "use herder", edited: "use Herdr")))
    }

    @Test(arguments: [
        "other app\n$ output", "history\n$ bogus" + String(repeating: "x", count: 250),
        "history\n$ Herdr" + String(repeating: "\nprivate", count: 100),
    ])
    func terminalRedrawDropsEvenPreviouslyCapturedEdit(_ redraw: String) throws {
        var reader = try #require(
            CorrectionObservation(terminalBefore: "history\n$ ", inserted: "herder", startedAt: 0))
        #expect(reader.sample("history\n$ herder", at: 0.1) == .waiting)
        #expect(reader.sample("history\n$ Herdr", at: 0.2) == .waiting)
        #expect(reader.finish(currentField: redraw, triggeredByCompletionKey: true, at: 0.3) == .finished)
        #expect(reader.lastTerminationReason == "terminalAnchorLost")
    }

    @Test func historyOccurrenceAloneCannotVerify() throws {
        var reader = try #require(
            CorrectionObservation(terminalBefore: "$ herder\n$ ", inserted: "herder", startedAt: 0))
        #expect(reader.sample("$ herder\n$ unrelated", at: 2) == .finished)
    }
}

extension CorrectionReaderTests {
    @Test func timeoutRechecksTerminalLandmarkAndRejectsTruncatedWraps() throws {
        var reader = try #require(
            CorrectionObservation(terminalBefore: "history\n$ ", inserted: "use herder", startedAt: 0))
        #expect(reader.sample("history\n$ use herder", at: 0.2) == .waiting)
        #expect(reader.sample("history\n$ use Herdr", at: 0.3) == .waiting)
        var wrapped = reader
        #expect(reader.sample("redrawn", at: 30.1) == .finished)
        #expect(wrapped.finish(currentField: "history\n$ use H\nerdr", at: 0.4) == .finished)
    }
}

extension CorrectionReaderTests {
    @Test func selectionlessAnchorsSurviveUnrelatedDocumentUpdates() throws {
        let left = String(repeating: "a", count: 80) + " input: "
        let right = " footer " + String(repeating: "z", count: 80)
        var reader = try #require(
            CorrectionObservation(before: "v1" + left + right, selection: nil, inserted: "herder", startedAt: 0))
        #expect(reader.sample("v2" + left + "herder" + right, at: 0.1) == .waiting)
        #expect(
            reader.finish(currentField: "v3" + left + "Herdr" + right + "updated", at: 0.3)
                == .evaluate(.init(original: "herder", edited: "Herdr")))
    }
}

extension CorrectionReaderTests {
    @Test func paddedViewportCanSubmitAndShowAnotherPrompt() throws {
        let padding = String(repeating: "\n", count: 80)
        var reader = try #require(
            CorrectionObservation(terminalBefore: "log\n$" + padding, inserted: "herder", startedAt: 0))
        #expect(reader.sample("log\n$ herder" + padding, at: 0.1) == .waiting)
        #expect(
            reader.finish(currentField: "log\n$ Herdr\n$" + padding, triggeredByCompletionKey: true, at: 0.5)
                == .evaluate(.init(original: "herder", edited: "Herdr")))
    }
}
