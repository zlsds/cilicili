import Combine
import SwiftUI
import UIKit

enum ZoomyImageContentMode {
    case fit, fill
    fileprivate var uiViewContentMode: UIView.ContentMode { self == .fit ? .scaleAspectFit : .scaleAspectFill }
}

enum ZoomyImageContentAlignment { case center, top }

nonisolated enum ZoomyImagePreviewQuality: Int, Sendable { case thumbnail, viewer }

@MainActor final class ZoomyImagePreviewGroup: ObservableObject {
    @Published var activeItemID: String?
    var isPresented: Bool { activeItemID != nil }
    func isItemHidden(_ itemID: String) -> Bool { activeItemID == itemID }
    private struct AnchorEntry { weak var anchor: ZoomySourceAnchor? }
    private final class ImageEntry {
        weak var weakImage: UIImage?
        let retainedImage: UIImage?
        let quality: ZoomyImagePreviewQuality
        init(image: UIImage, quality: ZoomyImagePreviewQuality) {
            weakImage = image
            retainedImage = quality == .viewer ? image : nil
            self.quality = quality
        }
        var image: UIImage? { retainedImage ?? weakImage }
    }
    private var anchors: [String: AnchorEntry] = [:]
    private var images: [String: ImageEntry] = [:]
    init() {}
    func register(anchor: ZoomySourceAnchor, itemID: String) { anchors[itemID] = AnchorEntry(anchor: anchor) }
    func unregister(anchor: ZoomySourceAnchor, itemID: String) {
        if anchors[itemID]?.anchor === anchor { anchors[itemID] = nil }
    }
    func sourceAnchor(for itemID: String) -> ZoomySourceAnchor? {
        guard let anchor = anchors[itemID]?.anchor else {
            anchors[itemID] = nil
            return nil
        }
        return anchor
    }
    func setImage(_ image: UIImage, for itemID: String, quality: ZoomyImagePreviewQuality = .thumbnail) {
        if let current = images[itemID], let currentImage = current.image {
            if current.quality.rawValue > quality.rawValue { return }
            if current.quality == quality,
                ZoomyViewerImageQuality.shouldKeepCurrent(
                    currentPixelSize: currentImage.zoomyPixelSize, candidatePixelSize: image.zoomyPixelSize)
            {
                return
            }
        }
        images[itemID] = ImageEntry(image: image, quality: quality)
    }
    func image(for itemID: String) -> UIImage? {
        guard let image = images[itemID]?.image else {
            images[itemID] = nil
            return nil
        }
        return image
    }
    func releaseViewerImages(except retainedItemID: String? = nil) {
        releaseViewerImages(except: Set(retainedItemID.map { [$0] } ?? []))
    }
    func releaseViewerImages(except retainedItemIDs: Set<String>) {
        images = images.filter { itemID, entry in entry.quality != .viewer || retainedItemIDs.contains(itemID) }
    }
}

nonisolated enum ZoomySourceVisibilityPolicy {
    static let minimumVisibleAreaRatio: CGFloat = 0.7
    static func isUsableSource(rect: CGRect, visibleRect: CGRect) -> Bool {
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 1, rect.height > 1, !visibleRect.isNull,
            visibleRect.width > 0, visibleRect.height > 0
        else { return false }
        return (visibleRect.width * visibleRect.height) >= (rect.width * rect.height * minimumVisibleAreaRatio)
    }
}

@MainActor final class ZoomySourceAnchor: ObservableObject {
    weak var view: UIView?
    private var windowFrame: CGRect = .zero
    func update(view: UIView, windowFrame: CGRect) {
        self.view = view
        self.windowFrame = windowFrame
    }
    func frame(in container: UIView) -> CGRect? {
        if let view, let viewWindow = view.window, let containerWindow = container.window,
            viewWindow === containerWindow, !view.isHidden, view.bounds.width > 1, view.bounds.height > 1
        {
            let converted = view.convert(view.bounds, to: container).integral
            return isUsableSourceFrame(converted, for: view, in: container, window: containerWindow) ? converted : nil
        }
        guard windowFrame.width > 1, windowFrame.height > 1 else { return nil }
        let converted =
            container.window.map { container.convert(windowFrame, from: $0).integral } ?? windowFrame.integral
        let visible = converted.intersection(container.bounds.inset(by: container.safeAreaInsets))
        return ZoomySourceVisibilityPolicy.isUsableSource(rect: converted, visibleRect: visible) ? converted : nil
    }
    private func isUsableSourceFrame(_ rect: CGRect, for view: UIView, in container: UIView, window: UIWindow) -> Bool {
        var visible = rect.intersection(container.bounds.inset(by: container.safeAreaInsets))
        var ancestor = view.superview
        while let parent = ancestor, parent !== window {
            if parent.isHidden { return false }
            if parent.clipsToBounds { visible = visible.intersection(parent.convert(parent.bounds, to: container)) }
            ancestor = parent.superview
        }
        return ZoomySourceVisibilityPolicy.isUsableSource(rect: rect, visibleRect: visible)
    }
}

struct ZoomyThumbnailImageView: UIViewRepresentable {
    let image: UIImage?
    let cornerRadius: CGFloat
    let contentMode: UIView.ContentMode
    let contentAlignment: ZoomyImageContentAlignment
    var sourceAnchor: ZoomySourceAnchor? = nil
    var animatedFileURL: URL? = nil
    var animatedMaxPixelSize: Int = AnimatedImageAutoplayPolicy.normalInlineMaxPixelSize
    var isAnimationActive: Bool = false
    func makeUIView(context _: Context) -> ZoomyThumbnailUIImageView {
        let imageView = ZoomyThumbnailUIImageView()
        imageView.backgroundColor = .clear
        imageView.clipsToBounds = true
        imageView.isOpaque = false
        imageView.isUserInteractionEnabled = false
        imageView.displayContentMode = contentMode
        imageView.contentAlignment = contentAlignment
        for axis: NSLayoutConstraint.Axis in [.horizontal, .vertical] {
            imageView.setContentHuggingPriority(.defaultLow, for: axis)
            imageView.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        imageView.layer.cornerCurve = .continuous
        imageView.layer.cornerRadius = cornerRadius
        sourceAnchor?.view = imageView
        return imageView
    }
    func updateUIView(_ imageView: ZoomyThumbnailUIImageView, context _: Context) {
        imageView.displayContentMode = contentMode
        imageView.contentAlignment = contentAlignment
        imageView.layer.cornerRadius = cornerRadius
        imageView.configureStreamingAnimation(
            fileURL: animatedFileURL, fallbackImage: image, maxPixelSize: animatedMaxPixelSize,
            isActive: isAnimationActive)
        if let sourceAnchor, sourceAnchor.view !== imageView {
            sourceAnchor.view = imageView
        }
    }
    static func dismantleUIView(_ imageView: ZoomyThumbnailUIImageView, coordinator _: ()) {
        imageView.stopStreamingAnimation()
    }
}

final class ZoomyThumbnailUIImageView: UIView {
    private let imageView: UIImageView = {
        let view = UIImageView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.contentMode = .scaleToFill
        view.layer.magnificationFilter = .trilinear
        view.layer.minificationFilter = .trilinear
        return view
    }()

    private let leaseID = UUID()
    private var animatedFileURL: URL?
    private var animatedMaxPixelSize: Int = AnimatedImageAutoplayPolicy.normalInlineMaxPixelSize
    private var wantsAnimation = false
    private var hasLease = false
    private var animatedDecoder: StreamingAnimatedImageDecoder?
    private var animationTask: Task<Void, Never>?
    private var activeAnimationTaskID: UUID?
    private var animationFrameIndex = 0
    private var animationFrameDelay: TimeInterval = AnimatedImageFrameTiming.defaultDelay

    var image: UIImage? {
        didSet {
            guard image !== oldValue else { return }
            if animationTask == nil {
                imageView.image = image
            } else if imageView.image == nil {
                imageView.image = image
            }
            updateImageViewLayout()
        }
    }
    var displayContentMode: UIView.ContentMode = .scaleAspectFill {
        didSet {
            guard displayContentMode != oldValue else { return }
            updateImageViewLayout()
        }
    }
    var contentAlignment: ZoomyImageContentAlignment = .center {
        didSet {
            guard contentAlignment != oldValue else { return }
            updateImageViewLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addSubview(imageView)
        AnimatedImagePlaybackCoordinator.shared.registerResumable(id: leaseID) { [weak self] in
            self?.updatePlaybackState()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        stopPlaybackAndReleaseLease()
        AnimatedImagePlaybackCoordinator.shared.unregisterResumable(id: leaseID)
    }

    override var intrinsicContentSize: CGSize { .zero }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateImageViewLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            stopPlaybackAndReleaseLease()
        } else {
            updatePlaybackState()
        }
    }

    func configureStreamingAnimation(fileURL: URL?, fallbackImage: UIImage? = nil, maxPixelSize: Int, isActive: Bool) {
        let clampedMaxPixelSize = max(maxPixelSize, 1)
        if animatedFileURL != fileURL || animatedMaxPixelSize != clampedMaxPixelSize {
            stopPlaybackAndReleaseLease()
            animatedFileURL = fileURL
            animatedMaxPixelSize = clampedMaxPixelSize
            animatedDecoder = fileURL.map {
                StreamingAnimatedImageDecoder(fileURL: $0, maxPixelSize: self.animatedMaxPixelSize)
            }
            animationFrameIndex = 0
            animationFrameDelay = AnimatedImageFrameTiming.defaultDelay
            if let fallbackImage {
                image = fallbackImage
                imageView.image = fallbackImage
            } else {
                imageView.image = image
            }
            updateImageViewLayout()
        } else if let fallbackImage, image !== fallbackImage {
            image = fallbackImage
            if animationTask == nil {
                imageView.image = fallbackImage
            }
            updateImageViewLayout()
        }
        wantsAnimation = isActive && fileURL != nil
        updatePlaybackState()
    }

    func stopStreamingAnimation() {
        wantsAnimation = false
        stopPlaybackAndReleaseLease()
        animatedDecoder = nil
        animatedFileURL = nil
        animationFrameIndex = 0
    }

    private func updatePlaybackState() {
        guard wantsAnimation, window != nil, let decoder = animatedDecoder else {
            stopPlaybackAndReleaseLease()
            return
        }
        if !hasLease {
            hasLease = AnimatedImagePlaybackCoordinator.shared.acquire(id: leaseID) { [weak self] in
                guard let self else { return }
                self.hasLease = false
                self.activeAnimationTaskID = nil
                self.animationTask?.cancel()
                self.animationTask = nil
                if let decoder = self.animatedDecoder {
                    Task { await decoder.releaseSource() }
                }
            }
        }
        guard hasLease, animationTask == nil else { return }
        let taskID = UUID()
        activeAnimationTaskID = taskID
        animationTask = Task { [weak self] in
            defer {
                if let self, self.activeAnimationTaskID == taskID {
                    self.activeAnimationTaskID = nil
                    self.animationTask = nil
                    if self.hasLease {
                        AnimatedImagePlaybackCoordinator.shared.release(id: self.leaseID)
                        self.hasLease = false
                    }
                    if let decoder = self.animatedDecoder {
                        Task { await decoder.releaseSource() }
                    }
                }
            }
            let total = await decoder.frameCount()
            guard total > 1, !Task.isCancelled else { return }
            while !Task.isCancelled {
                guard let self, self.window != nil else { return }
                if RemoteImageLoadSuppressionGate.isFastScrollingNow {
                    do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
                    continue
                }
                let delay = self.animationFrameDelay
                let deadline = ContinuousClock.now + .seconds(delay)
                let nextIndex = (self.animationFrameIndex + 1) % total
                guard let decoded = await decoder.decodeFrame(at: nextIndex), !Task.isCancelled else { return }
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                guard !Task.isCancelled, self.window != nil else { return }
                self.imageView.image = UIImage(cgImage: decoded.image, scale: 1, orientation: .up)
                self.animationFrameIndex = nextIndex
                self.animationFrameDelay = decoded.delay
            }
        }
    }

    private func stopPlaybackAndReleaseLease() {
        activeAnimationTaskID = nil
        animationTask?.cancel()
        animationTask = nil
        if hasLease {
            AnimatedImagePlaybackCoordinator.shared.release(id: leaseID)
            hasLease = false
        }
        if let decoder = animatedDecoder {
            Task { await decoder.releaseSource() }
        }
    }

    private func updateImageViewLayout() {
        let activeImage = image ?? imageView.image
        guard let activeImage, activeImage.size.width > 0, activeImage.size.height > 0,
              bounds.width > 0, bounds.height > 0
        else {
            imageView.frame = bounds
            return
        }
        let widthScale = bounds.width / activeImage.size.width
        let heightScale = bounds.height / activeImage.size.height
        let scale: CGFloat
        switch displayContentMode {
        case .scaleAspectFit:
            imageView.contentMode = .scaleToFill
            scale = min(widthScale, heightScale)
        case .scaleAspectFill:
            imageView.contentMode = .scaleToFill
            scale = max(widthScale, heightScale)
        default:
            imageView.contentMode = displayContentMode
            imageView.frame = bounds
            return
        }
        let scaledSize = CGSize(width: activeImage.size.width * scale, height: activeImage.size.height * scale)
        let originY = contentAlignment == .center ? bounds.midY - scaledSize.height / 2 : bounds.minY
        imageView.frame = CGRect(
            origin: CGPoint(x: bounds.midX - scaledSize.width / 2, y: originY),
            size: scaledSize)
    }
}

nonisolated enum ZoomyPreviewAccessibilityPolicy {
    static func accessibilityLabel(
        currentIndex: Int?,
        totalCount: Int,
        isAnimatedGIF: Bool,
        isLiveImage: Bool,
        isFailed: Bool
    ) -> String {
        if isFailed { return "图片加载失败" }
        let kindTitle: String =
            if isAnimatedGIF {
                "GIF 动图"
            } else if isLiveImage {
                "实况图片"
            } else {
                "图片"
            }
        if totalCount > 1, let currentIndex, currentIndex >= 0, currentIndex < totalCount {
            return "\(kindTitle)，第 \(currentIndex + 1) 张（共 \(totalCount) 张）"
        }
        return kindTitle
    }

    static func accessibilityHint(canOpenViewer: Bool) -> String {
        canOpenViewer ? "轻点全屏查看" : ""
    }
}

struct ZoomyRemoteImage<Placeholder: View>: View {
    let url, fallbackURL, viewerURL: URL?
    let viewerItems: [ZoomyImagePreviewItem]
    let viewerItemID: String?
    let viewerGroup: ZoomyImagePreviewGroup?
    let targetPixelSize: Int?
    let viewerTargetPixelSize: Int
    let cornerRadius: CGFloat
    let contentMode: ZoomyImageContentMode
    let contentAlignment: ZoomyImageContentAlignment
    let onImageLoaded: ((UIImage) -> Void)?
    let onViewerPresentationChange: ((Bool) -> Void)?
    @ViewBuilder let placeholder: (RemoteImageLoadingPhase) -> Placeholder
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var loader = CachedRemoteImageLoader()
    @StateObject private var sourceAnchor = ZoomySourceAnchor()
    @State private var animatedAsset: RemoteImageAnimatedAsset?
    @State private var isViewerPresented = false
    @State private var hasMountedPresenter = false
    @State private var isSourceContentHidden = false
    @State private var reportedImageIdentifier: ObjectIdentifier?
    @State private var viewerLoadTask: Task<Void, Never>?
    init(
        url: URL?, fallbackURL: URL? = nil, viewerURL: URL? = nil, viewerItems: [ZoomyImagePreviewItem] = [],
        viewerItemID: String? = nil, viewerGroup: ZoomyImagePreviewGroup? = nil, targetPixelSize: Int? = nil,
        viewerTargetPixelSize: Int = ZoomyViewerImageSizing.defaultPreviewPixelSize, cornerRadius: CGFloat,
        contentMode: ZoomyImageContentMode = .fill, contentAlignment: ZoomyImageContentAlignment = .center,
        onImageLoaded: ((UIImage) -> Void)? = nil, onViewerPresentationChange: ((Bool) -> Void)? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.init(
            url: url, fallbackURL: fallbackURL, viewerURL: viewerURL, viewerItems: viewerItems,
            viewerItemID: viewerItemID, viewerGroup: viewerGroup, targetPixelSize: targetPixelSize,
            viewerTargetPixelSize: viewerTargetPixelSize, cornerRadius: cornerRadius, contentMode: contentMode,
            contentAlignment: contentAlignment, onImageLoaded: onImageLoaded,
            onViewerPresentationChange: onViewerPresentationChange, phasePlaceholder: { _ in placeholder() })
    }
    init(
        url: URL?, fallbackURL: URL? = nil, viewerURL: URL? = nil, viewerItems: [ZoomyImagePreviewItem] = [],
        viewerItemID: String? = nil, viewerGroup: ZoomyImagePreviewGroup? = nil, targetPixelSize: Int? = nil,
        viewerTargetPixelSize: Int = ZoomyViewerImageSizing.defaultPreviewPixelSize, cornerRadius: CGFloat,
        contentMode: ZoomyImageContentMode = .fill, contentAlignment: ZoomyImageContentAlignment = .center,
        onImageLoaded: ((UIImage) -> Void)? = nil, onViewerPresentationChange: ((Bool) -> Void)? = nil,
        @ViewBuilder phasePlaceholder: @escaping (RemoteImageLoadingPhase) -> Placeholder
    ) {
        self.url = url
        self.fallbackURL = fallbackURL
        self.viewerURL = viewerURL
        self.viewerItems = viewerItems
        self.viewerItemID = viewerItemID
        self.viewerGroup = viewerGroup
        self.targetPixelSize = targetPixelSize
        self.viewerTargetPixelSize = viewerTargetPixelSize
        self.cornerRadius = cornerRadius
        self.contentMode = contentMode
        self.contentAlignment = contentAlignment
        self.onImageLoaded = onImageLoaded
        self.onViewerPresentationChange = onViewerPresentationChange
        self.placeholder = phasePlaceholder
    }
    var body: some View {
        let cacheIdentity =
            [url, fallbackURL].compactMap { $0?.absoluteString }.joined(separator: "|") + "|\(targetPixelSize ?? 0)"
        let displayedImage = animatedAsset?.image ?? currentDisplayImage
        let shouldHide = viewerGroup?.isItemHidden(resolvedViewerItemID) ?? isSourceContentHidden
        let items = resolvedViewerItems
        let currentIndex = items.firstIndex(where: { $0.id == resolvedViewerItemID })
        let currentItem = currentIndex.map { items[$0] } ?? items.first
        let isGIFCandidate = currentItem?.isAnimatedGIF == true
            || [url, fallbackURL, viewerURL].compactMap { $0 }.contains {
                SharedBiliImageTransport.isGIFURLPath($0.absoluteString)
            }
        let isConstrained = AnimatedImageAutoplayPolicy.isCurrentlyConstrained
        let streamingFileURL: URL? = {
            guard isGIFCandidate, !reduceMotion, let asset = animatedAsset, asset.canAutoplay,
                  let fileURL = asset.fileURL
            else { return nil }
            let meta = AnimatedImageMetadata(
                frameCount: asset.frameCount,
                width: Int(asset.sourcePixelSize?.width ?? asset.image.size.width),
                height: Int(asset.sourcePixelSize?.height ?? asset.image.size.height))
            return AnimatedImageAutoplayPolicy.allowsInlineAutoplay(metadata: meta, isConstrained: isConstrained)
                ? fileURL : nil
        }()
        let streamingMaxPixelSize = AnimatedImageAutoplayPolicy.inlineMaxPixelSize(
            requested: targetPixelSize, isConstrained: isConstrained)
        let isFailedLoad: Bool = {
            if case .failed = loader.phase, displayedImage == nil { return true }
            return false
        }()
        let canOpenViewer = displayedImage != nil || items.contains(where: { $0.displayURL != nil })
        Button(action: presentViewer) {
            ZStack {
                ZoomyThumbnailImageView(
                    image: displayedImage, cornerRadius: cornerRadius, contentMode: contentMode.uiViewContentMode,
                    contentAlignment: contentAlignment, sourceAnchor: sourceAnchor,
                    animatedFileURL: streamingFileURL,
                    animatedMaxPixelSize: streamingMaxPixelSize,
                    isAnimationActive: streamingFileURL != nil && !shouldHide && !isViewerPresented
                ).frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
                if displayedImage == nil {
                    placeholder(loader.phase).frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).opacity(shouldHide ? 0 : 1).animation(
                nil, value: shouldHide
            ).contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }.buttonStyle(.plain).task(id: cacheIdentity) {
            animatedAsset = nil
            registerWithViewerGroup()
            if isGIFCandidate {
                let candidateURLs = [viewerURL, url, fallbackURL].compactMap { $0 }.removingDuplicates()
                var loadedAsset: RemoteImageAnimatedAsset?
                for candidate in candidateURLs {
                    guard !Task.isCancelled else { return }
                    if let asset = await RemoteImageCache.shared.loadAnimatedAsset(
                        url: candidate, scale: 1, targetPixelSize: targetPixelSize, priority: .visible)
                    {
                        loadedAsset = asset
                        break
                    }
                }
                guard !Task.isCancelled else { return }
                if let loadedAsset {
                    animatedAsset = loadedAsset
                    viewerGroup?.setImage(loadedAsset.image, for: resolvedViewerItemID)
                    onImageLoaded?(loadedAsset.image)
                    return
                }
            }
            await loader.load(
                url: url, fallbackURL: fallbackURL, scale: 1, targetPixelSize: targetPixelSize,
                displayCachePolicy: .transient)
            reportLoadedImageIfNeeded()
        }.onAppear { registerWithViewerGroup() }.onChange(of: loader.image) { _, _ in reportLoadedImageIfNeeded() }
            .onDisappear {
                loader.cancel()
                viewerLoadTask?.cancel()
                viewerLoadTask = nil
                animatedAsset = nil
                viewerGroup?.unregister(anchor: sourceAnchor, itemID: resolvedViewerItemID)
                if !isViewerPresented {
                    isSourceContentHidden = false
                    if viewerGroup?.activeItemID == resolvedViewerItemID {
                        viewerGroup?.activeItemID = nil
                    }
                    onViewerPresentationChange?(false)
                }
                if loader.image == nil { loader.reset() }
            }.background {
                if hasMountedPresenter {
                    ZoomyImageViewerPresenter(
                        isPresented: $isViewerPresented, initialImage: displayedImage, url: viewerURL ?? url,
                        items: resolvedViewerItems, initialItemID: resolvedViewerItemID, viewerGroup: viewerGroup,
                        targetPixelSize: viewerTargetPixelSize, sourceAnchor: sourceAnchor,
                        sourceCornerRadius: cornerRadius, sourceContentMode: contentMode.uiViewContentMode,
                        onDismissed: {
                            isSourceContentHidden = false
                            hasMountedPresenter = false
                            if viewerGroup?.activeItemID != nil { viewerGroup?.activeItemID = nil }
                            onViewerPresentationChange?(false)
                        }
                    ).frame(width: 0, height: 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(
                ZoomyPreviewAccessibilityPolicy.accessibilityLabel(
                    currentIndex: currentIndex,
                    totalCount: items.count,
                    isAnimatedGIF: currentItem?.isAnimatedGIF == true,
                    isLiveImage: currentItem?.isLiveImage == true,
                    isFailed: isFailedLoad)
            )
            .accessibilityHint(ZoomyPreviewAccessibilityPolicy.accessibilityHint(canOpenViewer: canOpenViewer))
            .accessibilityAddTraits(.isImage)
    }
    private var resolvedViewerItemID: String {
        viewerItemID ?? (viewerURL ?? fallbackURL ?? url)?.absoluteString ?? "single-image"
    }
    private var resolvedViewerItems: [ZoomyImagePreviewItem] {
        viewerItems.isEmpty
            ? [
                ZoomyImagePreviewItem(
                    id: resolvedViewerItemID, thumbnailURL: url, fallbackURL: fallbackURL,
                    viewerURL: viewerURL ?? fallbackURL ?? url)
            ] : viewerItems
    }
    private var currentDisplayImage: UIImage? {
        loader.image ?? Self.syncMemoryCachedImage(
            url: url, fallbackURL: fallbackURL, targetPixelSize: targetPixelSize)
    }
    static func syncMemoryCachedImage(
        url: URL?, fallbackURL: URL?, targetPixelSize: Int?
    ) -> UIImage? {
        if let url,
            let image = RemoteImageDecodedMemoryStore.shared.image(
                for: url, scale: 1, targetPixelSize: targetPixelSize)
        {
            return image
        }
        if let fallbackURL, fallbackURL != url,
            let image = RemoteImageDecodedMemoryStore.shared.image(
                for: fallbackURL, scale: 1, targetPixelSize: targetPixelSize)
        {
            return image
        }
        return nil
    }
    private func presentViewer() {
        guard currentDisplayImage != nil || resolvedViewerItems.contains(where: { $0.displayURL != nil }) else { return }
        let viewerItem = resolvedViewerItems.first(where: { $0.id == resolvedViewerItemID }) ?? resolvedViewerItems[0]
        if let loadingURL = viewerItem.loadingURL(targetPixelSize: viewerTargetPixelSize),
            !viewerItem.needsOriginalMedia
        {
            let px = viewerTargetPixelSize
            viewerLoadTask?.cancel()
            viewerLoadTask = Task(priority: .userInitiated) {
                _ = await RemoteImageCache.shared.load(
                    url: loadingURL, scale: 1, targetPixelSize: px, priority: .visible, decodePolicy: .highQualityViewer
                )
            }
        }
        onViewerPresentationChange?(true)
        viewerGroup?.activeItemID = resolvedViewerItemID
        isSourceContentHidden = true
        hasMountedPresenter = true
        isViewerPresented = true
    }
    private func registerWithViewerGroup() {
        guard let viewerGroup else { return }
        viewerGroup.register(anchor: sourceAnchor, itemID: resolvedViewerItemID)
        if let image = currentDisplayImage { viewerGroup.setImage(image, for: resolvedViewerItemID) }
    }
    private func reportLoadedImageIfNeeded() {
        guard let image = loader.image else { return }
        let identifier = ObjectIdentifier(image)
        guard reportedImageIdentifier != identifier else { return }
        reportedImageIdentifier = identifier
        viewerGroup?.setImage(image, for: resolvedViewerItemID)
        onImageLoaded?(image)
    }
}

private struct ZoomyImageViewerPresenter: UIViewControllerRepresentable {
    @Environment(\.liquidGlassStylePreference) private var liquidGlassStylePreference
    @Binding var isPresented: Bool
    let initialImage: UIImage?
    let url: URL?
    let items: [ZoomyImagePreviewItem]
    let initialItemID: String
    let viewerGroup: ZoomyImagePreviewGroup?
    let targetPixelSize: Int
    let sourceAnchor: ZoomySourceAnchor
    let sourceCornerRadius: CGFloat
    let sourceContentMode: UIView.ContentMode
    let onDismissed: () -> Void
    func makeUIViewController(context: Context) -> PresenterViewController {
        let controller = PresenterViewController()
        controller.view.backgroundColor = .clear
        return controller
    }
    func updateUIViewController(_ controller: PresenterViewController, context: Context) {
        context.coordinator.update(
            isPresented: isPresented, initialImage: initialImage, url: url, items: items, initialItemID: initialItemID,
            viewerGroup: viewerGroup, targetPixelSize: targetPixelSize, sourceAnchor: sourceAnchor,
            sourceCornerRadius: sourceCornerRadius, sourceContentMode: sourceContentMode,
            liquidGlassStylePreference: liquidGlassStylePreference, onDismissed: onDismissed,
            from: controller, binding: $isPresented)
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    static func dismantleUIViewController(_ uiViewController: PresenterViewController, coordinator: Coordinator) {
        coordinator.cleanupOnDismantle()
    }
    final class PresenterViewController: UIViewController {}
    final class Coordinator {
        private weak var presentedController: UIViewController?
        private weak var presenterController: UIViewController?
        private weak var activeViewerGroup: ZoomyImagePreviewGroup?
        private var transitionDelegate: ZoomyImageViewerTransitioningDelegate?
        private var deferredPresentTask: Task<Void, Never>?
        private var lastOnDismissed: (() -> Void)?
        @MainActor func cleanupOnDismantle() {
            deferredPresentTask?.cancel()
            deferredPresentTask = nil
            let viewerGroup = activeViewerGroup
            let onDismissed = lastOnDismissed
            activeViewerGroup = nil
            lastOnDismissed = nil
            if let presentedController {
                self.presentedController = nil
                presentedController.dismiss(animated: false) { [weak self] in
                    viewerGroup?.releaseViewerImages()
                    self?.transitionDelegate = nil
                    onDismissed?()
                }
            } else {
                transitionDelegate = nil
            }
        }
        @MainActor func update(
            isPresented: Bool, initialImage: UIImage?, url: URL?, items: [ZoomyImagePreviewItem], initialItemID: String,
            viewerGroup: ZoomyImagePreviewGroup?, targetPixelSize: Int, sourceAnchor: ZoomySourceAnchor,
            sourceCornerRadius: CGFloat, sourceContentMode: UIView.ContentMode,
            liquidGlassStylePreference: AppLiquidGlassStylePreference, onDismissed: @escaping () -> Void,
            from presenter: UIViewController, binding: Binding<Bool>
        ) {
            presenterController = presenter
            activeViewerGroup = viewerGroup
            lastOnDismissed = onDismissed
            if isPresented {
                if presentedController != nil {
                    transitionDelegate?.sourceAnchor = sourceAnchor
                    transitionDelegate?.sourceCornerRadius = sourceCornerRadius
                    transitionDelegate?.sourceContentMode = sourceContentMode
                    return
                }
                if presenter.view.window == nil {
                    guard deferredPresentTask == nil else { return }
                    deferredPresentTask = Task { @MainActor [weak self, weak presenter] in
                        for _ in 0..<10 {
                            await Task.yield()
                            guard let self, !Task.isCancelled, let presenter else { return }
                            guard binding.wrappedValue, self.presentedController == nil else {
                                self.deferredPresentTask = nil
                                return
                            }
                            if presenter.view.window != nil {
                                self.deferredPresentTask = nil
                                self.update(
                                    isPresented: true, initialImage: initialImage, url: url, items: items,
                                    initialItemID: initialItemID, viewerGroup: viewerGroup,
                                    targetPixelSize: targetPixelSize, sourceAnchor: sourceAnchor,
                                    sourceCornerRadius: sourceCornerRadius, sourceContentMode: sourceContentMode,
                                    liquidGlassStylePreference: liquidGlassStylePreference, onDismissed: onDismissed,
                                    from: presenter, binding: binding)
                                return
                            }
                            try? await Task.sleep(nanoseconds: 16_000_000)
                        }
                        self?.deferredPresentTask = nil
                    }
                    return
                }
                deferredPresentTask?.cancel()
                deferredPresentTask = nil
                let resolvedItems =
                    items.isEmpty
                    ? [ZoomyImagePreviewItem(id: initialItemID, thumbnailURL: url, fallbackURL: url, viewerURL: url)]
                    : items
                let resolvedInitialID =
                    resolvedItems.contains(where: { $0.id == initialItemID })
                    ? initialItemID : (resolvedItems.first?.id ?? initialItemID)
                let delegate = ZoomyImageViewerTransitioningDelegate(
                    sourceAnchor: sourceAnchor, sourceAnchorProvider: { viewerGroup?.sourceAnchor(for: $0) },
                    currentItemID: resolvedInitialID, sourceCornerRadius: sourceCornerRadius,
                    sourceContentMode: sourceContentMode, image: initialImage,
                    imageAspectRatio: resolvedItems.first(where: { $0.id == resolvedInitialID })?.resolvedAspectRatio)
                let viewer = ZoomyFullScreenImageViewer(
                    initialImage: initialImage, url: url, items: resolvedItems, initialItemID: resolvedInitialID,
                    viewerGroup: viewerGroup, targetPixelSize: targetPixelSize, isPresented: binding,
                    onSelectedItemChanged: { [weak delegate, weak viewerGroup] item, image in
                        viewerGroup?.activeItemID = item.id
                        delegate?.currentItemID = item.id
                        delegate?.currentImage = image
                        delegate?.currentImageAspectRatio = item.resolvedAspectRatio
                    },
                    onDismissDragChanged: { [weak delegate] offset, scale, bgOpacity in
                        delegate?.dismissDragOffset = offset
                        delegate?.dismissDragScale = scale
                        delegate?.dismissBackgroundOpacity = CGFloat(bgOpacity)
                    }, onImageUpdated: { [weak delegate] image in delegate?.currentImage = image })
                let hosting = UIHostingController(
                    rootView: viewer.environment(\.liquidGlassStylePreference, liquidGlassStylePreference))
                hosting.safeAreaRegions = []
                hosting.view.backgroundColor = .clear
                hosting.modalPresentationStyle = .custom
                hosting.transitioningDelegate = delegate
                hosting.isModalInPresentation = false
                presentedController = hosting
                transitionDelegate = delegate
                presenter.present(hosting, animated: !UIAccessibility.isReduceMotionEnabled)
            } else {
                deferredPresentTask?.cancel()
                deferredPresentTask = nil
                if let presentedController {
                    self.presentedController = nil
                    presentedController.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak self] in
                        viewerGroup?.releaseViewerImages()
                        self?.transitionDelegate = nil
                        onDismissed()
                    }
                } else {
                    transitionDelegate = nil
                }
            }
        }
    }
}

private final class ZoomyImageViewerTransitioningDelegate: NSObject, UIViewControllerTransitioningDelegate {
    var sourceAnchor: ZoomySourceAnchor
    var sourceAnchorProvider: (String) -> ZoomySourceAnchor?
    var currentItemID: String
    var sourceCornerRadius: CGFloat
    var sourceContentMode: UIView.ContentMode
    var currentImage: UIImage?
    var currentImageAspectRatio: CGFloat?
    var dismissDragOffset: CGSize = .zero
    var dismissDragScale: CGFloat = 1
    var dismissBackgroundOpacity: CGFloat = 1
    init(
        sourceAnchor: ZoomySourceAnchor, sourceAnchorProvider: @escaping (String) -> ZoomySourceAnchor?,
        currentItemID: String, sourceCornerRadius: CGFloat, sourceContentMode: UIView.ContentMode, image: UIImage?,
        imageAspectRatio: CGFloat?
    ) {
        self.sourceAnchor = sourceAnchor
        self.sourceAnchorProvider = sourceAnchorProvider
        self.currentItemID = currentItemID
        self.sourceCornerRadius = sourceCornerRadius
        self.sourceContentMode = sourceContentMode
        self.currentImage = image
        self.currentImageAspectRatio = imageAspectRatio
    }
    func animationController(
        forPresented _: UIViewController, presenting _: UIViewController, source _: UIViewController
    ) -> UIViewControllerAnimatedTransitioning? {
        ZoomyImageViewerAnimator(
            mode: .presenting, sourceAnchor: sourceAnchorProvider(currentItemID) ?? sourceAnchor,
            sourceCornerRadius: sourceCornerRadius, image: currentImage, imageAspectRatio: currentImageAspectRatio)
    }
    func animationController(forDismissed _: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        ZoomyImageViewerAnimator(
            mode: .dismissing, sourceAnchor: sourceAnchorProvider(currentItemID) ?? sourceAnchor,
            sourceCornerRadius: sourceCornerRadius, image: currentImage, imageAspectRatio: currentImageAspectRatio,
            initialDismissTranslation: dismissDragOffset, initialDismissScale: dismissDragScale,
            initialDismissBackgroundOpacity: dismissBackgroundOpacity)
    }
    func presentationController(
        forPresented presented: UIViewController, presenting: UIViewController?, source: UIViewController
    ) -> UIPresentationController? {
        ZoomyOverlayPresentationController(presentedViewController: presented, presenting: presenting ?? source)
    }
}

private final class ZoomyOverlayPresentationController: UIPresentationController {
    override var shouldRemovePresentersView: Bool { false }
    override var frameOfPresentedViewInContainerView: CGRect { containerView?.bounds ?? .zero }
    override func containerViewDidLayoutSubviews() {
        super.containerViewDidLayoutSubviews()
        presentedView?.frame = frameOfPresentedViewInContainerView
    }
}

private final class ZoomyImageViewerAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    enum Mode { case presenting, dismissing }
    private let mode: Mode
    private let sourceAnchor: ZoomySourceAnchor
    private let sourceCornerRadius: CGFloat
    private let image: UIImage?
    private let imageAspectRatio: CGFloat?
    private let initialDismissTranslation: CGSize
    private let initialDismissScale, initialDismissBackgroundOpacity: CGFloat
    init(
        mode: Mode, sourceAnchor: ZoomySourceAnchor, sourceCornerRadius: CGFloat, image: UIImage?,
        imageAspectRatio: CGFloat?, initialDismissTranslation: CGSize = .zero, initialDismissScale: CGFloat = 1,
        initialDismissBackgroundOpacity: CGFloat = 1
    ) {
        self.mode = mode
        self.sourceAnchor = sourceAnchor
        self.sourceCornerRadius = sourceCornerRadius
        self.image = image
        self.imageAspectRatio = imageAspectRatio
        self.initialDismissTranslation = initialDismissTranslation
        self.initialDismissScale = initialDismissScale
        self.initialDismissBackgroundOpacity = initialDismissBackgroundOpacity
    }
    func transitionDuration(using _: UIViewControllerContextTransitioning?) -> TimeInterval {
        mode == .presenting ? 0.34 : 0.28
    }
    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        let container = transitionContext.containerView
        guard let image else {
            animateFadeTransition(using: transitionContext)
            return
        }
        switch mode {
        case .presenting:
            guard sourceAnchor.frame(in: container) != nil else {
                animateFadeTransition(using: transitionContext)
                return
            }
            animatePresenting(using: transitionContext, image: image)
        case .dismissing: animateDismissing(using: transitionContext, image: image)
        }
    }
    private func animatePresenting(using transitionContext: UIViewControllerContextTransitioning, image: UIImage) {
        guard let toView = transitionContext.view(forKey: .to),
            let toViewController = transitionContext.viewController(forKey: .to)
        else {
            transitionContext.completeTransition(false)
            return
        }
        let container = transitionContext.containerView
        toView.frame = transitionContext.finalFrame(for: toViewController)
        toView.alpha = 0
        container.addSubview(toView)
        toView.layoutIfNeeded()
        let backgroundView = makeBackgroundView(in: container, alpha: 0)
        let imageView = transitionImageView(image: image)
        imageView.frame =
            sourceAnchor.frame(in: container)
            ?? CGRect(x: container.bounds.midX - 1, y: container.bounds.midY - 1, width: 2, height: 2)
        imageView.layer.cornerRadius = sourceCornerRadius
        container.addSubview(backgroundView)
        container.addSubview(imageView)
        let endFrame = viewerFrame(for: image, in: container.bounds)
        let animator = UIViewPropertyAnimator(
            duration: transitionDuration(using: transitionContext), dampingRatio: 0.86
        ) {
            backgroundView.alpha = 1
            imageView.frame = endFrame
            imageView.layer.cornerRadius = 0
        }
        animator.addCompletion { position in
            let completed = position == .end && !transitionContext.transitionWasCancelled
            toView.alpha = completed ? 1 : 0
            backgroundView.removeFromSuperview()
            imageView.removeFromSuperview()
            transitionContext.completeTransition(completed)
        }
        animator.startAnimation()
    }
    private func animateDismissing(using transitionContext: UIViewControllerContextTransitioning, image: UIImage) {
        guard let fromView = transitionContext.view(forKey: .from) else {
            transitionContext.completeTransition(false)
            return
        }
        let container = transitionContext.containerView
        let backgroundView = makeBackgroundView(in: container, alpha: min(max(initialDismissBackgroundOpacity, 0), 1))
        let imageView = transitionImageView(image: image)
        let startFrame = scaledFrame(viewerFrame(for: image, in: container.bounds), scale: initialDismissScale)
            .offsetBy(dx: initialDismissTranslation.width, dy: initialDismissTranslation.height)
        imageView.frame = startFrame
        container.addSubview(backgroundView)
        container.addSubview(imageView)
        fromView.alpha = 0
        let resolvedEndFrame = sourceAnchor.frame(in: container)
        let endFrame = resolvedEndFrame ?? startFrame.insetBy(dx: startFrame.width * 0.07, dy: startFrame.height * 0.07)
        let animator = UIViewPropertyAnimator(
            duration: transitionDuration(using: transitionContext), dampingRatio: 0.90
        ) {
            backgroundView.alpha = 0
            imageView.frame = endFrame
            if resolvedEndFrame != nil {
                imageView.layer.cornerRadius = self.sourceCornerRadius
            } else {
                imageView.alpha = 0
            }
        }
        animator.addCompletion { position in
            let completed = position == .end && !transitionContext.transitionWasCancelled
            if completed { fromView.removeFromSuperview() } else { fromView.alpha = 1 }
            backgroundView.removeFromSuperview()
            imageView.removeFromSuperview()
            transitionContext.completeTransition(completed)
        }
        animator.startAnimation()
    }
    private func animateFadeTransition(using transitionContext: UIViewControllerContextTransitioning) {
        let container = transitionContext.containerView
        let isPresenting = mode == .presenting
        guard let targetView = transitionContext.view(forKey: isPresenting ? .to : .from) else {
            transitionContext.completeTransition(false)
            return
        }
        if isPresenting {
            targetView.frame = container.bounds
            targetView.alpha = 0
            container.addSubview(targetView)
        }
        UIView.animate(withDuration: transitionDuration(using: transitionContext)) {
            targetView.alpha = isPresenting ? 1 : 0
        } completion: { finished in
            if !isPresenting { targetView.removeFromSuperview() }
            transitionContext.completeTransition(finished && !transitionContext.transitionWasCancelled)
        }
    }
    private func makeBackgroundView(in container: UIView, alpha: CGFloat) -> UIView {
        let view = UIView(frame: container.bounds)
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
        view.alpha = alpha
        return view
    }
    private func transitionImageView(image: UIImage) -> UIImageView {
        let imageView = UIImageView(image: image)
        imageView.backgroundColor = .clear
        imageView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.layer.cornerCurve = .continuous
        return imageView
    }
    private func viewerFrame(for image: UIImage, in bounds: CGRect) -> CGRect {
        let ratio: CGFloat? = {
            if let imageAspectRatio, imageAspectRatio > 0 { return imageAspectRatio }
            return (image.size.width > 0 && image.size.height > 0) ? image.size.width / image.size.height : nil
        }()
        if let ratio, ZoomyViewerImageSizing.usesLongImageScrolling(widthToHeightAspectRatio: ratio) {
            return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.width / ratio).integral
        }
        guard image.size.width > 0, image.size.height > 0 else { return bounds }
        let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return CGRect(
            x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height
        ).integral
    }
    private func scaledFrame(_ frame: CGRect, scale: CGFloat) -> CGRect {
        let clamped = min(max(scale, 0.1), 1)
        let size = CGSize(width: frame.width * clamped, height: frame.height * clamped)
        return CGRect(
            x: frame.midX - size.width * 0.5, y: frame.midY - size.height * 0.5, width: size.width, height: size.height)
    }
}
