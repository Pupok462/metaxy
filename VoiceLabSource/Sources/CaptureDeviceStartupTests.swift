import Foundation

/// Exercise the real lifecycle coordinator with an intentionally blocked HAL substitute.
@MainActor enum CaptureDeviceStartupTests {
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        let gate = DispatchSemaphore(value: 0)
        private var begins = 0, cleanups = 0
        private var worker = false
        func begin(blocked: Bool = false) {
            lock.withLock { begins += 1; worker = !Thread.isMainThread }
            if blocked { gate.wait() }
        }
        func clean() { lock.withLock { cleanups += 1 } }
        var snapshot: (Int, Int, Bool) { lock.withLock { (begins, cleanups, worker) } }
    }

    private static func eventually(_ predicate: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate()
    }

    static func run() async {
        func check(_ value: Bool, _ label: String) { SelfTests.assert(value, "capture lifecycle: " + label) }
        let ready = Probe()
        let normal = CaptureDeviceStartup(begin: { ready.begin() }, cleanup: { ready.clean() })
        do { try await normal.start(timeout: 1) } catch { check(false, "ordinary start succeeds") }
        check(ready.snapshot.0 == 1 && ready.snapshot.2, "HAL start runs off the main thread")
        do { try await normal.start(); check(false, "duplicate start rejected") } catch {}
        check(ready.snapshot.1 == 0, "duplicate start leaves the running device intact")
        normal.stop(); normal.stop()
        let cleaned = await eventually { ready.snapshot.1 == 1 }
        check(cleaned, "stop cleans a running device exactly once")

        let timed = Probe()
        let timeout = CaptureDeviceStartup(begin: { timed.begin(blocked: true) }, cleanup: { timed.clean() })
        do { try await timeout.start(timeout: 0.05); check(false, "blocked start times out") }
        catch { check(!(error is CancellationError), "timeout reports a startup failure") }
        check(timed.snapshot.0 == 1 && timed.snapshot.1 == 0, "timeout never tears down an in-flight HAL start")
        timed.gate.signal()
        let lateCleaned = await eventually { timed.snapshot.1 == 1 }
        check(lateCleaned, "late HAL completion is retired instead of becoming ready")
        timeout.stop()
        check(timed.snapshot.1 == 1, "timeout and stop cannot double-clean")

        let cancelled = Probe()
        let cancellation = CaptureDeviceStartup(begin: { cancelled.begin(blocked: true) }, cleanup: { cancelled.clean() })
        let task = Task { try await cancellation.start(timeout: 1) }
        let began = await eventually { cancelled.snapshot.0 == 1 }
        check(began, "cancellation fixture reaches HAL start")
        task.cancel()
        do { try await task.value; check(false, "cancellation returns before HAL") }
        catch { check(error is CancellationError, "cancellation preserves its error") }
        check(cancelled.snapshot.1 == 0, "cancellation defers physical cleanup until HAL returns")
        cancelled.gate.signal()
        let cancelledCleaned = await eventually { cancelled.snapshot.1 == 1 }
        check(cancelledCleaned, "cancelled late completion cleans once")

        let stopped = Probe()
        let before = CaptureDeviceStartup(begin: { stopped.begin() }, cleanup: { stopped.clean() })
        before.stop()
        do { try await before.start(); check(false, "start after stop rejected") }
        catch { check(error is CancellationError, "stopped capture stays stopped") }
        let stoppedCleaned = await eventually { stopped.snapshot.1 == 1 }
        check(stoppedCleaned && stopped.snapshot.0 == 0, "stop before start never enters HAL")

        let failed = Probe()
        let failure = CaptureDeviceStartup(begin: { failed.begin(); throw CallError("Synthetic HAL failure") }, cleanup: { failed.clean() })
        do { try await failure.start(); check(false, "HAL error propagated") }
        catch { check(error.localizedDescription.contains("Synthetic HAL failure"), "original HAL failure preserved") }
        let failedCleaned = await eventually { failed.snapshot.1 == 1 }
        check(failedCleaned, "failed HAL start releases its resources")
    }
}
