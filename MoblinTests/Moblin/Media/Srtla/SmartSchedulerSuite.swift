import Foundation
@testable import Moblin
import Testing

private let millisecond: Int64 = 1000
private let second: Int64 = 1_000_000
private let packetSize = 1332

private struct Event {
    let time: Int64
    let handler: () -> Void
}

private class Path {
    let link: SmartLink
    var kbps: Int64
    let delay: Int64
    var uplink = true
    var freeAt: Int64 = 0
    var batch: [UInt32] = []
    var numberOfSentPackets = 0
    var numberOfDeliveredPackets = 0
    var longestQueue: Int64 = 0

    init(kbps: Int64, delayMs: Int64, priority: Double = 1) {
        link = SmartLink(priority: priority)
        self.kbps = kbps
        delay = delayMs * millisecond
    }
}

private class Network {
    let paths: [Path]
    var scheduler = SmartScheduler()
    var now: Int64 = second
    var numberOfPackets = 0
    private var events: [Event] = []

    init(_ paths: [Path]) {
        self.paths = paths
        run(durationMs: 1000, kbps: 0)
    }

    func run(durationMs: Int64, kbps: Int64) {
        let endTime = now + durationMs * millisecond
        let interval = kbps == 0 ? Int64.max / 2 : Int64(packetSize) * 8000 / kbps
        var nextDataTime = kbps == 0 ? Int64.max : now
        var nextKeepaliveTime = now
        while now < endTime {
            let nextEventTime = events.first?.time ?? .max
            now = max(now, min(nextDataTime, nextKeepaliveTime, nextEventTime))
            if nextEventTime <= now {
                events.removeFirst().handler()
            } else if nextKeepaliveTime <= now {
                sendKeepalives()
                nextKeepaliveTime = now + 50 * millisecond
            } else {
                sendData()
                nextDataTime += interval
            }
        }
    }

    func resetCounters() {
        for path in paths {
            path.numberOfSentPackets = 0
            path.numberOfDeliveredPackets = 0
            path.longestQueue = 0
        }
    }

    func share(of path: Path) -> Double {
        let total = paths.map(\.numberOfSentPackets).reduce(0, +)
        return Double(path.numberOfSentPackets) / Double(max(total, 1))
    }

    private func schedule(at time: Int64, handler: @escaping () -> Void) {
        let index = events.firstIndex { $0.time > time } ?? events.count
        events.insert(Event(time: time, handler: handler), at: index)
    }

    private func transmit(path: Path, count: Int, onArrival: @escaping () -> Void) {
        path.freeAt = max(path.freeAt, now) + Int64(count + 28) * 8000 / path.kbps
        path.longestQueue = max(path.longestQueue, path.freeAt - now)
        if path.uplink {
            schedule(at: path.freeAt + path.delay, handler: onArrival)
        }
    }

    private func sendKeepalives() {
        for path in paths {
            let sentAt = now
            path.link.updateStalled(now: now)
            path.link.keepaliveSent(now: now)
            transmit(path: path, count: 10) {
                self.schedule(at: self.now + path.delay) {
                    path.link.keepaliveReceived(sentAt: sentAt, now: self.now)
                }
            }
        }
    }

    private func sendData() {
        let sn = UInt32(numberOfPackets)
        numberOfPackets += 1
        guard let index = scheduler.selectLinkForData(links: paths.map(\.link),
                                                      sn: sn,
                                                      isRetransmission: false,
                                                      count: packetSize,
                                                      now: now)
        else {
            return
        }
        let path = paths[index]
        path.numberOfSentPackets += 1
        path.link.dataPacketSent(sn: sn, count: packetSize, now: now)
        transmit(path: path, count: packetSize) {
            path.numberOfDeliveredPackets += 1
            path.batch.append(sn)
            guard path.batch.count == 10 else {
                return
            }
            let sns = path.batch
            path.batch.removeAll()
            self.schedule(at: self.now + path.delay) {
                path.link.srtlaAckReceived(sns: sns, now: self.now)
            }
        }
    }
}

private func makeStalledLink(now: Int64) -> SmartLink {
    let link = SmartLink(priority: 1)
    link.keepaliveSent(now: now - 5 * second)
    link.keepaliveReceived(sentAt: now - 5 * second, now: now - 5 * second + 60 * millisecond)
    link.keepaliveSent(now: now - 4 * second)
    link.updateStalled(now: now)
    return link
}

struct SmartSchedulerSuite {
    @Test
    func usesSlowerLinkWhenFasterLinksAreNotEnough() {
        let slow = Path(kbps: 1000, delayMs: 60)
        let network = Network([Path(kbps: 4000, delayMs: 20), Path(kbps: 3000, delayMs: 40), slow])
        network.run(durationMs: 10000, kbps: 6500)
        let delivered = network.paths.map(\.numberOfDeliveredPackets).reduce(0, +)
        #expect(Double(delivered) > 0.97 * Double(network.numberOfPackets))
        #expect(network.share(of: slow) > 0.05)
    }

    @Test
    func leavesDeadLinkWithinHalfASecond() {
        let dead = Path(kbps: 5000, delayMs: 20)
        let network = Network([dead, Path(kbps: 5000, delayMs: 20)])
        network.run(durationMs: 3000, kbps: 3000)
        dead.uplink = false
        network.run(durationMs: 500, kbps: 3000)
        network.resetCounters()
        network.run(durationMs: 2000, kbps: 3000)
        #expect(dead.numberOfSentPackets == 0)
    }

    @Test
    func returningLinkGetsItsShareBack() {
        let returning = Path(kbps: 5000, delayMs: 20)
        let network = Network([returning, Path(kbps: 5000, delayMs: 20)])
        network.run(durationMs: 3000, kbps: 3000)
        returning.uplink = false
        network.run(durationMs: 3000, kbps: 3000)
        returning.uplink = true
        network.run(durationMs: 1000, kbps: 3000)
        network.resetCounters()
        network.run(durationMs: 2000, kbps: 3000)
        #expect((0.35 ... 0.65).contains(network.share(of: returning)))
    }

    @Test
    func doesNotFloodCollapsedLink() {
        let collapsed = Path(kbps: 3000, delayMs: 50)
        let network = Network([collapsed, Path(kbps: 3000, delayMs: 30), Path(kbps: 2500, delayMs: 80)])
        network.run(durationMs: 5000, kbps: 5000)
        collapsed.kbps = 360
        network.run(durationMs: 4000, kbps: 5000)
        #expect(collapsed.longestQueue < 1500 * millisecond)
        network.resetCounters()
        network.run(durationMs: 5000, kbps: 5000)
        #expect(collapsed.numberOfSentPackets * (packetSize + 28) * 8 / 5000 < 500)
    }

    @Test
    func dropsLateDataButNotControlPackets() {
        let path = Path(kbps: 1000, delayMs: 20)
        let network = Network([path])
        network.run(durationMs: 5000, kbps: 4000)
        #expect(path.numberOfSentPackets < network.numberOfPackets)
        #expect(path.longestQueue < second)
        #expect(network.scheduler.selectLinkForControl(links: [path.link]) == 0)
    }

    @Test
    func capacityOfFullWeakLinkIsItsMeasuredRate() {
        let link = SmartLink(priority: 1)
        var now = second
        for batch in 0 ..< UInt32(10) {
            let sns = Array(10 * batch ..< 10 * batch + 10)
            for sn in sns {
                link.dataPacketSent(sn: sn, count: packetSize, now: now)
            }
            link.srtlaAckReceived(sns: sns, now: now + 60 * millisecond)
            now += 363 * millisecond
        }
        link.setFull(now: now)
        let stats = SmartScheduler().getStats(links: [link], now: now)
        #expect((290_000 ... 310_000).contains(stats.capacity))
    }

    @Test
    func prefersLinkWithHigherPriority() {
        let preferred = Path(kbps: 5000, delayMs: 30, priority: 5)
        let network = Network([Path(kbps: 5000, delayMs: 20), preferred])
        network.run(durationMs: 5000, kbps: 2000)
        #expect(network.share(of: preferred) > 0.9)
    }

    @Test
    func retransmissionAvoidsLinkThatLostThePacket() {
        let lossy = SmartLink(priority: 1)
        let other = SmartLink(priority: 1)
        lossy.dataPacketSent(sn: 1, count: packetSize, now: second)
        other.dataPacketSent(sn: 2, count: packetSize, now: second)
        other.dataPacketSent(sn: 3, count: packetSize, now: second)
        var scheduler = SmartScheduler()
        let index = scheduler.selectLinkForData(links: [lossy, other],
                                                sn: 1,
                                                isRetransmission: true,
                                                count: packetSize,
                                                now: second)
        #expect(index == 1)
    }

    @Test
    func noLinks() {
        var scheduler = SmartScheduler()
        let index = scheduler.selectLinkForData(links: [],
                                                sn: 1,
                                                isRetransmission: false,
                                                count: packetSize,
                                                now: second)
        #expect(index == nil)
        #expect(scheduler.selectLinkForControl(links: []) == nil)
        #expect(scheduler.getStats(links: [], now: second).capacity == 0)
    }

    @Test
    func controlPacketsUseStalledLinkOnlyWhenAlone() {
        let stalled = makeStalledLink(now: 10 * second)
        let scheduler = SmartScheduler()
        #expect(scheduler.selectLinkForControl(links: [stalled, SmartLink(priority: 1)]) == 1)
        #expect(scheduler.selectLinkForControl(links: [stalled]) == 0)
    }

    @Test(arguments: [
        (10 * second - 2 * second, true),
        (0, true),
        (10 * second - 60 * millisecond, false),
    ])
    func onlyPromptAnswerRevivesStalledLink(sentAt: Int64, isStalled: Bool) {
        let now = 10 * second
        let link = makeStalledLink(now: now)
        #expect(link.isStalled)
        link.keepaliveReceived(sentAt: sentAt, now: now)
        #expect(link.isStalled == isStalled)
    }
}
