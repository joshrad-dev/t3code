import ImageIO
import Photos
import SwiftUI
import UIKit

/// One image entry shown by `T3NativeImageViewer`.
struct T3NativeImageViewerItem {
    let title: String
    let image: UIImage?
    let fileURL: URL?
    let remoteURL: URL?
    let resolveURL: (@MainActor () async throws -> URL)?

    init(
        title: String,
        image: UIImage? = nil,
        fileURL: URL? = nil,
        remoteURL: URL? = nil,
        resolveURL: (@MainActor () async throws -> URL)? = nil
    ) {
        self.title = title
        self.image = image
        self.fileURL = fileURL
        self.remoteURL = remoteURL
        self.resolveURL = resolveURL
    }
}

enum T3NativeImageSaveError: LocalizedError, Equatable {
    case unavailable
    case permissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "This image is not ready to save yet."
        case .permissionDenied:
            "Allow T3 Code to add photos in Settings."
        case let .saveFailed(message):
            message
        }
    }
}

/// Full-screen image gallery adapted from `apps/mobile/modules/t3-native-controls/ios/T3NativeImageViewer.swift`.
/// Supports source-frame spring transitions, pinch/double-tap zoom, swipe-to-dismiss,
/// multi-image paging, animated GIF playback, Save to Photos, Share, and hardware keyboard controls.
@MainActor
final class T3NativeImageViewer: NSObject {
    private static var activeViewer: T3NativeImageViewer?

    private let onDismiss: (() -> Void)?
    private let sourceViewProvider: ((Int) -> UIView?)?
    private var items: [T3NativeImageViewerItem] = []
    /// Downloaded or copied local files owned by this viewer (cleaned up on close).
    private var ownedFiles: [Int: URL] = [:]
    /// Resolved local files per page (either caller-supplied or downloaded).
    private var files: [URL?] = []
    private var placeholders: [UIImage?] = []
    private var loads: [Int: Task<Void, Never>] = [:]
    private var decodes: [Int: Task<Void, Never>] = [:]
    private var decodeQueue: Task<Void, Never>?
    private var decoded: Set<Int> = []
    private var currentIndex = 0
    private var controller: T3ImageViewerController?
    private var finished = false

    init(
        sourceViewProvider: ((Int) -> UIView?)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.sourceViewProvider = sourceViewProvider
        self.onDismiss = onDismiss
        super.init()
    }

    @discardableResult
    static func present(
        items: [T3NativeImageViewerItem],
        selectedIndex: Int = 0,
        sourceViewProvider: ((Int) -> UIView?)? = nil,
        from presenter: UIViewController? = nil,
        onDismiss: (() -> Void)? = nil
    ) -> T3NativeImageViewer? {
        guard !items.isEmpty else { return nil }
        guard let host = presenter ?? topMostViewController() else { return nil }
        activeViewer?.finishImmediately()
        let clampedIndex = min(max(0, selectedIndex), items.count - 1)
        let viewer = T3NativeImageViewer(sourceViewProvider: sourceViewProvider, onDismiss: onDismiss)
        activeViewer = viewer
        viewer.present(items: items, selectedIndex: clampedIndex, from: host)
        return viewer
    }

    func present(items: [T3NativeImageViewerItem], selectedIndex: Int, from presenter: UIViewController) {
        self.items = items
        files = items.map(\.fileURL)
        currentIndex = selectedIndex
        let titles = items.map(\.title)
        let viewer = T3ImageViewerController(titles: titles, selectedIndex: selectedIndex)
        viewer.sourceView = { [weak self] index in self?.sourceView(index) }
        viewer.fileForPage = { [weak self] index in self?.file(at: index) }
        viewer.onRetry = { [weak self] index in self?.load(index, retry: true) }
        viewer.onDismissed = { [weak self] in self?.finish() }
        viewer.onPageChange = { [weak self] index in self?.show(page: index) }
        controller = viewer
        viewer.loadViewIfNeeded()

        placeholders = items.indices.map { index in
            items[index].image ?? sourceView(index).flatMap(Self.thumbnail(of:))
        }
        for (index, item) in items.enumerated() {
            if let image = item.image {
                let isFinal = item.fileURL == nil && item.remoteURL == nil
                viewer.setImage(image, at: index, full: isFinal)
                if isFinal { decoded.insert(index) }
            } else if let placeholder = placeholders[index] {
                viewer.setImage(placeholder, at: index, full: false)
            }
        }

        presenter.present(T3ImageViewerNavigation(viewer: viewer), animated: false) {
            viewer.animateIn()
        }
        for index in items.indices {
            load(index, retry: false)
        }
    }

    func dismiss() {
        guard !finished else { return }
        guard let controller else {
            finish()
            return
        }
        controller.close()
    }

    func finishImmediately() {
        guard !finished else { return }
        controller?.presentingViewController?.dismiss(animated: false)
        finish()
    }

    private func file(at index: Int) -> URL? {
        files.indices.contains(index) ? files[index] : nil
    }

    private func sourceView(_ index: Int) -> UIView? {
        sourceViewProvider?(index)
    }

    private func load(_ index: Int, retry: Bool) {
        guard !finished, items.indices.contains(index), loads[index] == nil else { return }
        let item = items[index]
        if let localFile = files[index] {
            if isNearCurrent(index), !decoded.contains(index) {
                if retry { controller?.setLoading(at: index) }
                decode(index, file: localFile)
            }
            return
        }
        guard item.remoteURL != nil || item.resolveURL != nil else {
            if item.image == nil {
                controller?.setFailed(at: index, retryable: false)
            }
            return
        }
        if retry { controller?.setLoading(at: index) }
        let title = item.title
        loads[index] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.loads[index] = nil }
            do {
                guard let resolvedURL = try await item.resolveURL?() ?? item.remoteURL else {
                    throw FeatureMediaPreviewError.invalidResponse
                }
                let file = try await Self.prepareFile(url: resolvedURL, title: title)
                guard !self.finished, !Task.isCancelled else {
                    Self.removeOwnedDirectory(for: file)
                    return
                }
                if let previousOwned = self.ownedFiles.removeValue(forKey: index) {
                    Self.removeOwnedDirectory(for: previousOwned)
                }
                self.ownedFiles[index] = file
                self.files[index] = file
                self.decoded.remove(index)
                if self.isNearCurrent(index) {
                    self.decode(index, file: file)
                }
            } catch {
                guard !self.finished, !Task.isCancelled else { return }
                self.controller?.setFailed(at: index, retryable: true)
            }
        }
    }

    /// Only pages adjacent to the current page keep decoded bitmaps in memory.
    private func show(page index: Int) {
        currentIndex = index
        for other in decoded where !isNearCurrent(other) {
            // Keep pure in-memory UIImage items that have no backing file to re-decode.
            guard files[safe: other] ?? nil != nil else { continue }
            decoded.remove(other)
            controller?.release(at: other, placeholder: placeholders[safe: other] ?? nil)
        }
        for (other, task) in decodes where !isNearCurrent(other) {
            task.cancel()
        }
        for near in files.indices where isNearCurrent(near) {
            if let file = files[near] {
                decode(near, file: file)
            }
        }
    }

    private func isNearCurrent(_ index: Int) -> Bool {
        abs(index - currentIndex) <= 1
    }

    private func decode(_ index: Int, file: URL) {
        guard !finished, !decoded.contains(index), decodes[index] == nil else { return }
        let source = sourceView(index)
        let previous = decodeQueue
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            var settled = false
            defer {
                self.decodes[index] = nil
                if !settled, !self.finished, self.isNearCurrent(index),
                   !self.decoded.contains(index), let currentFile = self.file(at: index) {
                    self.decode(index, file: currentFile)
                }
            }
            guard !self.finished, !Task.isCancelled, self.isNearCurrent(index),
                  self.files[safe: index] == file else { return }
            let isSVG = file.pathExtension.lowercased() == "svg"
            let image = isSVG ? nil : await Task.detached(priority: .userInitiated) {
                Self.decodeImage(from: file)
            }.value
            guard !self.finished, !Task.isCancelled, self.isNearCurrent(index),
                  self.files[safe: index] == file else { return }
            if isSVG {
                await self.controller?.untilRevealed()
                guard !self.finished, !Task.isCancelled, self.isNearCurrent(index),
                      self.files[safe: index] == file else { return }
            }
            settled = true
            let resolved = image ?? (isSVG ? source.flatMap(Self.render(_:)) : nil) ?? self.items[safe: index]?.image
            if let resolved {
                self.decoded.insert(index)
                self.controller?.setImage(resolved, at: index, full: true)
            } else {
                if !isSVG, let owned = self.ownedFiles.removeValue(forKey: index) {
                    Self.removeOwnedDirectory(for: owned)
                    self.files[index] = nil
                }
                self.controller?.setFailed(at: index, retryable: true)
            }
        }
        decodes[index] = task
        decodeQueue = task
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        for task in loads.values { task.cancel() }
        loads.removeAll()
        for task in decodes.values { task.cancel() }
        decodes.removeAll()
        decodeQueue = nil
        for file in ownedFiles.values {
            Self.removeOwnedDirectory(for: file)
        }
        ownedFiles.removeAll()
        files.removeAll()
        controller = nil
        if Self.activeViewer === self {
            Self.activeViewer = nil
        }
        onDismiss?()
    }

    private static func prepareFile(url: URL, title: String) async throws -> URL {
        let directory = try FeatureMediaPreviewFiles.ownedDirectory()
        let fallbackName = url.lastPathComponent.isEmpty ? "image" : url.lastPathComponent
        let fileName = (try? FeatureMediaPreviewFiles.safeFileName(title))
            ?? (try? FeatureMediaPreviewFiles.safeFileName(fallbackName))
            ?? "image"
        let destination = directory.appendingPathComponent(fileName)
        if url.isFileURL {
            do {
                try FileManager.default.copyItem(at: url, to: destination)
                return destination
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
        let request = URLRequest(url: url, timeoutInterval: 30)
        do {
            let (temporaryURL, response) = try await URLSession.shared.download(for: request)
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            guard let http = response as? HTTPURLResponse else {
                throw FeatureMediaPreviewError.invalidResponse
            }
            guard (200 ... 299).contains(http.statusCode) else {
                throw FeatureMediaPreviewError.httpStatus(http.statusCode)
            }
            if http.expectedContentLength > FeatureMediaPreviewFiles.maximumBytes {
                throw FeatureMediaPreviewError.tooLarge
            }
            let byteCount = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard Int64(byteCount) <= FeatureMediaPreviewFiles.maximumBytes else {
                throw FeatureMediaPreviewError.tooLarge
            }
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func removeOwnedDirectory(for file: URL) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    // MARK: - Photos Save & ImageIO Decoding

    /// Saves original image bytes when available (preserving format and metadata), falling back to `UIImage`.
    static func saveToPhotos(fileURL: URL?, image: UIImage?) async throws {
        let copiedOriginal: URL? = fileURL.flatMap { file in
            guard file.pathExtension.lowercased() != "svg",
                  let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  CGImageSourceGetCount(source) > 0 else { return nil }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("t3-save-\(UUID().uuidString)", isDirectory: true)
            let copy = directory.appendingPathComponent(file.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: file, to: copy)
                return copy
            } catch {
                try? FileManager.default.removeItem(at: directory)
                return nil
            }
        }
        defer {
            if let copiedOriginal {
                try? FileManager.default.removeItem(at: copiedOriginal.deletingLastPathComponent())
            }
        }
        guard copiedOriginal != nil || image != nil else {
            throw T3NativeImageSaveError.unavailable
        }

        let status = await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
        guard status == .authorized || status == .limited else {
            throw T3NativeImageSaveError.permissionDenied
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                if let copiedOriginal {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: copiedOriginal, options: nil)
                } else if let image {
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }
            }, completionHandler: { saved, error in
                if saved {
                    continuation.resume()
                } else {
                    let message = error?.localizedDescription ?? "Photos could not save this image."
                    continuation.resume(throwing: T3NativeImageSaveError.saveFailed(message))
                }
            })
        }
    }

    /// Decodes off the main thread capped to 4096px for still images and keeps GIF/APNG animated.
    nonisolated static func decodeImage(from file: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        var animationOptions = options
        animationOptions[kCGImageSourceThumbnailMaxPixelSize] = 1024
        animationOptions[kCGImageSourceShouldCacheImmediately] = nil
        if count > 1,
           let first = CGImageSourceCreateThumbnailAtIndex(source, 0, animationOptions as CFDictionary),
           first.bytesPerRow * first.height * count <= animationByteBudget {
            var frames: [(image: UIImage, delay: Double)] = [(UIImage(cgImage: first), frameDuration(source, 0))]
            for index in 1 ..< count {
                guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, animationOptions as CFDictionary) else { continue }
                frames.append((UIImage(cgImage: frame), frameDuration(source, index)))
            }
            let total = frames.reduce(0) { $0 + $1.delay }
            let tick = max(0.02, total / 1_000)
            let timeline = frames.flatMap { frame in
                Array(repeating: frame.image, count: max(1, Int((frame.delay / tick).rounded())))
            }
            if frames.count > 1 {
                return UIImage.animatedImage(with: timeline, duration: Double(timeline.count) * tick)
            }
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    nonisolated private static func frameDuration(_ source: CGImageSource, _ index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let png = properties?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
            ?? gif?[kCGImagePropertyGIFDelayTime] as? Double
            ?? png?[kCGImagePropertyAPNGUnclampedDelayTime] as? Double
            ?? png?[kCGImagePropertyAPNGDelayTime] as? Double
            ?? 0.1
        return delay < 0.011 ? 0.1 : delay
    }

    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let preferredScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        let keyWindow = preferredScene?.windows.first(where: \.isKeyWindow)
            ?? preferredScene?.windows.first
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }

    private static func thumbnail(of view: UIView) -> UIImage? {
        var queue = [view]
        var best: (image: UIImage, area: CGFloat)?
        while let candidate = queue.popLast() {
            queue.append(contentsOf: candidate.subviews)
            guard let image = (candidate as? UIImageView)?.image,
                  image.size.width > 0, image.size.height > 0 else { continue }
            let area = candidate.bounds.width * candidate.bounds.height
            if area > best?.area ?? 0 { best = (image, area) }
        }
        if let best, best.area >= view.bounds.width * view.bounds.height / 2 { return best.image }
        return snapshot(view, scale: view.window?.screen.scale ?? 2)
    }

    private static func render(_ view: UIView) -> UIImage? {
        let screen = view.window?.screen.bounds.size ?? CGSize(width: 1024, height: 1024)
        let fit = min(screen.width / max(view.bounds.width, 1), screen.height / max(view.bounds.height, 1))
        return snapshot(view, scale: max(1, fit) * (view.window?.screen.scale ?? 2), afterScreenUpdates: true)
    }

    private static func snapshot(_ view: UIView, scale: CGFloat, afterScreenUpdates: Bool = false) -> UIImage? {
        guard view.bounds.width > 1, view.bounds.height > 1, view.window != nil else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: afterScreenUpdates)
        }
    }
}

private let animationByteBudget = 64 * 1024 * 1024

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// SwiftUI wrapper around `T3ImageViewerPage` for inline media preview surfaces
/// with pinch-to-zoom, double-tap zoom centered at tap location, and animated GIF support.
struct T3NativeZoomableImageView: UIViewRepresentable {
    let image: UIImage
    var accessibilityLabel: String = "Image preview"

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> T3ImageViewerPage {
        let page = T3ImageViewerPage()
        page.backgroundColor = .black
        page.imageView.accessibilityLabel = accessibilityLabel
        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        page.addGestureRecognizer(doubleTap)
        context.coordinator.page = page
        page.setImage(image, full: true)
        return page
    }

    func updateUIView(_ page: T3ImageViewerPage, context: Context) {
        page.imageView.accessibilityLabel = accessibilityLabel
        if page.image !== image {
            page.setImage(image, full: true)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        weak var page: T3ImageViewerPage?

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let page else { return }
            page.toggleZoom(at: gesture.location(in: page))
        }
    }
}

/// One zoomable page. Its content never exceeds its bounds at the fitted zoom, so a vertical
/// drag has nothing to scroll and always reaches the dismiss gesture.
final class T3ImageViewerPage: UIView, UIScrollViewDelegate {
    let scroll = UIScrollView()
    let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let failure = UIStackView()
    private var spinnerDelay: DispatchWorkItem?
    private var laidOutSize = CGSize.zero
    private(set) var isFull = false
    var onRetry: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.delegate = self
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.decelerationRate = .fast
        scroll.alwaysBounceVertical = false
        scroll.alwaysBounceHorizontal = false
        scroll.bouncesZoom = true
        addSubview(scroll)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        scroll.addSubview(imageView)
        spinner.color = .white
        spinner.hidesWhenStopped = true
        addSubview(spinner)
        configureFailure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureFailure() {
        let icon = UIImageView(image: UIImage(systemName: "exclamationmark.triangle"))
        icon.tintColor = UIColor(white: 1, alpha: 0.8)
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28, weight: .regular)
        let label = UILabel()
        label.text = "This image could not be loaded."
        label.textColor = UIColor(white: 1, alpha: 0.8)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.numberOfLines = 0
        var configuration = UIButton.Configuration.gray()
        configuration.title = "Try Again"
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .white
        configuration.baseBackgroundColor = UIColor(white: 1, alpha: 0.18)
        let retry = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.onRetry?()
        })
        failure.axis = .vertical
        failure.alignment = .center
        failure.spacing = 12
        failure.isHidden = true
        for view in [icon, label, retry] { failure.addArrangedSubview(view) }
        addSubview(failure)
    }

    var image: UIImage? { imageView.image }

    func setImage(_ image: UIImage, full: Bool) {
        guard full || !isFull else { return }
        let previous = imageView.image?.size
        imageView.image = image
        isFull = full
        stopLoading()
        failure.isHidden = true
        let ratio = { (size: CGSize) in size.width / max(size.height, 1) }
        if previous == nil || abs(ratio(previous ?? .zero) - ratio(image.size)) > 0.01 {
            laidOutSize = .zero
        }
        setNeedsLayout()
    }

    func release(to placeholder: UIImage?) {
        guard isFull else { return }
        isFull = false
        imageView.image = placeholder
        laidOutSize = .zero
        setNeedsLayout()
        setLoading()
    }

    func setLoading() {
        failure.isHidden = true
        imageView.alpha = 1
        guard imageView.image == nil, spinnerDelay == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.spinner.startAnimating() }
        spinnerDelay = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func setFailed(retryable: Bool) {
        stopLoading()
        guard !isFull else { return }
        failure.arrangedSubviews.last?.isHidden = !retryable
        failure.isHidden = false
        imageView.alpha = imageView.image == nil ? 1 : 0.35
    }

    private func stopLoading() {
        spinnerDelay?.cancel()
        spinnerDelay = nil
        spinner.stopAnimating()
        imageView.alpha = 1
    }

    var isZoomed: Bool { scroll.zoomScale > scroll.minimumZoomScale + 0.01 }

    func resetZoom(animated: Bool) {
        scroll.setZoomScale(scroll.minimumZoomScale, animated: animated)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        let width = min(bounds.width - 48, 320)
        let height = failure.systemLayoutSizeFitting(
            CGSize(width: width, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        failure.frame = CGRect(
            x: (bounds.width - width) / 2,
            y: (bounds.height - height) / 2,
            width: width,
            height: height
        )
        guard bounds.size != laidOutSize,
              bounds.width > 0, bounds.height > 0,
              let size = imageView.image?.size,
              size.width > 0, size.height > 0 else { return }
        laidOutSize = bounds.size
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        scroll.minimumZoomScale = 1
        scroll.zoomScale = 1
        imageView.transform = .identity
        imageView.frame = CGRect(x: 0, y: 0, width: size.width * fit, height: size.height * fit)
        scroll.contentSize = imageView.frame.size
        let fill = max(bounds.width / imageView.frame.width, bounds.height / imageView.frame.height)
        let pixels = 1 / fit / (window?.screen.scale ?? 2)
        scroll.maximumZoomScale = max(3, fill * 1.5, pixels)
        centerImage()
    }

    func fittedFrame(in view: UIView) -> CGRect {
        layoutIfNeeded()
        return imageView.convert(imageView.bounds, to: view)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    private func centerImage() {
        let content = scroll.contentSize
        imageView.center = CGPoint(
            x: max(content.width, scroll.bounds.width) / 2,
            y: max(content.height, scroll.bounds.height) / 2
        )
    }

    func toggleZoom(at point: CGPoint) {
        if isZoomed {
            resetZoom(animated: true)
            return
        }
        guard imageView.image != nil, imageView.bounds.width > 0, imageView.bounds.height > 0 else { return }
        let location = convert(point, to: imageView)
        let fill = max(scroll.bounds.width / imageView.bounds.width, scroll.bounds.height / imageView.bounds.height)
        let scale = min(scroll.maximumZoomScale, fill > 1.2 ? fill : 2.5)
        let width = scroll.bounds.width / scale
        let height = scroll.bounds.height / scale
        scroll.zoom(
            to: CGRect(x: location.x - width / 2, y: location.y - height / 2, width: width, height: height),
            animated: true
        )
    }
}

private final class T3ImageViewerNavigation: UINavigationController {
    init(viewer: T3ImageViewerController) {
        super.init(rootViewController: viewer)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .clear
        if #unavailable(iOS 26.0) {
            let bar = UINavigationBarAppearance()
            bar.configureWithDefaultBackground()
            navigationBar.scrollEdgeAppearance = bar
            navigationBar.compactScrollEdgeAppearance = bar
            let tools = UIToolbarAppearance()
            tools.configureWithDefaultBackground()
            toolbar.scrollEdgeAppearance = tools
            toolbar.compactScrollEdgeAppearance = tools
        }
        setNavigationBarHidden(true, animated: false)
        setToolbarHidden(true, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var childForStatusBarHidden: UIViewController? { topViewController }
    override var childForStatusBarStyle: UIViewController? { topViewController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { topViewController }
}

final class T3ImageViewerController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    var sourceView: (Int) -> UIView? = { _ in nil }
    var fileForPage: (Int) -> URL? = { _ in nil }
    var onRetry: (Int) -> Void = { _ in }
    var onPageChange: (Int) -> Void = { _ in }
    var onDismissed: () -> Void = {}

    private let titles: [String]
    private var currentIndex: Int
    private let backdrop = UIView()
    private let pager = UIScrollView()
    private var pages: [T3ImageViewerPage] = []
    private let titleLabel = UILabel()
    private let counterLabel = UILabel()
    private lazy var dismissPan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
    private var chromeHidden = false
    private var chromeHiddenBeforeDrag = false
    private var dragAnchor = CGPoint.zero
    private var transitioning = true
    private var closeRequested = false
    private var closing = false
    private var revealed = false
    private var revealWaiters: [CheckedContinuation<Void, Never>] = []
    private var laidOutSize = CGSize.zero
    private var isLayingOut = false
    private lazy var saveItem = UIBarButtonItem(
        title: "Save to Photos",
        image: UIImage(systemName: "square.and.arrow.down"),
        primaryAction: UIAction { [weak self] _ in self?.save() }
    )
    private lazy var shareItem = UIBarButtonItem(
        systemItem: .action,
        primaryAction: UIAction { [weak self] _ in self?.share() }
    )
    private static let pageGap: CGFloat = 20

    init(titles: [String], selectedIndex: Int) {
        self.titles = titles
        currentIndex = selectedIndex
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var prefersStatusBarHidden: Bool { chromeHidden }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersHomeIndicatorAutoHidden: Bool { chromeHidden }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        backdrop.backgroundColor = .black
        backdrop.alpha = 0
        view.addSubview(backdrop)
        pager.isPagingEnabled = true
        pager.showsHorizontalScrollIndicator = false
        pager.showsVerticalScrollIndicator = false
        pager.contentInsetAdjustmentBehavior = .never
        pager.alwaysBounceVertical = false
        pager.delegate = self
        pager.isHidden = true
        view.addSubview(pager)
        for index in titles.indices {
            let page = T3ImageViewerPage()
            page.imageView.accessibilityLabel = titles[index]
            page.onRetry = { [weak self] in self?.onRetry(index) }
            page.scroll.panGestureRecognizer.require(toFail: dismissPan)
            page.setLoading()
            pages.append(page)
            pager.addSubview(page)
        }
        pager.panGestureRecognizer.require(toFail: dismissPan)
        dismissPan.delegate = self
        dismissPan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(dismissPan)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        pager.addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.require(toFail: doubleTap)
        pager.addGestureRecognizer(singleTap)
        configureChrome()
        updateTitle()
    }

    private func configureChrome() {
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .close,
            primaryAction: UIAction { [weak self] _ in self?.close() }
        )
        if #unavailable(iOS 26.0) {
            titleLabel.font = .preferredFont(forTextStyle: .headline)
            counterLabel.font = .preferredFont(forTextStyle: .caption1)
            counterLabel.textColor = .secondaryLabel
            for label in [titleLabel, counterLabel] {
                label.textAlignment = .center
                label.adjustsFontForContentSizeCategory = true
                label.lineBreakMode = .byTruncatingMiddle
            }
            let stack = UIStackView(arrangedSubviews: [titleLabel, counterLabel])
            stack.axis = .vertical
            stack.alignment = .center
            navigationItem.titleView = stack
        }
        toolbarItems = [.flexibleSpace(), saveItem, shareItem]
        setContentScrollView(pager, for: .top)
        setContentScrollView(pager, for: .bottom)
    }

    private func setBarsVisible(_ visible: Bool) {
        navigationController?.setNavigationBarHidden(!visible, animated: true)
        navigationController?.setToolbarHidden(!visible, animated: true)
    }

    private func updateTitle() {
        updateActions()
        let title = titles[safe: currentIndex]
        let counter = titles.count > 1 ? "\(currentIndex + 1) of \(titles.count)" : nil
        navigationItem.title = title
        if #available(iOS 26.0, *) { navigationItem.subtitle = counter }
        titleLabel.text = title
        counterLabel.text = counter
        counterLabel.isHidden = counter == nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backdrop.frame = view.bounds
        guard view.bounds.size != laidOutSize else { return }
        laidOutSize = view.bounds.size
        isLayingOut = true
        defer { isLayingOut = false }
        let pageWidth = view.bounds.width + Self.pageGap
        pager.frame = CGRect(x: -Self.pageGap / 2, y: 0, width: pageWidth, height: view.bounds.height)
        for (index, page) in pages.enumerated() {
            page.transform = .identity
            page.frame = CGRect(
                x: CGFloat(index) * pageWidth + Self.pageGap / 2,
                y: 0,
                width: view.bounds.width,
                height: view.bounds.height
            )
        }
        pager.contentSize = CGSize(width: pageWidth * CGFloat(pages.count), height: view.bounds.height)
        pager.contentOffset = CGPoint(x: CGFloat(currentIndex) * pageWidth, y: 0)
    }

    func setImage(_ image: UIImage, at index: Int, full: Bool) {
        guard let page = pages[safe: index] else { return }
        page.setImage(image, full: full)
        updateActions()
    }

    func setLoading(at index: Int) { pages[safe: index]?.setLoading() }

    func release(at index: Int, placeholder: UIImage?) {
        pages[safe: index]?.release(to: placeholder)
        updateActions()
    }

    func setFailed(at index: Int, retryable: Bool) {
        pages[safe: index]?.setFailed(retryable: retryable)
        updateActions()
    }

    private func updateActions() {
        let ready = pages[safe: currentIndex]?.isFull == true
        saveItem.isEnabled = ready
        shareItem.isEnabled = ready
    }

    // MARK: - Transitions

    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    private func visibleSource(_ index: Int) -> UIView? {
        guard !reduceMotion, let source = sourceView(index),
              source.window === view.window, !source.isHidden else { return nil }
        let frame = source.convert(source.bounds, to: view)
        guard frame.width > 1, frame.height > 1, view.bounds.intersects(frame) else { return nil }
        return source
    }

    private static func cornerRadius(of view: UIView) -> CGFloat {
        var queue = [view]
        var depth = 0
        while !queue.isEmpty, depth < 4 {
            for candidate in queue where candidate.layer.cornerRadius > 0 {
                return candidate.layer.cornerRadius
            }
            queue = queue.flatMap(\.subviews)
            depth += 1
        }
        return 0
    }

    private func makeTransitionView(_ image: UIImage, frame: CGRect) -> UIImageView {
        let transition = UIImageView(image: image)
        transition.contentMode = .scaleAspectFill
        transition.clipsToBounds = true
        transition.frame = frame
        view.addSubview(transition)
        return transition
    }

    func untilRevealed() async {
        guard !revealed else { return }
        await withCheckedContinuation { revealWaiters.append($0) }
    }

    func animateIn() {
        view.layoutIfNeeded()
        guard let page = pages[safe: currentIndex] else { return }
        let reveal = { [weak self] in
            guard let self else { return }
            self.pager.isHidden = false
            self.transitioning = false
            self.revealed = true
            for waiter in self.revealWaiters { waiter.resume() }
            self.revealWaiters.removeAll()
            self.setNeedsStatusBarAppearanceUpdate()
            UIAccessibility.post(notification: .screenChanged, argument: page.imageView)
            if self.closeRequested { self.close() }
        }
        guard let image = page.image, let source = visibleSource(currentIndex) else {
            pager.isHidden = false
            pager.alpha = 0
            setBarsVisible(true)
            UIView.animate(withDuration: reduceMotion ? 0.2 : 0.25, animations: {
                self.backdrop.alpha = 1
                self.pager.alpha = 1
            }, completion: { _ in reveal() })
            return
        }
        let transition = makeTransitionView(image, frame: source.convert(source.bounds, to: view))
        transition.layer.cornerRadius = Self.cornerRadius(of: source)
        let sourceAlpha = source.alpha
        source.alpha = 0
        let target = page.fittedFrame(in: view)
        let animator = UIViewPropertyAnimator(duration: 0.42, dampingRatio: 0.86) {
            transition.frame = target
            transition.layer.cornerRadius = 0
            self.backdrop.alpha = 1
        }
        setBarsVisible(true)
        animator.addCompletion { _ in
            source.alpha = sourceAlpha
            transition.removeFromSuperview()
            reveal()
        }
        animator.startAnimation()
    }

    func close(velocity: CGPoint = .zero) {
        closeRequested = true
        guard !transitioning, !closing else { return }
        closing = true
        transitioning = true
        setNeedsStatusBarAppearanceUpdate()
        setBarsVisible(false)
        guard let page = pages[safe: currentIndex], let image = page.image else {
            UIView.animate(withDuration: 0.2, animations: { self.view.alpha = 0 }, completion: { _ in self.finishClose() })
            return
        }
        let transition = makeTransitionView(image, frame: page.imageView.convert(page.imageView.bounds, to: view))
        pager.isHidden = true
        guard let source = visibleSource(currentIndex) else {
            let direction: CGFloat = velocity.y < 0 ? -1 : 1
            let animator = UIViewPropertyAnimator(duration: 0.3, curve: .easeIn) {
                transition.center.y += direction * self.view.bounds.height
                self.backdrop.alpha = 0
                if self.reduceMotion { transition.alpha = 0 }
            }
            animator.addCompletion { _ in self.finishClose() }
            animator.startAnimation()
            return
        }
        let sourceAlpha = source.alpha
        source.alpha = 0
        let target = source.convert(source.bounds, to: view)
        let radius = Self.cornerRadius(of: source)
        let speed = hypot(velocity.x, velocity.y)
        let distance = hypot(target.midX - transition.center.x, target.midY - transition.center.y)
        let initial = distance > 0 ? CGVector(dx: velocity.x / distance, dy: velocity.y / distance) : .zero
        let timing = UISpringTimingParameters(dampingRatio: 0.88, initialVelocity: speed > 0 ? initial : .zero)
        let animator = UIViewPropertyAnimator(duration: 0.4, timingParameters: timing)
        animator.addAnimations {
            transition.frame = target
            transition.layer.cornerRadius = radius
            self.backdrop.alpha = 0
        }
        animator.addCompletion { _ in
            source.alpha = sourceAlpha
            self.finishClose()
        }
        animator.startAnimation()
    }

    private func finishClose() {
        let onDismissed = self.onDismissed
        presentingViewController?.dismiss(animated: false) {
            onDismissed()
        }
    }

    // MARK: - Gestures

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPan else { return true }
        guard !transitioning, !pager.isDragging, !pager.isDecelerating,
              let page = pages[safe: currentIndex], !page.isZoomed else { return false }
        let velocity = dismissPan.velocity(in: view)
        return abs(velocity.y) > abs(velocity.x)
    }

    @objc private func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
        guard let page = pages[safe: currentIndex] else { return }
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            chromeHiddenBeforeDrag = chromeHidden
            dragAnchor = gesture.location(in: page)
            setChromeHidden(true)
        case .changed:
            let progress = min(1, abs(translation.y) / max(view.bounds.height / 2, 1))
            let scale = 1 - 0.3 * progress
            let offset = CGPoint(x: dragAnchor.x - page.bounds.midX, y: dragAnchor.y - page.bounds.midY)
            page.transform = CGAffineTransform(
                translationX: translation.x + (1 - scale) * offset.x,
                y: translation.y + (1 - scale) * offset.y
            ).scaledBy(x: scale, y: scale)
            backdrop.alpha = 1 - progress
        case .ended, .cancelled, .failed:
            let velocity = gesture.velocity(in: view)
            let flung = abs(velocity.y) > 800 && velocity.y * translation.y > 0
            if gesture.state == .ended, flung || abs(translation.y) > 120 {
                close(velocity: velocity)
            } else {
                UIViewPropertyAnimator(duration: 0.35, dampingRatio: 0.8) {
                    page.transform = .identity
                    self.backdrop.alpha = 1
                }.startAnimation()
                setChromeHidden(chromeHiddenBeforeDrag)
            }
        default:
            break
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard !transitioning, let page = pages[safe: currentIndex] else { return }
        page.toggleZoom(at: gesture.location(in: page))
    }

    @objc private func handleSingleTap() {
        guard !transitioning else { return }
        setChromeHidden(!chromeHidden)
    }

    private func setChromeHidden(_ hidden: Bool) {
        guard chromeHidden != hidden else { return }
        chromeHidden = hidden
        setBarsVisible(!hidden)
        UIView.animate(withDuration: 0.2) { self.setNeedsStatusBarAppearanceUpdate() }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === pager, !transitioning, !isLayingOut, pager.bounds.width > 0 else { return }
        let index = Int((pager.contentOffset.x / pager.bounds.width).rounded())
        guard pages.indices.contains(index), index != currentIndex else { return }
        pages[currentIndex].resetZoom(animated: false)
        currentIndex = index
        updateTitle()
        onPageChange(index)
    }

    private func scroll(to index: Int) {
        guard pages.indices.contains(index), !transitioning else { return }
        pager.setContentOffset(CGPoint(x: CGFloat(index) * pager.bounds.width, y: 0), animated: !reduceMotion)
    }

    // MARK: - Save, Share, Keyboard & Accessibility

    private func save() {
        guard let page = pages[safe: currentIndex] else { return }
        let image = page.isFull ? page.image : nil
        let fileURL = fileForPage(currentIndex)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await T3NativeImageViewer.saveToPhotos(fileURL: fileURL, image: image)
                self.confirmSaved()
            } catch {
                self.showSaveError(error.localizedDescription)
            }
        }
    }

    private func confirmSaved() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        UIAccessibility.post(notification: .announcement, argument: "Saved to Photos")
        saveItem.image = UIImage(systemName: "checkmark")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.saveItem.image = UIImage(systemName: "square.and.arrow.down")
        }
    }

    private func showSaveError(_ message: String) {
        let alert = UIAlertController(title: "Could not save image", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func share() {
        guard let page = pages[safe: currentIndex] else { return }
        let item: Any? = fileForPage(currentIndex) ?? (page.isFull ? page.image : nil)
        guard let item else { return }
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceItem = shareItem
        present(sheet, animated: true)
    }

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleEscape)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handlePrevious)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleNext)),
        ]
    }

    @objc private func handleEscape() { close() }
    @objc private func handlePrevious() { scroll(to: currentIndex - 1) }
    @objc private func handleNext() { scroll(to: currentIndex + 1) }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .left: scroll(to: currentIndex + 1)
        case .right: scroll(to: currentIndex - 1)
        default: return false
        }
        UIAccessibility.post(notification: .pageScrolled, argument: counterLabel.text)
        return true
    }
}
