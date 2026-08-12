import AppKit
import QuickLookThumbnailing

/// Real content previews for files — the first page of a PDF, a frame from a
/// video, the image itself — rather than generic file-type icons.
///
/// This is what makes a folder preview useful rather than decorative: a grid
/// of identical PDF glyphs tells you nothing, while four visibly different
/// documents tell you which one you want. It's the same generator macOS uses
/// for its own Dock stacks and Finder icon view.
///
/// Generation is asynchronous and cached, with the file-type icon shown
/// immediately as a placeholder — a preview that arrives a moment late is
/// fine; a hover that blocks waiting for one is not.
@MainActor
final class FileThumbnails {
    static let shared = FileThumbnails()

    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: Set<String> = []

    private init() {
        cache.totalCostLimit = 16 << 20
        cache.countLimit = 200
    }

    /// Cached thumbnail, or nil if one hasn't been generated yet.
    func cached(for url: URL) -> NSImage? {
        cache.object(forKey: key(url))
    }

    /// The generic file-type icon — instant, always available.
    func icon(for url: URL) -> NSImage {
        NSWorkspace.shared.icon(forFile: url.path)
    }

    /// Generate a content preview, calling back on the main actor when ready.
    /// Coalesced per file, so a re-render mid-generation doesn't pile up.
    func generate(for url: URL, size: CGFloat, onReady: @escaping @MainActor () -> Void) {
        let cacheKey = key(url)
        guard cache.object(forKey: cacheKey) == nil else { return }
        let path = url.path
        guard !inFlight.contains(path) else { return }
        inFlight.insert(path)

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: size, height: size),
            scale: scale,
            // .all lets QuickLook fall back through content → icon, so we
            // always get *something* rather than failing on exotic types.
            representationTypes: .all)

        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            guard let cgImage = representation?.cgImage else {
                Task { @MainActor in FileThumbnails.shared.finish(path) }
                return
            }
            let image = NSImage(cgImage: cgImage,
                                size: NSSize(width: CGFloat(cgImage.width) / scale,
                                             height: CGFloat(cgImage.height) / scale))
            Task { @MainActor in
                FileThumbnails.shared.store(image, for: url, path: path)
                onReady()
            }
        }
    }

    private func store(_ image: NSImage, for url: URL, path: String) {
        cache.setObject(image, forKey: key(url),
                        cost: Int(image.size.width * image.size.height * 4))
        inFlight.remove(path)
    }

    private func finish(_ path: String) {
        inFlight.remove(path)
    }

    private func key(_ url: URL) -> NSString {
        // Include the modification date so an edited file re-thumbnails.
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                      .contentModificationDate)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(Int(date))" as NSString
    }
}
