// Exercise the production CPU compositor on macOS without a player or account.
// Test patterns represent the workload of sprites, never real comment counts.
import Foundation
import CoreGraphics
import CoreVideo

@main struct PixelTests {
    static func main() {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil,960,540,kCVPixelFormatType_32BGRA,nil,&pixel)
        precondition(status == kCVReturnSuccess)
        let source = pixel!
        CVPixelBufferLockBaseAddress(source,[])
        let stride = CVPixelBufferGetBytesPerRow(source)
        let address = CVPixelBufferGetBaseAddress(source)!
        for y in 0..<540 {
            let p = address.advanced(by:y * stride).assumingMemoryBound(to:UInt32.self)
            for x in 0..<960 { p[x] = 0xff0000ff }
        }
        CVPixelBufferUnlockBaseAddress(source,[])
        let ctx = CGContext(data:nil,width:120,height:24,bitsPerComponent:8,bytesPerRow:0,
                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red:1,green:0,blue:0,alpha:1)
        ctx.fill(CGRect(x:0,y:0,width:120,height:24))
        let texture = ctx.makeImage()!
        let mixer = NCOPiPBlender()
        func sample(_ buffer: CVPixelBuffer,_ x: Int,_ y: Int) -> UInt32 {
            CVPixelBufferLockBaseAddress(buffer,.readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
            return CVPixelBufferGetBaseAddress(buffer)!.advanced(by:y * CVPixelBufferGetBytesPerRow(buffer))
                .assumingMemoryBound(to:UInt32.self)[x]
        }
        let overlay = NCOPiPImage(image:texture,rect:CGRect(x:7,y:12,width:120,height:24),alpha:1)
        let small = mixer.render(source,target:CGSize(width:480,height:270),overlays:[overlay])!
        precondition(sample(small,12,18) == 0xffff0000 && sample(small,12,250) == 0xff0000ff)
        precondition(sample(source,12,18) == 0xff0000ff)
        let clean = mixer.render(source,target:CGSize(width:960,height:540),overlays:[])!
        precondition(sample(clean,12,18) == 0xff0000ff)
        for count in [100,200,300,311,500,1000] {
            let start = Date()
            for tick in 0..<60 {
                autoreleasepool {
                    var sprites: [NCOPiPImage] = []
                    sprites.reserveCapacity(count)
                    for i in 0..<count {
                        let x = CGFloat((i * 71 + 960 - tick * 3) % 1080 - 120)
                        let y = CGFloat((i * 47) % 517)
                        let rect = CGRect(x:x,y:y,width:120,height:24)
                        sprites.append(NCOPiPImage(image:texture,rect:rect,alpha:0.9))
                    }
                    let frame = mixer.render(source,target:CGSize(width:960,height:540),overlays:sprites)
                    precondition(frame != nil)
                }
            }
            print("PiP benchmark",count,"sprites mean ms",String(format:"%.3f",Date().timeIntervalSince(start)*1000/60))
        }
        print("PiP pixel tests passed")
    }
}
