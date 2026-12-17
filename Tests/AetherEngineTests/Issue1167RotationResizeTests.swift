import Foundation
import QuartzCore
import Testing
@testable import AetherEngine
#if canImport(UIKit)
import UIKit
#endif

/// AE#1167: the picture's sublayers follow the view's own resize animation instead of jumping.
@Suite("Rotation resize follows the view (AE#1167)")
struct Issue1167RotationResizeTests {

    private func template() -> CABasicAnimation {
        let spring = CASpringAnimation(keyPath: "bounds.size")
        spring.mass = 3
        spring.stiffness = 1000
        spring.damping = 500
        spring.duration = 0.42
        spring.isAdditive = true
        return spring
    }

    @Test("a resize becomes additive size and position deltas on the template's timing", .timeLimit(.minutes(3)))
    func deltasCarryTiming() throws {
        let old = CGRect(x: 0, y: 0, width: 390, height: 844)
        let new = CGRect(x: 0, y: 0, width: 844, height: 390)
        let animations = ResizeFollow.animations(from: old, to: new, template: template())
        #expect(animations.map(\.keyPath) == ["bounds.size", "position"])
        for animation in animations {
            let spring = try #require(animation as? CASpringAnimation)
            #expect(spring.isAdditive)
            #expect(spring.duration == 0.42)
            #expect(spring.stiffness == 1000)
        }
        let size = try #require(animations[0].fromValue as? NSValue)
        let position = try #require(animations[1].fromValue as? NSValue)
        #if canImport(UIKit)
        #expect(size.cgSizeValue == CGSize(width: -454, height: 454))
        #expect(position.cgPointValue == CGPoint(x: -227, y: 227))
        #else
        #expect(size.sizeValue == CGSize(width: -454, height: 454))
        #expect(position.pointValue == CGPoint(x: -227, y: 227))
        #endif
    }

    @Test("an unchanged frame adds nothing", .timeLimit(.minutes(3)))
    func unchangedFrameAddsNothing() {
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        #expect(ResizeFollow.animations(from: frame, to: frame, template: template()).isEmpty)
    }

    @Test("only a size animation is taken as the template", .timeLimit(.minutes(3)))
    func templateMatchesSizeKeyPath() {
        let layer = CALayer()
        layer.add(CABasicAnimation(keyPath: "opacity"), forKey: "opacity")
        #expect(ResizeFollow.template(on: layer) == nil)
        // Kept after its 0.42 s: a transaction that commits on this worker thread once that has passed
        // (another test's, under a loaded parallel run) removes a finished animation from the layer.
        let size = template()
        size.isRemovedOnCompletion = false
        layer.add(size, forKey: "bounds.size")
        #expect(ResizeFollow.template(on: layer)?.keyPath == "bounds.size")
    }

    #if canImport(UIKit)
    @MainActor
    @Test("an animated resize animates the hosted layer, a plain one does not", .timeLimit(.minutes(3)))
    func hostedLayerFollowsAnimatedResize() {
        let view = AetherPlayerView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let hosted = CALayer()
        view.attach(hosted)
        view.layoutIfNeeded()

        UIView.animate(withDuration: 0.4) {
            view.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
            view.layoutIfNeeded()
        }
        #expect(hosted.frame == CGRect(x: 0, y: 0, width: 844, height: 390))
        let keyPaths = Set((hosted.animationKeys() ?? []).compactMap { (hosted.animation(forKey: $0) as? CABasicAnimation)?.keyPath })
        #expect(keyPaths == ["bounds.size", "position"])

        // The view's own animation is still running, and a resize inside it follows it on purpose.
        view.layer.removeAllAnimations()
        hosted.removeAllAnimations()
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        view.layoutIfNeeded()
        #expect(hosted.frame == CGRect(x: 0, y: 0, width: 390, height: 844))
        #expect(hosted.animationKeys() == nil)
    }
    #endif
}
