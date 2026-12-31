import Foundation
@testable import Moblin
import Testing

private class Handler: AdaptiveBitrateDelegate {
    var bitrate: UInt32?

    func adaptiveBitrateSetVideoStreamBitrate(bitrate: UInt32) {
        self.bitrate = bitrate
    }
}

private func makeStats(capacity: Int64, packets: Int, congested: Int) -> StreamStats {
    StreamStats(rttMs: 30,
                packetsInFlight: 15,
                transportBitrate: 10_000_000,
                latency: 3000,
                mbpsSendRate: 5,
                relaxed: false,
                smartSchedulerStats: SmartSchedulerStats(capacity: capacity,
                                                         numberOfPackets: packets,
                                                         numberOfCongestedPackets: congested))
}

private struct Step {
    let capacity: Int64
    let congestedPercent: Int
    let seconds: Int
}

private struct Case: CustomTestStringConvertible {
    let testDescription: String
    let steps: [Step]
    let bitrate: ClosedRange<UInt32>
}

struct AdaptiveBitrateSrtlaSmartSuite {
    @Test(arguments: [
        Case(testDescription: "reaches target fast without congestion",
             steps: [Step(capacity: 9_000_000, congestedPercent: 0, seconds: 5)],
             bitrate: 5_000_000 ... 5_000_000),
        Case(testDescription: "keyframe bursts are not congestion",
             steps: [Step(capacity: 9_000_000, congestedPercent: 30, seconds: 5)],
             bitrate: 5_000_000 ... 5_000_000),
        Case(testDescription: "drops below capacity when congested",
             steps: [Step(capacity: 9_000_000, congestedPercent: 0, seconds: 5),
                     Step(capacity: 2_000_000, congestedPercent: 100, seconds: 1)],
             bitrate: 1_000_000 ... 1_600_000),
        Case(testDescription: "recovers after congestion",
             steps: [Step(capacity: 9_000_000, congestedPercent: 0, seconds: 5),
                     Step(capacity: 2_000_000, congestedPercent: 100, seconds: 1),
                     Step(capacity: 9_000_000, congestedPercent: 0, seconds: 10)],
             bitrate: 5_000_000 ... 5_000_000),
        Case(testDescription: "holds when no connection works",
             steps: [Step(capacity: 9_000_000, congestedPercent: 0, seconds: 5),
                     Step(capacity: 0, congestedPercent: 100, seconds: 3)],
             bitrate: 5_000_000 ... 5_000_000),
        Case(testDescription: "never below minimum",
             steps: [Step(capacity: 100_000, congestedPercent: 100, seconds: 10)],
             bitrate: 250_000 ... 250_000),
    ])
    private func bitrateFollowsCapacity(testCase: Case) {
        let handler = Handler()
        let adaptiveBitrate = AdaptiveBitrateSrtlaSmart(targetBitrate: 5_000_000, delegate: handler)
        var now = ContinuousClock.now
        var packets = 0
        var congested = 0
        for step in testCase.steps {
            for _ in 0 ..< step.seconds * 50 {
                now += .milliseconds(20)
                packets += 10
                congested += step.congestedPercent / 10
                let stats = makeStats(capacity: step.capacity, packets: packets, congested: congested)
                adaptiveBitrate.update(stats: stats, now: now)
            }
        }
        #expect(testCase.bitrate.contains(adaptiveBitrate.getCurrentBitrate()))
        #expect(handler.bitrate == adaptiveBitrate.getCurrentBitrate())
    }
}
