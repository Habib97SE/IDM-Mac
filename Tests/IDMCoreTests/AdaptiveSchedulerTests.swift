import Foundation
import Testing

@testable import IDMCore

/// A clock the test advances by hand.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Duration = .zero

    func advance(by duration: Duration) { lock.withLock { now += duration } }
    var read: SegmentScheduler.Clock { { self.lock.withLock { self.now } } }
}

struct AdaptiveSchedulerTests {
    let mb: Int64 = 1_000_000

    /// Two segments of 50 MB; after 2 s, segment 0 runs at `speed0` MB/s and segment 1 at `speed1`.
    private func twoMeasuredSegments(speed0: Double, speed1: Double) async -> (SegmentScheduler, ManualClock) {
        let clock = ManualClock()
        let scheduler = SegmentScheduler(totalLength: 100 * mb, minimumSplitSize: 1 * mb, clock: clock.read)
        _ = await scheduler.claim()
        _ = await scheduler.claim()  // No speeds known yet: halves into [0, 50M) and [50M, 100M).
        clock.advance(by: .seconds(2))
        _ = await scheduler.reserve(0, count: Int(speed0 * 2 * Double(mb)))
        _ = await scheduler.reserve(1, count: Int(speed1 * 2 * Double(mb)))
        return (scheduler, clock)
    }

    @Test func splitsTheSegmentThatWillFinishLastInProportionToSpeed() async {
        let (scheduler, _) = await twoMeasuredSegments(speed0: 3, speed1: 1)
        // ETA: segment 0 = 44 MB / 3 MB/s ≈ 15 s; segment 1 = 48 MB / 1 MB/s = 48 s.
        // A new connection is expected to run at the 2 MB/s average, so it should
        // take 2/3 of segment 1's remaining 48 MB.
        let newID = await scheduler.claim()
        #expect(newID == 2)
        let splitPoint = await scheduler.bounds(of: 1).end
        #expect(abs(splitPoint - 68 * mb) <= 1)
        #expect(await scheduler.bounds(of: 2).end == 100 * mb)
        #expect(await scheduler.bounds(of: 0).end == 50 * mb)  // Untouched.
    }

    @Test func slowSegmentIsTakenOverEntirely() async {
        let (scheduler, _) = await twoMeasuredSegments(speed0: 3, speed1: 0.1)
        let newID = await scheduler.claim()
        #expect(newID == 2)
        let slow = await scheduler.bounds(of: 1)
        #expect(slow.position == slow.end)  // Old owner has nothing left and will stop.
        #expect(await scheduler.bounds(of: 2) == (slow.position, 100 * mb))
    }

    @Test func stalledSegmentIsTakenOverByTheConnectionThatFinished() async {
        let (scheduler, clock) = await twoMeasuredSegments(speed0: 3, speed1: 3)
        // Segment 1 stops receiving anything; segment 0 keeps going at 3 MB/s until done.
        for _ in 0..<14 {
            clock.advance(by: .seconds(1))
            _ = await scheduler.reserve(0, count: Int(3 * mb))
        }
        clock.advance(by: .milliseconds(500))
        #expect(await scheduler.reserve(0, count: Int(3 * mb)).remaining == 0)
        await scheduler.release(0)

        // Segment 1's speed has decayed to ~0.36 MB/s with no new samples, far
        // below the ~3 MB/s the finishing connection just achieved.
        let newID = await scheduler.claim(after: 0)
        let stalled = await scheduler.bounds(of: 1)
        #expect(newID == 2)
        #expect(stalled.position == stalled.end)
    }

    @Test func finishingConnectionsOwnSpeedSizesItsShare() async {
        let clock = ManualClock()
        let scheduler = SegmentScheduler(totalLength: 20 * mb, minimumSplitSize: mb / 10, clock: clock.read)
        _ = await scheduler.claim()
        _ = await scheduler.claim()  // [0, 10M) and [10M, 20M)
        clock.advance(by: .seconds(2))
        _ = await scheduler.reserve(0, count: Int(2 * mb))
        _ = await scheduler.reserve(1, count: Int(6 * mb))
        clock.advance(by: .seconds(2))
        _ = await scheduler.reserve(0, count: Int(2 * mb))  // 1 MB/s, 6 MB left
        #expect(await scheduler.reserve(1, count: Int(4 * mb)).remaining == 0)  // 2.5 MB/s, done
        await scheduler.release(1)

        // The finishing connection ran at 2.5 MB/s vs. 1 MB/s, so it takes
        // 2.5 / 3.5 ≈ 71% of segment 0's remaining 6 MB, not half. (The average
        // of the *active* segments would be just 1 MB/s, giving 50%.)
        _ = await scheduler.claim(after: 1)
        let given = await scheduler.bounds(of: 2)
        let share = Double(given.end - given.position) / Double(6 * mb)
        #expect(abs(share - 2.5 / 3.5) < 0.01)
    }

    @Test func noTakeoverBeforeSpeedIsMeasurable() async {
        let clock = ManualClock()
        let scheduler = SegmentScheduler(totalLength: 100 * mb, minimumSplitSize: 1 * mb, clock: clock.read)
        _ = await scheduler.claim()
        _ = await scheduler.claim()
        clock.advance(by: .milliseconds(500))
        _ = await scheduler.reserve(0, count: Int(10 * mb))
        _ = await scheduler.reserve(1, count: 1)
        _ = await scheduler.claim()
        // Speeds are unknown under the 1 s observation window, so it falls back to halving.
        let segments = await scheduler.snapshot()
        #expect(segments.allSatisfy { $0.remaining > 0 })
    }

    @Test func nonAdaptiveModeAlwaysHalvesLargest() async {
        let clock = ManualClock()
        let scheduler = SegmentScheduler(
            totalLength: 100 * mb, minimumSplitSize: 1 * mb, tuning: .init(adaptive: false), clock: clock.read
        )
        _ = await scheduler.claim()
        _ = await scheduler.claim()
        clock.advance(by: .seconds(2))
        _ = await scheduler.reserve(0, count: Int(6 * mb))
        _ = await scheduler.reserve(1, count: Int(1 * mb / 5))
        _ = await scheduler.claim()
        // Segment 1 has the most bytes left (49.8 MB) and is halved, not taken over.
        let slow = await scheduler.bounds(of: 1)
        #expect(slow.end - slow.position == (50 * mb - mb / 5) / 2)
    }

    @Test func durableRangesOnlyIncludeCommittedBytes() async {
        let scheduler = SegmentScheduler(totalLength: 1000, minimumSplitSize: 10)
        _ = await scheduler.claim()
        _ = await scheduler.reserve(0, count: 300)
        await scheduler.commit(0, upTo: 200)  // The last 100 bytes are reserved but not yet written.
        #expect(await scheduler.durableRanges() == [SegmentRange(start: 0, written: 200, end: 1000)])
    }

    @Test func resumedSchedulerContinuesFromWrittenBytes() async {
        let ranges = [
            SegmentRange(start: 0, written: 500, end: 500),
            SegmentRange(start: 500, written: 700, end: 1000),
        ]
        let scheduler = SegmentScheduler(totalLength: 1000, minimumSplitSize: 10, resuming: ranges)
        #expect(await scheduler.isComplete == false)
        #expect(await scheduler.claim() == 1)
        #expect(await scheduler.bounds(of: 1) == (700, 1000))
    }
}
