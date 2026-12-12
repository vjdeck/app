import CoreVideo
import Metal
import QuartzCore
import XCTest

final class MediaPresentationTests: XCTestCase {
    func testVideoItemDefaultsToLocalFilenameAndAcceptsDisplayTitle() {
        let url = URL(fileURLWithPath: "/tmp/cache/media.mp4")
        XCTAssertEqual(VideoItem(url: url).title, "media.mp4")
        XCTAssertEqual(
            VideoItem(url: url, title: "Original YouTube Title 🎬").title,
            "Original YouTube Title 🎬"
        )
    }

    func testPDFUsesFillWhileOtherMediaKeepsFit() {
        XCTAssertEqual(MediaKind.pdf.contentMode, .fill)
        XCTAssertEqual(MediaKind.stillImage.contentMode, .fit)
        XCTAssertEqual(MediaKind.video.contentMode, .fit)
    }

    func testFillScaleCoversViewportWithoutDistortingSource() {
        let textureSizes = [
            SIMD2<Float>(1_920, 1_080),
            SIMD2<Float>(1_358, 1_920)
        ]
        let viewSize = SIMD2<Float>(1_920, 1_080)

        for textureSize in textureSizes {
            let scale = MetalRenderer.presentationScale(
                textureSize: textureSize,
                viewSize: viewSize,
                contentMode: .fill
            )
            let viewAspect = viewSize.x / viewSize.y

            XCTAssertGreaterThanOrEqual(scale.x, 1)
            XCTAssertGreaterThanOrEqual(scale.y, 1)
            XCTAssertEqual(
                scale.x * viewAspect / scale.y,
                textureSize.x / textureSize.y,
                accuracy: 0.0001
            )
        }
    }

    func testRotationDoesNotChangeFillSize() {
        let viewSize = CGSize(width: 1_920, height: 1_080)
        let scale = MetalRenderer.presentationScale(
            textureSize: SIMD2<Float>(1_358, 1_920),
            viewSize: SIMD2<Float>(1_920, 1_080),
            contentMode: .fill
        )
        let angles: [Float] = [0, .pi / 6, .pi / 4, .pi / 2, .pi * 3 / 4]

        for angle in angles {
            let uniforms = VideoVertexUniforms.make(
                baseScale: scale,
                viewSize: viewSize,
                flipped: false,
                transform: MediaRenderTransform(
                    rotationRadians: angle,
                    zoomScale: 1,
                    isMirroredHorizontally: false
                )
            )

            XCTAssertEqual(uniforms.transform.x, scale.x)
            XCTAssertEqual(uniforms.transform.y, scale.y)
        }
    }

    func testFillCanvasMatchesViewportAspectWithoutUpscaling() {
        let canvas = MetalRenderer.fillCanvasSize(
            textureWidth: 1_358,
            textureHeight: 1_920,
            viewSize: CGSize(width: 1_920, height: 1_080)
        )

        XCTAssertEqual(canvas.width, 1_358)
        XCTAssertEqual(canvas.height, 764)
        XCTAssertLessThanOrEqual(canvas.width, 1_358)
        XCTAssertLessThanOrEqual(canvas.height, 1_920)
        XCTAssertEqual(
            Double(canvas.width) / Double(canvas.height),
            16.0 / 9.0,
            accuracy: 0.002
        )
    }

    func testAPreviewWithoutSyphonDrawsTheSameNV12FrameAsTheSyphonPath() throws {
        guard let renderer = MetalRenderer() else {
            throw XCTSkip("Metal device or shader library is unavailable")
        }
        // Each quadrant has its own brightness, so a flip or a misplaced frame shows.
        // Chroma is constant on purpose: at a sharp chroma edge the two paths
        // filter colour differently (the Syphon path interpolates it at source
        // size first), which shifts only edge pixels of the downscaled preview.
        let frame = try makeQuadrantNV12(width: 16, height: 8, luma: [180, 120, 90, 64], cb: 110, cr: 150)
        let planes = try XCTUnwrap(renderer.texturesNV12(from: frame))
        // Taller than the 2:1 frame, so the fit leaves bars above and below.
        let size = CGSize(width: 24, height: 20)

        let throughSyphonFrame = try drawPreview(on: renderer.device, size: size) { drawable in
            let rendered = try XCTUnwrap(renderer.renderYUVAndGetTexture(
                yTexture: planes.y, uvTexture: planes.uv, toDrawable: drawable, viewSize: size
            ))
            return rendered.0
        }
        let direct = try drawPreview(on: renderer.device, size: size) { drawable in
            try XCTUnwrap(renderer.renderYUV(
                yTexture: planes.y, uvTexture: planes.uv, toDrawable: drawable, viewSize: size
            ))
        }

        XCTAssertEqual(direct.count, throughSyphonFrame.count)
        var largestDifference = 0
        for index in 0..<min(direct.count, throughSyphonFrame.count) {
            let difference = abs(Int(direct[index]) - Int(throughSyphonFrame[index]))
            largestDifference = max(largestDifference, difference)
        }
        // The Syphon path rounds to 8 bits between its two passes.
        XCTAssertLessThanOrEqual(largestDifference, 2)

        func green(x: Int, y: Int) -> Int { Int(direct[(y * 24 + x) * 4 + 1]) }
        XCTAssertLessThan(green(x: 12, y: 1), 20, "letterbox bar keeps the clear colour")
        XCTAssertGreaterThan(green(x: 5, y: 6), green(x: 18, y: 6) + 30, "top left is brighter than top right")
        XCTAssertGreaterThan(green(x: 18, y: 6), green(x: 5, y: 13) + 15, "top right is brighter than bottom left")
        XCTAssertGreaterThan(green(x: 5, y: 13), green(x: 18, y: 13) + 15, "bottom left is brighter than bottom right")
    }

    private func makeQuadrantNV12(
        width: Int, height: Int, luma: [UInt8], cb: UInt8, cr: UInt8
    ) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attributes as CFDictionary, &buffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }

        let lumaRows = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 0))
            .assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        for y in 0..<height {
            for x in 0..<width {
                let quadrant = (y < height / 2 ? 0 : 2) + (x < width / 2 ? 0 : 1)
                lumaRows[y * lumaStride + x] = luma[quadrant]
            }
        }
        let chromaRows = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 1))
            .assumingMemoryBound(to: UInt8.self)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        for y in 0..<height / 2 {
            for x in 0..<width / 2 {
                chromaRows[y * chromaStride + 2 * x] = cb
                chromaRows[y * chromaStride + 2 * x + 1] = cr
            }
        }
        return frame
    }

    /// Renders into an offscreen deck-preview drawable and reads it back as BGRA bytes.
    private func drawPreview(
        on device: MTLDevice,
        size: CGSize,
        _ encode: (CAMetalDrawable) throws -> MTLCommandBuffer
    ) throws -> [UInt8] {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.drawableSize = size
        guard let drawable = layer.nextDrawable() else {
            throw XCTSkip("Offscreen CAMetalLayer drawable is unavailable")
        }
        let commandBuffer = try encode(drawable)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed)

        let width = Int(size.width)
        let height = Int(size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        let copy = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let readback = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(readback.makeBlitCommandEncoder())
        blit.copy(from: drawable.texture, to: copy)
        if copy.storageMode == .managed {
            blit.synchronize(resource: copy)
        }
        blit.endEncoding()
        readback.commit()
        readback.waitUntilCompleted()

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        copy.getBytes(
            &bytes,
            bytesPerRow: width * 4,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        return bytes
    }
}
