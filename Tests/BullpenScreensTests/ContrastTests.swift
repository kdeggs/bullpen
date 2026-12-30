import SwiftUI
import Testing

@testable import BullpenScreens

@Suite("Colors")
struct ContrastTests {
    /// As the Web Content Accessibility Guidelines count it.
    private func contrast(_ one: Color, _ other: Color) -> Double {
        func light(_ color: Color) -> Double {
            let color = color.resolve(in: EnvironmentValues())
            return 0.2126 * Double(color.linearRed) + 0.7152 * Double(color.linearGreen)
                + 0.0722 * Double(color.linearBlue)
        }
        let (a, b) = (light(one), light(other))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    @Test("Text can be read on every ground it stands on, in both looks", arguments: [Palette.dark, .light])
    func text(palette: Palette) {
        let grounds = [
            ("panel", palette.panel), ("stripe", palette.stripe), ("box", palette.box),
            ("button", palette.button), ("selected", palette.selected), ("stage", palette.stage),
            ("flap", palette.flapTop), ("flap", palette.flapBottom),
        ]
        for (name, ground) in grounds {
            #expect(contrast(palette.text, ground) >= 4.5, "text on \(name)")
            if name != "stage" { #expect(contrast(palette.quiet, ground) >= 4.5, "quiet text on \(name)") }
        }
        #expect(contrast(palette.quietOnStage, palette.stage) >= 4.5)
        #expect(contrast(palette.flagged, palette.stage) >= 4.5, "a slow render time")
        for ground in [palette.panel, palette.box] {
            #expect(contrast(palette.amber, ground) >= 4.5, "a warning")
            #expect(contrast(palette.flagged, ground) >= 4.5, "a value that is pointed out")
        }
        for label in [palette.amber, palette.flagged] {
            #expect(contrast(palette.box, label) >= 4.5, "a label")
        }
        #expect(contrast(palette.panel, palette.text) >= 4.5, "the chosen button")
        for part in [0xb32a2a, 0xc93232] { #expect(contrast(.white, .hex(UInt32(part))) >= 4.5) }
        if palette == .dark {
            #expect(contrast(palette.flagged, palette.bar) >= 1.7, "a slow frame in the chart")
        }
        // Lines and lights need less, because words stand beside them.
        for shape in [palette.red, palette.green, palette.bar] {
            #expect(contrast(shape, palette.stage) >= 3 || contrast(shape, palette.box) >= 3)
        }
    }
}
