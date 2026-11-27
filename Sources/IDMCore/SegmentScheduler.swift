import Foundation

/// A point-in-time view of one segment, for progress reporting and UI.
public struct SegmentSnapshot: Sendable, Equatable, Identifiable {
    public let id: Int
    /// First byte of the segment (inclusive).
    public let start: Int64
    /// Next byte to be written.
    public let position: Int64
    /// End of the segment (exclusive). Shrinks when the segment is split.
    public let end: Int64
    /// Whether a connection currently owns this segment.
    public let isActive: Bool
    /// Recent throughput of the owning connection, once measurable.
    public let bytesPerSecond: Double?

    public var received: Int64 { position - start }
    public var remaining: Int64 { end - position }
}

/// The durable form of a segment: bytes `[start, written)` are on disk and
/// `[written, end)` are still needed.
public struct SegmentRange: Codable, Sendable, Equatable {
    public var start: Int64
    public var written: Int64
    public var end: Int64

    public init(start: Int64, written: Int64, end: Int64) {
        self.start = start
        self.written = written
        self.end = end
    }
}

/// Owns the segment table of one download and implements dynamic segmentation.
///
/// Every byte range is half-open: `[start, end)`. Connections ask for work with
/// `claim()`. When no unassigned work is left, an in-flight segment is split and
/// the back part goes to the idle connection. The original owner keeps streaming
/// and discovers its new, smaller `end` via `reserve`.
///
/// With adaptive splitting (the default) the scheduler measures each segment's
/// throughput and:
/// - splits the segment that will finish *last* (remaining / speed), not the one
///   with the most bytes left;
/// - splits it in proportion to the two connections' speeds, so both should
///   finish together;
/// - lets an idle connection take over the whole remainder of a segment whose
///   connection is far slower than average (stalled or throttled), which is
///   what normally makes the last few percent of a download crawl.
public actor SegmentScheduler {
    /// Monotonic time since an arbitrary origin. Injectable for tests.
    public typealias Clock = @Sendable () -> Duration

    public struct Tuning: Sendable {
        public var adaptive: Bool
        /// Throughput is measured over this trailing window.
        public var speedWindow: Duration
        /// A segment's speed is unknown until it has been owned this long.
        public var minimumObservation: Duration
        /// Take over a segment whose speed is below this fraction of average.
        public var takeoverRatio: Double
        /// Estimated cost of opening a new connection, used to decide whether a
        /// takeover is worth it.
        public var connectionSetupCost: Duration

        public init(
            adaptive: Bool = true,
            speedWindow: Duration = .seconds(3),
            minimumObservation: Duration = .seconds(1),
            takeoverRatio: Double = 0.3,
            connectionSetupCost: Duration = .milliseconds(300)
        ) {
            self.adaptive = adaptive
            self.speedWindow = speedWindow
            self.minimumObservation = minimumObservation
            self.takeoverRatio = takeoverRatio
            self.connectionSetupCost = connectionSetupCost
        }
    }

    struct Sample {
        let time: Duration
        let position: Int64
    }

    struct Segment {
        let id: Int
        let start: Int64
        /// Reserved frontier: bytes before it have been handed to a writer.
        var position: Int64
        /// Committed frontier: bytes before it are written to the file.
        var written: Int64
        var end: Int64
        var isAssigned: Bool
        var assignedAt: Duration = .zero
        /// Sparse (≥100 ms apart) position samples; the first is the speed anchor.
        var samples: [Sample] = []
        /// The owning connection's speed on its previous segment, if known.
        var expectedSpeed: Double?
        /// Speed of the owning connection when it released the segment.
        var finalSpeed: Double?
        var remaining: Int64 { end - position }
    }

    public let totalLength: Int64
    public let minimumSplitSize: Int64
    private let tuning: Tuning
    private let clock: Clock
    /// Segment ids are indices into this array; segments are never removed.
    private var segments: [Segment]

    public init(
        totalLength: Int64,
        minimumSplitSize: Int64 = 512 * 1024,
        resuming ranges: [SegmentRange]? = nil,
        tuning: Tuning = Tuning(),
        clock: @escaping Clock = SegmentScheduler.systemClock()
    ) {
        precondition(totalLength >= 0, "totalLength must not be negative")
        self.totalLength = totalLength
        self.minimumSplitSize = max(1, minimumSplitSize)
        self.tuning = tuning
        self.clock = clock
        let initial = ranges ?? (totalLength > 0 ? [SegmentRange(start: 0, written: 0, end: totalLength)] : [])
        self.segments = initial.enumerated().map { index, range in
            Segment(id: index, start: range.start, position: range.written, written: range.written, end: range.end, isAssigned: false)
        }
    }

    public static func systemClock() -> Clock {
        let origin = ContinuousClock.now
        return { ContinuousClock.now - origin }
    }

    // MARK: - Work distribution

    /// Hands work to an idle connection, or returns nil when nothing can be
    /// taken right now. Pass the connection's previous segment so its measured
    /// speed sizes the new work; otherwise the average speed is assumed.
    ///
    /// A nil result doesn't mean the download is done: while `hasUnfinishedWork`
    /// is true the connection should wait and ask again, because a segment may
    /// become worth taking over once its speed is known.
    public func claim(after previous: Int? = nil) -> Int? {
        let now = clock()
        let ownSpeed = previous.flatMap { segments[$0].finalSpeed }.flatMap { $0 > 0 ? $0 : nil }
        if let free =
            segments
            .filter({ !$0.isAssigned && $0.remaining > 0 })
            .max(by: { $0.remaining < $1.remaining })
        {
            assign(free.id, at: now, expectedSpeed: ownSpeed)
            return free.id
        }

        let active = segments.filter { $0.isAssigned && $0.remaining > 0 }
        guard !active.isEmpty else { return nil }
        guard tuning.adaptive, let newSpeed = ownSpeed ?? averageSpeed(at: now) else {
            return splitLargestInHalf(active, at: now)
        }

        // Latest-finishing segment first; fall back to the next if it can't be split.
        // A segment too new to measure is assumed to run at its owner's last known
        // speed, and failing that at the newcomer's.
        let ranked = active.map { segment -> (segment: Segment, measured: Double?, estimate: Double, eta: Double) in
            let measured = speed(of: segment, at: now)
            let estimate = max(measured ?? segment.expectedSpeed ?? newSpeed, 1)
            return (segment, measured, estimate, Double(segment.remaining) / estimate)
        }
        .sorted { $0.eta > $1.eta }

        for (segment, measured, estimate, eta) in ranked {
            if let measured, measured < tuning.takeoverRatio * newSpeed,
                Double(segment.remaining) / newSpeed + seconds(tuning.connectionSetupCost) < eta
            {
                return split(segment.id, newPartSize: segment.remaining, at: now, expectedSpeed: ownSpeed, reason: "takeover")
            }
            let newPart = Int64(Double(segment.remaining) * newSpeed / (estimate + newSpeed))
            if newPart >= minimumSplitSize, segment.remaining - newPart >= minimumSplitSize {
                return split(segment.id, newPartSize: newPart, at: now, expectedSpeed: ownSpeed, reason: "split")
            }
        }
        return nil
    }

    /// Whether any bytes are still unclaimed or in flight.
    public var hasUnfinishedWork: Bool {
        segments.contains { $0.remaining > 0 }
    }

    private func splitLargestInHalf(_ active: [Segment], at now: Duration) -> Int? {
        guard
            let largest =
                active
                .filter({ $0.remaining >= 2 * minimumSplitSize })
                .max(by: { $0.remaining < $1.remaining })
        else { return nil }
        return split(largest.id, newPartSize: largest.remaining - largest.remaining / 2, at: now, expectedSpeed: nil, reason: "halve")
    }

    /// Moves the last `newPartSize` bytes of a segment into a new, assigned segment.
    private func split(_ id: Int, newPartSize: Int64, at now: Duration, expectedSpeed: Double?, reason: String) -> Int {
        trace(
            "\(reason) seg\(id): \(segments[id].remaining / 1000) KB left at \(Self.format(speed(of: segments[id], at: now)))"
                + " → new seg\(segments.count) gets \(newPartSize / 1000) KB (claimer \(Self.format(expectedSpeed)))")
        let splitPoint = segments[id].end - newPartSize
        let newID = segments.count
        segments.append(
            Segment(id: newID, start: splitPoint, position: splitPoint, written: splitPoint, end: segments[id].end, isAssigned: false))
        segments[id].end = splitPoint
        assign(newID, at: now, expectedSpeed: expectedSpeed)
        return newID
    }

    private func assign(_ id: Int, at now: Duration, expectedSpeed: Double?) {
        segments[id].isAssigned = true
        segments[id].assignedAt = now
        segments[id].expectedSpeed = expectedSpeed
        segments[id].samples = [Sample(time: now, position: segments[id].position)]
    }

    // MARK: - Tracing

    /// Set IDM_TRACE=1 to log scheduling decisions to stderr.
    private static let isTracing = ProcessInfo.processInfo.environment["IDM_TRACE"] != nil

    private func trace(_ message: @autoclosure () -> String) {
        guard Self.isTracing else { return }
        let line = String(format: "%7.2fs ", seconds(clock())) + message() + "\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    private static func format(_ speed: Double?) -> String {
        speed.map { String(format: "%.2f MB/s", $0 / 1e6) } ?? "? MB/s"
    }

    // MARK: - Progress from connections

    /// The segment's current write position and (possibly shrunk) end.
    public func bounds(of id: Int) -> (position: Int64, end: Int64) {
        (segments[id].position, segments[id].end)
    }

    /// Reserves up to `count` bytes at the segment's current position and
    /// advances it. Returns the file offset to write at, how many bytes may be
    /// written (fewer than `count` if a split moved the end), and how many
    /// bytes remain in the segment afterwards. Call `commit` once written.
    public func reserve(_ id: Int, count: Int) -> (offset: Int64, allowed: Int, remaining: Int64) {
        let offset = segments[id].position
        let allowed = Int(min(Int64(count), max(0, segments[id].remaining)))
        segments[id].position += Int64(allowed)
        recordSample(id)
        return (offset, allowed, segments[id].remaining)
    }

    /// Records that bytes up to `offset` (exclusive) are written to disk.
    public func commit(_ id: Int, upTo offset: Int64) {
        segments[id].written = max(segments[id].written, min(offset, segments[id].end))
    }

    /// Marks the segment as no longer owned by a connection. Unfinished
    /// released segments are handed out again by `claim()`.
    public func release(_ id: Int) {
        // A shorter window than for takeover decisions: this only sizes the
        // connection's next share, and short segments are common near the end.
        segments[id].finalSpeed = speed(of: segments[id], at: clock(), minimumObservation: .milliseconds(300))
        trace("seg\(id) released at \(Self.format(segments[id].finalSpeed))")
        segments[id].isAssigned = false
    }

    public var isComplete: Bool {
        segments.allSatisfy { $0.written == $0.end }
    }

    // MARK: - Reporting

    public func snapshot() -> [SegmentSnapshot] {
        let now = clock()
        return segments.map {
            SegmentSnapshot(
                id: $0.id, start: $0.start, position: $0.position, end: $0.end,
                isActive: $0.isAssigned, bytesPerSecond: $0.isAssigned ? speed(of: $0, at: now) : nil
            )
        }
    }

    /// What is safely on disk, for persisting resume state.
    public func durableRanges() -> [SegmentRange] {
        segments.map { SegmentRange(start: $0.start, written: $0.written, end: $0.end) }
    }

    // MARK: - Speed estimation

    private func recordSample(_ id: Int) {
        let now = clock()
        guard let last = segments[id].samples.last, now - last.time >= .milliseconds(100) else { return }
        segments[id].samples.append(Sample(time: now, position: segments[id].position))
        // Keep exactly one sample older than the window as the anchor.
        while segments[id].samples.count >= 2, segments[id].samples[1].time <= now - tuning.speedWindow {
            segments[id].samples.removeFirst()
        }
    }

    /// Bytes per second since the anchor sample. Measured against *now*, so a
    /// stalled connection's speed decays towards zero even with no new samples.
    func speed(of segment: Segment, at now: Duration, minimumObservation: Duration? = nil) -> Double? {
        guard segment.isAssigned, now - segment.assignedAt >= minimumObservation ?? tuning.minimumObservation,
            let anchor = segment.samples.first
        else { return nil }
        let elapsed = seconds(now - anchor.time)
        guard elapsed > 0 else { return nil }
        return Double(segment.position - anchor.position) / elapsed
    }

    /// Expected speed of a fresh connection: the mean of measurable active segments.
    private func averageSpeed(at now: Duration) -> Double? {
        let speeds = segments.filter { $0.remaining > 0 }.compactMap { speed(of: $0, at: now) }
        guard !speeds.isEmpty else { return nil }
        let mean = speeds.reduce(0, +) / Double(speeds.count)
        return mean > 0 ? mean : nil
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
