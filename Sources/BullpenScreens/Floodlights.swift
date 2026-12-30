import AppKit
import QuartzCore
import SwiftUI

/// The light over the field while something renders. Two lamps move a little, as in warm air, and cool down slowly when
/// the last render ends.
///
/// The layers are animated by macOS itself, slowly and only while they are lit, so that a render keeps the GPU.
struct Floodlights: NSViewRepresentable {
    let isLit: Bool
    let isDark: Bool
    /// For people who ask the Mac for less motion.
    let keepsStill: Bool

    /// Lamps come on quickly and unevenly, and go out slowly.
    nonisolated static let rise: TimeInterval = 1.6
    nonisolated static let fall: TimeInterval = 3.2

    func makeNSView(context: Context) -> Field { Field() }
    func updateNSView(_ field: Field, context: Context) {
        field.show(isLit: isLit, isDark: isDark, keepsStill: keepsStill)
    }

    final class Field: NSView {
        private let light = CALayer()
        private let lamps = [CAGradientLayer(), CAGradientLayer()]
        private let edge = CALayer()
        private(set) var isLit: Bool?
        private var keepsStill = false
        /// Counts how often they went on or off, so that only the last change ends what moves.
        private var changes = 0
        private var isFading = false

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = true
            light.opacity = 0
            layer?.addSublayer(light)
            for lamp in lamps {
                lamp.type = .radial
                (lamp.startPoint, lamp.endPoint) = (CGPoint(x: 0.5, y: 1), CGPoint(x: 1, y: 0))
                light.addSublayer(lamp)
            }
            light.addSublayer(edge)
        }
        required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let (width, height) = (bounds.width, bounds.height)
            light.frame = bounds
            for (lamp, x) in zip(lamps, [0.3, 0.7]) {
                lamp.bounds = CGRect(x: 0, y: 0, width: width * 0.56, height: height)
                lamp.position = CGPoint(x: width * x, y: height / 2)
            }
            edge.frame = CGRect(x: 0, y: height - 2, width: width, height: 2)
            CATransaction.commit()
            move()
        }

        func show(isLit: Bool, isDark: Bool, keepsStill: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let glow = isDark ? NSColor(srgbRed: 1, green: 0.98, blue: 0.91, alpha: 0.3) : .white
            for lamp in lamps { lamp.colors = [glow.cgColor, glow.withAlphaComponent(0).cgColor] }
            edge.backgroundColor = CGColor(srgbRed: 1, green: 0.965, blue: 0.863, alpha: 1)
            CATransaction.commit()
            let isNew = self.keepsStill != keepsStill
            self.keepsStill = keepsStill
            guard self.isLit != isLit else {
                if isNew { move() }
                return
            }
            // On the first look they are simply on or off.
            let isFirst = self.isLit == nil
            self.isLit = isLit
            let now = light.presentation()?.opacity ?? light.opacity
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            light.opacity = isLit ? 1 : 0
            CATransaction.commit()
            if isFirst || isNew || isLit && moving == 0 { move() }
            guard !isFirst else { return }
            let change = CAKeyframeAnimation(keyPath: "opacity")
            if keepsStill {
                (change.values, change.duration) = ([now, light.opacity], 0.3)
            } else if isLit {
                change.values = [now, 0.35, 0.22, 0.7, 0.62, 1]
                change.keyTimes = [0, 0.12, 0.2, 0.5, 0.6, 1]
                change.duration = Floodlights.rise
            } else {
                change.values = [now, now * 0.55, now * 0.2, 0]
                change.keyTimes = [0, 0.25, 0.6, 1]
                change.duration = Floodlights.fall
            }
            CATransaction.begin()
            // Once it is dark, unless somebody has started a render meanwhile.
            changes += 1
            isFading = true
            CATransaction.setCompletionBlock { [weak self, changes] in
                MainActor.assumeIsolated {
                    guard let self, self.changes == changes else { return }
                    self.isFading = false
                    if self.isLit == false { self.move() }
                }
            }
            light.add(change, forKey: "light")
            CATransaction.commit()
        }

        /// How many of its lamps move.
        var moving: Int { lamps.count { !($0.animationKeys() ?? []).isEmpty } }

        /// A few points to the side and back, each lamp at its own pace. Lamps that are off stand still.
        private func move() {
            for (lamp, pace) in zip(lamps, [7.0, 9.5]) {
                lamp.removeAllAnimations()
                guard isLit == true || isFading, !keepsStill, bounds.width > 0 else { continue }
                let drift = CABasicAnimation(keyPath: "position.x")
                (drift.fromValue, drift.toValue) = (
                    lamp.position.x - bounds.width * 0.02, lamp.position.x + bounds.width * 0.02
                )
                let shimmer = CABasicAnimation(keyPath: "opacity")
                (shimmer.fromValue, shimmer.toValue) = (1, 0.72)
                for (key, animation, length) in [("drift", drift, pace), ("shimmer", shimmer, pace * 0.6)] {
                    animation.duration = length
                    // Nobody sees more steps in something this slow.
                    animation.preferredFrameRateRange = .init(minimum: 8, maximum: 24, preferred: 15)
                    animation.autoreverses = true
                    animation.repeatCount = .infinity
                    animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    lamp.add(animation, forKey: key)
                }
            }
        }
    }
}
