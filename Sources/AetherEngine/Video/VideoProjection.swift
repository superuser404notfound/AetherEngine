import AetherLibavcodec
import AetherLibavutil

/// The projection the source video declares: `AetherEngine.sourceVideoProjection`, one case per projection
/// FFmpeg reports. It is only the declaration. The engine itself maps nothing onto a sphere, and a host
/// that maps 180° or 360° video onto one reads this instead of guessing from the file name.
public enum VideoProjection: Sendable, Equatable {
    /// The whole sphere, equirectangular (360°).
    case equirectangular
    /// The front half of the sphere, equirectangular (180°): APMP `hequ`, or an equirectangular tile
    /// that keeps the middle half of the width and the full height (VR180).
    case halfEquirectangular
    /// Another part of the sphere, equirectangular. Each bound is the fraction of the whole sphere's width
    /// (`left`, `right`) or height (`top`, `bottom`) the picture leaves out on that side.
    case equirectangularTile(left: Double, top: Double, right: Double, bottom: Double)
    /// The sphere on the six faces of a cube, each face padded by `padding` pixels at its edges.
    case cubemap(padding: Int)
    /// Apple's fisheye projection.
    case fisheye
    /// Apple's parametric immersive projection.
    case parametricImmersive
    /// A flat picture.
    case rectilinear
    /// A projection a later FFmpeg reports that this list does not name yet.
    case other
}

extension VideoProjection {

    /// The declaration in a stream's spherical side data (`AV_PKT_DATA_SPHERICAL`: an MP4's `sv3d`,
    /// APMP's `vexu { proj }`, Matroska `Projection`), nil when there is none.
    static func container(_ codecpar: UnsafePointer<AVCodecParameters>) -> VideoProjection? {
        guard let item = av_packet_side_data_get(codecpar.pointee.coded_side_data,
                                                 codecpar.pointee.nb_coded_side_data, AV_PKT_DATA_SPHERICAL),
              let raw = item.pointee.data, item.pointee.size >= MemoryLayout<AVSphericalMapping>.size
        else { return nil }
        return resolve(UnsafeRawPointer(raw).loadUnaligned(as: AVSphericalMapping.self))
    }

    /// How far each bound of a VR180 tile may stray, as a fraction of the sphere's width or height: left and
    /// right from a quarter, top and bottom from 0.
    /// Writers do not always split the left-out half evenly: a VR180 WebM declares 1921 and 1919 of 7680 pixels.
    static let frontHalfBoundTolerance = 0.01

    static func resolve(_ mapping: AVSphericalMapping) -> VideoProjection {
        switch mapping.projection {
        case AV_SPHERICAL_EQUIRECTANGULAR: return .equirectangular
        case AV_SPHERICAL_HALF_EQUIRECTANGULAR: return .halfEquirectangular
        case AV_SPHERICAL_EQUIRECTANGULAR_TILE:
            // The bounds are 0.32 fixed point.
            func fraction(_ bound: UInt32) -> Double { Double(bound) / 0x1_0000_0000 }
            let left = fraction(mapping.bound_left), top = fraction(mapping.bound_top)
            let right = fraction(mapping.bound_right), bottom = fraction(mapping.bound_bottom)
            // VR180 leaves out a quarter on the left and on the right.
            let isFrontHalf = abs(left - 0.25) <= frontHalfBoundTolerance && abs(right - 0.25) <= frontHalfBoundTolerance
                && top <= frontHalfBoundTolerance && bottom <= frontHalfBoundTolerance
            return isFrontHalf
                ? .halfEquirectangular
                : .equirectangularTile(left: left, top: top, right: right, bottom: bottom)
        case AV_SPHERICAL_CUBEMAP: return .cubemap(padding: Int(mapping.padding))
        case AV_SPHERICAL_FISHEYE: return .fisheye
        case AV_SPHERICAL_PARAMETRIC_IMMERSIVE: return .parametricImmersive
        case AV_SPHERICAL_RECTILINEAR: return .rectilinear
        default: return .other
        }
    }
}
