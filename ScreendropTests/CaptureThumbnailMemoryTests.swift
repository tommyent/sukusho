import CoreGraphics
import Foundation
import Testing

/// The Library's thumbnails in memory: the room they get, and the lookup a card makes without waiting.
@Suite struct CaptureThumbnailMemoryTests {
    private static func image(_ size: Int = 16) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    @Test func theRoomIsTwiceWhatIsOnScreenWithinItsFloorAndCeiling() {
        let megabyte = 1 << 20
        let none = CaptureThumbnailMemory.budget(shown: 0, shownBytes: 0)
        #expect(none.bytes == 8 * megabyte && none.count == 24)
        // Six cards at 640 px: 2 x 6 x 640 x 640 x 4 bytes.
        let six = CaptureThumbnailMemory.budget(shown: 6, shownBytes: 6 * 640 * 640 * 4)
        #expect(six.bytes == 19_660_800 && six.count == 24)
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
        #expect(memory.image(request: "shot:320:false") == nil)
        memory.link("shot:320:false", to: "key")
        #expect(memory.image(request: "shot:320:false") == nil, "its decode hasn't landed")
        memory.insert(picture, for: "key")
        #expect(memory.image(request: "shot:320:false") === picture)
        #expect(memory.image(request: "shot:640:false") == nil, "another size is another thumbnail")
        memory.removeAll()
        #expect(memory.image(request: "shot:320:false") == nil && memory.image(for: "key") == nil)
    }
}
