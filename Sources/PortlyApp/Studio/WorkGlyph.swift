import AppKit
import SwiftUI

/// The mark of a session at work: the six characters of Claude Code's
/// terminal spinner (`· ✢ ✳ ✶ ✻ ✽`), drawn as one shape that flows from each
/// into the next while it slowly turns. The same glyph Portly Phone shows
/// beside a conversation that is being answered.
///
/// It keeps one size, so the name beside it never moves, and holds still on
/// the six teardrops when the system asks for less motion.
struct WorkGlyph: View {
    /// Side of the glyph's square, in points.
    var side: CGFloat = 12
    /// A given moment of the movement, held still, instead of the movement.
    var still: WorkGlyphFrame?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Claude's orange: the lighter one on a dark ground, the deeper one on a light ground.
    static let tint = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)
            : NSColor(srgbRed: 0.757, green: 0.373, blue: 0.235, alpha: 1)
    })

    /// Where time is counted from. Any fixed date does: only the rhythm matters.
    private static let origin = Date(timeIntervalSinceReferenceDate: 0)
    /// Thirty frames a second is all so small a shape needs, on every row that works.
    private static let frameInterval: TimeInterval = 1.0 / 30
    /// Blur that melts the glyph's shapes into one another, as a share of its side.
    private static let blur: CGFloat = 0.03
    /// The glyph is drawn this many times larger than shown, then reduced: the
    /// cut that makes it liquid leaves hard edges, which the reduction smooths.
    private static let oversampling: CGFloat = 3

    var body: some View {
        Rectangle()
            .fill(Self.tint)
            .mask {
                if let still {
                    drawing(of: still)
                } else if reduceMotion {
                    drawing(of: .resting)
                } else {
                    TimelineView(.animation(minimumInterval: Self.frameInterval)) { context in
                        drawing(of: WorkGlyphFrame.at(context.date.timeIntervalSince(Self.origin)))
                    }
                }
            }
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }

    /// The frame, drawn the liquid way: overlapping shapes are blurred, then
    /// everything under half opacity is dropped, which rounds each junction
    /// as two drops running together.
    private func drawing(of frame: WorkGlyphFrame) -> some View {
        let drawnSide = side * Self.oversampling
        return Canvas { context, _ in
            context.addFilter(.alphaThreshold(min: 0.5))
            context.addFilter(.blur(radius: drawnSide * Self.blur))
            context.drawLayer { layer in
                for shape in frame.shapes(side: drawnSide) {
                    layer.fill(Path(shape), with: .color(.white))
                }
            }
        }
        .frame(width: drawnSide, height: drawnSide)
        .scaleEffect(1 / Self.oversampling)
        .frame(width: side, height: side)
    }
}

/// The shapes the glyph goes through, and how one flows into the next.
///
/// Claude Code's terminal swaps six characters forward then back. Here they
/// are one shape: arms around a drop, whose direction, length and thickness
/// move from one silhouette to the next. Every silhouette is made of eight
/// spokes; one with fewer arms lays several spokes on the same arm, so that
/// an arm can split in two or two arms run together.
struct WorkGlyphSilhouette: Equatable {
    /// Radius of the drop at the centre, as a share of the glyph's radius.
    var core: Double
    var spokes: [Spoke]
    /// How the spokes are laid out. Two silhouettes whose layouts share their
    /// symmetry flow into each other arm by arm; others go through the drop.
    var layout: Layout

    /// One spoke: where it points, how far it reaches, how thick it is at its
    /// foot and at its tip.
    struct Spoke: Equatable {
        /// Direction, in turns (0 points up, a quarter points right).
        var direction: Double
        /// Reach, as a share of the glyph's radius.
        var length: Double
        /// Half-thickness at the centre.
        var foot: Double
        /// Half-thickness at the tip: more than the foot makes a teardrop,
        /// almost none a point.
        var tip: Double

        /// The spoke drawn in to a share of its length, its tip thinning as it goes.
        func reaching(_ share: Double) -> Spoke {
            var spoke = self
            spoke.length *= share
            spoke.tip = foot + (tip - foot) * share
            return spoke
        }
    }

    enum Layout: Equatable {
        /// Four arms, two spokes on each.
        case four
        case eight
        /// Six arms, the spokes nearest to each other in the eight-arm figure
        /// sharing one.
        case six

        /// Directions of the eight spokes, in turns.
        var directions: [Double] {
            switch self {
            case .four: return [0, 0, 90, 90, 180, 180, 270, 270].map { $0 / 360 }
            case .eight: return [0, 45, 90, 135, 180, 225, 270, 315].map { $0 / 360 }
            case .six: return [0, 60, 60, 120, 180, 240, 240, 300].map { $0 / 360 }
            }
        }

        /// Whether arms can travel from one layout to the other and stay a
        /// regular figure on the way: four arms split evenly into eight, but
        /// eight cannot become six without lurching.
        func flowsDirectly(to other: Layout) -> Bool {
            self == other || (self != .six && other != .six)
        }
    }

    /// A silhouette whose arms are all alike.
    private init(layout: Layout, core: Double, length: Double, foot: Double, tip: Double) {
        self.layout = layout
        self.core = core
        spokes = layout.directions.map { Spoke(direction: $0, length: length, foot: foot, tip: tip) }
    }

    /// The six silhouettes, from the dot to the full flower.
    static let all: [WorkGlyphSilhouette] = [
        // · a drop: the four arms are there, drawn in.
        WorkGlyphSilhouette(layout: .four, core: 0.34, length: 0, foot: 0.12, tip: 0.12),
        // ✢ four slender arms, slightly swollen at the tip.
        WorkGlyphSilhouette(layout: .four, core: 0.2, length: 0.94, foot: 0.11, tip: 0.15),
        // ✳ eight thin arms.
        WorkGlyphSilhouette(layout: .eight, core: 0.24, length: 0.96, foot: 0.09, tip: 0.09),
        // ✶ a six-pointed star: wide at the foot, drawn to a point.
        WorkGlyphSilhouette(layout: .six, core: 0.3, length: 1, foot: 0.28, tip: 0.03),
        // ✻ six teardrops.
        WorkGlyphSilhouette(layout: .six, core: 0.2, length: 0.98, foot: 0.11, tip: 0.19),
        // ✽ six heavy teardrops.
        WorkGlyphSilhouette(layout: .six, core: 0.26, length: 1, foot: 0.15, tip: 0.26),
    ]

    /// The silhouette shown when nothing moves: the six teardrops.
    static let resting = all[4]

    /// Share of a change through the drop during which one set of arms is still out.
    private static let overlap = 0.62

    /// The shape between two silhouettes; `progress` 0 is `self`, 1 is `other`.
    func blended(with other: WorkGlyphSilhouette, progress: Double) -> WorkGlyphSilhouette {
        func mix(_ from: Double, _ to: Double) -> Double { from + (to - from) * progress }
        var result = other
        result.core = mix(core, other.core)
        if layout.flowsDirectly(to: other.layout) {
            // Arm by arm: each spoke travels, grows and thickens towards its counterpart.
            result.spokes = zip(spokes, other.spokes).map { from, to in
                Spoke(
                    direction: mix(from.direction, to.direction),
                    length: mix(from.length, to.length),
                    foot: mix(from.foot, to.foot),
                    tip: mix(from.tip, to.tip)
                )
            }
        } else {
            // Through the drop: the arms of the first draw back into the
            // centre while those of the second flow out of it.
            let leaving = max(0, 1 - progress / Self.overlap)
            let arriving = max(0, 1 - (1 - progress) / Self.overlap)
            result.spokes = spokes.map { $0.reaching(leaving) } + other.spokes.map { $0.reaching(arriving) }
        }
        return result
    }
}

/// What the glyph looks like at a given moment.
struct WorkGlyphFrame: Equatable {
    var silhouette: WorkGlyphSilhouette
    /// How far the whole glyph has turned, in turns.
    var rotation: Double
    /// Size of the glyph, 1 at rest: it gathers itself a little while it changes.
    var scale: Double

    /// How long the glyph takes to flow from one silhouette to the next:
    /// twice the pace of Claude Code's terminal, which only swaps characters.
    static let stepDuration: TimeInterval = 0.25
    /// How far it turns meanwhile, in turns: a twist rather than a spin.
    private static let stepRotation = 1.0 / 24
    /// How much it draws in half-way through a change, as a share of its size.
    private static let squeeze = 0.06
    /// How much its centre swells half-way through a change, as a share of its radius.
    private static let gathering = 0.08
    /// How much more it swells when the arms go through the central drop.
    private static let dropSwell = 2.2
    /// Share of its square the glyph reaches: the rest is room for the blur.
    private static let reach = 0.86

    /// The order the silhouettes are played in: up to the flower, a pause,
    /// back down to the dot, a pause. Twelve steps, as in the terminal.
    private static let order = [0, 1, 2, 3, 4, 5, 5, 4, 3, 2, 1, 0]

    /// The still frame, for when the system asks for less motion.
    static let resting = WorkGlyphFrame(silhouette: .resting, rotation: 0, scale: 1)

    /// The frame at a time counted in seconds from any fixed origin.
    static func at(_ time: TimeInterval) -> WorkGlyphFrame {
        let position = time / stepDuration
        let step = Int(position.rounded(.down))
        let progress = position - Double(step)
        // Slow out of a silhouette, slow into the next: each one is seen, none is held still.
        let eased = progress * progress * (3 - 2 * progress)
        let index = ((step % order.count) + order.count) % order.count
        let from = WorkGlyphSilhouette.all[order[index]]
        let to = WorkGlyphSilhouette.all[order[(index + 1) % order.count]]
        var silhouette = from.blended(with: to, progress: eased)
        // Half-way through a change, matter gathers at the centre before it flows out again.
        let gathered = from == to ? 0 : sin(.pi * eased)
        let throughDrop = from.layout.flowsDirectly(to: to.layout) ? 1.0 : dropSwell
        silhouette.core += gathering * gathered * throughDrop
        return WorkGlyphFrame(
            silhouette: silhouette,
            // It turns as it changes, and keeps the turn: the next silhouette starts where this one ends.
            rotation: (Double(step) + eased) * stepRotation,
            scale: 1 - squeeze * gathered
        )
    }

    /// The shapes to fill, in a square of the given side: the drop, then for
    /// each spoke its arm and the disc of its tip. They overlap on purpose:
    /// blurred then cut at half opacity, they melt into one another.
    func shapes(side: CGFloat) -> [CGPath] {
        let centre = CGPoint(x: side / 2, y: side / 2)
        let radius = side / 2 * Self.reach * scale
        let core = silhouette.core * radius
        var shapes = [CGPath(ellipseIn: CGRect(x: centre.x - core, y: centre.y - core, width: core * 2, height: core * 2), transform: nil)]
        for spoke in silhouette.spokes where spoke.length > 0.02 {
            let angle = (spoke.direction + rotation) * 2 * .pi
            let along = CGPoint(x: sin(angle), y: -cos(angle))
            let across = CGPoint(x: -along.y, y: along.x)
            let tip = spoke.tip * radius
            let foot = spoke.foot * radius
            // The disc of the tip stays inside the glyph's radius.
            let reach = max(0, spoke.length * radius - tip)
            let end = CGPoint(x: centre.x + along.x * reach, y: centre.y + along.y * reach)
            let arm = CGMutablePath()
            arm.move(to: CGPoint(x: centre.x + across.x * foot, y: centre.y + across.y * foot))
            arm.addLine(to: CGPoint(x: end.x + across.x * tip, y: end.y + across.y * tip))
            arm.addLine(to: CGPoint(x: end.x - across.x * tip, y: end.y - across.y * tip))
            arm.addLine(to: CGPoint(x: centre.x - across.x * foot, y: centre.y - across.y * foot))
            arm.closeSubpath()
            shapes.append(arm)
            shapes.append(CGPath(ellipseIn: CGRect(x: end.x - tip, y: end.y - tip, width: tip * 2, height: tip * 2), transform: nil))
        }
        return shapes
    }
}

/// The mark of a session that has news and is not at work: it has finished
/// and you have not looked yet, or it stopped on a question and waits for you.
struct ActivityDot: View {
    let color: Color

    /// Finished, not seen yet.
    static let finished = Color.accentColor
    /// Waiting for your answer: the one mark that asks for something.
    static let waiting = Color(nsColor: .systemRed)

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .shadow(color: color.opacity(0.5), radius: 3)
            .transition(.opacity.combined(with: .scale(scale: 0.4)))
            .accessibilityHidden(true)
    }
}
