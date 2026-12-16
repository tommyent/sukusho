import CoreGraphics
import Foundation
import Testing

/// The Library's thumbnails in memory: their sizes, the room they get, and the lookup a card makes without waiting.
@Suite struct CaptureThumbnailMemoryTests {
    private static func image(_ size: Int = 16) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    @Test func aCardUpTo240PointsTakesTheMiddleSize() {
        #expect(CaptureThumbnailMemory.bucket(for: 320) == 320)
        #expect(CaptureThumbnailMemory.bucket(for: 321) == 480)
        #expect(CaptureThumbnailMemory.bucket(for: 480) == 480) // 240 pt at 2x
        #expect(CaptureThumbnailMemory.bucket(for: 481) == 640)
        #expect(CaptureThumbnailMemory.bucket(for: 2000) == 640)
    }

    @Test func theRoomIsTwiceWhatIsOnScreenWithinItsFloorAndCeiling() {
        let megabyte = 1 << 20
        let none = CaptureThumbnailMemory.budget(shown: 0, shownBytes: 0)
        #expect(none.bytes == 8 * megabyte && none.count == 24)
        // Twelve cards at 480 px: 2 x 12 x 480 x 480 x 4 bytes.
        let twelve = CaptureThumbnailMemory.budget(shown: 12, shownBytes: 12 * 480 * 480 * 4)
        #expect(twelve.bytes == 22_118_400 && twelve.count == 24)
        // Sixty small cards: every one of them and a screenful more may stay, within 24 MB.
        let sixty = CaptureThumbnailMemory.budget(shown: 60, shownBytes: 60 * 320 * 320 * 4)
        #expect(sixty.bytes == 24 * megabyte && sixty.count == 120)
    }

    @Test func aThumbnailOnScreenCountsUntilItIsLetGo() {
        let memory = CaptureThumbnailMemory()
        #expect(memory.limits.bytes == 8 << 20 && memory.limits.count == 24)
        var views = (0..<30).map { _ in memory.show(bucket: 640) }
        #expect(memory.limits.bytes == 24 << 20 && memory.limits.count == 60)
        views.removeLast(15)
        #expect(memory.limits.count == 30)
        views.removeAll()
        #expect(memory.limits.bytes == 8 << 20 && memory.limits.count == 24)
    }

    @Test func aRequestFindsItsThumbnailWhileItStaysInMemory() {
        let memory = CaptureThumbnailMemory()
        let picture = Self.image()
        #expect(memory.image(request: "shot:480:false") == nil)
        memory.link("shot:480:false", to: "key")
        #expect(memory.image(request: "shot:480:false") == nil, "its decode hasn't landed")
        memory.insert(picture, for: "key")
        #expect(memory.image(request: "shot:480:false") === picture)
        #expect(memory.image(request: "shot:640:false") == nil, "another size is another thumbnail")
        memory.removeAll()
        #expect(memory.image(request: "shot:480:false") == nil && memory.image(for: "key") == nil)
    }
}
