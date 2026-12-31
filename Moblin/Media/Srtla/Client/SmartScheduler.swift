import Foundation

private let assumedRate = 500_000.0 / 8_000_000
private let minimumRate = 50000.0 / 8_000_000
private let minimumWindow = 10.0 * 1400
private let maximumArrivalTimeUs = 1_000_000.0

struct SmartSchedulerStats {
    var capacity: Int64
    var numberOfPackets: Int
    var numberOfCongestedPackets: Int
}

private struct Candidate {
    let index: Int
    let isFull: Bool
    let isRepeat: Bool
    let arrivalTimeUs: Double
    let cost: Double

    func isBetter(than other: Candidate) -> Bool {
        if isFull != other.isFull {
            !isFull
        } else if isRepeat != other.isRepeat {
            !isRepeat
        } else {
            cost < other.cost
        }
    }
}

struct SmartScheduler {
    private var numberOfPackets = 0
    private var numberOfCongestedPackets = 0

    mutating func selectLinkForData(links: [SmartLink],
                                    sn: UInt32,
                                    isRetransmission: Bool,
                                    count: Int,
                                    now: Int64) -> Int?
    {
        let averageRate = averageRate(links: links, now: now)
        var best: Candidate?
        for (index, link) in links.enumerated() where !link.isStalled {
            let rate = plannedRate(link: link, averageRate: averageRate, now: now)
            let load = Double(link.bytesInFlight + count)
            let isFull = load > max(2 * rate * link.minimumRttUs(), minimumWindow)
            if isFull {
                link.setFull(now: now)
            }
            let arrivalTimeUs = (link.currentRttUs(now: now) / 2 + load / rate) / (1 - min(link.loss, 0.9))
            let candidate = Candidate(index: index,
                                      isFull: isFull,
                                      isRepeat: isRetransmission && link.hasSent(sn: sn),
                                      arrivalTimeUs: arrivalTimeUs,
                                      cost: isFull ? arrivalTimeUs : arrivalTimeUs / link.priority)
            if best.map({ candidate.isBetter(than: $0) }) ?? true {
                best = candidate
            }
        }
        guard let best else {
            return nil
        }
        numberOfPackets += 1
        guard best.isFull else {
            return best.index
        }
        numberOfCongestedPackets += 1
        return best.arrivalTimeUs < maximumArrivalTimeUs ? best.index : nil
    }

    func selectLinkForControl(links: [SmartLink]) -> Int? {
        links.indices.min { first, second in
            if links[first].isStalled != links[second].isStalled {
                links[second].isStalled
            } else {
                links[first].smoothRttUs ?? .infinity < links[second].smoothRttUs ?? .infinity
            }
        }
    }

    func getStats(links: [SmartLink], now: Int64) -> SmartSchedulerStats {
        let averageRate = averageRate(links: links, now: now)
        var capacity = 0.0
        for link in links where !link.isStalled {
            capacity += plannedRate(link: link, averageRate: averageRate, now: now) * (1 - link.loss)
        }
        return SmartSchedulerStats(capacity: Int64(8_000_000 * capacity),
                                   numberOfPackets: numberOfPackets,
                                   numberOfCongestedPackets: numberOfCongestedPackets)
    }

    private func plannedRate(link: SmartLink, averageRate: Double, now: Int64) -> Double {
        let rate = knownRate(link: link, now: now)
        if link.wasRecentlyFull(now: now) {
            return rate
        } else {
            return max(rate, averageRate, assumedRate)
        }
    }

    private func knownRate(link: SmartLink, now: Int64) -> Double {
        let rate = link.measuredRate(now: now)
        return rate > 0 ? max(rate, minimumRate) : assumedRate
    }

    private func averageRate(links: [SmartLink], now: Int64) -> Double {
        var sum = 0.0
        var count = 0
        for link in links where !link.isStalled {
            sum += knownRate(link: link, now: now)
            count += 1
        }
        return count > 0 ? sum / Double(count) : assumedRate
    }
}
