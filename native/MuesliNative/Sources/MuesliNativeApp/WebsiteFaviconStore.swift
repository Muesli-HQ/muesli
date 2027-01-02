import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import SwiftUI

enum WebsiteFaviconBacking: Equatable, Sendable {
    case fullBleed
    case lightTile
    case darkTile
}

struct WebsiteFaviconAsset: @unchecked Sendable {
    let image: NSImage
    let backing: WebsiteFaviconBacking
}

/// Strict direct-origin rules for website favicon fetching and decoding.
/// Never routes hostnames through third-party favicon proxy services.
enum WebsiteFaviconPolicy {
    static let maxBytes = 512 * 1024
    private static let sampleDimension = 56
    private static let minPixelDimension = 16
    private static let maxPixelDimension = 2048

    private static let privateSuffixes = [".local", ".internal", ".lan", ".localhost"]

    static func hostForFetch(fromPattern pattern: String) -> String? {
        guard let parsed = DictationModeWebsiteMatcher.parse(pattern) else { return nil }
        guard parsed.port == nil else { return nil }
        let host = parsed.host
        guard host.contains("."), !host.contains(":") else { return nil }
        if privateSuffixes.contains(where: { host.hasSuffix($0) }) { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // Reject IPv4 literals (all numeric labels).
        if labels.allSatisfy({ label in !label.isEmpty && label.utf8.allSatisfy { (48...57).contains($0) } }) {
            return nil
        }
        return host
    }

    static func candidateURLs(forPattern pattern: String) -> [URL] {
        guard let host = hostForFetch(fromPattern: pattern) else { return [] }
        return [
            URL(string: "https://\(host)/apple-touch-icon.png"),
            URL(string: "https://\(host)/favicon.ico"),
        ].compactMap { $0 }
    }

    static func isAllowedRedirectURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host,
              url.port == nil else { return false }
        return hostForFetch(fromPattern: host) != nil
    }

    static func cacheFilename(forHost host: String) -> String {
        let digest = SHA256.hash(data: Data(host.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".png"
    }

    static func decodeAndClassify(_ data: Data) -> WebsiteFaviconAsset? {
        guard !data.isEmpty, data.count <= maxBytes, let raw = NSImage(data: data) else { return nil }

        let rasterReps = raw.representations.filter { $0.pixelsWide > 0 || $0.pixelsHigh > 0 }
        if !rasterReps.isEmpty {
            let validRasterReps = rasterReps.filter { rep in
                let w = rep.pixelsWide
                let h = rep.pixelsHigh
                return w >= minPixelDimension && h >= minPixelDimension
                    && w <= maxPixelDimension && h <= maxPixelDimension
            }
            guard let rep = validRasterReps.max(by: { lhs, rhs in
                (lhs.pixelsWide * lhs.pixelsHigh) < (rhs.pixelsWide * rhs.pixelsHigh)
            }) else {
                return nil
            }
            return renderAndClassify { context, rect in
                NSGraphicsContext.saveGraphicsState()
                let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
                NSGraphicsContext.current = nsContext
                rep.draw(in: rect)
                NSGraphicsContext.restoreGraphicsState()
            }
        }

        // Vector/size-only fallback when no raster representation is present.
        guard !raw.representations.isEmpty, raw.size.width >= 1, raw.size.height >= 1 else { return nil }
        return renderAndClassify { context, rect in
            NSGraphicsContext.saveGraphicsState()
            let nsContext = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.current = nsContext
            raw.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    static func encodePNG(for asset: WebsiteFaviconAsset) -> Data? {
        guard let cgImage = asset.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    private static func renderAndClassify(_ draw: (CGContext, CGRect) -> Void) -> WebsiteFaviconAsset? {
        let side = sampleDimension
        let bytesPerRow = side * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * side)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        return pixels.withUnsafeMutableBytes { rawBuffer -> WebsiteFaviconAsset? in
            guard let base = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: side,
                      height: side,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return nil }

            context.interpolationQuality = .high
            draw(context, CGRect(x: 0, y: 0, width: side, height: side))

            let totalPixels = side * side
            var transparentCount = 0
            var visibleWeight = 0.0
            var weightedLuminance = 0.0

            for idx in stride(from: 0, to: rawBuffer.count, by: 4) {
                let a = rawBuffer[idx + 3]
                if a < 230 {
                    transparentCount += 1
                }
                if a >= 64 {
                    let alpha = Double(a) / 255.0
                    let r = min(1.0, (Double(rawBuffer[idx]) / 255.0) / alpha)
                    let g = min(1.0, (Double(rawBuffer[idx + 1]) / 255.0) / alpha)
                    let b = min(1.0, (Double(rawBuffer[idx + 2]) / 255.0) / alpha)
                    let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    weightedLuminance += luminance * alpha
                    visibleWeight += alpha
                }
            }

            // Discard completely empty/transparent icons so we fall back to the globe badge.
            guard visibleWeight > 0, let cgImage = context.makeImage() else { return nil }

            let backing: WebsiteFaviconBacking
            if Double(transparentCount) / Double(totalPixels) < 0.05 {
                backing = .fullBleed
            } else if (weightedLuminance / visibleWeight) < 0.45 {
                backing = .lightTile
            } else {
                backing = .darkTile
            }

            let image = NSImage(cgImage: cgImage, size: NSSize(width: 28, height: 28))
            return WebsiteFaviconAsset(image: image, backing: backing)
        }
    }
}

private final class WebsiteFaviconRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, WebsiteFaviconPolicy.isAllowedRedirectURL(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

private enum WebsiteFaviconFetchError: Error {
    case nonSuccessStatus
    case responseTooLarge
}

@MainActor
final class WebsiteFaviconLoader {
    static let shared = WebsiteFaviconLoader()

    typealias FetchHandler = @Sendable (URL) async throws -> (Data, URLResponse)

    private enum CacheEntry {
        case hit(WebsiteFaviconAsset)
        case miss(expiresAt: Date)
    }

    private let fetchData: FetchHandler
    private let cacheDirectory: URL?
    private let negativeCacheTTL: TimeInterval
    private let now: @Sendable () -> Date
    private var memoryCache: [String: CacheEntry] = [:]
    private var inFlightTasks: [String: Task<WebsiteFaviconAsset?, Never>] = [:]
    private let session: URLSession?

    init(
        fetchData: FetchHandler? = nil,
        cacheDirectory: URL? = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Muesli/favicons", isDirectory: true),
        negativeCacheTTL: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cacheDirectory = cacheDirectory
        self.negativeCacheTTL = negativeCacheTTL
        self.now = now
        if let fetchData {
            self.session = nil
            self.fetchData = fetchData
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 4
            config.timeoutIntervalForResource = 6
            config.waitsForConnectivity = false
            let delegate = WebsiteFaviconRedirectDelegate()
            let ephemeral = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            self.session = ephemeral
            self.fetchData = { url in
                let (asyncBytes, response) = try await ephemeral.bytes(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    asyncBytes.task.cancel()
                    throw WebsiteFaviconFetchError.nonSuccessStatus
                }
                let maxBytes = WebsiteFaviconPolicy.maxBytes
                if response.expectedContentLength > Int64(maxBytes) {
                    asyncBytes.task.cancel()
                    throw WebsiteFaviconFetchError.responseTooLarge
                }
                var data = Data()
                if response.expectedContentLength > 0 {
                    data.reserveCapacity(Int(response.expectedContentLength))
                } else {
                    data.reserveCapacity(min(maxBytes, 16 * 1024))
                }
                for try await byte in asyncBytes {
                    if data.count >= maxBytes {
                        asyncBytes.task.cancel()
                        throw WebsiteFaviconFetchError.responseTooLarge
                    }
                    data.append(byte)
                }
                return (data, response)
            }
        }
    }

    /// Pure in-memory lookup suitable for SwiftUI `body` (zero disk or network I/O).
    func cachedAsset(forPattern pattern: String) -> WebsiteFaviconAsset? {
        guard let host = WebsiteFaviconPolicy.hostForFetch(fromPattern: pattern),
              case .hit(let asset) = memoryCache[host] else { return nil }
        return asset
    }

    func loadAsset(forPattern pattern: String) async -> WebsiteFaviconAsset? {
        guard let host = WebsiteFaviconPolicy.hostForFetch(fromPattern: pattern) else { return nil }
        if let entry = memoryCache[host] {
            switch entry {
            case .hit(let asset):
                return asset
            case .miss(let expiresAt):
                if now() < expiresAt {
                    return nil
                }
            }
        }
        if let existing = inFlightTasks[host] {
            return await existing.value
        }

        let fetchData = self.fetchData
        let cacheURL = cacheDirectory?.appendingPathComponent(WebsiteFaviconPolicy.cacheFilename(forHost: host))
        let candidates = WebsiteFaviconPolicy.candidateURLs(forPattern: pattern)

        let task = Task.detached(priority: .utility) { () -> WebsiteFaviconAsset? in
            if let cacheURL,
               let diskData = try? Data(contentsOf: cacheURL),
               let asset = WebsiteFaviconPolicy.decodeAndClassify(diskData) {
                return asset
            }

            for url in candidates {
                guard !Task.isCancelled else { return nil }
                guard let (data, response) = try? await fetchData(url),
                      let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      data.count <= WebsiteFaviconPolicy.maxBytes,
                      let asset = WebsiteFaviconPolicy.decodeAndClassify(data) else {
                    continue
                }
                if let cacheURL, let png = WebsiteFaviconPolicy.encodePNG(for: asset) {
                    let dir = cacheURL.deletingLastPathComponent()
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? png.write(to: cacheURL, options: .atomic)
                }
                return asset
            }
            return nil
        }

        inFlightTasks[host] = task
        let result = await task.value
        inFlightTasks[host] = nil
        if let result {
            memoryCache[host] = .hit(result)
        } else {
            memoryCache[host] = .miss(expiresAt: now().addingTimeInterval(negativeCacheTTL))
        }
        return result
    }
}

struct WebsiteFaviconView: View {
    let pattern: String
    var size: CGFloat = 28
    var loader: WebsiteFaviconLoader = .shared

    @State private var asset: WebsiteFaviconAsset?

    var body: some View {
        let resolved = asset ?? loader.cachedAsset(forPattern: pattern)
        Group {
            if let resolved {
                switch resolved.backing {
                case .fullBleed:
                    Image(nsImage: resolved.image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                        )
                case .lightTile:
                    Image(nsImage: resolved.image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .padding(4)
                        .frame(width: size, height: size)
                        .background(Color.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                        )
                case .darkTile:
                    Image(nsImage: resolved.image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .padding(4)
                        .frame(width: size, height: size)
                        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                        )
                }
            } else {
                Image(systemName: "globe")
                    .font(.system(size: max(11, size * 0.46), weight: .medium))
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .frame(width: size, height: size)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .accessibilityHidden(true)
        .task(id: pattern) {
            asset = loader.cachedAsset(forPattern: pattern)
            let loaded = await loader.loadAsset(forPattern: pattern)
            guard !Task.isCancelled else { return }
            asset = loaded
        }
    }
}
