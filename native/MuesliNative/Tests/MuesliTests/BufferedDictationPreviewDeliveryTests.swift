import Testing
import MuesliCore
@testable import MuesliNativeApp

@Suite("Buffered dictation preview delivery")
@MainActor
struct BufferedDictationPreviewDeliveryTests {
    @MainActor
    private final class Editor {
        var revisions: [UInt64] = []
        var blocked: [UInt64: CheckedContinuation<Bool, Never>] = [:]
        var entered: [UInt64: CheckedContinuation<Void, Never>] = [:]

        func deliver(_ update: BufferedTranscriptionUpdate) async -> Bool {
            revisions.append(update.revision)
            return await withCheckedContinuation { continuation in
                blocked[update.revision] = continuation
                entered.removeValue(forKey: update.revision)?.resume()
            }
        }

        func waitFor(_ revision: UInt64) async {
            if blocked[revision] != nil { return }
            await withCheckedContinuation { entered[revision] = $0 }
        }

        func acknowledge(_ revision: UInt64, accepted: Bool = true) {
            blocked.removeValue(forKey: revision)?.resume(returning: accepted)
        }
    }

    private func update(_ revision: UInt64) -> BufferedTranscriptionUpdate {
        .init(committedText: "stable ", tail: "draft \(revision)", revision: revision)
    }

    @Test func onlyCommittedGroupsReachTheEditor() async {
        var delivered: [BufferedTranscriptionUpdate] = []
        let delivery = BufferedDictationPreviewDelivery(deliver: {
            delivered.append($0)
            return true
        })
        delivery.offer(.init(committedText: "Hello", tail: " speculative words", revision: 1))
        await delivery.waitUntilIdle()
        delivery.offer(.init(committedText: "Hello", tail: " revised hypothesis", revision: 2))
        await delivery.waitUntilIdle()
        delivery.offer(.init(committedText: "Hello world", tail: " uncertain ending", revision: 3))
        await delivery.waitUntilIdle()
        #expect(delivered.map(\.text) == ["Hello", "Hello", "Hello world"])
        #expect(delivered.allSatisfy { $0.tail.isEmpty })
    }

    @Test func soundCuesNeverReachTheCursorAcrossCommitBoundaries() async {
        var delivered: [String] = []
        let delivery = BufferedDictationPreviewDelivery(deliver: {
            delivered.append($0.text)
            return true
        })
        for (index, text) in ["Hello *cric", "Hello *crickets*", "Hello *crickets* world"].enumerated() {
            delivery.offer(.init(committedText: text, tail: " [cheers]", revision: UInt64(index + 1)))
            await delivery.waitUntilIdle()
        }
        #expect(delivered == ["Hello", "Hello", "Hello world"])
    }

    @Test func slowEditorReceivesOnlyCurrentAndNewestPreview() async {
        let editor = Editor()
        var completed: [UInt64] = []
        let delivery = BufferedDictationPreviewDelivery(deliver: editor.deliver,
            onResult: { completed.append($0.revision); #expect($1) })
        delivery.offer(update(1))
        await editor.waitFor(1)
        for revision in UInt64(2)...1000 { delivery.offer(update(revision)) }
        #expect(editor.revisions == [1])
        editor.acknowledge(1)
        await editor.waitFor(1000)
        #expect(editor.revisions == [1, 1000])
        editor.acknowledge(1000)
        await delivery.waitUntilIdle()
        #expect(completed == [1, 1000])
    }

    @Test func stoppingDiscardsPendingButAllowsActiveAcknowledgment() async {
        let editor = Editor()
        let delivery = BufferedDictationPreviewDelivery(deliver: editor.deliver)
        delivery.offer(update(1))
        await editor.waitFor(1)
        delivery.offer(update(2))
        delivery.close()
        delivery.offer(update(3))
        editor.acknowledge(1)
        await delivery.waitUntilIdle()
        #expect(editor.revisions == [1])
    }

    @Test func failedWriteNeverDispatchesQueuedOrLaterPreviews() async {
        let editor = Editor()
        var results: [Bool] = []
        let delivery = BufferedDictationPreviewDelivery(deliver: editor.deliver,
            onResult: { _, accepted in results.append(accepted) })
        delivery.offer(update(1))
        await editor.waitFor(1)
        delivery.offer(update(2))
        editor.acknowledge(1, accepted: false)
        await delivery.waitUntilIdle()
        delivery.offer(update(3))
        await delivery.waitUntilIdle()
        #expect(editor.revisions == [1])
        #expect(results == [false])
    }

    @Test func staleAndDuplicateRevisionsCannotReplaceNewest() async {
        let editor = Editor()
        let delivery = BufferedDictationPreviewDelivery(deliver: editor.deliver)
        delivery.offer(update(2))
        delivery.offer(update(1))
        await editor.waitFor(2)
        delivery.offer(update(4))
        delivery.offer(update(3))
        delivery.offer(update(2))
        editor.acknowledge(2)
        await editor.waitFor(4)
        editor.acknowledge(4)
        await delivery.waitUntilIdle()
        #expect(editor.revisions == [2, 4])
        delivery.offer(update(4))
        await delivery.waitUntilIdle()
        #expect(editor.revisions == [2, 4])
    }

    @Test func appendOnlyPipelineAppliesDictionaryAndPreservesSpacing() {
        var pipeline = BufferedAppendOnlyTextPipeline(
            customWords: [CustomWord(word: "musely", replacement: "muesli")],
            applyFillerFilter: false
        )
        #expect(pipeline.advance(committedText: "Hello") == "Hello")
        #expect(pipeline.advance(committedText: "Hello from musely") == "Hello from muesli")
        #expect(pipeline.advance(committedText: "Hello from musely app") == "Hello from muesli app")
        #expect(pipeline.advance(committedText: "Short") == "Hello from muesli app")
    }

    @Test func appendOnlyPipelineFiltersFillersWithoutDoubleSpaces() {
        var pipeline = BufferedAppendOnlyTextPipeline(applyFillerFilter: true)
        #expect(pipeline.advance(committedText: "Hello") == "Hello")
        #expect(pipeline.advance(committedText: "Hello um") == "Hello")
        #expect(pipeline.advance(committedText: "Hello um world") == "Hello world")
    }

    @Test func appendOnlyPipelineFinalizesOnlyRemainingRawTail() {
        var pipeline = BufferedAppendOnlyTextPipeline(
            customWords: [CustomWord(word: "gdocs", replacement: "Google Docs")],
            applyFillerFilter: false
        )
        #expect(pipeline.advance(committedText: "Testing live") == "Testing live")
        #expect(pipeline.finalizeCanvasText(rawFinalTranscript: "Testing live inside gdocs.") == "Testing live inside Google Docs.")
    }

    @Test func appendOnlyPipelineDoesNotDuplicateOnPunctuationOrCasingShift() {
        var pipeline = BufferedAppendOnlyTextPipeline()
        #expect(pipeline.advance(committedText: "Hello world this is a test") == "Hello world this is a test")
        #expect(pipeline.finalizeCanvasText(rawFinalTranscript: "Hello, world this is a test and more") == "Hello world this is a test and more")
    }

    @Test func appendOnlyPipelineFailsClosedOnDivergedFallbackTranscript() {
        var pipeline = BufferedAppendOnlyTextPipeline()
        #expect(pipeline.advance(committedText: "Hello world") == "Hello world")
        #expect(pipeline.finalizeCanvasText(rawFinalTranscript: "Completely different rewrite") == "Hello world")
    }

    @Test func appendOnlyPipelineStripsSoundCuesConsistentlyOnFinalize() {
        var withTail = BufferedAppendOnlyTextPipeline()
        #expect(withTail.advance(committedText: "Hello [music] world") == "Hello world")
        #expect(withTail.finalizeCanvasText(rawFinalTranscript: "Hello [music] world again") == "Hello world again")

        var cueOnly = BufferedAppendOnlyTextPipeline()
        #expect(cueOnly.advance(committedText: "Hello") == "Hello")
        #expect(cueOnly.finalizeCanvasText(rawFinalTranscript: "Hello [applause]") == "Hello")
    }

    @Test func appendOnlyPipelinePreservesTrailingPunctuationWithoutDuplication() {
        var doubleSpace = BufferedAppendOnlyTextPipeline()
        #expect(doubleSpace.advance(committedText: "Hello  world") == "Hello world")
        #expect(doubleSpace.finalizeCanvasText(rawFinalTranscript: "Hello  world.") == "Hello world.")

        var shifted = BufferedAppendOnlyTextPipeline()
        #expect(shifted.advance(committedText: "Hello world") == "Hello world")
        #expect(shifted.finalizeCanvasText(rawFinalTranscript: "Hello, world.") == "Hello world.")

        var alreadyPunctuated = BufferedAppendOnlyTextPipeline()
        #expect(alreadyPunctuated.advance(committedText: "Hello, world.") == "Hello, world.")
        #expect(alreadyPunctuated.finalizeCanvasText(rawFinalTranscript: "Hello world.") == "Hello, world.")
    }

    @Test func appendOnlyPipelinePreservesLeadingNewlineAcrossCommitBoundary() {
        var pipeline = BufferedAppendOnlyTextPipeline()
        #expect(pipeline.advance(committedText: "Hello") == "Hello")
        #expect(pipeline.advance(committedText: "Hello\nworld") == "Hello\nworld")
    }

    @Test func appendOnlyPipelinePreservesBoundaryPunctuationWhenPrefixShifts() {
        var shifted = BufferedAppendOnlyTextPipeline()
        #expect(shifted.advance(committedText: "Hello world") == "Hello world")
        #expect(shifted.finalizeCanvasText(rawFinalTranscript: "Hello, world. Again") == "Hello world. Again")

        var noDuplicate = BufferedAppendOnlyTextPipeline()
        #expect(noDuplicate.advance(committedText: "Hello world.") == "Hello world.")
        #expect(noDuplicate.finalizeCanvasText(rawFinalTranscript: "Hello, world. Again") == "Hello world. Again")

        var newline = BufferedAppendOnlyTextPipeline()
        #expect(newline.advance(committedText: "Hello world") == "Hello world")
        #expect(newline.finalizeCanvasText(rawFinalTranscript: "Hello, world.\nNext line") == "Hello world.\nNext line")
    }

    @Test func appendOnlyPipelineSelectsEarliestTrailingAnchorMatch() {
        var pipeline = BufferedAppendOnlyTextPipeline()
        #expect(pipeline.advance(committedText: "Hello") == "Hello")
        #expect(pipeline.advance(committedText: "Hi Hello there Hello again") == "Hello there Hello again")
    }

    @Test func appendOnlyPipelineAlignsUnspacedScriptsAcrossInsertedPunctuation() {
        var withTail = BufferedAppendOnlyTextPipeline()
        #expect(withTail.advance(committedText: "你好世界") == "你好世界")
        #expect(withTail.finalizeCanvasText(rawFinalTranscript: "你好，世界。再见") == "你好世界。再见")

        var trailingOnly = BufferedAppendOnlyTextPipeline()
        #expect(trailingOnly.advance(committedText: "你好世界") == "你好世界")
        #expect(trailingOnly.finalizeCanvasText(rawFinalTranscript: "你好，世界。") == "你好世界。")
    }
}
