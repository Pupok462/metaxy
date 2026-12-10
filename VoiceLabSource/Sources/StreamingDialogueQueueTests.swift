import Foundation

enum StreamingDialogueQueueTests {
    @MainActor static func run() {
        func check(_ value: Bool, _ label: String) {
            SelfTests.assert(value, "dialogue voice queue: " + label)
        }
        func commit(_ ordinal: Int, _ text: String) -> StreamingASRCommit {
            .init(ordinal: ordinal, source: text, receivedAt: Double(ordinal),
                  firstPartialAt: nil, lastRevisionAt: nil, partialRevisions: 0)
        }
        let segment1 = StreamingSourceSegment(commit(1, "We use the")).appending(commit(2, "hybrid search."))
        let segment2 = StreamingSourceSegment(commit(3, "Again."))
        let segment3 = StreamingSourceSegment(commit(4, "Again."))
        func clause(_ segment: StreamingSourceSegment, _ number: Int, _ text: String) -> StreamingDialogueWork {
            .clause(.init(segment: segment, clause: number, text: text, enqueuedAt: 0))
        }
        func end(_ segment: StreamingSourceSegment, _ number: Int) -> StreamingDialogueWork {
            .segmentEnd(.init(segment: segment, lastClause: number, enqueuedAt: 0))
        }
        func rejected(_ original: StreamingDialogueOrder, _ work: StreamingDialogueWork) -> Bool {
            var copy = original
            do { _ = try copy.accept(work); return false } catch { return true }
        }
        var order = StreamingDialogueOrder()
        check(rejected(order, end(segment1, 1)), "end cannot open an empty socket")
        check(rejected(order, clause(segment1, 2, "Late.")), "first clause must be numbered one")
        check(rejected(order, clause(segment2, 1, "Early.")), "later segment cannot start first")
        check(rejected(order, clause(segment1, 1, "  ")), "empty clause rejected")
        do {
            let open = try order.accept(clause(segment1, 1, "We use it."))
            check(open == .open && order.active?.firstOrdinal == 1 && order.active?.lastOrdinal == 2,
                  "start one session on first immutable clause of joined ASR segment")
            check(rejected(order, clause(segment1, 1, "We use it.")), "duplicate ordinal rejected")
            check(rejected(order, clause(segment1, 3, "Skip.")), "clause gaps rejected")
            check(rejected(order, clause(segment2, 1, "Again.")), "next segment cannot interleave")
            check(rejected(order, end(segment1, 2)), "end must match accepted clause count")
            check(rejected(order, end(segment2, 1)), "end cannot close a different segment")
            let append = try order.accept(clause(segment1, 2, "We use it."))
            check(append == .append && order.acceptedClauses == 2,
                  "identical legitimate phrase extends existing socket")
            let finish = try order.accept(end(segment1, 2))
            check(finish == .finish && order.active == nil && order.lastFinishedOrdinal == 2,
                  "one explicit segment-end sentinel")
            check(rejected(order, end(segment1, 2)), "duplicate end rejected")
            check(rejected(order, clause(segment1, 3, "After end.")), "late clause rejected after segment end")
            let open2 = try order.accept(clause(segment2, 1, "Again."))
            let finish2 = try order.accept(end(segment2, 1))
            let open3 = try order.accept(clause(segment3, 1, "Again."))
            let finish3 = try order.accept(end(segment3, 1))
            check(open2 == .open && finish2 == .finish && open3 == .open && finish3 == .finish &&
                  order.lastFinishedOrdinal == 4, "identical successive committed segments get separate sessions")
            order.reset()
            check(order.active == nil && order.acceptedClauses == 0 && order.lastFinishedOrdinal == 0,
                  "stop invalidates all segment state")
        } catch { check(false, "valid work sequence") }

        let queue = StreamingBoundedQueue<StreamingDialogueWork>(capacity: 2, stage: "fixture WS")
        do {
            try queue.offer(clause(segment1, 1, "First."))
            try queue.offer(end(segment1, 1))
            check(true, "bounded capacity includes end sentinel")
            do {
                try queue.offer(clause(segment2, 1, "Second."))
                check(false, "overflow explicitly fails instead of dropping clause")
            } catch { check(true, "overflow explicitly fails instead of dropping clause") }
        } catch { check(false, "queue setup") }
        queue.finish()
        do {
            try queue.offer(end(segment2, 1))
            check(false, "closed queue rejects later sentinel")
        } catch { check(true, "closed queue rejects later sentinel") }

        check(VoiceEngine.streamingCascadeWS.isCascade && VoiceEngine.streamingCascadeWS.isStreamingCascade &&
              VoiceEngine.streamingCascadeWS.capturePacketBytes == VoiceEngine.streamingCascade.capturePacketBytes &&
              VoiceEngine.streamingCascadeWS.rate == VoiceEngine.streamingCascade.rate,
              "WS engine retains cascade consent/credential, frame-duration and cost classification")
        check(VoiceEngine.streamingCascadeWS.benchmarkID != VoiceEngine.streamingCascade.benchmarkID &&
              VoiceProfile.streamingWS.incoming == .streamingCascadeWS &&
              VoiceProfile.streamingWS.outgoing == .streamingCascadeWS &&
              VoiceProfile.streaming.incoming == .streamingCascade && VoiceProfile.streaming.outgoing == .streamingCascade,
              "separate experimental WS profile; HTTP baseline retained")
    }
}
