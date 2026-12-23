#if canImport(UIKit)
import AVFoundation
import PhotosUI
import QuickLook
import UIKit
import UniformTypeIdentifiers

/// A message file: the `media.download` response. The link is temporary, so it lives only in memory.
struct MediaInfo: Equatable {
    let id: Int64
    let name: String
    let mime: String
    let size: Int64
    let url: URL

    var isImage: Bool { mime.hasPrefix("image/") }
    var isVideo: Bool { mime.hasPrefix("video/") }
}

/// `NEW_MESSAGE` carries only `mediaId`: the screen asks for name, type and link separately and remembers them
/// until closed.
@MainActor
final class MediaStore {
    /// Held: an answer may arrive when the screen is closed and `configure` has replaced the core.
    private let core: Core
    private var items: [Int64: MediaInfo] = [:]
    private var loading: Set<Int64> = []
    private(set) var unavailable: Set<Int64> = []
    private var files: [Int64: URL] = [:]
    /// Pictures that did not load by a fresh link either: no new link is asked for them on every redraw.
    private var broken: Set<Int64> = []
    var onChange: ((Int64) -> Void)?

    init(core: Core) { self.core = core }

    /// The visitor changed: download links and files of the previous one are not offered to the next.
    func forget() { (items, unavailable, files, broken) = ([:], [], [:], []) }

    /// `nil`: still loading or unavailable; loading starts by itself.
    func info(_ id: Int64) -> MediaInfo? {
        if let item = items[id] { return item }
        load(id)
        return nil
    }

    func load(_ id: Int64, retry: Bool = false) {
        if retry { unavailable.remove(id) }
        guard !loading.contains(id), !unavailable.contains(id) else { return }
        loading.insert(id)
        Task {
            defer { loading.remove(id); onChange?(id) }
            let epoch = core.visitorEpoch
            let item = await request(id)
            // The visitor changed while the link was on its way: it leads to the previous person's file.
            guard epoch == core.visitorEpoch else { return }
            // A dropped connection does not make a file unavailable forever: the next row display asks again.
            if let item { items[id] = item } else if core.status == .open { unavailable.insert(id) } else {
                // `onChange` redraws the row, and the row asks again at once: a pause between attempts without a
                // connection.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func request(_ id: Int64) async -> MediaInfo? {
        guard let reply = try? await core.call("media.download", ["mediaId": id]), let url = reply.string("downloadUrl").flatMap(URL.web) else { return nil }
        return MediaInfo(
            id: id, name: reply.string("fileName") ?? "file", mime: reply.string("mimeType") ?? "application/octet-stream",
            size: reply.int("fileSize") ?? 0, url: url)
    }

    /// A link lives for an hour: one that gave nothing is replaced with a fresh one. `nil`: there is none, or the
    /// visitor changed and the file is the previous person's.
    private func renew(_ old: MediaInfo) async -> MediaInfo? {
        guard let known = items[old.id] else { return nil }
        // Already replaced while this one was being tried.
        if known.url != old.url { return known }
        let epoch = core.visitorEpoch
        guard let fresh = await request(old.id), epoch == core.visitorEpoch else { return nil }
        items[old.id] = fresh
        return fresh
    }

    /// The body of a refusal (an expired link, a deleted file) is not the file.
    private static func download(_ url: URL) async -> URL? {
        guard let (file, response) = try? await Attachments.session.download(from: url) else { return nil }
        if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) { return file }
        try? FileManager.default.removeItem(at: file)
        return nil
    }

    /// A tile's picture. It leaves memory when space is needed and is loaded again, by then its link may be dead.
    func picture(_ info: MediaInfo) async -> UIImage? {
        if let image = await ImageLoader.shared.image(info.url) { return image }
        guard !broken.contains(info.id), let fresh = await renew(info) else { return nil }
        let image = await ImageLoader.shared.image(fresh.url)
        if image == nil { broken.insert(info.id) }
        return image
    }

    /// The file on disk for the system preview. Stays in the temporary folder until the app is closed.
    func localFile(_ id: Int64) async -> URL? {
        if let file = files[id], FileManager.default.fileExists(atPath: file.path) { return file }
        let epoch = core.visitorEpoch
        if items[id] == nil {
            // A photo under "+N" has no tile: nothing has asked for its link yet.
            let item = await request(id)
            guard epoch == core.visitorEpoch else { return nil }
            items[id] = item
        }
        guard var info = items[id] else { return nil }
        var file = await Self.download(info.url)
        if file == nil, let fresh = await renew(info) {
            info = fresh
            file = await Self.download(info.url)
        }
        guard let downloaded = file else { return nil }
        // The visitor changed during the download: the file does not land in the folder that was just emptied.
        // Nor does a file several times larger than anything the server accepts.
        let size = (try? downloaded.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        guard epoch == core.visitorEpoch, Int64(size) <= 4 * UploadRules.maxSize else {
            try? FileManager.default.removeItem(at: downloaded)
            return nil
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trusend-media/\(id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The file name comes from the server: only the last component, so the path cannot leave the folder.
        let target = folder.appendingPathComponent((info.name as NSString).lastPathComponent)
        try? FileManager.default.removeItem(at: target)
        guard (try? FileManager.default.moveItem(at: downloaded, to: target)) != nil else {
            try? FileManager.default.removeItem(at: downloaded)
            return nil
        }
        files[id] = target
        return target
    }
}

/// Message attachments: a single image, an album grid with "+N", or a file card.
final class MediaGridView: UIView {
    private unowned let screen: ChatViewController
    private let ids: [Int64]

    init(_ ids: [Int64], screen: ChatViewController, revision: Int) {
        self.ids = ids
        self.screen = screen
        super.init(frame: .zero)
        let content: UIView
        if ids.count == 1 {
            content = tile(0, size: CGSize(width: 240, height: 180), single: true)
        } else {
            // A 2×2 grid: the fourth tile shows how many more there are.
            let shown = min(ids.count, 4)
            // An odd last tile takes the full width: there is no empty corner in the grid.
            let tiles = (0..<shown).map { index in
                let wide = shown % 2 == 1 && index == shown - 1
                return tile(index, size: CGSize(width: wide ? 243 : 120, height: 120), single: false, more: index == 3 ? ids.count - 4 : 0)
            }
            let rows = stride(from: 0, to: shown, by: 2).map { UI.stack(.horizontal, spacing: 3, Array(tiles[$0..<min($0 + 2, shown)])) }
            content = UI.stack(.vertical, spacing: 3, alignment: .leading, rows)
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func tile(_ index: Int, size: CGSize, single: Bool, more: Int = 0) -> UIView {
        let id = ids[index]
        let strings = screen.strings
        let button = UIControl()
        button.backgroundColor = DS.muted
        button.clipsToBounds = true
        button.isAccessibilityElement = true
        button.accessibilityTraits = .button
        var inner: UIView
        if let info = screen.media.info(id) {
            if info.isImage {
                let picture = RemoteImageView(nil)
                picture.image = ImageLoader.shared.cached(info.url)
                if picture.image == nil { Task { [weak picture, media = screen.media] in await picture?.fadeIn(media.picture(info)) } }
                inner = picture
                button.accessibilityLabel = ids.count > 1 ? strings("album.tile.open", "\(index + 1)", "\(ids.count)") : strings("media.open")
                button.accessibilityTraits.insert(.image)
            } else if single, !info.isVideo {
                // File: name, size, tap opens the system preview with "Share".
                let icon = UIImageView(image: UIImage(systemName: "doc.fill", withConfiguration: UIImage.SymbolConfiguration(textStyle: .title2)))
                icon.tintColor = DS.mutedInk
                icon.setContentHuggingPriority(.required, for: .horizontal)
                icon.setContentCompressionResistancePriority(.required, for: .horizontal)
                let size = ByteCountFormatter.string(fromByteCount: info.size, countStyle: .file)
                let labels = UI.stack(.vertical, spacing: 2, [UI.label(info.name, .subheadline, lines: 2, weight: .medium), UI.label(size, .caption1, color: DS.mutedInk)])
                (labels.arrangedSubviews[0] as? UILabel)?.lineBreakMode = .byTruncatingMiddle
                let row = UI.stack(.horizontal, spacing: 10, alignment: .center, [icon, labels])
                row.isLayoutMarginsRelativeArrangement = true
                row.layoutMargins = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
                row.isUserInteractionEnabled = false
                button.accessibilityLabel = "\(info.name), \(size)"
                pin(row, in: button)
                button.widthAnchor.constraint(equalToConstant: 240).isActive = true
                button.addAction(UIAction { [unowned screen, ids] _ in screen.openMedia(ids, at: index) }, for: .touchUpInside)
                return button
            } else {
                let icon = UIImageView(image: UIImage(systemName: info.isVideo ? "play.circle.fill" : "doc.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 36)))
                icon.tintColor = DS.mutedInk
                icon.contentMode = .center
                inner = icon
                button.accessibilityLabel = info.name
            }
        } else if screen.media.unavailable.contains(id) {
            inner = UI.label(strings("media.unavailable"), .caption1, color: DS.mutedInk, alignment: .center)
            button.accessibilityLabel = "\(strings("media.unavailable")). \(strings("media.retry"))"
        } else {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            inner = spinner
            button.accessibilityLabel = strings("media.loading")
        }
        inner.isUserInteractionEnabled = false
        pin(inner, in: button)
        if more > 0 {
            let veil = UI.label("+\(more)", .title2, color: .white, weight: .semibold, alignment: .center)
            veil.backgroundColor = UIColor.black.withAlphaComponent(0.5)
            veil.isUserInteractionEnabled = false
            pin(veil, in: button)
            button.accessibilityLabel = strings.count("album.tile.more", more)
        }
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: size.width), button.heightAnchor.constraint(equalToConstant: size.height)])
        button.addAction(UIAction { [unowned screen, ids] _ in
            if screen.media.unavailable.contains(id) { screen.media.load(id, retry: true) } else { screen.openMedia(ids, at: index) }
        }, for: .touchUpInside)
        return button
    }

    private func pin(_ view: UIView, in box: UIView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: box.topAnchor), view.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: box.leadingAnchor), view.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
    }
}

/// System preview: zoom, album paging, "Share".
final class MediaPreview: NSObject, QLPreviewControllerDataSource {
    private let files: [URL]

    init(_ files: [URL]) { self.files = files }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { files.count }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { files[index] as NSURL }
}

// MARK: Picking and validation

enum Attachments {
    /// Transfers to and from the file storage. The addresses come from the server, so nothing of the app goes with
    /// the request: no cookies, no stored credentials, no cache, like the SDK's API session.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        (configuration.httpCookieStorage, configuration.urlCredentialStorage, configuration.urlCache) = (nil, nil, nil)
        return URLSession(configuration: configuration)
    }()

    /// The error string key, or `nil` if the file is fine. The rules themselves are in `UploadRules`.
    static func problem(with file: URL, alreadyChosen: Int) -> String? {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
        return UploadRules.problem(extension: file.pathExtension, size: Int64(size), alreadyChosen: alreadyChosen)
    }

    /// A copy in the SDK temporary folder: the picked source lives only until the callback ends.
    static func stash(_ data: Data, name: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trusend-upload/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        return (try? data.write(to: file)) == nil ? nil : file
    }

    static func stash(copyOf source: URL) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trusend-upload/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(source.lastPathComponent)
        return (try? FileManager.default.copyItem(at: source, to: file)) == nil ? nil : file
    }

    /// A photo from the camera, gallery or clipboard is sent as JPEG: the server does not accept HEIC.
    static func stash(_ image: UIImage) -> URL? { stash(image, name: "photo-\(Int(Date().timeIntervalSince1970))") }

    static func stash(_ image: UIImage, name: String) -> URL? {
        image.jpegData(compressionQuality: 0.85).flatMap { stash($0, name: name + ".jpg") }
    }

    /// A video goes out without where it was shot: a camera file carries the location. The system's sharing filter
    /// removes it and keeps the device model and the date; the picture and sound are copied, not re-encoded.
    /// `nil` if the file cannot be cleaned: it is not sent as it is.
    static func stash(videoAt source: URL) async -> URL? {
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough) else { return nil }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trusend-upload/\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(source.lastPathComponent)
        (export.outputURL, export.outputFileType) = (file, source.pathExtension.lowercased() == "mov" ? .mov : .mp4)
        export.metadataItemFilter = .forSharing()
        await export.export()
        // A track the container cannot hold is left out without an error: a video that lost its sound is not sent.
        let tracks = { (url: URL) in (try? await AVURLAsset(url: url).load(.tracks).count) ?? 0 }
        guard export.status == .completed, await tracks(file) == tracks(source) else {
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
        return file
    }

    /// A file from "Files". A camera photo or video is cleaned like one from the gallery; anything else goes as it is.
    static func stash(pickedFile source: URL) async -> URL? {
        switch source.pathExtension.lowercased() {
        case "jpg", "jpeg", "heic", "heif", "tif", "tiff":
            UIImage(contentsOfFile: source.path).flatMap { stash($0, name: source.deletingPathExtension().lastPathComponent) }
        case "mov", "mp4", "m4v": await stash(videoAt: source)
        default: stash(copyOf: source)
        }
    }

    static func pending(_ file: URL) -> PendingAttachment {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
        let mime = UploadRules.type(forExtension: file.pathExtension) ?? "application/octet-stream"
        var item = PendingAttachment(fileURL: file, name: file.lastPathComponent, mime: mime, size: Int64(size))
        if mime.hasPrefix("image/") { item.thumbnail = UIImage(contentsOfFile: file.path)?.preparingThumbnail(of: CGSize(width: 240, height: 240)) }
        return item
    }
}

/// Camera, gallery and files. The result is files in the SDK temporary folder.
@MainActor
final class AttachmentPicker: NSObject, PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIDocumentPickerDelegate {
    /// The files, and whether some of the picked ones could not be read or cleaned and are not among them.
    var onPick: (([URL], Bool) -> Void)?
    /// Grows when the visitor changes: a pick that was still loading for the previous one is dropped.
    var generation = 0

    /// Files of a finished pick go to the screen, unless the visitor changed while they were loading.
    /// The picker lives as long as its screen: without it there is nobody to give them to.
    private static func deliver(_ files: [URL], of picked: Int, pickedAt started: Int, to picker: AttachmentPicker?) {
        guard let picker, started == picker.generation else {
            return files.forEach { try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) }
        }
        picker.onPick?(files, files.count < picked)
    }

    func menu(strings: L10n, from host: ChatViewController, room: Int) -> UIMenu {
        var actions: [UIAction] = []
        // Without the description in Info.plist the system crashes the app on opening the camera: hide the item.
        if UIImagePickerController.isSourceTypeAvailable(.camera), Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil {
            actions.append(UIAction(title: strings("sdk.attach.camera"), image: UIImage(systemName: "camera")) { [unowned self, unowned host] _ in
                let camera = UIImagePickerController()
                camera.sourceType = .camera
                camera.delegate = self
                host.show(camera)
            })
        }
        actions.append(UIAction(title: strings("sdk.attach.photos"), image: UIImage(systemName: "photo.on.rectangle")) { [unowned self, unowned host] _ in
            // The system photo picker runs in a separate process: the app does not ask for access to the whole
            // library.
            var configuration = PHPickerConfiguration()
            configuration.selectionLimit = max(1, room)
            configuration.filter = .any(of: [.images, .videos])
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = self
            host.show(picker)
        })
        actions.append(UIAction(title: strings("sdk.attach.files"), image: UIImage(systemName: "folder")) { [unowned self, unowned host] _ in
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.allowsMultipleSelection = true
            picker.delegate = self
            host.show(picker)
        })
        return UIMenu(children: actions)
    }

    /// Images from the system "Paste" menu.
    func take(_ providers: [NSItemProvider]) {
        Task { [weak self, started = generation] in
            var files: [URL] = []
            for provider in providers { if let file = await Self.image(from: provider) { files.append(file) } }
            Self.deliver(files, of: providers.count, pickedAt: started, to: self)
        }
    }

    private static func image(from provider: NSItemProvider) async -> URL? {
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in continuation.resume(returning: data) }
        }
        return data.flatMap(UIImage.init).flatMap(Attachments.stash)
    }

    private static func video(from provider: NSItemProvider) async -> URL? {
        let copy: URL? = await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                // A gallery file lives only within this call.
                continuation.resume(returning: url.flatMap(Attachments.stash(copyOf:)))
            }
        }
        guard let copy else { return nil }
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        return await Attachments.stash(videoAt: copy)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let providers = results.map(\.itemProvider)
        Task { [weak self, started = generation] in
            var files: [URL] = []
            for provider in providers {
                let file = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                    ? await Self.video(from: provider) : await Self.image(from: provider)
                if let file { files.append(file) }
            }
            Self.deliver(files, of: providers.count, pickedAt: started, to: self)
        }
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        if let file = (info[.originalImage] as? UIImage).flatMap(Attachments.stash) { onPick?([file], false) }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { picker.dismiss(animated: true) }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task { [weak self, started = generation] in
            var files: [URL] = []
            for url in urls {
                if let file = await Attachments.stash(pickedFile: url) { files.append(file) }
                // `asCopy` left the picked file in the app's Inbox folder: it is not kept there.
                try? FileManager.default.removeItem(at: url)
            }
            Self.deliver(files, of: urls.count, pickedAt: started, to: self)
        }
    }
}

// MARK: Upload

/// Attachments of one send: files are uploaded, then go out as one message or album.
struct UploadBatch: Equatable {
    struct Item: Equatable {
        let attachment: PendingAttachment
        var progress = 0.0
        var mediaID: Int64?
        var failed = false
    }

    let id = UUID()
    var items: [Item]
    let caption: String
    let replyTo: Int64?
    /// An album is the first reply to a trigger's message: the snapshot goes with it and is the same on retry.
    var proactive: ProactiveSend?
    let queuedAt = Date()
    /// All files are uploaded, but the message was not sent.
    var sendFailed = false

    var hasFailure: Bool { sendFailed || items.contains { $0.failed } }
    var uploaded: Int { items.filter { $0.mediaID != nil }.count }
}

/// `PUT` of a file to a temporary link with progress reporting.
final class UploadProgress: NSObject, URLSessionTaskDelegate, Sendable {
    private let report: @Sendable (Double) -> Void

    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData sent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        report(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}

/// The visitor's own message with attachments while files upload: tiles with progress and a caption.
final class UploadView: UIView {
    init(_ batch: UploadBatch, screen: ChatViewController) {
        super.init(frame: .zero)
        let strings = screen.strings
        let tiles = batch.items.prefix(4).map { item -> UIView in
            let tile = UIView()
            tile.backgroundColor = DS.muted
            tile.clipsToBounds = true
            tile.layer.cornerRadius = 10
            NSLayoutConstraint.activate([tile.widthAnchor.constraint(equalToConstant: 72), tile.heightAnchor.constraint(equalToConstant: 72)])
            let picture = UIImageView(image: item.attachment.thumbnail ?? UIImage(systemName: "doc.fill"))
            picture.contentMode = item.attachment.thumbnail == nil ? .center : .scaleAspectFill
            picture.tintColor = DS.mutedInk
            picture.frame = CGRect(x: 0, y: 0, width: 72, height: 72)
            picture.alpha = item.mediaID == nil ? 0.5 : 1
            tile.addSubview(picture)
            if item.failed {
                let mark = UIImageView(image: UIImage(systemName: "exclamationmark.circle.fill"))
                mark.tintColor = DS.destructive
                mark.frame = CGRect(x: 26, y: 26, width: 20, height: 20)
                tile.addSubview(mark)
            } else if item.mediaID == nil {
                let bar = UIProgressView(progressViewStyle: .bar)
                bar.progress = Float(item.progress)
                bar.progressTintColor = screen.theme.accent
                bar.frame = CGRect(x: 8, y: 60, width: 56, height: 4)
                tile.addSubview(bar)
            }
            return tile
        }
        var parts: [UIView] = [UI.stack(.horizontal, spacing: 4, Array(tiles))]
        if !batch.caption.isEmpty { parts.append(UI.label(batch.caption, .body)) }
        let status = UI.label(strings("album.uploadedOf", "\(batch.uploaded)", "\(batch.items.count)"), .caption1, color: DS.mutedInk)
        var meta: [UIView] = [status]
        if batch.hasFailure {
            let mark = UIButton(type: .system)
            mark.setImage(UIImage(systemName: "exclamationmark.circle.fill"), for: .normal)
            mark.tintColor = DS.destructive
            mark.accessibilityLabel = "\(strings("message.notSent")). \(strings("message.tapToRetry"))"
            mark.showsMenuAsPrimaryAction = true
            let id = batch.id
            mark.menu = UIMenu(title: strings("message.failed.retryHint"), children: [
                UIAction(title: strings("message.retrySending"), image: UIImage(systemName: "arrow.clockwise")) { [unowned screen] _ in screen.retryUpload(id) },
                UIAction(title: strings("message.deleteMessage"), image: UIImage(systemName: "trash"), attributes: .destructive) { [unowned screen] _ in screen.discardUpload(id) },
            ])
            NSLayoutConstraint.activate([mark.widthAnchor.constraint(greaterThanOrEqualToConstant: 44), mark.heightAnchor.constraint(greaterThanOrEqualToConstant: 36)])
            meta.append(mark)
        }
        parts.append(UI.stack(.horizontal, spacing: 6, alignment: .center, meta))
        let column = UI.stack(.vertical, spacing: 6, alignment: .trailing, parts)
        let aligned = UI.aligned(column, trailing: true, maxWidth: 0.8)
        aligned.translatesAutoresizingMaskIntoConstraints = false
        addSubview(aligned)
        NSLayoutConstraint.activate([
            aligned.topAnchor.constraint(equalTo: topAnchor), aligned.bottomAnchor.constraint(equalTo: bottomAnchor),
            aligned.leadingAnchor.constraint(equalTo: leadingAnchor), aligned.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        isAccessibilityElement = true
        accessibilityLabel = [strings("aria.your_message"), strings.count("album.images", batch.items.count), status.text].compactMap { $0 }.joined(separator: ", ")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#endif
