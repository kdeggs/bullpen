import BullpenCore
import Foundation
import Testing

@Suite("Automatic checks")
struct FrameChecksTests {
    /// A soft light that moves across, as an ordinary shot does.
    private func look(
        _ position: Double, light: Double = 0.6, noise: Int = 2, flat: FrameLook.Flat? = nil,
        size: (Int, Int) = (1920, 1080)
    ) -> FrameLook {
        var small = Data()
        var seed = UInt64(position * 1000) &+ 7
        for row in 0..<FrameLook.rows {
            for column in 0..<FrameLook.columns {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                let far = pow(Double(column) / 32 - position, 2) + pow(Double(row) / 18 - 0.5, 2)
                let value = 40 + 200 * light * exp(-far * 6) + Double(Int(seed >> 60) % (noise + 1))
                small.append(contentsOf: [UInt8(min(255, value)), UInt8(min(255, value * 0.8)), 60])
            }
        }
        return FrameLook(width: size.0, height: size.1, flat: flat, brightness: light, small: small)
    }
    private func black(_ flat: FrameLook.Flat = .oneColor) -> FrameLook {
        FrameLook(width: 1920, height: 1080, flat: flat, brightness: 0, small: Data(count: 32 * 18 * 3))
    }
    private func shot(_ count: Int = 60, _ change: (Int, inout FrameChecks.Facts) -> Void = { _, _ in })
        -> [FrameChecks.Facts]
    {
        (1...count).map { frame in
            var facts = FrameChecks.Facts(
                frame: frame, seconds: 72 + Double(frame * 37 % 3), look: look(Double(frame) / Double(count)))
            change(frame, &facts)
            return facts
        }
    }
    private func kinds(_ frames: [FrameChecks.Facts]) -> [Int: [FrameFlag.Kind]] {
        FrameChecks.flags(frames).mapValues { $0.map(\.kind) }
    }

    @Test("Each planted problem is found, and nothing beside it")
    func planted() {
        let frames = shot { frame, facts in
            switch frame {
            case 5: facts.damage = "It ends too early"
            case 10: facts.look = look(0.17, size: (960, 540))
            case 15: facts.look = black(.transparent)
            case 20: facts.look = black()
            case 25: facts.look = look(0.95)
            case 30: facts.wasReset = true
            case 35: facts.isOlder = true
            case 40: facts.seconds = 101
            default: break
            }
        }
        #expect(
            kinds(frames) == [
                5: [.damaged], 10: [.wrongSize], 15: [.transparent], 20: [.oneColor], 25: [.jump],
                30: [.gpuReset],
                35: [.olderScene], 40: [.slow],
            ])
        let flags = FrameChecks.flags(frames)
        #expect(flags[10]?[0].detail == "960 × 540 instead of 1920 × 1080")
        #expect(flags[40]?[0].detail?.hasPrefix("1:41, adjacent frames 1:1") == true)
    }

    @Test(
        "Ordinary shots raise nothing: a cut, a fade, a flash that stays, flicker, and changing render times")
    func clean() {
        #expect(kinds(shot()).isEmpty)
        #expect(
            kinds(shot { frame, facts in if frame > 30 { facts.look = look(0.9, light: 0.2) } }).isEmpty,
            "a cut")
        #expect(
            kinds(shot { frame, facts in facts.look = look(0.5, light: Double(60 - frame) / 60) }).isEmpty,
            "a fade")
        #expect(
            kinds(shot { frame, facts in facts.look = look(0.5, light: frame % 2 == 0 ? 0.3 : 0.7) }).isEmpty,
            "a strobe")
        #expect(kinds(shot { frame, facts in facts.look = look(0.5, noise: 9 + frame % 3) }).isEmpty, "grain")
        #expect(kinds(shot { frame, facts in facts.seconds = 20 + Double(frame) * 3 }).isEmpty, "ever slower")
        #expect(
            kinds(shot { frame, facts in facts.seconds = Double([60, 95, 70, 120, 64][frame % 5]) }).isEmpty,
            "always different")
        #expect(kinds(shot { _, facts in facts.look = look(0.5) }).isEmpty, "a still")
    }

    @Test("Two bad frames in a row stand out, also in animation on twos")
    func two() {
        let pair = shot { frame, facts in if [25, 26].contains(frame) { facts.look = look(0.95) } }
        #expect(kinds(pair) == [25: [.jump], 26: [.jump]])
        let twos = shot { frame, facts in
            facts.look = [25, 26].contains(frame) ? look(0.95) : look(Double((frame + 1) / 2) / 30)
        }
        #expect(kinds(twos) == [25: [.jump], 26: [.jump]])
    }

    private func gray(_ value: Double) -> FrameLook {
        let small = Data((0..<32 * 18 * 3).map { UInt8(max(0, min(255, value * 255 + Double($0 % 7)))) })
        return FrameLook(width: 1920, height: 1080, flat: nil, brightness: value, small: small)
    }
    /// The way a screen shows light that is added up in the scene.
    private func shown(_ light: Double) -> Double {
        light <= 0.0031308 ? 12.92 * light : 1.055 * pow(light, 1 / 2.4) - 0.055
    }

    @Test(
        "Black at the ends of a fade is meant, however it runs, and a black frame in between isn't",
        arguments: [12, 24, 96], [0, 1, 2])
    func fades(_ length: Int, _ way: Int) {
        func light(_ part: Double) -> Double {
            switch way {
            case 0: 0.6 * part
            case 1: shown(0.35 * part)
            default: shown(0.35 * part * part * (3 - 2 * part))
            }
        }
        let count = 2 * length + 50
        func fade(_ flat: FrameLook.Flat, _ broken: Int? = nil) -> [FrameChecks.Facts] {
            shot(count) { frame, facts in
                let part = min(1, Double(min(frame, count + 1 - frame) - 6) / Double(length))
                facts.look = part <= 0 || frame == broken ? black(flat) : gray(light(part))
            }
        }
        #expect(kinds(fade(.oneColor)).isEmpty)
        #expect(kinds(fade(.transparent)).isEmpty)
        #expect(kinds(fade(.oneColor, count / 2)) == [count / 2: [.oneColor]])
    }

    @Test("An overlay that appears at once is empty before, and nothing but empty frames is wrong")
    func overlays() {
        let start = shot { frame, facts in facts.look = frame == 1 ? black() : gray(0.5) }
        #expect(kinds(start) == [1: [.oneColor]])
        #expect(kinds(shot(6) { _, facts in facts.look = black() }).count == 6)
        #expect(kinds(shot(6) { _, facts in facts.look = black(.transparent) }).count == 6)
        let title = shot { frame, facts in
            facts.look = (20...40).contains(frame) ? gray(0.5) : black(.transparent)
        }
        #expect(kinds(title).isEmpty)
        let gap = shot { frame, facts in facts.look = frame == 30 ? black(.transparent) : gray(0.5) }
        #expect(kinds(gap) == [30: [.transparent]])
    }

    @Test("A walk that goes back and forth between a few poses raises nothing")
    func cycles() {
        let poses = [0.3, 0.45, 0.6, 0.45]
        #expect(kinds(shot(48) { frame, facts in facts.look = look(poses[(frame - 1) / 2 % 4]) }).isEmpty)
        // Bad frames in a still are found, also when there are a few.
        let still = shot { frame, facts in facts.look = look([20, 25, 31].contains(frame) ? 0.95 : 0.4) }
        #expect(kinds(still) == [20: [.jump], 25: [.jump], 31: [.jump]])
    }

    @Test("The first frame may take longer, because the program prepares the scene with it")
    func first() {
        #expect(
            kinds(shot { frame, facts in if frame == 1 { (facts.seconds, facts.isFirst) = (160, true) } })
                .isEmpty)
        #expect(kinds(shot { frame, facts in if frame == 1 { facts.seconds = 160 } }) == [1: [.slow]])
    }

    @Test("A check without anything to compare with isn't made, and says so")
    func notMade() {
        let frames = shot(12) { frame, facts in
            if frame == 1 { facts.isFirst = true }
            if frame == 6 { facts.look = nil }
        }
        let not = FrameChecks.notMade(frames)
        #expect(not[1] == [.jump, .slow] && not[12] == [.jump])
        #expect(not[5] == [.jump] && not[6] == [.oneColor, .wrongSize, .jump] && not[7] == [.jump])
        #expect(not.keys.sorted() == [1, 5, 6, 7, 12])
        let few = FrameChecks.notMade(Array(frames.prefix(3)), size: (1920, 1080))
        #expect(few[2] == [.slow])
    }

    @Test("With few frames, or gaps between them, it says only what it can know")
    func few() {
        #expect(FrameChecks.flags([]).isEmpty)
        #expect(kinds([.init(frame: 1, seconds: 500, look: look(0.5))]).isEmpty)
        // Every tenth frame: neighbors are far apart, so a difference means nothing.
        let sparse = shot(100).filter { $0.frame % 10 == 1 }
        #expect(kinds(sparse).isEmpty)
        // Two sizes that are as common.
        let half = shot { frame, facts in if frame > 30 { facts.look = look(0.5, size: (960, 540)) } }
        #expect(!kinds(half).values.joined().contains(.wrongSize))
        #expect(
            FrameChecks.flags(half, size: (1920, 1080)).values.joined().filter { $0.kind == .wrongSize }.count
                == 30)
    }
}
