import ArchiverCore

import CSpotlightImporter
import Foundation

/// Spotlight finds archives by the names inside them and their comments (G-A8.31). Called by the importer plug-in
/// (CSpotlightImporter) for each archive Spotlight indexes. Settings › Integration can turn it off and caps the names
/// per archive (50,000 by default); when the choices can't be read, the defaults apply.
@_cdecl("GrabwellArchiverImport")
public func grabwellArchiverImport(_ attributes: CFMutableDictionary, _ contentType: CFString, _ path: CFString) -> Bool {
    autoreleasepool {
        let appID = ImporterBundle.info["ArchiverAppBundleID"] as? String ?? ""
        let options = ExtensionOptions.load(bundleID: appID)
        guard options.spotlightNames else { return false }
        UnRAR.allowed = options.useUnRAR
        DiskImages.mountingAllowed = false
        let url = URL(fileURLWithPath: path as String)
        let (names, comment) = SpotlightText.names(url, limit: max(1, options.spotlightLimit))
        let dict = attributes as NSMutableDictionary
        if !names.isEmpty { dict["kMDItemTextContent"] = names.joined(separator: "\n") }
        if let comment, !comment.isEmpty { dict["kMDItemComment"] = comment }
        return !names.isEmpty || comment?.isEmpty == false
    }
}

/// The importer's own Info.plist (it runs inside Spotlight's process, so Bundle.main is Spotlight's).
private final class ImporterBundle {
    static let info: [String: Any] = Bundle(for: ImporterBundle.self).infoDictionary ?? [:]
}
