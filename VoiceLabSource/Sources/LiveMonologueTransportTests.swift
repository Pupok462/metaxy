import Foundation

enum LiveMonologueTransportTests {
    static func run() {
        let check = SelfTests.assert
        var frames = TranslationFrameBuffer()
        for bytes in [2_400, 1_920] {
            frames.append(Data(repeating: 23, count: bytes))
            let inFlight = frames.take(size: 1_920)
            frames.reset()
            check(inFlight == Data(repeating: 23, count: 1_920) && frames.count == 0,
                  "monologue: resetting consumed or partial capture while a send holds its frame is safe")
        }
        // Non-aligned device quanta leave a remainder across multiple
        // compactions. Every sample is reframed in order after a burst.
        var expected = Data()
        var actual = Data()
        for index in 0..<1001 {
            let chunk = Data(repeating: UInt8(truncatingIfNeeded:index), count: 482)
            expected.append(chunk)
            frames.append(chunk)
            while let sent = frames.take(size: 960) { actual.append(sent) }
        }
        if frames.count > 0, let last = frames.take(size:frames.count) { actual.append(last) }
        check(actual == expected, "monologue: PCM framing preserves an entire stream of unaligned mic callbacks")
        let slots = CaptureQueuePolicy.slots(packetBytes: 960, cloud: true, outgoingLiveSpeech: true)
        let stream = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingOldest(slots))
        var acceptedAll = true
        for packetNumber in 0..<200 {
            if case .enqueued = stream.continuation.yield(packetNumber) { continue }
            acceptedAll = false
        }
        let rejectedNewest: Bool
        if case .dropped(200) = stream.continuation.yield(200) { rejectedNewest = true }
        else { rejectedNewest = false }
        stream.continuation.finish()
        check(acceptedAll && rejectedNewest && slots == 200,
              "monologue: four seconds of outgoing mic packets retained in original order under pressure, excess reported")
        check(!CaptureQueuePolicy.stale(age: 3.75, cloud: true, outgoingLiveSpeech: true)
              && CaptureQueuePolicy.stale(age: 4.01, cloud: true, outgoingLiveSpeech: true)
              && CaptureQueuePolicy.stale(age: 1.3, cloud: true)
              && CaptureQueuePolicy.stale(age: 0.46, cloud: false, outgoingLiveSpeech: true),
              "monologue: brief sender stall tolerated, persistent backlog bounded, local route stays live")
        check(!ProviderProgressPolicy.mayRetry(expired:true, continuousPCM:true, wireGap:20,
                                              pendingVoice:true)
              && !ProviderProgressPolicy.mayRetry(expired:true, continuousPCM:true, wireGap:20,
                                                  translatedTextGap:1),
              "monologue: ongoing playout and recent target text protect a progressing translation from reconnect")
        check(ProviderProgressPolicy.mayRetry(expired:true, continuousPCM:true, wireGap:31,
                                             translatedTextGap:1)
              && ProviderProgressPolicy.mayRetry(expired:true, continuousPCM:true, wireGap:20,
                                                 translatedTextGap:4),
              "monologue: text progress cannot mask sustained missing voice indefinitely")
    }
}
