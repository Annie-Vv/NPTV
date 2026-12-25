//
//  StrokeFalloff.swift
//  LiquidGlass
//

import Foundation
import SwiftUI

/// The edge-highlight opacity falloff shared by every renderer.
///
/// The Platform 27 lens highlight fades from a high point at the center of each
/// straight edge down to a low point at the corner tangents, so it stops before
/// the rounded corners. The SwiftUI renderer samples this curve into a
/// `LinearGradient`; the Core Graphics renderer — used by the AppKit and UIKit
/// host views — samples it into a Quartz linear gradient. Tuning the curve here
/// keeps all three platforms in step.
///
///     opacity(t) = low + (high - low) * (1 - |2t - 1|^power)
///
/// The curve reaches `low` at both ends — `alpha(at: 0)` and `alpha(at: 1)` —
/// and `high` at the center (`t = 0.5`). With the defaults (`low = 0`,
/// `high = 0.75`) it is pinned to zero at the edges and peaks at `0.75`.
enum StrokeFalloff {
    /// Opacity at the ends of the stroke (`t = 0` and `t = 1`).
    static let low: Double = 0

    /// Opacity at the center of the stroke (`t = 0.5`).
    static let high: Double = 0.75

    /// Fullness exponent of the falloff. `2` reproduces the original parabola;
    /// higher values keep the highlight bright farther toward the corners
    /// before it drops to `low` at the edges.
    static let power: Double = 2.0

    /// Number of equal intervals the curve is sampled at across the stroke
    /// (11 stops for the default of 10).
    static let steps = 10

    /// The edge-highlight opacity at position `t` along the stroke.
    ///
    /// - Parameters:
    ///   - t: Position along the stroke: 0 at the leading edge, 1 at the
    ///     trailing edge.
    ///   - low: Opacity at the ends (`t = 0` and `t = 1`).
    ///   - high: Opacity at the center (`t = 0.5`).
    ///   - power: Fullness exponent; higher values make the curve fatter.
    /// - Returns: The opacity, clamped to `0...1`.
    static func alpha(
        at t: Double,
        low: Double = StrokeFalloff.low,
        high: Double = StrokeFalloff.high,
        power: Double = StrokeFalloff.power
    ) -> Double {
        // 0 at the ends, 1 at the center.
        let distanceFromCenter = abs(2 * t - 1)
        let shape = 1 - pow(distanceFromCenter, power)
        return min(max(low + (high - low) * shape, 0), 1)
    }

    /// The curve sampled at ``steps`` equal intervals across the stroke.
    ///
    /// Renderers map these onto their own gradient-stop types; the gradient
    /// then interpolates linearly between them.
    ///
    /// With a non-zero `cornerFraction`, the samples are fitted to the straight
    /// span between the two corner tangents (`cornerFraction … 1 -
    /// cornerFraction`). Renderers only stroke that span, so the highlight
    /// reaches `low` exactly where the straight edge meets the corner instead of
    /// running into the corner arc.
    ///
    /// - Parameters:
    ///   - low: Opacity at the ends (`t = 0` and `t = 1`).
    ///   - high: Opacity at the center (`t = 0.5`).
    ///   - power: Fullness exponent; higher values make the curve fatter.
    ///   - cornerFraction: Width of one corner, as a fraction of the stroke's
    ///     width (`radius / width`). `0` samples the bare curve across the
    ///     full width.
    /// - Returns: `(location, alpha)` pairs in ascending location order.
    static func sampledAlphas(
        low: Double = StrokeFalloff.low,
        high: Double = StrokeFalloff.high,
        power: Double = StrokeFalloff.power,
        cornerFraction: Double = 0
    ) -> [(location: Double, alpha: Double)] {
        let samples: [(location: Double, alpha: Double)] = (0...steps).map { step in
            let location = Double(step) / Double(steps)
            return (
                location: location,
                alpha: alpha(at: location, low: low, high: high, power: power)
            )
        }

        let inset = min(max(cornerFraction, 0), 0.5)
        guard inset > 0 else { return samples }

        // Compress the full-width curve onto the straight span so it reaches
        // `low` at each corner tangent; the arcs themselves are not stroked.
        return samples.map { sample in
            (location: inset + sample.location * (1 - 2 * inset), alpha: sample.alpha)
        }
    }
}

// NPTV edit: Swift Charts debug/preview chart removed (not used at runtime).
