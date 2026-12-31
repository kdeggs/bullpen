import CoreText
import SwiftUI

/// The colors of one look. Text on every ground it is used on has a contrast of at least 4.5 to 1.
struct Palette: Equatable {
    /// Behind the frame.
    var stage: Color
    /// Bars and columns.
    var panel: Color
    /// Boxes on a striped ground.
    var box: Color
    var stripe: Color
    var button: Color
    var selected: Color
    var line: Color
    var text: Color
    var quiet: Color
    /// Quiet text beside the frame.
    var quietOnStage: Color
    var red: Color
    /// Something to look at, or a frame that somebody has marked. Words always stand beside it.
    var amber: Color
    /// A frame that a check has found something about, such as a slow one.
    var flagged: Color
    var green: Color
    /// The parts of a chart that aren't pointed out.
    var bar: Color
    var chartFill: Color
    var stitchLeft: Color
    var flapTop: Color
    var flapBottom: Color
    var flapFold: Color
    /// Around the control that the keyboard is on. No other line has this color.
    var focus: Color

    static let dark = Palette(
        stage: .hex(0x191a1a), panel: .hex(0x0f2a20), box: .hex(0x0b2018), stripe: .hex(0x112e23),
        button: .hex(0x1a3d30), selected: .hex(0x1a3d30), line: .hex(0x28493c), text: .hex(0xededea),
        quiet: .hex(0xa9bdb3), quietOnStage: .hex(0xa5aaa7), red: .hex(0xe03a3a), amber: .hex(0xf0b45c),
        flagged: .hex(0xff7d6b),
        green: .hex(0x6cc497), bar: .hex(0x6f7974), chartFill: .hex(0x16372b), stitchLeft: .hex(0x4a4d4c),
        flapTop: .hex(0x0b2018), flapBottom: .hex(0x0f2a20), flapFold: .black.opacity(0.55),
        focus: .hex(0x7cb8ff))

    static let light = Palette(
        stage: .hex(0xd3d5d3), panel: .hex(0xeef3e9), box: .hex(0xfbfcf8), stripe: .hex(0xe4ecdd),
        button: .hex(0xfbfcf8), selected: .hex(0xd3e2ca), line: .hex(0xb7c6b0), text: .hex(0x14261d),
        quiet: .hex(0x465a4e), quietOnStage: .hex(0x3f4d45), red: .hex(0xc62828), amber: .hex(0x8a5000),
        flagged: .hex(0xa82a1c),
        green: .hex(0x1d7a4c), bar: .hex(0x6f7572), chartFill: .hex(0xd3e2ca), stitchLeft: .hex(0x8b908d),
        flapTop: .hex(0xffffff), flapBottom: .hex(0xeef3e9), flapFold: .hex(0x14261d).opacity(0.16),
        focus: .hex(0x0a58ca))

    /// More contrast, for people who ask the Mac for it.
    var stronger: Palette {
        var palette = self
        palette.quiet = text
        palette.quietOnStage = text
        palette.line = text.opacity(0.6)
        return palette
    }
}

extension Color {
    static func hex(_ value: UInt32) -> Color {
        func part(_ shift: UInt32) -> Double { Double(value >> shift & 0xff) / 255 }
        return Color(.sRGB, red: part(16), green: part(8), blue: part(0))
    }
}

extension EnvironmentValues {
    @Entry var palette = Palette.dark
}

/// Picks the colors for everything inside.
struct Looks: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let palette = scheme == .dark ? Palette.dark : .light
        let chosen = contrast == .increased ? palette.stronger : palette
        content
            .environment(\.palette, chosen)
            .font(.body13)
            .foregroundStyle(chosen.text)
            .tint(chosen.text)
            // Buttons draw their own, because the one of macOS hardly shows on these grounds.
            .focusEffectDisabled()
    }
}

/// The fonts come with the app. Without them, the ones of macOS stand in.
enum Fonts {
    static let areThere: Bool = {
        let names = ["Geist", "SofiaSansExtraCondensed-Bold"]
        let files = names.compactMap {
            Bundle.module.url(forResource: $0, withExtension: "ttf", subdirectory: "Fonts")
        }
        for file in files { CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil) }
        return files.count == names.count
    }()
}

extension Font {
    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        (Fonts.areThere ? Font.custom("Geist", fixedSize: size) : .system(size: size))
            .weight(weight).monospacedDigit()
    }
    static let body13 = text(13)
    static let strong = text(13, .semibold)
    static let small = text(12)
    static let title = text(19, .semibold)
    static func scoreboard(_ size: CGFloat) -> Font {
        Fonts.areThere
            ? .custom("SofiaSansExtraCondensed-Bold", fixedSize: size)
            : .system(size: size * 0.8, weight: .bold).width(.compressed)
    }
}
