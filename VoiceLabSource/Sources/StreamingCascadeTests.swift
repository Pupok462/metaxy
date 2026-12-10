import Foundation

// Deterministic, no network, audio devices or credentials.
enum StreamingCascadeTests {
    @MainActor static func run() {
        func require(_ value: Bool, _ label: String) {
            SelfTests.assert(value, "streaming cascade: " + label)
        }
        func committed(_ text: String, _ ordinal: Int, _ now: Double) -> StreamingASRCommit {
            .init(ordinal: ordinal, source: text, receivedAt: now,
                  firstPartialAt: nil, lastRevisionAt: nil, partialRevisions: 0)
        }
        do {
            var asr = StreamingASRState()
            let early = try asr.accept(["message_type": "partial_transcript", "text": "I approved 50"], now: 1)
            require(early == nil && asr.partial == "I approved 50", "partial is not committed")
            let revised = try asr.accept(["message_type": "partial_transcript", "text": "I did not approve 15."], now: 1.2)
            require(revised == nil && asr.partial == "I did not approve 15.", "revision replaces, preserves negation and digits")
            _ = try asr.accept(["message_type": "partial_transcript", "text": "I did not approve 15."], now: 1.3)
            let final = try asr.accept(["message_type": "committed_transcript", "text": "I did not approve 15."], now: 1.4)
            require(final?.source == "I did not approve 15." && final?.ordinal == 1 &&
                    final?.partialRevisions == 2 && final?.lastRevisionAt == 1.2 && asr.partial.isEmpty,
                    "only committed final returned; keepalive does not reset revision age")
            let ancillary = try asr.accept(["message_type": "committed_transcript_with_timestamps", "text": "I did not approve 15."], now: 1.5)
            require(ancillary == nil, "ancillary result is not a second commit")
            let repeated1 = try asr.accept(["message_type": "committed_transcript", "text": "Again."], now: 2)
            let repeated2 = try asr.accept(["message_type": "committed_transcript", "text": "Again."], now: 2.5)
            require(repeated1?.source == repeated2?.source && repeated1?.ordinal == 2 &&
                    repeated2?.ordinal == 3, "legitimate repeated turns remain distinct")
            _ = try asr.accept(["message_type": "partial_transcript", "text": "discarded noise"], now: 2.6)
            let empty = try asr.accept(["message_type": "committed_transcript", "text": "  "], now: 2.7)
            require(empty == nil && asr.partial.isEmpty && asr.nextOrdinal == 4, "empty commit resets partial, advances no ordinal")
            let changedFinal = try asr.accept(["message_type": "committed_transcript", "text": "No."], now: 2.8)
            require(changedFinal?.source == "No." && changedFinal?.ordinal == 4 &&
                    changedFinal?.firstPartialAt == nil, "final without matching partial is authoritative")
        } catch { require(false, "ASR state handles documented events") }

        for kind in ["auth_error", "invalid_request", "session_time_limit_exceeded", "queue_overflow",
                     "resource_exhausted", "insufficient_audio_activity", "commit_throttled"] {
            do {
                _ = try StreamingASRParser.committed(["message_type": kind])
                require(false, "explicit error for " + kind)
            } catch {
                require(true, "explicit error for " + kind)
            }
        }
        do {
            _ = try StreamingASRParser.committed(["message_type": "committed_transcript"])
            require(false, "malformed committed event fails")
        } catch { require(true, "malformed committed event fails") }

        var fragments = StreamingFragmentBuffer()
        require(fragments.accept(committed("We use the", 1, 10)).isEmpty && fragments.pending != nil,
                "briefly hold clearly unfinished committed fragment")
        let coalesced = fragments.accept(committed("hybrid search.", 2, 10.4))
        require(coalesced.count == 1 && coalesced.first?.source == "We use the hybrid search." &&
                coalesced.first?.firstOrdinal == 1 && coalesced.first?.lastOrdinal == 2 && fragments.pending == nil,
                "merge contiguous commits without text rewrite")
        let short = fragments.accept(committed("No.", 3, 11))
        require(short.first?.source == "No.", "complete short correction is immediate")
        require(fragments.accept(committed("The number is 415", 4, 12)).isEmpty, "guard numeric pause")
        require(fragments.expire(now: 12.5) == nil, "fragment cannot expire prematurely")
        let timeout = fragments.expire(now: 12.66)
        require(timeout?.source == "The number is 415" && fragments.pending == nil,
                "bounded wait releases unmodified source")
        let fresh = fragments.accept(committed("Да.", 5, 13))
        let repeated = fragments.accept(committed("Да.", 6, 13.01))
        require(fresh.first?.source == "Да." && repeated.first?.source == "Да." &&
                fresh.first?.firstOrdinal != repeated.first?.firstOrdinal, "complete adjacent repetitions both emitted")

        require(fragments.accept(committed("because", 7, 14)).isEmpty, "hold first fragment")
        require(fragments.accept(committed("if", 8, 14.3)).isEmpty, "hold second fragment within original deadline")
        require(fragments.expire(now: 14.66)?.source == "because if", "deadline does not extend on subsequent commits")
        require(fragments.accept(committed("and", 9, 15)).isEmpty, "cap setup")
        require(fragments.accept(committed("if", 10, 15.1)).isEmpty, "cap second part")
        let capped = fragments.accept(committed("the", 11, 15.2))
        require(capped.first?.source == "and if the" && capped.first?.count == 3 && fragments.pending == nil,
                "maximum join count prevents unbounded fragmentation")

        require(fragments.accept(committed("for", 12, 16)).isEmpty, "late join setup")
        let expiredAndNext = fragments.accept(committed("Hello.", 13, 17))
        require(expiredAndNext.map(\.source) == ["for", "Hello."], "late next commit never swallows expired fragment")
        require(fragments.accept(committed("и", 14, 18)).isEmpty, "stop setup")
        fragments.reset()
        require(fragments.expire(now: 20) == nil, "stop clears pending timer state")

        var context = StreamingRecentContext()
        for index in 1...5 { context.append(source: "source \(index)", target: "target \(index)") }
        require(context.pairs.count == 4 && context.pairs.first?.source == "source 2" &&
                context.pairs.last?.target == "target 5", "recent context keeps whole matching pairs")
        context.append(source: String(repeating: "a", count: 1600), target: String(repeating: "б", count: 1400))
        require(context.pairs.count == 1 && context.pairs.first?.source.count == 1600 &&
                context.pairs.first?.target.count == 1400, "bounded context evicts whole pairs, never slices words")
        context.append(source: String(repeating: "a", count: 3001), target: "b")
        require(context.pairs.isEmpty, "oversize context not silently truncated")

        let queue = StreamingBoundedQueue<Int>(capacity: 2, stage: "test")
        do {
            try queue.offer(1)
            try queue.offer(2)
            require(true, "bounded queue accepts capacity")
            do {
                try queue.offer(3)
                require(false, "full queue raises explicit failure")
            } catch { require(true, "full queue raises explicit failure") }
        } catch { require(false, "fixture queue capacity") }
        queue.finish()
        do {
            try queue.offer(4)
            require(false, "closed queue refuses later work")
        } catch { require(true, "closed queue refuses later work") }

        // Verify the wire configuration and 24k PCM without opening a socket.
        let session = URLSession(configuration: .ephemeral)
        let pipeline = StreamingCascade(target: "ru", eleven: "fixture", textKey: "fixture", session: session)
        let request = pipeline.request(source: "en")
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        func value(_ key: String) -> String? { query.first { $0.name == key }?.value }
        require(value("model_id") == "scribe_v3_live" && value("commit_strategy") == "turn_prediction" &&
                value("vad_silence_threshold_secs") == "0.55" && value("audio_format") == "pcm_24000",
                "documented fast coherent-turn request")
        let pcm = Data(repeating: 5, count: 2880)
        let packet = pipeline.audio(pcm, level: 0.9)
        let encoded = (packet["audio_base_64"] as? String).flatMap { Data(base64Encoded: $0) }
        require(encoded == pcm && packet["sample_rate"] as? Int == 24000 &&
                packet["commit"] as? Bool == false, "native PCM unchanged; no forced mid-word commit")
        pipeline.stop()
        pipeline.stop()
        session.invalidateAndCancel()
    }
}
