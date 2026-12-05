import QuartzCore
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// AE#1167: UIKit animates a rotation (or any animated resize) on a view's backing layer only. The
/// picture is a plain sublayer of `AetherPlayerView`, so setting its frame without actions moved it to
/// the end size in the first frame of the rotation, then it turned with the window. This copies the
/// backing layer's own resize animation (timing, spring parameters, begin time) onto the sublayers.
enum ResizeFollow {

    /// The backing layer's running size animation, if a resize is animating right now. UIKit adds its
    /// bounds animations additively under keys like `bounds.size`, so match on the key path, and take
    /// the newest when an interrupted rotation stacked several.
    static func template(on layer: CALayer) -> CABasicAnimation? {
        var found: CABasicAnimation?
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) as? CABasicAnimation,
                  animation.keyPath == "bounds.size" || animation.keyPath == "bounds" else { continue }
            found = animation
        }
        return found
    }

    /// Additive animations that carry a layer from `old` to `new` (the model frame already set to `new`)
    /// on `template`'s timing. Additive, like UIKit's own, so a second rotation mid-way stacks instead of
    /// jumping back to a stale start.
    static func animations(from old: CGRect, to new: CGRect, template: CABasicAnimation) -> [CABasicAnimation] {
        var result: [CABasicAnimation] = []
        let size = CGSize(width: old.width - new.width, height: old.height - new.height)
        if size != .zero {
            result.append(copy(template, keyPath: "bounds.size", from: value(size), to: value(CGSize.zero)))
        }
        // The anchor point is the default (0.5, 0.5) for every layer the view hosts, so position is the centre.
        let position = CGPoint(x: old.midX - new.midX, y: old.midY - new.midY)
        if position != .zero {
            result.append(copy(template, keyPath: "position", from: value(position), to: value(CGPoint.zero)))
        }
        return result
    }

    /// A non-additive animation of `keyPath` from `from` to `to` on `template`'s timing.
    static func animation(keyPath: String, from: Any?, to: Any?, template: CABasicAnimation) -> CABasicAnimation {
        let animation = copy(template, keyPath: keyPath, from: from, to: to)
        animation.isAdditive = false
        return animation
    }

    /// `template` cut to the part still to run on `layer`, starting now (nil once it has ended). For a
    /// target that changes after the layout pass, so it lands with the resize instead of after it.
    static func remainder(of template: CABasicAnimation, on layer: CALayer) -> CABasicAnimation? {
        // Not committed yet: Core Animation stamps the begin time at commit, so all of it is still to run.
        if template.beginTime == 0 { return template.copy() as? CABasicAnimation }
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)
        let left = template.beginTime + template.duration - now
        guard left > 0.001 else { return nil }
        let animation = template.copy() as! CABasicAnimation
        animation.beginTime = 0
        animation.duration = min(left, template.duration)
        return animation
    }

    /// Adds `animations(from:to:template:)` to `layer` under keys of its own, so they never replace one
    /// another or a running one. Not under a nil key: those are left out of `animationKeys()`.
    @MainActor
    static func follow(_ layer: CALayer, from old: CGRect, to new: CGRect, template: CABasicAnimation) {
        for animation in animations(from: old, to: new, template: template) {
            serial &+= 1
            layer.add(animation, forKey: "aether.resize.\(animation.keyPath ?? "").\(serial)")
        }
    }

    @MainActor private static var serial = 0

    private static func value(_ size: CGSize) -> NSValue {
        #if canImport(UIKit)
        NSValue(cgSize: size)
        #else
        NSValue(size: size)
        #endif
    }

    private static func value(_ point: CGPoint) -> NSValue {
        #if canImport(UIKit)
        NSValue(cgPoint: point)
        #else
        NSValue(point: point)
        #endif
    }

    private static func copy(_ template: CABasicAnimation, keyPath: String, from: Any?, to: Any?) -> CABasicAnimation {
        // A copy keeps the subclass (UIKit's spring) and its timing; only the property and values change.
        let animation = template.copy() as! CABasicAnimation
        animation.keyPath = keyPath
        animation.fromValue = from
        animation.toValue = to
        animation.byValue = nil
        animation.isAdditive = true
        return animation
    }
}
