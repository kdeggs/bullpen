import SwiftUI

/// Numbers on a flap, as on a scoreboard. Whoever puts them on screen says what they mean to a screen reader.
struct Flap: View {
    let text: String
    var size: CGFloat = 36
    var height: CGFloat = 54
    /// `nil` takes all the room there is.
    var width: CGFloat?
    var isLit = false
    /// Whether it turns like the ones on a board when its number changes. Only for numbers that change slowly.
    var turns = false
    @State private var before: String?
    /// From 0 to 1, how far it has turned.
    @State private var part = 1.0
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceMotion) private var keepsStill

    var body: some View {
        Turning(part: part, before: before.map(face), now: face(text))
            .clipShape(.rect(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4).strokeBorder(isLit ? Color.hex(0xd95050) : palette.line)
            }
            .onChange(of: text) { old, _ in
                guard turns, !keepsStill else { return }
                (before, part) = (old, 0)
                withAnimation(.easeIn(duration: 0.42)) {
                    part = 1
                } completion: {
                    before = nil
                }
            }
    }

    private func face(_ text: String) -> some View {
        Text(text)
            .font(.scoreboard(size))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .foregroundStyle(isLit ? Color.white : palette.text)
            .padding(.horizontal, 3)
            .frame(maxWidth: width ?? .infinity)
            .frame(width: width, height: height)
            .background {
                VStack(spacing: 0) {
                    isLit ? Color.hex(0xb32a2a) : palette.flapTop
                    isLit ? Color.hex(0xc93232) : palette.flapBottom
                }
            }
            .overlay { palette.flapFold.frame(height: 1) }
    }
}

/// The upper half of the old number falls over the fold, and its back is the lower half of the new one.
private struct Turning<Face: View>: View, Animatable {
    var part: Double
    let before: Face?
    let now: Face
    nonisolated var animatableData: Double {
        get { part }
        set { part = newValue }
    }

    var body: some View {
        if let before, part < 1 {
            ZStack {
                now
                before.mask { Half(isLower: true) }
                if part < 0.5 {
                    before.mask { Half() }
                        .rotation3DEffect(.degrees(-180 * part), axis: (1, 0, 0), perspective: 0.3)
                } else {
                    now.mask { Half(isLower: true) }
                        .rotation3DEffect(.degrees(180 * (1 - part)), axis: (1, 0, 0), perspective: 0.3)
                }
            }
        } else {
            now
        }
    }

    private struct Half: View {
        var isLower = false
        var body: some View {
            VStack(spacing: 0) {
                Color.black.opacity(isLower ? 0 : 1)
                Color.black.opacity(isLower ? 1 : 0)
            }
        }
    }
}

extension View {
    /// Reads as one sentence, whatever it is drawn with.
    func spoken(_ words: String) -> some View {
        accessibilityElement(children: .ignore).accessibilityLabel(words).accessibilityAddTraits(
            .isStaticText)
    }
}

/// One flap for each digit, with the unit behind them.
struct Digits: View {
    let text: String
    let unit: String

    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(text.enumerated()), id: \.offset) { _, digit in
                Flap(text: String(digit), size: 46, height: 56, width: 34)
            }
            Text(unit).font(.text(15)).padding(.leading, 5).padding(.bottom, 4)
        }
        .accessibilityHidden(true)
    }
}

/// The stitches of a ball. The red ones are done.
struct Seam: View {
    /// From 0 to 1. `nil` for a seam that is only an ornament.
    let part: Double?
    var hasBall = true
    /// The parts that are done, if they don't all begin at the left.
    var done: [ClosedRange<Double>]?
    @Environment(\.palette) private var palette

    /// The thread is curved, so everything on it has to ask where it runs.
    static func height(_ x: Double) -> Double {
        let middle = 2 * x - 1
        return 10 + 6 * middle * middle
    }

    var body: some View {
        Canvas { context, size in
            let part = min(1, max(0, part ?? 1))
            let done = done ?? (part > 0 ? [0...part] : [])
            func thread(from start: Double = 0, to end: Double) -> Path {
                Path { path in
                    path.move(to: CGPoint(x: start * size.width, y: Self.height(start)))
                    for step in 1...60 {
                        let x = start + Double(step) / 60 * (end - start)
                        path.addLine(to: CGPoint(x: x * size.width, y: Self.height(x)))
                    }
                }
            }
            let (red, left) = (
                GraphicsContext.Shading.color(palette.red), GraphicsContext.Shading.color(palette.stitchLeft)
            )
            context.stroke(thread(to: 1), with: left, lineWidth: 1.6)
            for one in done {
                context.stroke(thread(from: one.lowerBound, to: one.upperBound), with: red, lineWidth: 1.6)
            }
            let count = max(8, Int(size.width / 8.5))
            let round = StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round)
            for index in 0..<count {
                let x = (Double(index) + 0.4) / Double(count)
                let (left0, y) = (x * size.width - 1.8, Self.height(x))
                let stitch = Path { path in
                    path.move(to: CGPoint(x: left0, y: y - 6.5))
                    path.addLine(to: CGPoint(x: left0 + 4, y: y))
                    path.addLine(to: CGPoint(x: left0, y: y + 6.5))
                }
                context.stroke(stitch, with: done.contains { $0.contains(x) } ? red : left, style: round)
            }
        }
        .frame(height: 26)
        .overlay(alignment: .topLeading) {
            if let part, hasBall {
                GeometryReader { place in
                    let part = min(1, max(0, part))
                    Ball(ground: palette.stage).position(x: part * place.size.width, y: Self.height(part))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct Ball: View {
    let ground: Color
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Circle().fill(Color.hex(0xfffffe))
            .overlay {
                Canvas { context, size in
                    for x in [-0.42, 1.42] {
                        let center = CGPoint(x: x * size.width, y: size.height / 2)
                        let arc = Path { path in
                            path.addEllipse(
                                in: CGRect(
                                    x: center.x - size.width * 0.66, y: center.y - size.height * 0.66,
                                    width: size.width * 1.32, height: size.height * 1.32))
                        }
                        context.stroke(arc, with: .color(palette.red), lineWidth: 1.3)
                    }
                }.clipShape(.circle)
            }
            // White on a light ground needs an edge.
            .overlay {
                if scheme == .light { Circle().strokeBorder(palette.text.opacity(0.7), lineWidth: 1) }
            }
            .overlay { Circle().stroke(ground, lineWidth: 2).padding(-1) }
            .frame(width: 13, height: 13)
            .accessibilityHidden(true)
    }
}

/// The mowed stripes of an outfield.
struct Stripes: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Canvas { context, size in
            let (width, lean) = (59.0, size.height * 0.176)
            var x = -lean
            while x < size.width + lean {
                let stripe = Path { path in
                    path.move(to: CGPoint(x: x + lean, y: 0))
                    path.addLine(to: CGPoint(x: x + lean + width, y: 0))
                    path.addLine(to: CGPoint(x: x + width, y: size.height))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    path.closeSubpath()
                }
                context.fill(stripe, with: .color(palette.stripe))
                x += 2 * width
            }
        }
        .background(palette.panel)
        .accessibilityHidden(true)
    }
}

/// The mark of the app: home plate with the seam of a ball.
struct Mark: View {
    /// For the menu bar, where macOS picks the color and the seam is cut out.
    var isTemplate = false
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    /// The plate is always white, as on a field. On a light ground it lies on a piece of green, like in the icon.
    private var hasField: Bool { !isTemplate && scheme == .light }

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 100, y: size.height / 100)
            if hasField {
                context.fill(
                    Path(roundedRect: CGRect(x: 0, y: 0, width: 100, height: 100), cornerRadius: 24),
                    with: .color(Palette.dark.panel))
                context.translateBy(x: 50, y: 50)
                context.scaleBy(x: 0.68, y: 0.68)
                context.translateBy(x: -48, y: -50)
            }
            let plate = Path { path in
                path.move(to: CGPoint(x: 9, y: 10))
                path.addLine(to: CGPoint(x: 59, y: 10))
                path.addLine(to: CGPoint(x: 90, y: 50))
                path.addLine(to: CGPoint(x: 59, y: 90))
                path.addLine(to: CGPoint(x: 9, y: 90))
                path.closeSubpath()
            }
            let color = GraphicsContext.Shading.color(isTemplate ? .black : Palette.dark.text)
            context.fill(plate, with: color)
            context.stroke(plate, with: color, style: StrokeStyle(lineWidth: 6, lineJoin: .round))
            context.clip(to: plate)
            let seam = Path { path in
                path.move(to: CGPoint(x: 31, y: 5))
                path.addCurve(
                    to: CGPoint(x: 31, y: 95), control1: CGPoint(x: 45, y: 34),
                    control2: CGPoint(x: 45, y: 66))
                for (y, x) in [(14.7, 27.8), (29.8, 31.3), (45, 32.5), (60.2, 31.3), (75.3, 27.8)] {
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x + 5.5, y: y + 3.5))
                    path.move(to: CGPoint(x: x + 18, y: y))
                    path.addLine(to: CGPoint(x: x + 12.5, y: y + 3.5))
                }
            }
            if isTemplate { context.blendMode = .destinationOut }
            context.stroke(
                seam, with: isTemplate ? .color(.black) : .color(.hex(0xd12f2f)),
                style: StrokeStyle(lineWidth: isTemplate ? 6 : hasField ? 6 : 4.5, lineCap: .round))
        }
        .frame(width: isTemplate ? 18 : hasField ? 30 : 26, height: isTemplate ? 18 : hasField ? 30 : 26)
        .accessibilityHidden(true)
    }

    /// Drawn once.
    @MainActor static let menuImage: NSImage = {
        let drawing = ImageRenderer(content: Mark(isTemplate: true))
        drawing.scale = 2
        let image = drawing.nsImage ?? NSImage()
        image.isTemplate = true
        return image
    }()
}

/// A word that says something about a job that nobody would expect.
struct Chip: View {
    let text: String
    @Environment(\.palette) private var palette
    var body: some View {
        Text(text).font(.text(11, .medium)).lineLimit(1).fixedSize()
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(palette.button, in: .capsule)
            .overlay { Capsule().strokeBorder(palette.line) }
    }
}

/// Every button of the app. `isOn` marks the chosen one of a few, or the main one on a screen.
struct PlainButton: PrimitiveButtonStyle {
    var isOn = false

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(PlainLook(isOn: isOn)).modifier(FocusRing(radius: 8, outset: 3))
    }
}

/// Only the look, for menus. They don't take a style with a ring of its own, so they get `FocusRing` beside it.
struct PlainLook: ButtonStyle {
    var isOn = false
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.text(13, .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(isOn ? palette.panel : palette.text)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .background(isOn ? palette.text : palette.button, in: .rect(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isHovered && isEnabled ? palette.quiet : isOn ? palette.text : palette.line)
            }
            .opacity(!isEnabled ? 0.5 : configuration.isPressed ? 0.75 : 1)
            .contentShape(.rect)
            .onHover { isHovered = $0 }
    }
}

/// A button without a look of its own, such as a row of a list.
struct BareButton: PrimitiveButtonStyle {
    var radius: CGFloat = 4
    /// How far the ring lies outside. A row that fills its column has it at its edge.
    var outset: CGFloat = 2

    func makeBody(configuration: Configuration) -> some View {
        Button(configuration).buttonStyle(.plain).modifier(FocusRing(radius: radius, outset: outset))
    }
}

struct SmallSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// What VoiceOver says instead of a percentage.
    var spoken: String?

    var body: some View {
        let slider = Slider(value: $value, in: range).controlSize(.small).accessibilityLabel(title)
        Group { if let spoken { slider.accessibilityValue(spoken) } else { slider } }
            .modifier(FocusRing(radius: 6, outset: 4))
    }
}

/// Shows which control the keyboard is on. It goes around the button, because its label doesn't know.
struct FocusRing: ViewModifier {
    let radius: CGFloat
    let outset: CGFloat
    @FocusState private var isFocused: Bool
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        content.focused($isFocused).overlay {
            if isFocused {
                RoundedRectangle(cornerRadius: radius).strokeBorder(palette.focus, lineWidth: 2)
                    .background { ComesIntoView() }
                    .padding(-outset).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

/// Scrolls the page to where it appears, because a page doesn't follow the keyboard by itself.
private struct ComesIntoView: NSViewRepresentable {
    final class Place: NSView {
        private var hasShown = false
        override func layout() {
            super.layout()
            guard !hasShown, window != nil, !bounds.isEmpty else { return }
            hasShown = true
            // The page is still being laid out.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scrollToVisible(bounds.insetBy(dx: 0, dy: -16))
            }
        }
    }
    func makeNSView(context: Context) -> Place { Place() }
    func updateNSView(_ view: Place, context: Context) {}
}

/// A name and its value. Without a value there is no row.
struct Row: View {
    let name: String
    let value: String?
    var isStrong = false
    var isPointedOut = false
    @Environment(\.palette) private var palette

    init(_ name: String, _ value: String?, isStrong: Bool = false, isPointedOut: Bool = false) {
        self.name = name
        self.value = value
        self.isStrong = isStrong
        self.isPointedOut = isPointedOut
    }

    var body: some View {
        if let value {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(name).foregroundStyle(palette.quiet).fixedSize()
                Spacer(minLength: 0)
                Text(value)
                    .font(isStrong ? .strong : .body13)
                    .foregroundStyle(isPointedOut ? palette.flagged : palette.text)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
    }
}

/// A light with its word. The word says everything, and the light helps to find it.
struct Light: View {
    enum Kind { case good, look, flagged, off }
    let kind: Kind
    @Environment(\.palette) private var palette

    var body: some View {
        let color =
            switch kind {
            case .good: palette.green
            case .look: palette.amber
            case .flagged: palette.flagged
            case .off: palette.quiet
            }
        Circle().fill(color).frame(width: 10, height: 10).shadow(color: color.opacity(0.6), radius: 3)
            .accessibilityHidden(true)
    }
}

/// A box on a striped ground.
struct Box<Content: View>: View {
    var title: String
    var aside: String?
    @ViewBuilder let content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.strong).accessibilityAddTraits(.isHeader)
                Spacer()
                if let aside { Text(aside).foregroundStyle(palette.quiet) }
            }
            .lineLimit(1)
            content
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.box)
        // Otherwise a screen reader goes from line to line across all boxes that stand side by side.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// The icon of an app on this Mac, small and in its own colors. Nothing if macOS doesn't know the app.
struct AppIcon: View {
    let path: String?
    var size: CGFloat = 13

    var body: some View {
        if let path {
            Image(nsImage: Self.icon(path))
                .resizable()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    /// macOS takes a moment for each question, and these are asked with every update of the screen.
    @MainActor private static var icons: [String: NSImage] = [:]
    @MainActor private static var paths: [String: String?] = [:]

    @MainActor private static func icon(_ path: String) -> NSImage {
        if let known = icons[path] { return known }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icons[path] = icon
        return icon
    }

    /// Where the app is that a program or an agent belongs to.
    @MainActor static func path(of name: String?) -> String? {
        guard let name = name?.lowercased() else { return nil }
        let known = [
            ("blender", "org.blenderfoundation.blender"), ("claude", "com.anthropic.claudefordesktop"),
            ("codex", "com.openai.codex"),
        ]
        guard let id = known.first(where: { name.hasPrefix($0.0) })?.1 else { return nil }
        if let known = paths[id] { return known }
        let path = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.path(percentEncoded: false)
        paths[id] = path
        return path
    }
}
