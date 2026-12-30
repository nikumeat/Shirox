#if os(iOS) || os(macOS)
import Foundation
import CoreVideo
import Accelerate
import CoreGraphics

// Each request owns its source until completion. The player buffer is read-only;
// neither the original video nor the previous composite is ever drawn into.
struct NCOPiPImage: @unchecked Sendable {
    let image: CGImage
    let rect: CGRect
    let alpha: CGFloat
}

// Worker-queue only. Neither Metal submissions nor CADisplayLink are reliable
// while the app is off screen. Composite into a bounded pool of IOSurfaces.
final class NCOPiPBlender: @unchecked Sendable {
    private var pool: CVPixelBufferPool?
    private var size = CGSize.zero
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private func allocate(_ target: CGSize) -> CVPixelBuffer? {
        if target != size || pool == nil {
            let attrs: [CFString:Any] = [
                kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey:Int(target.width), kCVPixelBufferHeightKey:Int(target.height),
                kCVPixelBufferBytesPerRowAlignmentKey:64,
                kCVPixelBufferIOSurfacePropertiesKey:[:] as CFDictionary
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil,nil,attrs as CFDictionary,&newPool) == kCVReturnSuccess else { return nil }
            pool = newPool
            size = target
        }
        guard let pool else { return nil }
        let aux = [kCVPixelBufferPoolAllocationThresholdKey:6] as CFDictionary
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,aux,&buffer)
        return buffer
    }

    func render(_ source: CVPixelBuffer, target: CGSize, overlays: [NCOPiPImage]) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              let dest = allocate(target),
              CVPixelBufferLockBaseAddress(source,.readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(source,.readOnly) }
        guard CVPixelBufferLockBaseAddress(dest,[]) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dest,[]) }
        guard let input = CVPixelBufferGetBaseAddress(source), let output = CVPixelBufferGetBaseAddress(dest) else { return nil }
        let w = Int(target.width), h = Int(target.height), stride = CVPixelBufferGetBytesPerRow(dest)
        let sw = CVPixelBufferGetWidth(source), sh = CVPixelBufferGetHeight(source)
        var src = vImage_Buffer(data:input,height:vImagePixelCount(sh),width:vImagePixelCount(sw),
                                rowBytes:CVPixelBufferGetBytesPerRow(source))
        var dst = vImage_Buffer(data:output,height:vImagePixelCount(h),width:vImagePixelCount(w),rowBytes:stride)
        if sw == w && sh == h {
            guard vImageCopyBuffer(&src,&dst,4,vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        } else {
            guard vImageScale_ARGB8888(&src,&dst,nil,vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        }
        if !overlays.isEmpty {
            let bitmap = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let ctx = CGContext(data:output,width:w,height:h,bitsPerComponent:8,bytesPerRow:stride,
                                      space:colorSpace,bitmapInfo:bitmap) else { return nil }
            for part in overlays {
                var rect = part.rect
                rect.origin.y = target.height - rect.maxY
                ctx.setAlpha(part.alpha)
                ctx.draw(part.image,in:rect)
            }
        }
        return dest
    }
}

#endif
