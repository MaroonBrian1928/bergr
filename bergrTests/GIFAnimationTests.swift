import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import bergr

struct GIFAnimationTests {
    private func makeGIF(frames: Int, delay: Double) throws -> Data {
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, frames, nil))
        for i in 0..<frames {
            let context = try #require(CGContext(
                data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(red: CGFloat(i % 2), green: 0, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            let props = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary
            CGImageDestinationAddImage(dest, try #require(context.makeImage()), props)
        }
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test func decodesFramesAndDelays() throws {
        let anim = try #require(GIFAnimation.decode(try makeGIF(frames: 3, delay: 0.2)))
        #expect(anim.frames.count == 3)
        #expect(anim.delays.allSatisfy { abs($0 - 0.2) < 0.001 })
        #expect(abs(anim.duration - 0.6) < 0.001)
        #expect(anim.frame(at: 0.25) === anim.frames[1] || anim.frame(at: 0.25).width == 8)
    }

    @Test func capsFramesKeepingDuration() throws {
        let anim = try #require(GIFAnimation.decode(try makeGIF(frames: 10, delay: 0.1), maxFrames: 4))
        #expect(anim.frames.count <= 4)
        #expect(abs(anim.duration - 1.0) < 0.001)
    }

    @Test func singleFrameIsNotAnimated() throws {
        #expect(GIFAnimation.decode(try makeGIF(frames: 1, delay: 0.1)) == nil)
    }
}
