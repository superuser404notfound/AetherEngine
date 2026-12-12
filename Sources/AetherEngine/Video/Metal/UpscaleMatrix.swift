import Foundation
import CoreVideo

/// The Y'CbCr matrix the frame chain converts with, from the buffer's tag. Untagged and unrecognised (SMPTE
/// 240M included) decode as BT.709; the output buffer keeps the input's tag either way.
enum UpscaleMatrix: Equatable, Sendable {
    case bt601, bt709, bt2020

    var kr: Float {
        switch self { case .bt601: 0.299; case .bt709: 0.2126; case .bt2020: 0.2627 }
    }
    var kb: Float {
        switch self { case .bt601: 0.114; case .bt709: 0.0722; case .bt2020: 0.0593 }
    }

    static func of(_ buffer: CVPixelBuffer) -> UpscaleMatrix {
        guard let tag = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String else { return .bt709 }
        if tag == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String { return .bt601 }
        if tag == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String { return .bt2020 }
        return .bt709
    }
}
