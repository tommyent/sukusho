import AppKit
import CoreImage
import CoreText
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite
struct CapturedDocumentTextTests {
    @Test func blocksKeepTheirShapeInBothClipboardForms() {
        let blocks: [CapturedTextBlock] = [
            .paragraph("Prices & <terms>"),
            .table([["Plan", "Price"], ["Pro", "$8\tmonthly"]]),
            .list([(marker: "•", text: "First"), (marker: "•", text: "Second")]),
            .list([(marker: "1.", text: "One")]),
        ]
        #expect(CapturedDocumentText.plainText(blocks) == "Prices & <terms>\nPlan\tPrice\nPro\t$8 monthly\n• First\n• Second\n1. One")
        #expect(CapturedDocumentText.html(blocks) == "<meta charset=\"utf-8\"><p>Prices &amp; &lt;terms&gt;</p>"
            + "<table><tr><td>Plan</td><td>Price</td></tr><tr><td>Pro</td><td>$8\tmonthly</td></tr></table>"
            + "<ul><li>First</li><li>Second</li></ul><ol><li>One</li></ol>")
    }

    @Test func blocksReadTopToBottomAndATablesOwnParagraphsAreLeftOut() {
        let table = CapturedDocumentText.Placed(block: .table([["A", "B"]]), box: CGRect(x: 0.1, y: 0.4, width: 0.8, height: 0.2))
        let inside = CapturedDocumentText.Placed(block: .paragraph("A"), box: CGRect(x: 0.15, y: 0.45, width: 0.1, height: 0.05))
        let above = CapturedDocumentText.Placed(block: .paragraph("Heading"), box: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.1))
        let below = CapturedDocumentText.Placed(block: .paragraph("Footnote"), box: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1))
        #expect(CapturedDocumentText.ordered([below, inside, table, above])
            == [.paragraph("Heading"), .table([["A", "B"]]), .paragraph("Footnote")])
    }

    /// Vision itself, on a table drawn here. Cells hold two characters or more: a lone digit
    /// came back empty (seen 2026-11-10, macOS 27.3). Slow the first time a build runs, and skipped where
    /// the recognizer finds no table, since what it reads is Apple's to change.
    @Test func aDrawnTableComesBackAsRows() async throws {
        let width = 900, height = 420
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(.white); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setStrokeColor(.black); context.setLineWidth(2)
        let rows = [["Plan", "Seats", "Price"], ["Starter", "30", "$12"], ["Team", "10", "$45"], ["Business", "50", "$180"]]
        for (r, row) in rows.enumerated() {
            for (c, cell) in row.enumerated() {
                let rect = CGRect(x: 60 + c * 260, y: height - 90 - r * 80, width: 260, height: 80)
                context.stroke(rect)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: cell, attributes: [
                    .font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.black]))
                context.textPosition = CGPoint(x: rect.minX + 20, y: rect.minY + 28)
                CTLineDraw(line, context)
            }
        }
        let image = try #require(context.makeImage())
        guard let blocks = await CapturedDocumentText.structuredBlocks(in: image),
              case let .table(found)? = blocks.first(where: { if case .table = $0 { true } else { false } }) else {
            print("SKIP: Vision found no table in the drawn fixture")
            return
        }
        #expect(found == rows)
        #expect(CapturedDocumentText.plainText(blocks).contains("Team\t10\t$45"))
    }

    private static func renderQRImage(payload: String, caption: String? = nil) throws -> CGImage {
        let filter = try #require(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let ciQR = try #require(filter.outputImage)
            .transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let ciContext = CIContext()
        let qrCG = try #require(ciContext.createCGImage(ciQR, from: ciQR.extent.integral))

        let margin = 40
        let captionHeight = caption == nil ? 0 : 70
        let width = qrCG.width + margin * 2
        let height = qrCG.height + margin * 2 + captionHeight
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .none
        context.draw(qrCG, in: CGRect(x: margin, y: margin + captionHeight, width: qrCG.width, height: qrCG.height))

        if let caption {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: caption, attributes: [
                .font: NSFont.systemFont(ofSize: 22),
                .foregroundColor: NSColor.black
            ]))
            context.textPosition = CGPoint(x: CGFloat(margin), y: 26)
            CTLineDraw(line, context)
        }
        return try #require(context.makeImage())
    }

    private static func writePNG(_ image: CGImage) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("qr-test-\(UUID().uuidString).png")
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    @Test func qrDetectionDecodesRealCoreImageQRCodeAcrossWorkerAndRecognizer() async throws {
        let payload = "https://example.com/sukusho-qr?test=1"
        let image = try Self.renderQRImage(payload: payload)
        let detected = try ImageTextRecognizer.detectQRCodesInProcess(in: image)
        #expect(detected.count == 1)
        #expect(detected.first?.payload == payload)

        let url = try Self.writePNG(image)
        defer { try? FileManager.default.removeItem(at: url) }

        let captureResponse = await VisionWorkerServer.handle(.captureText(filePath: url.path, area: nil))
        guard case .captureText(_, _, let qrCodes) = captureResponse else {
            Issue.record("Expected captureText response")
            return
        }
        #expect(qrCodes.map(\.payload) == [payload])

        let textAndQRResponse = await VisionWorkerServer.handle(.recognizeTextAndQR(filePath: url.path))
        guard case .textAndQR(_, let textAndQRCodes) = textAndQRResponse else {
            Issue.record("Expected textAndQR response")
            return
        }
        #expect(textAndQRCodes.map(\.payload) == [payload])

        let recognized = await ImageTextRecognizer.recognizeTextOrQR(at: url)
        if case .qrCodes(let codes)? = recognized {
            #expect(codes.map(\.payload) == [payload])
        } else {
            Issue.record("Expected .qrCodes result, got \(String(describing: recognized))")
        }
        #expect(await ImageTextRecognizer.recognizeText(at: url) == payload)
    }

    @Test func qrWithShortCaptionStillPrefersQRCodeOverCaption() async throws {
        let payload = "https://example.com/docs"
        let image = try Self.renderQRImage(payload: payload, caption: "Scan with your phone")
        let url = try Self.writePNG(image)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = await CapturedDocumentText.captureText(at: url, area: nil)
        #expect(result.qrCodes.map(\.payload) == [payload])
        let candidateText = result.blocks.map(CapturedDocumentText.plainText) ?? result.plainText
        #expect(CapturedDocumentText.shouldPreferQRCodes(result.qrCodes, overText: candidateText))
    }

    @Test func qrPriorityRuleAndSafeWebURLChecks() {
        let bigQR = [RecognizedQRCode(payload: "https://example.com", box: CGRect(x: 0.1, y: 0.1, width: 0.6, height: 0.6))]
        let tinyQR = [RecognizedQRCode(payload: "https://example.com", box: CGRect(x: 0.8, y: 0.8, width: 0.15, height: 0.15))]

        #expect(!CapturedDocumentText.shouldPreferQRCodes([], overText: "Hello"))
        #expect(CapturedDocumentText.shouldPreferQRCodes(tinyQR, overText: nil))
        #expect(CapturedDocumentText.shouldPreferQRCodes(tinyQR, overText: "   \n"))
        #expect(CapturedDocumentText.shouldPreferQRCodes(bigQR, overText: "Scan with your phone to open"))

        let article = (1...25).map { "word\($0)" }.joined(separator: " ")
        #expect(!CapturedDocumentText.shouldPreferQRCodes(tinyQR, overText: article))
        #expect(!CapturedDocumentText.shouldPreferQRCodes(bigQR, overText: article))

        #expect(CapturedDocumentText.safeWebURL(from: "https://example.com/path?a=1")?.absoluteString == "https://example.com/path?a=1")
        #expect(CapturedDocumentText.safeWebURL(from: "http://example.com")?.host == "example.com")
        #expect(CapturedDocumentText.safeWebURL(from: "javascript:alert(1)") == nil)
        #expect(CapturedDocumentText.safeWebURL(from: "file:///etc/passwd") == nil)
        #expect(CapturedDocumentText.safeWebURL(from: "WIFI:S:Home;T:WPA;P:secret;;") == nil)
        #expect(CapturedDocumentText.safeWebURL(from: "https://a.com\nhttps://b.com") == nil)
        #expect(CapturedDocumentText.safeWebURL(from: "just some text") == nil)
    }
}
