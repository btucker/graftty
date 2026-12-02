import Foundation
#if canImport(ImageIO)
import ImageIO
#if canImport(CoreGraphics)
import CoreGraphics
#else
import Foundation
#endif
import UniformTypeIdentifiers
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum ProjectIconDiscovery {
    #if canImport(ImageIO)
    /// Samples opaque, colorful pixels; white icon backgrounds do not wash out the rail tint.
    public static func accentHex(_ data: Data) -> String? {
        guard data.count <= 65536, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let sampled = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard sampled else { return nil }
        var red = 0.0, green = 0.0, blue = 0.0, weight = 0.0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[offset + 3]) / 255
            guard alpha > 0.4 else { continue }
            let r = Double(pixels[offset]) / 255 / alpha
            let g = Double(pixels[offset + 1]) / 255 / alpha
            let b = Double(pixels[offset + 2]) / 255 / alpha
            let saturation = max(r, g, b) - min(r, g, b)
            guard saturation > 0.12 else { continue }
            let w = saturation * alpha
            red += r * w; green += g * w; blue += b * w; weight += w
        }
        guard weight > 0 else { return nil }
        return String(format: "%02X%02X%02X", Int(min(255, red / weight * 255)),
            Int(min(255, green / weight * 255)), Int(min(255, blue / weight * 255)))
    }
    #endif

    /// Open without following a final symlink or blocking on a FIFO, then
    /// validate the opened descriptor so replacing the path cannot bypass it.
    public static func readImageData(at url: URL) -> Data? {
        let limit = 2 * 1024 * 1024
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0,
              attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              attributes.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    #if canImport(ImageIO)
    public static func thumbnail(_ data: Data) -> Data? {
        guard data.count <= 2 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let output = PNGThumbnail.encode(source: source, maxPixelSize: 64),
              output.count <= 65536 else { return nil }
        return output
    }
    public static func discover(at root: URL) -> Data? {
        discoverIcon(at: root)?.data
    }

    public static func discoverIcon(at root: URL) -> (url: URL, data: Data)? {
        discover(at: root) { url, bytes in thumbnail(bytes).map { (url, $0) } }
    }
    #endif

    /// Headless hosts send bounded original images for the viewing device to decode.
    public static func discoverSource(at root: URL) -> Data? {
        discover(at: root) { _, bytes in hasImageSignature(bytes) ? bytes : nil }
    }

    // Reject common non-image placeholders without requiring a graphics framework on Linux.
    private static func hasImageSignature(_ data: Data) -> Bool {
        let signatures: [[UInt8]] = [
            [137, 80, 78, 71, 13, 10, 26, 10], // PNG
            [255, 216, 255], [0, 0, 1, 0], // JPEG, ICO
            Array("icns".utf8), Array("GIF87a".utf8), Array("GIF89a".utf8),
            Array("BM".utf8), [73, 73, 42, 0], [77, 77, 0, 42], // BMP, TIFF
        ]
        return signatures.contains { data.starts(with: $0) }
            || (data.starts(with: Array("RIFF".utf8)) && data.count >= 12
                && data.dropFirst(8).starts(with: Array("WEBP".utf8)))
    }

    private static func discover<T>(at root: URL, transform: (URL, Data) -> T?) -> T? {
        let fm = FileManager.default
        var candidates = [String]()
        for directory in ["", "public/", "static/", "app/", "src/app/"] {
            for ext in ["ico", "png"] { candidates.append(directory + "favicon." + ext) }
        }
        candidates += ["Resources/AppIcon.png", "Resources/AppIcon.icns"]
        let rootPrefix = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        func load(_ url: URL) -> T? {
            guard url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(rootPrefix),
                  let data = readImageData(at: url) else { return nil }
            return transform(url, data)
        }
        for candidate in candidates { if let image = load(root.appendingPathComponent(candidate)) { return image } }
        // Search a bounded set of directories for nested icons and logos. Never descend
        // into dependencies, worktrees, or build products to find an icon.
        let excluded: Set<String> = [".git", ".worktrees", ".build", "node_modules", "vendor", "Pods", "build", "dist", "DerivedData", "Carthage"]
        let imageExtensions: Set<String> = ["png", "ico", "icns", "jpg", "jpeg", "webp", "gif", "tif", "tiff", "bmp"]
        var favicons = [URL]()
        var appIcons = [URL]()
        var logos = [URL]()
        var pending: [(URL, Int)] = [(root, 0)]
        var visited = 0
        var inspected = 0
        while visited < pending.count, visited < 200, inspected < 10000 {
            let (directory, depth) = pending[visited]
            visited += 1
            guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles) else { continue }
            for url in urls.sorted(by: { $0.path < $1.path }) {
                guard inspected < 10000 else { break }
                inspected += 1
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true else { continue }
                if values?.isDirectory == true {
                    if depth < 5, !excluded.contains(url.lastPathComponent) { pending.append((url, depth + 1)) }
                    continue
                }
                guard imageExtensions.contains(url.pathExtension.lowercased()) else { continue }
                let name = url.deletingPathExtension().lastPathComponent.lowercased()
                if name == "favicon" || name.hasPrefix("favicon-") || name.hasPrefix("favicon_") {
                    favicons.append(url)
                } else if directory.lastPathComponent == "AppIcon.appiconset" || name == "appicon" {
                    appIcons.append(url)
                } else if name.contains("logo") {
                    logos.append(url)
                }
            }
        }
        for candidate in favicons + appIcons + logos { if let image = load(candidate) { return image } }
        return nil
    }
    public static func revision(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
