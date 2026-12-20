import Foundation

enum OriginalCatchUpFIFOTests {
    static func run() {
        let check = SelfTests.assert
        func pcm(_ value: Int16, _ frames: Int) -> Data {
            Array(repeating: value.littleEndian, count: frames).withUnsafeBytes { Data($0) }
        }
        func drain(_ fifo: inout OriginalCatchUpFIFO) -> Data {
            var result = Data()
            var withinBudget = true
            while let part = fifo.pop(maxBytes: 961) {
                withinBudget = withinBudget && part.count <= 960 && part.count.isMultiple(of: 2)
                result.append(part)
            }
            check(withinBudget, "VAD FIFO: reads obey the device budget")
            return result
        }
        let word = pcm(2_400, 4_800), quietWord = pcm(35, 480), pause = pcm(0, 24_000)
        var fifo = OriginalCatchUpFIFO()
        let original = word + pause + quietWord
        _ = fifo.append(original)
        check(drain(&fifo) == original, "VAD FIFO: unknown, failed or late analysis preserves every PCM sample")
        _ = fifo.append(original)
        let base = original.count / 2
        fifo.confirmPause((base + 4_800 + 4_608)..<(base + 4_800 + 24_000 - 4_608))
        let compact = drain(&fifo)
        check(compact == word + pcm(0, 9_216) + quietWord,
              "VAD FIFO: only the confirmed pause interior is removed; quiet onset is exact")
        check(fifo.skippedFrames == 14_784, "VAD FIFO: removed duration is observable")
        _ = fifo.append(quietWord)
        fifo.confirmPause(0..<24_000)
        check(drain(&fifo) == quietWord, "VAD FIFO: stale source timestamps cannot delete a fresh word")

        var cut = OriginalCatchUpFIFO()
        _ = cut.append(original)
        cut.confirmPause(4_800..<(4_800 + 24_000))
        cut.disableCompaction()
        cut.confirmPause(4_800..<(4_800 + 24_000))
        check(drain(&cut) == original, "VAD FIFO: hard cut revokes existing and late pause permissions")

        var live = OriginalCatchUpFIFO()
        _ = live.appendLive(original, limit: original.count)
        live.confirmPause(0..<original.count / 2)
        check(drain(&live) == original, "VAD FIFO: ordinary live audio ignores pause confirmations")
        for _ in 0..<100 { _ = live.appendLive(word, limit: 4_800) }
        check(live.bufferedBytes == 4_800 && drain(&live) == Data(word.suffix(4_800)),
              "VAD FIFO: blocked ordinary monitoring retains the bounded fresh window")

        var limited = OriginalCatchUpFIFO(maxSeconds: 0.03)
        _ = limited.append(quietWord)
        check(!limited.append(word) && !limited.append(Data([1])) && limited.pop(maxBytes: 1) == nil,
              "VAD FIFO: rejected packets are atomic and do not evict admitted words")
        check(limited.pop(maxBytes: Int.max) == quietWord, "VAD FIFO: overflow leaves the queued word intact")
        limited.reset()
        check(limited.bufferedBytes == 0 && limited.endFrame == 0, "VAD FIFO: explicit reset starts a new source timeline")

        var long = OriginalCatchUpFIFO()
        let data = (0..<200).reduce(into: Data()) { $0.append(pcm(Int16($1 + 100), 480)) }
        _ = long.append(data)
        check(drain(&long) == data, "VAD FIFO: storage reclamation preserves sample order")
        var reserve = OriginalCatchUpFIFO()
        _ = reserve.append(pause)
        reserve.confirmPause(0..<24_000)
        check(drain(&reserve).count == 5_760, "VAD FIFO: pause removal never drains below the 120 ms live reserve")
    }
}
