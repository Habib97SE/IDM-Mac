import Testing

@testable import IDMCore

struct SegmentSchedulerTests {
    @Test func firstClaimTakesWholeFile() async {
        let scheduler = SegmentScheduler(totalLength: 1000, minimumSplitSize: 10)
        let id = await scheduler.claim()
        #expect(id == 0)
        #expect(await scheduler.bounds(of: 0) == (0, 1000))
    }

    @Test func idleConnectionSplitsLargestSegmentInHalf() async {
        let scheduler = SegmentScheduler(totalLength: 1000, minimumSplitSize: 10)
        _ = await scheduler.claim()
        _ = await scheduler.reserve(0, count: 200)  // position 200, 800 remaining

        let newID = await scheduler.claim()
        #expect(newID == 1)
        #expect(await scheduler.bounds(of: 0) == (200, 600))
        #expect(await scheduler.bounds(of: 1) == (600, 1000))
    }

    @Test func splitsEvenlyAcrossManyConnections() async {
        let scheduler = SegmentScheduler(totalLength: 8000, minimumSplitSize: 10)
        for _ in 0..<8 { #expect(await scheduler.claim() != nil) }
        let sizes = await scheduler.snapshot().map(\.remaining)
        #expect(sizes == Array(repeating: 1000, count: 8))
    }

    @Test func reserveIsClampedAfterSplit() async {
        let scheduler = SegmentScheduler(totalLength: 100, minimumSplitSize: 1)
        _ = await scheduler.claim()
        _ = await scheduler.claim()  // segment 0 is now [0, 50)

        let result = await scheduler.reserve(0, count: 80)
        #expect(result.offset == 0)
        #expect(result.allowed == 50)
        #expect(result.remaining == 0)
    }

    @Test func doesNotSplitBelowMinimum() async {
        let scheduler = SegmentScheduler(totalLength: 100, minimumSplitSize: 60)
        _ = await scheduler.claim()
        #expect(await scheduler.claim() == nil)
    }

    @Test func releasedUnfinishedSegmentIsReclaimedFirst() async {
        let scheduler = SegmentScheduler(totalLength: 1000, minimumSplitSize: 10)
        _ = await scheduler.claim()
        _ = await scheduler.reserve(0, count: 100)
        await scheduler.release(0)

        #expect(await scheduler.claim() == 0)
        #expect(await scheduler.bounds(of: 0) == (100, 1000))
    }

    @Test func completesOnlyWhenAllBytesCommitted() async {
        let scheduler = SegmentScheduler(totalLength: 100, minimumSplitSize: 1)
        _ = await scheduler.claim()
        _ = await scheduler.claim()
        _ = await scheduler.reserve(0, count: 50)
        _ = await scheduler.reserve(1, count: 50)
        #expect(await scheduler.isComplete == false)  // Reserved, not yet written.
        await scheduler.commit(0, upTo: 50)
        await scheduler.commit(1, upTo: 100)
        #expect(await scheduler.isComplete)
    }
}

struct ContentRangeTests {
    @Test func parsesKnownTotal() {
        #expect(ContentRange("bytes 0-0/12345") == ContentRange(first: 0, last: 0, total: 12345))
    }

    @Test func parsesUnknownTotal() {
        #expect(ContentRange("bytes 10-19/*")?.total == nil)
    }

    @Test(arguments: ["", "bytes 5-1/10", "items 0-1/10", "bytes 0-9/5", "bytes x-1/10"])
    func rejectsInvalid(_ header: String) {
        #expect(ContentRange(header) == nil)
    }
}

extension ContentRange {
    init(first: Int64, last: Int64, total: Int64?) {
        self = ContentRange("bytes \(first)-\(last)/\(total.map(String.init) ?? "*")")!
    }
}
