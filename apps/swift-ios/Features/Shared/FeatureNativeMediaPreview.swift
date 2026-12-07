import AVKit
import Foundation
import QuickLook
import SwiftUI
import UIKit

enum FeatureMediaPreviewSource: Equatable, Sendable {
    case localImage(Data)
    case file(URL)
    case remote(URL)
}

struct FeatureTypedMediaPreviewRoute: Equatable {
    let path: String
    let kind: FeatureFilePreviewKind

    static func parse(_ url: URL) -> Self? {
        guard url.scheme?.lowercased() == "t3code",
              url.host?.lowercased() == "media-preview",
              url.path == "/open",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = components.queryItems?.first(where: { $0.name == "path" })?.value,
              !path.isEmpty, path.count <= 1_024,
              let rawKind = components.queryItems?.first(where: { $0.name == "kind" })?.value
        else { return nil }
        let kind: FeatureFilePreviewKind
        switch rawKind {
        case "image": kind = .image
        case "video": kind = .video
        case "audio": kind = .audio
        case "browser": kind = .browser
        case "pdf": kind = .pdf
        case "document": kind = .document
        default: return nil
        }
        return Self(path: path, kind: kind)
    }
}

struct FeatureMediaPreviewGeneration {
    private(set) var value = 0
    mutating func begin() -> Int {
        value += 1
        return value
    }
    mutating func invalidate() { value += 1 }
    func isCurrent(_ candidate: Int) -> Bool { value == candidate }
}

enum FeatureMediaPreviewError: LocalizedError, Equatable {
    case invalidResponse
    case httpStatus(Int)
    case tooLarge
    case invalidFileName

    var errorDescription: String? {
        switch self {
        case .invalidResponse: "The server returned an invalid file."
        case let .httpStatus(status): "The server returned HTTP \(status)."
        case .tooLarge: "The file is too large to preview."
        case .invalidFileName: "The file name is invalid."
        }
    }
}

enum FeatureMediaPreviewFiles {
    static let maximumBytes: Int64 = 64 * 1_024 * 1_024

    static func safeFileName(_ proposedName: String) throws -> String {
        let name = URL(fileURLWithPath: proposedName).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
              !name.contains("/") else {
            throw FeatureMediaPreviewError.invalidFileName
        }
        return name.replacingOccurrences(of: ":", with: "_")
    }

    static func ownedDirectory(fileManager: FileManager = .default) throws -> URL {
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("T3CodePreviews", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func shareURL(
        for source: FeatureMediaPreviewSource,
        downloadedURL: URL?
    ) -> URL? {
        switch source {
        case let .file(url): url
        case .localImage, .remote: downloadedURL
        }
    }
}

@MainActor
final class FeatureMediaPreviewLoader: ObservableObject {
    @Published private(set) var fileURL: URL?
    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false

    private var ownedDirectory: URL?
    private var generation = FeatureMediaPreviewGeneration()

    deinit {
        if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) }
    }

    func load(
        source: FeatureMediaPreviewSource,
        fileName: String,
        resolveURL: (@MainActor () async throws -> URL)? = nil
    ) async {
        guard fileURL == nil, !isLoading else { return }
        let activeGeneration = generation.begin()
        errorMessage = nil
        isLoading = true
        defer {
            if generation.isCurrent(activeGeneration) { isLoading = false }
        }
        do {
            switch source {
            case let .file(url):
                fileURL = url
            case let .localImage(data):
                guard Int64(data.count) <= FeatureMediaPreviewFiles.maximumBytes else {
                    throw FeatureMediaPreviewError.tooLarge
                }
                let directory = try FeatureMediaPreviewFiles.ownedDirectory()
                ownedDirectory = directory
                let destination = directory.appendingPathComponent(
                    try FeatureMediaPreviewFiles.safeFileName(fileName)
                )
                try data.write(to: destination, options: .atomic)
                fileURL = destination
            case let .remote(url):
                let url = try await resolveURL?() ?? url
                try Task.checkCancellation()
                guard generation.isCurrent(activeGeneration) else { return }
                let request = URLRequest(url: url, timeoutInterval: 30)
                let (temporaryURL, response) = try await URLSession.shared.download(for: request)
                defer { try? FileManager.default.removeItem(at: temporaryURL) }
                guard generation.isCurrent(activeGeneration), !Task.isCancelled else { return }
                guard let response = response as? HTTPURLResponse else {
                    throw FeatureMediaPreviewError.invalidResponse
                }
                guard (200 ... 299).contains(response.statusCode) else {
                    throw FeatureMediaPreviewError.httpStatus(response.statusCode)
                }
                if response.expectedContentLength > FeatureMediaPreviewFiles.maximumBytes {
                    throw FeatureMediaPreviewError.tooLarge
                }
                let byteCount = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard Int64(byteCount) <= FeatureMediaPreviewFiles.maximumBytes else {
                    throw FeatureMediaPreviewError.tooLarge
                }
                let directory = try FeatureMediaPreviewFiles.ownedDirectory()
                ownedDirectory = directory
                let destination = directory.appendingPathComponent(
                    try FeatureMediaPreviewFiles.safeFileName(fileName)
                )
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                guard generation.isCurrent(activeGeneration), !Task.isCancelled else {
                    cleanUp()
                    return
                }
                fileURL = destination
            }
        } catch is CancellationError {
            guard generation.isCurrent(activeGeneration) else { return }
            if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) }
            ownedDirectory = nil
            return
        } catch {
            guard generation.isCurrent(activeGeneration) else { return }
            if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) }
            ownedDirectory = nil
            errorMessage = error.localizedDescription
        }
    }

    func cleanUp() {
        generation.invalidate()
        if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) }
        self.ownedDirectory = nil
        fileURL = nil
        isLoading = false
        errorMessage = nil
    }
}

struct FeatureNativeMediaPreviewView: View {
    let source: FeatureMediaPreviewSource
    let kind: FeatureFilePreviewKind
    let fileName: String
    var mimeType: String? = nil
    var resolveURL: (@MainActor () async throws -> URL)? = nil

    @StateObject private var loader = FeatureMediaPreviewLoader()
    @State private var sharedFile: FeatureSharedFile?
    @State private var shareError: String?
    @State private var nativeFile: FeatureSharedFile?
    @State private var nativeError: String?
    @State private var saveError: String?
    @State private var savedToPhotos = false
    @State private var isSavingToPhotos = false
    @State private var decodedImage: UIImage?
    @State private var decodedImageFailed = false

    private var contentKind: FeatureAttachmentContentKind {
        // Existing workspace and linked-media callers already supply a resolved kind.
        // Attachment callers can pass a MIME type to retain its precedence over the name.
        if let mimeType { return .infer(name: fileName, mimeType: mimeType) }
        return switch kind {
        case .image: .image
        case .video: .video
        case .audio: .audio
        case .browser: .html
        case .pdf: .pdf
        case .markdown: .markdown
        case .source, .plainText, .document: .infer(name: fileName)
        }
    }

    private var loadsOnOpen: Bool {
        !isRemoteBrowser && ![.text, .markdown].contains(contentKind)
            && !(isRemoteSource && [.video, .audio].contains(contentKind))
    }

    private var isRemoteBrowser: Bool { kind == .browser && isRemoteSource && mimeType == nil }

    var body: some View {
        Group {
            if isRemoteBrowser, case let .remote(url) = source {
                FeatureBrowserPreviewView(url: url, resolveURL: resolveURL)
            } else if contentKind == .text || contentKind == .markdown {
                FeatureAttachmentDocumentView(
                    source: source, kind: contentKind, fileName: fileName,
                    mimeType: mimeType, resolveURL: resolveURL, openNative: openNative
                )
            } else if [.video, .audio].contains(contentKind), case let .remote(url) = source {
                FeatureVideoPlayerView(url: url, isAudio: contentKind == .audio, resolveURL: resolveURL)
            } else if contentKind == .image, case .localImage = source {
                if let image = decodedImage {
                    T3NativeZoomableImageView(image: image, accessibilityLabel: fileName)
                } else if decodedImageFailed {
                    T3ContentUnavailableView("Image unavailable", systemImage: "photo.badge.exclamationmark")
                } else {
                    Text("Loading preview…")
                        .foregroundStyle(T3Colors.textSecondary)
                }
            } else if let fileURL = loader.fileURL {
                preview(fileURL)
            } else if let errorMessage = loader.errorMessage {
                T3ContentUnavailableView {
                    Label("Preview unavailable", systemImage: "doc.badge.ellipsis")
                } description: { Text(errorMessage) } actions: {
                    Button("Try again") {
                        Task { await loader.load(source: source, fileName: fileName, resolveURL: resolveURL) }
                    }
                }
            } else {
                Text("Loading preview…")
                    .foregroundStyle(T3Colors.textSecondary)
            }
        }
        .background(T3Colors.background)
        .task(id: source) {
            loader.cleanUp()
            decodedImage = nil
            decodedImageFailed = false
            if contentKind == .image, case let .localImage(data) = source {
                let image = await Task.detached(priority: .userInitiated) {
                    UIImage(data: data)
                }.value
                guard !Task.isCancelled else { return }
                decodedImage = image
                decodedImageFailed = image == nil
            }
            if loadsOnOpen {
                await loader.load(source: source, fileName: fileName, resolveURL: resolveURL)
            }
        }
        .task(id: loader.fileURL) {
            guard contentKind == .image, let fileURL = loader.fileURL else { return }
            if case .localImage = source, decodedImage != nil { return }
            decodedImageFailed = false
            let image = await Task.detached(priority: .userInitiated) {
                T3NativeImageViewer.decodeImage(from: fileURL)
                    ?? UIImage(contentsOfFile: fileURL.path)
            }.value
            guard !Task.isCancelled else { return }
            decodedImage = image
            decodedImageFailed = image == nil
        }
        .onDisappear {
            loader.cleanUp()
            decodedImage = nil
            decodedImageFailed = false
        }
        .sheet(item: $sharedFile) { file in
            FeatureFileActivityView(url: file.url)
        }
        .sheet(item: $nativeFile) { file in
            NavigationStack {
                FeatureQuickLookPreview(url: file.url)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Close", systemImage: "xmark") { nativeFile = nil }.labelStyle(.iconOnly)
                        }
                    }
            }
        }
        .alert("Preview unavailable", isPresented: Binding(
            get: { nativeError != nil }, set: { if !$0 { nativeError = nil } }
        )) {
            Button("OK") { nativeError = nil }
        } message: { Text(nativeError ?? "") }
        .alert("Could not share file", isPresented: Binding(
            get: { shareError != nil }, set: { if !$0 { shareError = nil } }
        )) {
            Button("OK") { shareError = nil }
        } message: { Text(shareError ?? "") }
        .alert("Could not save image", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK") { saveError = nil }
        } message: { Text(saveError ?? "") }
        .toolbar {
            if contentKind == .image, decodedImage != nil || loader.fileURL != nil {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        presentFullScreenImageViewer()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .accessibilityLabel("Full screen image viewer")

                    Button {
                        saveCurrentImageToPhotos()
                    } label: {
                        Image(systemName: savedToPhotos ? "checkmark" : "square.and.arrow.down")
                    }
                    .disabled(isSavingToPhotos)
                    .accessibilityLabel("Save to Photos")

                    if let fileURL = loader.fileURL {
                        ShareLink(item: fileURL) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Share file")
                    }
                }
            } else if !loadsOnOpen {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await loader.load(source: source, fileName: fileName, resolveURL: resolveURL)
                            guard !Task.isCancelled else { return }
                            sharedFile = FeatureMediaPreviewFiles.shareURL(
                                for: source,
                                downloadedURL: loader.fileURL
                            ).map(FeatureSharedFile.init)
                            shareError = sharedFile == nil ? loader.errorMessage : nil
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(loader.isLoading)
                    .accessibilityLabel("Share file")
                }
            } else if let fileURL = loader.fileURL {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: fileURL) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Share file")
                }
            }
        }
    }

    private var isRemoteSource: Bool {
        if case .remote = source { true } else { false }
    }

    private func presentFullScreenImageViewer() {
        let item = T3NativeImageViewerItem(
            title: fileName,
            image: decodedImage,
            fileURL: loader.fileURL,
            remoteURL: {
                if case let .remote(url) = source { return url }
                return nil
            }(),
            resolveURL: resolveURL
        )
        T3NativeImageViewer.present(items: [item], selectedIndex: 0)
    }

    private func saveCurrentImageToPhotos() {
        guard !isSavingToPhotos else { return }
        let fileURL = loader.fileURL
        let image = decodedImage
        isSavingToPhotos = true
        Task { @MainActor in
            defer { isSavingToPhotos = false }
            do {
                try await T3NativeImageViewer.saveToPhotos(fileURL: fileURL, image: image)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                UIAccessibility.post(notification: .announcement, argument: "Saved to Photos")
                savedToPhotos = true
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                savedToPhotos = false
            } catch {
                saveError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func preview(_ url: URL) -> some View {
        switch contentKind {
        case .image:
            if let image = decodedImage {
                T3NativeZoomableImageView(image: image, accessibilityLabel: fileName)
            } else if decodedImageFailed {
                T3ContentUnavailableView("Image unavailable", systemImage: "photo.badge.exclamationmark")
            } else {
                Text("Loading preview…")
                    .foregroundStyle(T3Colors.textSecondary)
            }
        case .video, .audio:
            FeatureVideoPlayerView(url: url, isAudio: contentKind == .audio)
        case .pdf, .native:
            FeatureQuickLookPreview(url: url)
        case .html, .markdown, .text:
            FeatureAttachmentDocumentView(
                source: .file(url), kind: contentKind, fileName: fileName, mimeType: mimeType,
                openNative: openNative
            )
        }
    }

    private func openNative() {
        Task {
            await loader.load(source: source, fileName: fileName, resolveURL: resolveURL)
            guard !Task.isCancelled else { return }
            nativeFile = loader.fileURL.map(FeatureSharedFile.init)
            nativeError = nativeFile == nil ? loader.errorMessage : nil
        }
    }
}

struct FeatureVideoPlayerView: View {
    var url: URL? = nil
    var isAudio = false
    var resolveURL: (@MainActor () async throws -> URL)? = nil
    @StateObject private var playback = FeatureVideoPlayback()
    @State private var revision = 0
    @SwiftUI.Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if playback.failed {
                T3ContentUnavailableView {
                    Label(isAudio ? "Audio unavailable" : "Video unavailable", systemImage: isAudio ? "speaker.slash" : "video.slash")
                } description: { Text(playback.errorMessage ?? "The media could not load.") } actions: {
                    Button("Try again") { revision += 1 }
                }
            } else {
                VideoPlayer(player: playback.player)
                    .overlay {
                        if !playback.ready {
                            Text(isAudio ? "Loading audio…" : "Loading video…").foregroundStyle(.white)
                        }
                    }
            }
        }
        .task(id: revision) { await playback.load(url, resolveURL: resolveURL) }
        .t3OnChange(of: url) { _, _ in revision += 1 }
        .t3OnChange(of: scenePhase) { _, phase in
            if phase == .active { revision += 1 } else { playback.stop() }
        }
        .onDisappear { playback.stop() }
    }
}

@MainActor
private final class FeatureVideoPlayback: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var failed = false
    @Published private(set) var ready = false
    @Published private(set) var errorMessage: String?
    private var observation: NSKeyValueObservation?
    private var generation = FeatureMediaPreviewGeneration()

    func load(_ url: URL?, resolveURL: (@MainActor () async throws -> URL)?) async {
        stop()
        let activeGeneration = generation.begin()
        failed = false
        ready = false
        errorMessage = nil
        do {
            guard let resolvedURL = try await resolveURL?() ?? url else {
                throw FeatureMediaPreviewError.invalidResponse
            }
            try Task.checkCancellation()
            guard generation.isCurrent(activeGeneration) else { return }
            let item = AVPlayerItem(url: resolvedURL)
            player.replaceCurrentItem(with: item)
            observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.player.currentItem === item else { return }
                    self.failed = item.status == .failed
                    self.ready = item.status == .readyToPlay
                }
            }
        } catch {
            guard !Task.isCancelled, generation.isCurrent(activeGeneration) else { return }
            failed = true
            errorMessage = error.localizedDescription
        }
    }

    func stop() {
        generation.invalidate()
        observation?.invalidate()
        observation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

private struct FeatureFileActivityView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct FeatureSharedFile: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct FeatureQuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(
            _ controller: QLPreviewController,
            previewItemAt index: Int
        ) -> QLPreviewItem { url as NSURL }
    }
}
