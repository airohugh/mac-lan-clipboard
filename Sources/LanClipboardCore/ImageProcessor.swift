import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Darwin

public enum ImageError: Error, Equatable {
    case invalidImage
    case dimensionsExceeded(width: Int, height: Int)
    case inputTooLarge(Int64)
    case outputTooLarge(Int64)
    case transcodeFailed
}

public struct ImageDimensions: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public var pixels: Int64 { Int64(width) * Int64(height) }

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public enum ImageRoute: Equatable, Sendable {
    case transcodeToPNG
    case passthroughPNG
}

public struct PreparedImageFile: Sendable {
    public let path: String
    public let byteSize: Int64
    public let dimensions: ImageDimensions
    public let isPassthroughPNG: Bool
    public let isTemporary: Bool

    public func cleanupIfTemporary() {
        if isTemporary {
            _ = unlink(path)
        }
    }
}

/// Enforces bounded-memory image transcoding rules:
/// - Process-wide transcode mutex (concurrency = 1).
/// - All decoding/encoding MUST go through private temporary file URLs (`CGImageSourceCreateWithURL`
///   + `CGImageDestinationCreateWithURL`), never `NSMutableData`, so `phys_footprint`/RSS drops back
///   to ~13-14MB within 5 seconds after processing a 12M-pixel worst-case image.
public final class ImageProcessor: @unchecked Sendable {
    public static let shared = ImageProcessor()
    private let transcodeLock = NSLock()
    private let tempDir: String

    public init(tempDir: String = NSTemporaryDirectory()) {
        self.tempDir = tempDir
    }

    public static func classifyImage(dimensions: ImageDimensions, isPNG: Bool, compressedBytes: Int64) throws -> ImageRoute {
        let maxSide = max(dimensions.width, dimensions.height)
        guard dimensions.width > 0, dimensions.height > 0 else {
            throw ImageError.invalidImage
        }
        // Absolute hard ceiling
        if maxSide > HardCaps.maxImagePassthroughDimension || dimensions.pixels > HardCaps.maxImagePassthroughPixels {
            throw ImageError.dimensionsExceeded(width: dimensions.width, height: dimensions.height)
        }
        if compressedBytes > HardCaps.maxImageBytes {
            throw ImageError.inputTooLarge(compressedBytes)
        }

        if isPNG {
            // Pure PNG can pass through zero-decode up to 32M px / 8192px / 50MB
            if maxSide > HardCaps.maxImageTranscodeDimension || dimensions.pixels > HardCaps.maxImageTranscodePixels || compressedBytes > HardCaps.maxImageTranscodeInputBytes {
                return .passthroughPNG
            }
            return .passthroughPNG
        }

        // Non-PNG requires decoding/transcoding: strict 12M px / 6144px / 25MB limit
        if maxSide > HardCaps.maxImageTranscodeDimension || dimensions.pixels > HardCaps.maxImageTranscodePixels {
            throw ImageError.dimensionsExceeded(width: dimensions.width, height: dimensions.height)
        }
        if compressedBytes > HardCaps.maxImageTranscodeInputBytes {
            throw ImageError.inputTooLarge(compressedBytes)
        }
        return .transcodeToPNG
    }

    public static func canGenerateTIFFPreview(dimensions: ImageDimensions, pngBytes: Int64) -> Bool {
        let maxSide = max(dimensions.width, dimensions.height)
        return maxSide <= HardCaps.maxImageTranscodeDimension &&
            dimensions.pixels <= HardCaps.maxImageTranscodePixels &&
            pngBytes <= HardCaps.maxImageTranscodeInputBytes
    }

    public static func probeDimensions(fileURL: URL) throws -> (ImageDimensions, String?) {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ImageError.invalidImage
        }
        let uti = CGImageSourceGetType(src) as String?
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else {
            throw ImageError.invalidImage
        }
        return (ImageDimensions(width: w, height: h), uti)
    }

    /// Writes `rawData` to a private 0600 temp file, inspects dimensions without decoding pixels,
    /// and either keeps the PNG untouched (zero-decode passthrough) or transcodes to PNG via file URLs.
    public func prepareOutgoingPNG(rawData: Data, sourceIsPNG: Bool) throws -> PreparedImageFile {
        if rawData.isEmpty { throw ImageError.invalidImage }
        let srcLimit = sourceIsPNG ? HardCaps.maxImageBytes : HardCaps.maxImageTranscodeInputBytes
        if Int64(rawData.count) > srcLimit {
            throw ImageError.inputTooLarge(Int64(rawData.count))
        }

        let srcPath = makeTempPath(ext: sourceIsPNG ? "png" : "img")
        try writeSecureTempFile(path: srcPath, data: rawData)
        var keepSrc = false
        defer { if !keepSrc { _ = unlink(srcPath) } }

        let srcURL = URL(fileURLWithPath: srcPath)
        let (dims, detectedUTI) = try Self.probeDimensions(fileURL: srcURL)
        let isActualPNG = (detectedUTI == UTType.png.identifier)
        let route = try Self.classifyImage(dimensions: dims, isPNG: isActualPNG, compressedBytes: Int64(rawData.count))

        if route == .passthroughPNG {
            keepSrc = true
            let isBigPassthrough = max(dims.width, dims.height) > HardCaps.maxImageTranscodeDimension ||
                dims.pixels > HardCaps.maxImageTranscodePixels ||
                Int64(rawData.count) > HardCaps.maxImageTranscodeInputBytes
            return PreparedImageFile(
                path: srcPath,
                byteSize: Int64(rawData.count),
                dimensions: dims,
                isPassthroughPNG: isBigPassthrough,
                isTemporary: true
            )
        }

        let dstPath = makeTempPath(ext: "png")
        let dstBytes = try transcodeViaFileURL(srcPath: srcPath, dstPath: dstPath, targetType: .png, maxOutputBytes: HardCaps.maxImageBytes)
        return PreparedImageFile(
            path: dstPath,
            byteSize: dstBytes,
            dimensions: dims,
            isPassthroughPNG: false,
            isTemporary: true
        )
    }

    /// Converts a received PNG file into a TIFF temp file ONLY when within the 12M/6144/25MB transcode budget.
    /// Returns nil when the PNG is in the 12M-32M zero-decode passthrough band (caller writes only `public.png`).
    public func createTIFFPreviewIfAllowed(pngPath: String, pngByteSize: Int64) throws -> String? {
        let srcURL = URL(fileURLWithPath: pngPath)
        let (dims, detectedUTI) = try Self.probeDimensions(fileURL: srcURL)
        guard detectedUTI == UTType.png.identifier else {
            throw ImageError.invalidImage
        }
        let maxSide = max(dims.width, dims.height)
        if maxSide > HardCaps.maxImagePassthroughDimension || dims.pixels > HardCaps.maxImagePassthroughPixels {
            throw ImageError.dimensionsExceeded(width: dims.width, height: dims.height)
        }
        guard Self.canGenerateTIFFPreview(dimensions: dims, pngBytes: pngByteSize) else {
            return nil
        }
        let dstPath = makeTempPath(ext: "tiff")
        _ = try transcodeViaFileURL(srcPath: pngPath, dstPath: dstPath, targetType: .tiff, maxOutputBytes: HardCaps.maxImageBytes * 2)
        return dstPath
    }

    /// Process-wide serialized file-URL-to-file-URL transcode (avoids in-memory NSMutableData retention).
    /// Takes frame 0 for animated images, preserves alpha channel via 8-bit sRGB RGBA, never writes BMP.
    public func transcodeViaFileURL(srcPath: String, dstPath: String, targetType: UTType, maxOutputBytes: Int64) throws -> Int64 {
        precondition(targetType != .bmp, "BMP output is strictly forbidden")
        transcodeLock.lock()
        defer { transcodeLock.unlock() }

        var resultSize: Int64 = 0
        var caught: Error? = nil

        autoreleasepool {
            let srcURL = URL(fileURLWithPath: srcPath)
            let dstURL = URL(fileURLWithPath: dstPath)
            guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let decoded = CGImageSourceCreateImageAtIndex(src, 0, [
                      kCGImageSourceShouldCache: false,
                      kCGImageSourceShouldCacheImmediately: false,
                  ] as CFDictionary) else {
                caught = ImageError.invalidImage
                return
            }

            let w = decoded.width
            let h = decoded.height
            let maxSide = max(w, h)
            if w <= 0 || h <= 0 || maxSide > HardCaps.maxImageTranscodeDimension || Int64(w) * Int64(h) > HardCaps.maxImageTranscodePixels {
                caught = ImageError.dimensionsExceeded(width: w, height: h)
                return
            }

            // Normalize to 8-bit sRGB RGBA preserving alpha (prevents 16-bit/float memory blow-up)
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: nil,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: w * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                caught = ImageError.transcodeFailed
                return
            }
            ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let normalized = ctx.makeImage() else {
                caught = ImageError.transcodeFailed
                return
            }

            // Pre-create 0600 file exclusively before ImageIO writes to it
            let fd = open(dstPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                caught = ImageError.transcodeFailed
                return
            }
            close(fd)

            guard let dest = CGImageDestinationCreateWithURL(dstURL as CFURL, targetType.identifier as CFString, 1, nil) else {
                _ = unlink(dstPath)
                caught = ImageError.transcodeFailed
                return
            }
            CGImageDestinationAddImage(dest, normalized, nil)
            guard CGImageDestinationFinalize(dest) else {
                _ = unlink(dstPath)
                caught = ImageError.transcodeFailed
                return
            }

            var st = stat()
            guard lstat(dstPath, &st) == 0 else {
                _ = unlink(dstPath)
                caught = ImageError.transcodeFailed
                return
            }
            if st.st_size > maxOutputBytes {
                _ = unlink(dstPath)
                caught = ImageError.outputTooLarge(st.st_size)
                return
            }
            resultSize = st.st_size
        }

        if let caught { throw caught }
        return resultSize
    }

    public func makeTempPath(ext: String) -> String {
        try? SupportDirGuard.ensureSecureDir(tempDir)
        let name = "lclp-img-\(UUID().uuidString.lowercased()).\(ext)"
        return (tempDir as NSString).appendingPathComponent(name)
    }

    private func writeSecureTempFile(path: String, data: Data) throws {
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ImageError.transcodeFailed }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    throw ImageError.transcodeFailed
                }
                written += n
            }
        }
    }
}
