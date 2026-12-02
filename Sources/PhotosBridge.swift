import AppKit
import Carbon.HIToolbox
import CoreServices
import Photos

/// Works out what to show from what you're looking at in Photos (via its AppleScript dictionary)
/// and loads it with PhotoKit.
///
/// Photos has no extension point for its viewer and is SIP-protected, so nothing can change how Photos
/// itself goes fullscreen. Instead EdgeToEdge asks Photos what is selected and shows it itself.
enum PhotosBridge {
    enum Failure: LocalizedError {
        case automationDenied, libraryDenied, notFound, emptyLibrary
        case script(String)

        var errorDescription: String? {
            switch self {
            case .automationDenied:
                "EdgeToEdge isn't allowed to ask Photos what you're looking at. Turn on “Photos” under EdgeToEdge in System Settings › Privacy & Security › Automation."
            case .libraryDenied:
                "EdgeToEdge can't read your photo library. Allow it in System Settings › Privacy & Security › Photos."
            case .notFound:
                "The selected items couldn't be found in the system photo library. EdgeToEdge can only show items from the library that is set as the System Photo Library."
            case .emptyLibrary:
                "Your photo library is empty."
            case .script(let message):
                "Photos didn't say what is selected: \(message)"
            }
        }

        var settingsURL: URL? {
            switch self {
            case .automationDenied: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
            case .libraryDenied: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")
            default: nil
            }
        }
    }

    /// One selected item: its id (e.g. "9F3C…/L0/001") and, when Photos says so, the album it was
    /// opened from. Both are PhotoKit local identifiers.
    struct Selected {
        let id: String
        let albumID: String?
    }

    /// The selected items (or the photo open in Photos), in selection order. Empty when nothing is
    /// selected or Photos isn't running.
    @MainActor
    static func selection() throws -> [Selected] {
        // Without this check AppleScript would launch Photos just to report an empty selection.
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Photos").isEmpty else {
            return []
        }
        let source = "tell application id \"com.apple.Photos\" to return selection"
        var errorInfo: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let code = errorInfo[NSAppleScript.errorNumber] as? Int ?? 0
            if code == -1743 { throw Failure.automationDenied } // errAEEventNotPermitted
            throw Failure.script(errorInfo[NSAppleScript.errorMessage] as? String ?? "error \(code)")
        }
        guard let result else { return [] }
        guard result.descriptorType == DescType(typeAEList) else { return selected(from: result).map { [$0] } ?? [] }
        guard result.numberOfItems > 0 else { return [] }
        return (1...result.numberOfItems).compactMap { result.atIndex($0).flatMap(selected(from:)) }
    }

    /// Reads `media item id "…" (of album id "…")` from the reference itself. Asking Photos to
    /// resolve it (`id of …`) fails while a photo is open, because that album isn't scriptable.
    private static func selected(from reference: NSAppleEventDescriptor) -> Selected? {
        guard let id = reference.forKeyword(AEKeyword(keyAEKeyData))?.stringValue ?? reference.stringValue else { return nil }
        let container = reference.forKeyword(AEKeyword(keyAEContainer))
        return Selected(id: id, albumID: container?.forKeyword(AEKeyword(keyAEKeyData))?.stringValue)
    }

    /// Leaves Photos at `id` (a PhotoKit local identifier), selected in its library grid, so it's at
    /// the photo you last looked at when you go back. Calls `done` once Photos is there (or has given up).
    ///
    /// Scripts can't set Photos' selection. Its `spotlight` command is the only way to point it at
    /// an item, and it opens the photo. Then EdgeToEdge presses Esc in Photos, as you would, which
    /// goes back to the grid with that photo selected. Pressing keys in another app needs
    /// Accessibility access; without it Photos stays on the opened photo.
    @MainActor
    static func reveal(id: String, whenDone done: @escaping @MainActor () -> Void = {}) {
        guard let photos = NSRunningApplication.runningApplications(withBundleIdentifier: photosID).first else { return done() }
        let canPressKeys = CGPreflightPostEventAccess()
        if !canPressKeys { CGRequestPostEventAccess() } // macOS asks once, then it's up to System Settings
        let pid = photos.processIdentifier
        let start = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { DispatchQueue.main.async { done() } }
            do {
                try send(event("IPXS", "spot", mediaItem(id)), waitForReply: canPressKeys)
                guard canPressKeys else { return }
                // Esc only once Photos has the photo open (its selection then names an album):
                // in the grid, Esc would do something else.
                guard try waitForSelection(of: id, open: true) else {
                    logger.error("Photos didn't open \(id, privacy: .public); left it as it is")
                    return
                }
                pressEscape(in: pid)
                guard try waitForSelection(of: id, open: false) else {
                    logger.error("Photos didn't go back to the grid from \(id, privacy: .public)")
                    return
                }
                Thread.sleep(forTimeInterval: 0.3) // Photos' zoom back into the grid
                let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
                logger.debug("returned Photos to the grid at \(id, privacy: .public) after \(ms, format: .fixed(precision: 0)) ms")
            } catch {
                logger.error("couldn't show the photo in Photos: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Polls Photos' selection, every 50 ms for up to 2 s, until it is `id`: opened, or in the grid.
    private static func waitForSelection(of id: String, open: Bool) throws -> Bool {
        for _ in 0..<40 {
            if let first = try currentSelection().first, first.id == id, (first.albumID != nil) == open { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private static let photosID = "com.apple.Photos"

    private static func code(_ s: String) -> OSType { s.utf8.reduce(0) { $0 << 8 | OSType($1) } }

    private static func specifier(class desired: DescType, form: DescType, data: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let spec = NSAppleEventDescriptor.record().coerce(toDescriptorType: DescType(typeObjectSpecifier))!
        spec.setDescriptor(NSAppleEventDescriptor(typeCode: desired), forKeyword: AEKeyword(keyAEDesiredClass))
        spec.setDescriptor(NSAppleEventDescriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        spec.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        spec.setDescriptor(.null(), forKeyword: AEKeyword(keyAEContainer))
        return spec
    }

    /// `media item id "…"`
    private static func mediaItem(_ id: String) -> NSAppleEventDescriptor {
        specifier(class: code("IPmi"), form: DescType(formUniqueID), data: NSAppleEventDescriptor(string: id))
    }

    private static func event(_ eventClass: String, _ eventID: String, _ directObject: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: code(eventClass), eventID: code(eventID),
            targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: photosID),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(directObject, forKeyword: AEKeyword(keyDirectObject))
        return event
    }

    @discardableResult
    private static func send(_ event: NSAppleEventDescriptor, waitForReply: Bool) throws -> NSAppleEventDescriptor {
        try event.sendEvent(options: waitForReply ? [.waitForReply] : [.noReply], timeout: 5)
    }

    /// `get selection`, usable off the main thread (unlike NSAppleScript).
    private static func currentSelection() throws -> [Selected] {
        let property = specifier(class: DescType(typeProperty), form: DescType(formPropertyID),
                                 data: NSAppleEventDescriptor(typeCode: code("selc")))
        let reply = try send(event("core", "getd", property), waitForReply: true)
        guard let result = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return [] }
        guard result.descriptorType == DescType(typeAEList) else { return selected(from: result).map { [$0] } ?? [] }
        guard result.numberOfItems > 0 else { return [] }
        return (1...result.numberOfItems).compactMap { result.atIndex($0).flatMap(selected(from:)) }
    }

    private static func pressEscape(in pid: pid_t) {
        for down in [true, false] {
            guard let key = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: down) else { return }
            key.flags = [] // not ⌥Esc while you still hold ⌥ from ⌥Space
            key.postToPid(pid)
        }
    }

    /// What to show for the selection in Photos:
    /// - several items selected → just those;
    /// - one item (or a photo open in Photos) → the album it was opened from, or else the whole
    ///   library in Photos' date order, starting there;
    /// - nothing → the whole library, starting at the newest item.
    @MainActor
    static func browseList(selection: [Selected]) async throws -> (list: MediaList, start: Int) {
        let ids = selection.map(\.id)
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else { throw Failure.libraryDenied }

        let selected = assets(for: ids)
        if !ids.isEmpty, selected.isEmpty { throw Failure.notFound }
        if selected.count >= 2 { return (MediaList(selected.map(MediaItem.asset)), 0) }

        let byDate = PHFetchOptions()
        byDate.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        if let asset = selected.first, let albumID = selection.first?.albumID,
           let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject {
            // Your own albums keep their order; smart albums (and the library itself) go by date, as in Photos.
            let assets = PHAsset.fetchAssets(in: album, options: album.assetCollectionType == .album ? nil : byDate)
            let index = assets.index(of: asset)
            logger.debug("opened from album “\(album.localizedTitle ?? "?", privacy: .public)” (type \(album.assetCollectionType.rawValue), subtype \(album.assetCollectionSubtype.rawValue)), \(assets.count) items, at \(index)")
            if index != NSNotFound { return (MediaList(assets), index) }
        } else if let albumID = selection.first?.albumID {
            logger.debug("opened from \(albumID, privacy: .public), not a PhotoKit album: using the library")
        }

        let library = PHAsset.fetchAssets(with: byDate) // lazy; hidden items excluded, as in Photos
        guard library.count > 0 else { throw Failure.emptyLibrary }
        guard let asset = selected.first else {
            logger.debug("no selection: library of \(library.count) items from the newest")
            return (MediaList(library), library.count - 1)
        }
        let index = library.index(of: asset)
        guard index != NSNotFound else { return (MediaList([.asset(asset)]), 0) } // e.g. a hidden photo
        logger.debug("one selected: library of \(library.count) items from \(index)")
        return (MediaList(library), index)
    }

    /// The assets for Photos' AppleScript ids, in the same order.
    private static func assets(for ids: [String]) -> [PHAsset] {
        guard !ids.isEmpty else { return [] }
        // The AppleScript id and PhotoKit's localIdentifier share the asset UUID; match on it so a
        // differing suffix can't break the lookup.
        let uuid = { (id: String) in String(id.prefix { $0 != "/" }) }
        var byUUID: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: ids.map { uuid($0) + "/L0/001" }, options: nil)
            .enumerateObjects { asset, _, _ in byUUID[uuid(asset.localIdentifier)] = asset }
        return ids.compactMap { byUUID[uuid($0)] }
    }
}
