import CoreVideo
import Foundation

/// Fast (<0.1ms) luma-based stereo layout detector comparing left/right and top/bottom halves of a CVPixelBuffer.
enum AutoStereoDetector {
    static func detect(from pixelBuffer: CVPixelBuffer) -> VRProjectionMode? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 64, height >= 32 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isPlanarY8 = (
            fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            fmt == kCVPixelFormatType_420YpCbCr8Planar ||
            fmt == kCVPixelFormatType_420YpCbCr8PlanarFullRange
        )
        let isPlanarY10 = (
            fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        )

        let rawBase: UnsafeMutableRawPointer?
        let bytesPerRow: Int
        let bytesPerPixel: Int

        if isPlanarY8 {
            rawBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
            bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            bytesPerPixel = 1
        } else if isPlanarY10 {
            rawBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
            bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            bytesPerPixel = 2
        } else if fmt == kCVPixelFormatType_32BGRA {
            rawBase = CVPixelBufferGetBaseAddress(pixelBuffer)
            bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            bytesPerPixel = 4
        } else {
            return nil
        }

        guard let rawBase, bytesPerRow > 0 else { return nil }
        let basePtr = rawBase.assumingMemoryBound(to: UInt8.self)

        func lumaAt(x: Int, y: Int) -> Double {
            let cx = min(width - 1, max(0, x))
            let cy = min(height - 1, max(0, y))
            let p = basePtr.advanced(by: cy * bytesPerRow + cx * bytesPerPixel)
            if bytesPerPixel == 1 {
                return Double(p[0])
            }
            if bytesPerPixel == 2 {
                // P010 little-endian 16-bit container -> shift down to 8-bit luma scale.
                let u16 = UInt16(p[0]) | (UInt16(p[1]) << 8)
                return Double(u16 >> 8)
            }
            // BGRA -> Rec.709 luma
            let b = Double(p[0])
            let g = Double(p[1])
            let r = Double(p[2])
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }

        // Check contrast across a 32x16 grid so black intro frames don't trigger false detection.
        let cols = 32
        let rows = 16
        var samples = [Double]()
        samples.reserveCapacity(cols * rows)
        var sum = 0.0
        for gy in 0..<rows {
            let y = ((gy * 2 + 1) * height) / (rows * 2)
            for gx in 0..<cols {
                let x = ((gx * 2 + 1) * width) / (cols * 2)
                let val = lumaAt(x: x, y: y)
                samples.append(val)
                sum += val
            }
        }

        let mean = sum / Double(samples.count)
        var varianceSum = 0.0
        for v in samples {
            let d = v - mean
            varianceSum += d * d
        }
        let stdDev = sqrt(varianceSum / Double(samples.count))
        if stdDev < 8.0 {
            return nil
        }

        // Mean absolute difference between left half and right half (16x16 grid).
        var diffLR = 0.0
        var countLR = 0
        let halfW = width / 2
        for gy in 0..<16 {
            let y = ((gy * 2 + 1) * height) / 32
            for gx in 0..<16 {
                let x = ((gx * 2 + 1) * halfW) / 32
                diffLR += abs(lumaAt(x: x, y: y) - lumaAt(x: x + halfW, y: y))
                countLR += 1
            }
        }
        let madLR = diffLR / Double(max(1, countLR))

        // Mean absolute difference between top half and bottom half (32x8 grid).
        var diffTB = 0.0
        var countTB = 0
        let halfH = height / 2
        for gy in 0..<8 {
            let y = ((gy * 2 + 1) * halfH) / 16
            for gx in 0..<32 {
                let x = ((gx * 2 + 1) * width) / 64
                diffTB += abs(lumaAt(x: x, y: y) - lumaAt(x: x, y: y + halfH))
                countTB += 1
            }
        }
        let madTB = diffTB / Double(max(1, countTB))

        if madLR < madTB * 0.78 && madLR < 28.0 {
            let aspect = Double(width) / Double(max(1, height))
            return (aspect >= 1.7 && aspect <= 2.3) ? .sbs180 : .sbs360
        }
        if madTB < madLR * 0.78 && madTB < 28.0 {
            return .tb360
        }
        return .mono360
    }
}
