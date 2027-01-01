import AppKit
import QuartzCore

/// The menu bar beam's wave while an agent acts (ofs-ml8.23): a soft glow travels from the bottom ray to the top and back
/// down, over and over, with no pause between trips.
///
/// At each quarter of `period` the glow sits on one ray, in the order bottom, middle, top, middle, bottom, and in
/// between it moves to the next ray: the ray it leaves fades to `restLevel` while the one it reaches brightens to full,
/// both eased with smoothstep. The two changes add up to a constant, so the icon's total ink never dips and the wave
/// never reads as a stop. The same curve drives the Core Animation keyframes (`animation(ray:beginTime:)`) and the
/// fallback's template frames (`level(ray:at:)`).
public enum StatusBeamWave {
    /// One trip up and back down, in seconds: the glow moves from one ray to the next in a quarter of it (0.4 s, about
    /// the rise and fall of each ray in the earlier outward wave).
    public static let period = 1.6
    /// How lit a ray stays while the glow is elsewhere: a quarter of its ink.
    public static let restLevel: CGFloat = 0.25
    /// The key path the rays' animations change.
    public static let keyPath = "opacity"
    /// The key each ray layer's animation is added under.
    public static let animationKey = "offstage.beam"
    /// The frame rate asked of the render server: the glow is slow, so 30 a second looks smooth and costs less than a
    /// 120 Hz display's full rate.
    public static let frameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)

    /// Which ray the glow sits on at each quarter of the period, from the start: bottom (0), middle, top (2), middle,
    /// bottom. The last equals the first, so the repeat has no seam.
    public static let glowPath = [0, 1, 2, 1, 0]
    /// The keyframe times, as fractions of the period.
    public static let keyTimes: [Double] = [0, 0.25, 0.5, 0.75, 1]

    /// One ray's level at each key time: full where the glow sits, `restLevel` elsewhere.
    public static func keyframes(ray: Int) -> [CGFloat] {
        glowPath.map { $0 == ray ? 1 : restLevel }
    }

    /// Smoothstep, 3x² - 2x³: starts and ends at rest, so each ray eases in and out of its peak.
    static func ease(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return x * x * (3 - 2 * x)
    }

    /// The timing function between keyframes. A cubic Bézier with control points (1/3, 0) and (2/3, 1) has x = t, so it
    /// draws smoothstep exactly and the layers follow the same curve as `level(ray:at:)`.
    public static func timingFunction() -> CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 1.0 / 3, 0, 2.0 / 3, 1)
    }

    /// A ray's level `time` seconds after the wave started (any time: the wave repeats every `period`).
    public static func level(ray: Int, at time: Double) -> CGFloat {
        let wrapped = (time.truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period)
        let quarters = wrapped / period * 4
        let segment = min(Int(quarters), 3)
        let values = keyframes(ray: ray)
        let from = values[segment], to = values[segment + 1]
        return from + (to - from) * CGFloat(ease(quarters - Double(segment)))
    }

    /// The opacity animation of one ray's layer: the ray's keyframes over one period, smoothstep between them, repeated
    /// forever. The render server runs it, so it keeps time whatever the main thread is doing. All three rays take the
    /// same `beginTime`, so they stay in step.
    public static func animation(ray: Int, beginTime: CFTimeInterval) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = keyframes(ray: ray).map { NSNumber(value: Double($0)) }
        animation.keyTimes = keyTimes.map { NSNumber(value: $0) }
        animation.timingFunctions = Array(repeating: timingFunction(), count: keyTimes.count - 1)
        animation.calculationMode = .linear
        animation.duration = period
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.beginTime = beginTime
        animation.preferredFrameRateRange = frameRateRange
        return animation
    }
}
