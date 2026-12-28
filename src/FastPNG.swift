import Foundation
import ImageIO
import CoreGraphics
import zlib

private let kFastPNGPixelThreshold = 9_000_000

func writeImageIOPNG(_ cg: CGImage, to url: URL, dpi: Double) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        return false
    }
    let props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
    CGImageDestinationAddImage(dest, cg, props as CFDictionary)
    return CGImageDestinationFinalize(dest)
}

func writeFastPNGZlib(_ cg: CGImage, to url: URL, dpi: Double) -> Bool {
    let w = cg.width
    let h = cg.height
    guard w > 0, h > 0 else { return false }

    let bytesPerRow = w * 4
    let rgbaCount = bytesPerRow * h
    let rgba = UnsafeMutablePointer<UInt8>.allocate(capacity: rgbaCount)
    defer { rgba.deallocate() }

    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
    guard let ctx = CGContext(
        data: rgba,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: cs,
        bitmapInfo: bitmapInfo
    ) else {
        return false
    }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

    // Opaque 24-bit RGB with PNG Sub filter (1) + zlib level 1 Z_RLE
    let bpp = 3
    let rowBytes = w * bpp
    let rawStride = 1 + rowBytes
    let rawCount = rawStride * h
    let raw = UnsafeMutablePointer<UInt8>.allocate(capacity: rawCount)
    defer { raw.deallocate() }

    for y in 0..<h {
        let sRow = rgba + y * bytesPerRow
        let dRow = raw + y * rawStride
        dRow[0] = 1
        var p0: UInt8 = 0, p1: UInt8 = 0, p2: UInt8 = 0
        var si = 0, di = 1
        for _ in 0..<w {
            let r = sRow[si], g = sRow[si + 1], b = sRow[si + 2]
            dRow[di] = r &- p0
            dRow[di + 1] = g &- p1
            dRow[di + 2] = b &- p2
            p0 = r; p1 = g; p2 = b
            si += 4; di += 3
        }
    }

    var stream = z_stream()
    guard deflateInit2_(&stream, 1, Z_DEFLATED, 15, 8, Z_RLE, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        return false
    }
    defer { deflateEnd(&stream) }
    let bound = Int(deflateBound(&stream, uLong(rawCount)))
    let compressed = UnsafeMutablePointer<UInt8>.allocate(capacity: bound)
    defer { compressed.deallocate() }

    stream.next_in = raw
    stream.avail_in = uInt(rawCount)
    stream.next_out = compressed
    stream.avail_out = uInt(bound)
    guard deflate(&stream, Z_FINISH) == Z_STREAM_END else { return false }
    let compLen = Int(stream.total_out)

    var out = Data(capacity: compLen + 128)
    out.append(contentsOf: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    func appendBE32(_ v: UInt32) {
        var b = v.bigEndian
        withUnsafeBytes(of: &b) { out.append(contentsOf: $0) }
    }
    func appendChunk(_ type: [UInt8], _ ptr: UnsafePointer<UInt8>?, _ len: Int) {
        appendBE32(UInt32(len))
        out.append(contentsOf: type)
        if let p = ptr, len > 0 { out.append(p, count: len) }
        var c = crc32(0, type, 4)
        if let p = ptr, len > 0 { c = crc32(c, p, uInt(len)) }
        appendBE32(UInt32(c))
    }

    var ihdr = [UInt8](repeating: 0, count: 13)
    var wb = UInt32(w).bigEndian, hb = UInt32(h).bigEndian
    withUnsafeBytes(of: &wb) { ihdr.replaceSubrange(0..<4, with: $0) }
    withUnsafeBytes(of: &hb) { ihdr.replaceSubrange(4..<8, with: $0) }
    ihdr[8] = 8; ihdr[9] = 2; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0
    ihdr.withUnsafeBufferPointer { appendChunk([0x49, 0x48, 0x44, 0x52], $0.baseAddress, 13) }

    let srgb: [UInt8] = [0]
    srgb.withUnsafeBufferPointer { appendChunk([0x73, 0x52, 0x47, 0x42], $0.baseAddress, 1) }

    let ppm = UInt32((dpi / 0.0254).rounded())
    var phys = [UInt8](repeating: 0, count: 9)
    var pb = ppm.bigEndian
    withUnsafeBytes(of: &pb) {
        phys.replaceSubrange(0..<4, with: $0)
        phys.replaceSubrange(4..<8, with: $0)
    }
    phys[8] = 1
    phys.withUnsafeBufferPointer { appendChunk([0x70, 0x48, 0x59, 0x73], $0.baseAddress, 9) }

    appendChunk([0x49, 0x44, 0x41, 0x54], compressed, compLen)
    appendChunk([0x49, 0x45, 0x4E, 0x44], nil, 0)

    do {
        try out.write(to: url)
        return true
    } catch {
        return false
    }
}

/// Size-adaptive PNG writer: fast zlib L1 RLE Sub for >= 9 MP images, ImageIO default otherwise.
func writeScreenshotPNG(_ cg: CGImage, to url: URL, dpi: Double) -> (ok: Bool, fast: Bool) {
    let pixels = cg.width * cg.height
    if pixels >= kFastPNGPixelThreshold {
        if writeFastPNGZlib(cg, to: url, dpi: dpi) {
            return (true, true)
        }
    }
    return (writeImageIOPNG(cg, to: url, dpi: dpi), false)
}
