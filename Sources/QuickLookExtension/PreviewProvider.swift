import ArchiverCore
import Foundation
import QuickLookUI

/// Space on an archive in Finder (G-A4.4, G-A8.28 – G-A8.30): its contents as a list, or a comic's first pages.
/// Lists at most 10,000 entries within about 2 seconds (G-A13.34) and never unpacks data, except comic pages within
/// a size budget. The options come from the app (Settings › Integration).
@objc(PreviewProvider)
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        let appID = Bundle.main.infoDictionary?["ArchiverAppBundleID"] as? String ?? ""
        let options = ExtensionOptions.load(bundleID: appID)
        UnRAR.allowed = options.useUnRAR
        DiskImages.mountingAllowed = false   // no hdiutil in the sandbox
        let html: String
        do {
            let r = try QuickListing.load(url)
            let pages = options.comicPages && ComicPages.isComic(url) ? ComicPages.pages(url) : []
            html = QuickLookPage.html(r, options: options, pages: pages)
        } catch let e as ArchiveError {
            html = QuickLookPage.error(e, name: url.lastPathComponent, options: options)
        }
        return QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 720, height: 560)) { _ in Data(html.utf8) }
    }
}
