import Collections
import Foundation

private let ipUdpHeaderSize = 28
private let reorderTimeUs: Int64 = 30000
private let rateSampleTimeUs: Int64 = 100_000
private let rateWindowUs: Int64 = 1_000_000
private let minimumRttWindowUs: Int64 = 10_000_000
private let maximumLogCount = 8192
private let defaultRttUs = 100_000.0

private struct SentPacket {
    let sn: UInt32
    let size: Int
    let sentAt: Int64
    var inFlight: Bool
}

private struct Sample {
    let time: Int64
    let value: Double
}

final class SmartLink {
    var priority: Double
    private(set) var isStalled = false
    private(set) var bytesInFlight = 0
    private(set) var loss = 0.0
    private(set) var smoothRttUs: Double?
    private var latestKeepaliveSentAt: Int64?
    private var unansweredSince: Int64?
    private var minimumRtts: Deque<Sample> = []
    private var log: Deque<SentPacket> = []
    private var rateStartTime: Int64?
    private var rateByteCount = 0.0
    private var rates: Deque<Sample> = []
    private var latestRate: Double?
    private var averagePacketSize = 0.0
    private var latestFullTime: Int64?

    init(priority: Double) {
        self.priority = priority
    }

    func minimumRttUs() -> Double {
        minimumRtts.first?.value ?? defaultRttUs
    }

    func currentRttUs(now: Int64) -> Double {
        let waitingTime = unansweredSince.map { Double(now - $0) } ?? 0
        return max(smoothRttUs ?? defaultRttUs, waitingTime)
    }

    func measuredRate(now: Int64) -> Double {
        let bestRate = rates.map(\.value).max() ?? 0
        guard isQueueing(now: now) else {
            return bestRate
        }
        let rate = min(latestRate ?? bestRate, bestRate)
        let elapsed = rateStartTime.map { now - $0 } ?? 0
        guard elapsed >= 2 * rateSampleTimeUs else {
            return rate
        }
        return min(rate, (rateByteCount + 10 * averagePacketSize) / Double(elapsed))
    }

    func wasRecentlyFull(now: Int64) -> Bool {
        guard let latestFullTime else {
            return false
        }
        return now - latestFullTime < 1_000_000
    }

    func setFull(now: Int64) {
        latestFullTime = now
    }

    func hasSent(sn: UInt32) -> Bool {
        log.contains { $0.sn == sn }
    }

    func dataPacketSent(sn: UInt32, count: Int, now: Int64) {
        let size = count + ipUdpHeaderSize
        log.append(SentPacket(sn: sn, size: size, sentAt: now, inFlight: true))
        bytesInFlight += size
        if averagePacketSize == 0 {
            averagePacketSize = Double(size)
        } else {
            averagePacketSize = 0.95 * averagePacketSize + 0.05 * Double(size)
        }
        unansweredSince = unansweredSince ?? now
        if log.count > maximumLogCount {
            removeOldestPacket()
        }
    }

    func keepaliveSent(now: Int64) {
        latestKeepaliveSentAt = now
        unansweredSince = unansweredSince ?? now
    }

    func keepaliveReceived(sentAt: Int64, now: Int64) {
        guard sentAt > 0, sentAt <= now, now - sentAt <= 10_000_000 else {
            return
        }
        for index in log.indices {
            guard log[index].sentAt <= sentAt else {
                break
            }
            if log[index].inFlight {
                log[index].inFlight = false
                bytesInFlight -= log[index].size
            }
        }
        answerReceived(sentAt: sentAt, now: now)
    }

    func srtlaAckReceived(sns: [UInt32], now: Int64) {
        var latestSentAt: Int64?
        for sn in sns {
            latestSentAt = nil
            guard let index = log.firstIndex(where: { $0.sn == sn }) else {
                continue
            }
            let packet = log.remove(at: index)
            if packet.inFlight {
                bytesInFlight -= packet.size
            }
            loss -= loss / 200
            latestSentAt = packet.sentAt
        }
        updateRate(byteCount: Double(sns.count) * averagePacketSize, now: now)
        guard let latestSentAt else {
            return
        }
        while let packet = log.first, packet.sentAt + reorderTimeUs < latestSentAt {
            removeOldestPacket()
            loss += (1 - loss) / 200
        }
        answerReceived(sentAt: latestSentAt, now: now)
    }

    func updateStalled(now: Int64) {
        guard !isStalled, let unansweredSince else {
            return
        }
        let patience = (4 * (smoothRttUs ?? 75000)).clamped(to: 300_000 ... 1_000_000)
        guard Double(now - unansweredSince) > patience else {
            return
        }
        isStalled = true
        smoothRttUs = nil
        log.removeAll()
        bytesInFlight = 0
        rateStartTime = nil
        rateByteCount = 0
    }

    private func isQueueing(now: Int64) -> Bool {
        currentRttUs(now: now) > 2 * minimumRttUs() + 50000
    }

    private func removeOldestPacket() {
        guard let packet = log.popFirst(), packet.inFlight else {
            return
        }
        bytesInFlight -= packet.size
    }

    private func answerReceived(sentAt: Int64, now: Int64) {
        unansweredSince = log.first { $0.inFlight && $0.sentAt > sentAt }?.sentAt
        if let latestKeepaliveSentAt, latestKeepaliveSentAt > sentAt {
            unansweredSince = min(unansweredSince ?? latestKeepaliveSentAt, latestKeepaliveSentAt)
        }
        let rtt = Double(now - sentAt)
        updateMinimumRtt(rtt: rtt, now: now)
        if isStalled, rtt > 2 * minimumRttUs() + 100_000 {
            return
        }
        isStalled = false
        if let smoothRttUs {
            self.smoothRttUs = smoothRttUs + (rtt - smoothRttUs) / 8
        } else {
            smoothRttUs = rtt
        }
    }

    private func updateMinimumRtt(rtt: Double, now: Int64) {
        while let sample = minimumRtts.first, sample.time + minimumRttWindowUs <= now {
            minimumRtts.removeFirst()
        }
        while let sample = minimumRtts.last, sample.value >= rtt {
            minimumRtts.removeLast()
        }
        minimumRtts.append(Sample(time: now, value: rtt))
    }

    private func updateRate(byteCount: Double, now: Int64) {
        guard let rateStartTime else {
            rateStartTime = now
            return
        }
        rateByteCount += byteCount
        let elapsed = now - rateStartTime
        guard elapsed >= rateSampleTimeUs else {
            return
        }
        let rate = rateByteCount / Double(elapsed)
        latestRate = rate
        while let sample = rates.first, sample.time + rateWindowUs <= now {
            rates.removeFirst()
        }
        rates.append(Sample(time: now, value: rate))
        self.rateStartTime = now
        rateByteCount = 0
    }
}
