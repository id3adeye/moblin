import Foundation

private let congestionWindow: ContinuousClock.Duration = .milliseconds(500)
private let calmTime: ContinuousClock.Duration = .seconds(1)
private let increaseInterval: ContinuousClock.Duration = .milliseconds(500)

class AdaptiveBitrateSrtlaSmart: AdaptiveBitrate {
    private var targetBitrate: Int64
    private var currentBitrate: Int64 = adaptiveBitrateStart
    private var minimumBitrate = adaptiveBitrateBelaboxSettings.minimumBitrate
    private var hasBeenCongested = false
    private var latestCongestedTime: ContinuousClock.Instant?
    private var latestIncreaseTime: ContinuousClock.Instant?
    private var windowStartTime: ContinuousClock.Instant?
    private var windowStartStats: SmartSchedulerStats?

    init(targetBitrate: UInt32, delegate: any AdaptiveBitrateDelegate) {
        self.targetBitrate = Int64(targetBitrate)
        super.init(delegate: delegate)
    }

    override func setTargetBitrate(bitrate: UInt32) {
        targetBitrate = Int64(bitrate)
    }

    override func setSettings(settings: AdaptiveBitrateSettings) {
        logger.info("adaptive-bitrate: Using settings \(settings)")
        minimumBitrate = settings.minimumBitrate
    }

    override func getCurrentBitrate() -> UInt32 {
        UInt32(currentBitrate)
    }

    override func getCurrentMaximumBitrateInKbps() -> Int64 {
        currentBitrate / 1000
    }

    override func update(stats: StreamStats) {
        update(stats: stats, now: .now)
        super.update(stats: stats)
    }

    func update(stats: StreamStats, now: ContinuousClock.Instant) {
        guard let schedulerStats = stats.smartSchedulerStats else {
            return
        }
        var bitrate = currentBitrate
        if schedulerStats.capacity > 0 {
            if isCongested(schedulerStats: schedulerStats, now: now) {
                bitrate = decrease(bitrate: bitrate, capacity: schedulerStats.capacity)
                hasBeenCongested = true
                latestCongestedTime = now
            } else if canIncrease(now: now) {
                bitrate = increase(bitrate: bitrate, capacity: schedulerStats.capacity)
                latestIncreaseTime = now
            }
        }
        bitrate = stats.limitByTransportBitrate(bitrate: bitrate)
        bitrate = max(min(bitrate, targetBitrate), minimumBitrate)
        if bitrate != currentBitrate {
            currentBitrate = bitrate
            delegate?.adaptiveBitrateSetVideoStreamBitrate(bitrate: UInt32(bitrate))
        }
    }

    private func isCongested(schedulerStats: SmartSchedulerStats, now: ContinuousClock.Instant) -> Bool {
        guard let windowStartTime, let windowStartStats else {
            startWindow(schedulerStats: schedulerStats, now: now)
            return false
        }
        guard windowStartTime.duration(to: now) >= congestionWindow else {
            return false
        }
        startWindow(schedulerStats: schedulerStats, now: now)
        let packets = schedulerStats.numberOfPackets - windowStartStats.numberOfPackets
        let congestedPackets = schedulerStats.numberOfCongestedPackets - windowStartStats
            .numberOfCongestedPackets
        return 2 * congestedPackets > packets
    }

    private func startWindow(schedulerStats: SmartSchedulerStats, now: ContinuousClock.Instant) {
        windowStartTime = now
        windowStartStats = schedulerStats
    }

    private func decrease(bitrate: Int64, capacity: Int64) -> Int64 {
        let newBitrate = min(bitrate * 8 / 10, capacity * 8 / 10)
        logAdaptiveAcion(
            actionTaken: """
            Congested: Decreasing bitrate from \(bitrate / 1000)k to \(newBitrate / 1000)k, \
            capacity \(capacity / 1000)k
            """
        )
        return newBitrate
    }

    private func canIncrease(now: ContinuousClock.Instant) -> Bool {
        if let latestCongestedTime, latestCongestedTime.duration(to: now) < calmTime {
            return false
        }
        if let latestIncreaseTime, latestIncreaseTime.duration(to: now) < increaseInterval {
            return false
        }
        return true
    }

    private func increase(bitrate: Int64, capacity: Int64) -> Int64 {
        if !hasBeenCongested {
            bitrate * 125 / 100
        } else if bitrate < capacity * 7 / 10 {
            bitrate * 115 / 100
        } else {
            bitrate * 105 / 100
        }
    }
}
