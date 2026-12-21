import os
import SwiftUI
import UIKit

enum DynamicTextLineBreakStyle {
    static func attributedString(for text: String, lineLimit: Int?, lineSpacing: CGFloat = 0) -> AttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = lineBreakMode(for: text, lineLimit: lineLimit)
        paragraphStyle.alignment = .natural
        paragraphStyle.hyphenationFactor = 0
        paragraphStyle.lineSpacing = lineSpacing
        paragraphStyle.lineBreakStrategy = lineBreakStrategy(for: text)
        return AttributedString(NSAttributedString(string: text, attributes: [.paragraphStyle: paragraphStyle]))
    }
    static func lineBreakMode(for text: String, lineLimit: Int?) -> NSLineBreakMode {
        guard lineLimit != 1 else { return .byTruncatingTail }
        return text.prefersCharacterWrappingForCJKText ? .byCharWrapping : .byWordWrapping
    }
    static func lineBreakStrategy(for text: String) -> NSParagraphStyle.LineBreakStrategy {
        text.prefersCharacterWrappingForCJKText ? NSParagraphStyle.LineBreakStrategy() : .standard
    }
}

extension View {
    @ViewBuilder func dynamicCopyableText(_ text: String?, onCopied: (() -> Void)? = nil) -> some View {
        if let copyText = text?.trimmingCharacters(in: .whitespacesAndNewlines), !copyText.isEmpty {
            contextMenu {
                Button {
                    UIPasteboard.general.string = copyText
                    Haptics.success()
                    AccessibilityNotification.Announcement("已复制正文").post()
                    onCopied?()
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
            }
        } else {
            self
        }
    }
}

// MARK: - Attributed Text Input

struct DynamicAttributedTextInput: Equatable {
    let segments: [DynamicTextSegment]
    let baseFont: UIFont
    let textColor: UIColor
    let emoteSize: CGFloat
    let maxLines: Int?
    let typographyRole: AppTypography.Role?
    let lineSpacing: CGFloat
    static let feedBodyFont = FeedTypography.bodyUIFont
    init(
        segments: [DynamicTextSegment], baseFont: UIFont, textColor: UIColor, emoteSize: CGFloat, maxLines: Int?,
        typographyRole: AppTypography.Role?, lineSpacing: CGFloat = 0
    ) {
        self.segments = segments
        self.baseFont = baseFont
        self.textColor = textColor
        self.emoteSize = emoteSize
        self.maxLines = maxLines
        self.typographyRole = typographyRole
        self.lineSpacing = lineSpacing
    }
    static func dynamicFeedBody(segments: [DynamicTextSegment], emoteSize: CGFloat, maxLines: Int?)
        -> DynamicAttributedTextInput
    {
        DynamicAttributedTextInput(
            segments: segments.isEmpty ? [.text(" ")] : segments, baseFont: Self.feedBodyFont, textColor: .label,
            emoteSize: emoteSize, maxLines: maxLines, typographyRole: .dynamicBody,
            lineSpacing: FeedTypography.bodyLineSpacing)
    }
    static func == (lhs: DynamicAttributedTextInput, rhs: DynamicAttributedTextInput) -> Bool {
        lhs.segments == rhs.segments && lhs.baseFont.fontName == rhs.baseFont.fontName
            && lhs.baseFont.pointSize == rhs.baseFont.pointSize && lhs.textColor == rhs.textColor
            && lhs.emoteSize == rhs.emoteSize && lhs.maxLines == rhs.maxLines
            && lhs.typographyRole == rhs.typographyRole && lhs.lineSpacing == rhs.lineSpacing
    }
    var cacheKey: String {
        let segSep = "\u{1f}"
        let fieldSep = "\u{1e}"
        var result = String()
        result.reserveCapacity(segments.count * 24 + 96)
        for (index, segment) in segments.enumerated() {
            if index > 0 { result.append(segSep) }
            switch segment {
            case .text(let text):
                result.append("t:")
                result.append(text)
            case .emoji(let text, let url):
                result.append("e:")
                result.append(text)
                result.append(":")
                if let url { result.append(url) }
            case .link(let text, let url):
                result.append("l:")
                result.append(text)
                result.append(":")
                result.append(url)
            case .mention(let text, let mid, let url):
                result.append("m:")
                result.append(text)
                result.append(":")
                if let mid { result.append(String(mid)) }
                result.append(":")
                if let url { result.append(url) }
            }
        }
        result.append(fieldSep)
        result.append(baseFont.fontName)
        result.append(fieldSep)
        result.append(String(Double(baseFont.pointSize)))
        result.append(fieldSep)
        result.append(textColor.rgbaCacheKey)
        result.append(fieldSep)
        result.append(String(Double(emoteSize)))
        result.append(fieldSep)
        result.append(String(maxLines ?? -1))
        result.append(fieldSep)
        if let typographyRole { result.append(typographyRole.rawValue) }
        result.append(fieldSep)
        result.append(String(Double(lineSpacing)))
        return result
    }
    func resolvingTypography(contentSizeCategory: UIContentSizeCategory) -> DynamicAttributedTextInput {
        guard let typographyRole else { return self }
        let resolvedFont = typographyRole.uiFont(contentSizeCategory: contentSizeCategory)
        return DynamicAttributedTextInput(
            segments: segments, baseFont: resolvedFont, textColor: textColor,
            emoteSize: emoteSize * resolvedFont.pointSize / typographyRole.pointSize, maxLines: maxLines,
            typographyRole: typographyRole, lineSpacing: lineSpacing)
    }
    func replacingLineSpacing(_ lineSpacing: CGFloat) -> DynamicAttributedTextInput {
        DynamicAttributedTextInput(
            segments: segments, baseFont: baseFont, textColor: textColor, emoteSize: emoteSize, maxLines: maxLines,
            typographyRole: typographyRole, lineSpacing: lineSpacing)
    }
    var nativePlainText: String? {
        var text = ""
        for segment in segments {
            guard case .text(let value) = segment else { return nil }
            text += value
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
    func nativeSwiftUIFont() -> Font {
        if let typographyRole { return typographyRole.nativeFont() }
        let weight: Font.Weight = baseFont.fontDescriptor.symbolicTraits.contains(.traitBold) ? .semibold : .regular
        return .system(size: baseFont.pointSize, weight: weight)
    }
    func nativeAttributedPlainText(_ text: String) -> AttributedString {
        DynamicTextLineBreakStyle.attributedString(for: text, lineLimit: maxLines, lineSpacing: lineSpacing)
    }
    private final class LineOverflowLRUCache {
        private final class Node {
            let key: String
            var value: Bool
            var prev: Node?
            var next: Node?
            init(key: String, value: Bool) {
                self.key = key
                self.value = value
            }
        }
        private struct State {
            var nodesByKey: [String: Node] = [:]
            var head: Node?
            var tail: Node?
        }
        private let countLimit: Int
        private let state = OSAllocatedUnfairLock(initialState: State())
        init(countLimit: Int) { self.countLimit = max(1, countLimit) }
        func value(forKey key: String) -> Bool? {
            state.withLock { s in
                guard let node = s.nodesByKey[key] else { return nil }
                Self.moveToHead(node, state: &s)
                return node.value
            }
        }
        func setValue(_ value: Bool, forKey key: String) {
            state.withLock { s in
                if let existing = s.nodesByKey[key] {
                    existing.value = value
                    Self.moveToHead(existing, state: &s)
                    return
                }
                let node = Node(key: key, value: value)
                s.nodesByKey[key] = node
                Self.insertAtHead(node, state: &s)
                while s.nodesByKey.count > countLimit, let oldest = s.tail, oldest !== s.head {
                    Self.remove(oldest, state: &s)
                }
            }
        }
        func removeAll() {
            state.withLock { s in
                s.nodesByKey.removeAll(keepingCapacity: false)
                s.head = nil
                s.tail = nil
            }
        }
        private static func insertAtHead(_ node: Node, state: inout State) {
            node.prev = nil
            node.next = state.head
            state.head?.prev = node
            state.head = node
            if state.tail == nil { state.tail = node }
        }
        private static func moveToHead(_ node: Node, state: inout State) {
            guard state.head !== node else { return }
            if node === state.tail { state.tail = node.prev }
            node.prev?.next = node.next
            node.next?.prev = node.prev
            node.prev = nil
            node.next = state.head
            state.head?.prev = node
            state.head = node
            if state.tail == nil { state.tail = node }
        }
        private static func remove(_ node: Node, state: inout State) {
            state.nodesByKey.removeValue(forKey: node.key)
            if node === state.head { state.head = node.next }
            if node === state.tail { state.tail = node.prev }
            node.prev?.next = node.next
            node.next?.prev = node.prev
            node.prev = nil
            node.next = nil
        }
    }
    private static let lineOverflowCache = LineOverflowLRUCache(countLimit: 512)
    static func clearLineOverflowCache() {
        lineOverflowCache.removeAll()
    }
    static func lineOverflowCacheKey(inputKey: String, width: CGFloat, maxLines: Int) -> String {
        "\(inputKey)|w=\(Int(width.rounded()))|m=\(maxLines)"
    }
    static func inlinePreviewCacheKey(inputKey: String, width: CGFloat, maxLines: Int, tintKey: String) -> String {
        "dyn-exp|\(inputKey)|w=\(Int(width.rounded()))|m=\(maxLines)|t=\(tintKey)"
    }
    static func cachedLineOverflow(forInputKey inputKey: String, width: CGFloat, maxLines: Int) -> Bool? {
        guard maxLines > 0, width.isFinite, width > 1 else { return nil }
        return lineOverflowCache.value(forKey: lineOverflowCacheKey(inputKey: inputKey, width: width, maxLines: maxLines))
    }
    static func recordLineOverflow(_ exceeds: Bool, forInputKey inputKey: String, width: CGFloat, maxLines: Int) {
        guard maxLines > 0, width.isFinite, width > 1 else { return }
        lineOverflowCache.setValue(exceeds, forKey: lineOverflowCacheKey(inputKey: inputKey, width: width, maxLines: maxLines))
    }
    private static func canSkipTextKitForSingleLine(_ attributed: NSAttributedString, fittingWidth width: CGFloat) -> Bool {
        let rawString = attributed.string
        for scalar in rawString.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x2028 || v == 0x2029 || v == 0xFFFC {
                return false
            }
        }
        return attributed.size().width <= width - 2
    }
    func exceedsMaximumLineCount(fittingWidth width: CGFloat) -> Bool {
        guard let maxLines, maxLines > 0, width.isFinite, width > 1 else { return false }
        let inputKey = cacheKey
        let overflowKey = Self.lineOverflowCacheKey(inputKey: inputKey, width: width, maxLines: maxLines)
        if let cached = Self.lineOverflowCache.value(forKey: overflowKey) { return cached }
        let attributed: NSAttributedString
        let canCacheResult: Bool
        if let cachedRender = DynamicAttributedTextLabel.cachedRenderResult(for: inputKey) {
            attributed = cachedRender.attributedString
            canCacheResult = cachedRender.missingImageURLs.isEmpty
        } else {
            let rendered = render()
            attributed = rendered.attributedString
            canCacheResult = rendered.missingImageURLs.isEmpty
            if canCacheResult {
                DynamicAttributedTextLabel.storeCachedRenderResult(
                    DynamicAttributedTextRenderResult(
                        key: inputKey + "|", attributedString: rendered.attributedString, missingImageURLs: [],
                        overflowCacheKey: inputKey),
                    for: inputKey)
            }
        }
        if Self.canSkipTextKitForSingleLine(attributed, fittingWidth: width) {
            if canCacheResult {
                Self.lineOverflowCache.setValue(false, forKey: overflowKey)
            }
            return false
        }
        let textStorage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.lineBreakMode = lineBreakMode
        textContainer.maximumNumberOfLines = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        var lineCount = 0
        var glyphIndex = glyphRange.location
        let glyphRangeEnd = NSMaxRange(glyphRange)
        var exceeds = false
        while glyphIndex < glyphRangeEnd {
            var lineRange = NSRange()
            layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &lineRange)
            guard lineRange.length > 0 else { break }
            lineCount += 1
            if lineCount > maxLines {
                exceeds = true
                break
            }
            glyphIndex = NSMaxRange(lineRange)
        }
        if canCacheResult {
            Self.lineOverflowCache.setValue(exceeds, forKey: overflowKey)
        }
        return exceeds
    }
    func render() -> (attributedString: NSAttributedString, missingImageURLs: [URL]) {
        let result = NSMutableAttributedString()
        var missingImageURLs = [URL]()
        for segment in segments {
            switch segment {
            case .text(let text): result.append(attributedText(text))
            case .emoji(let text, let url):
                result.append(emoteAttachment(for: text, urlString: url, missingImageURLs: &missingImageURLs))
            case .link(let title, let rawURL):
                if let normalized = AppLinkRouter.normalizedHTTPURLString(rawURL), let url = URL(string: normalized) {
                    result.append(BiliMentionTextRenderer.linkAttributedString(title: title, url: url, font: baseFont))
                } else {
                    result.append(attributedText(title))
                }
            case .mention(let text, let mid, let url):
                let mention = BiliMention(text: text, mid: mid, url: url)
                result.append(
                    BiliMentionTextRenderer.attributedString(
                        for: text, baseColor: textColor, font: baseFont, mentions: [mention].compactMap { $0 }))
            }
        }
        if result.length == 0 { result.append(attributedText(" ")) }
        let style = NSMutableParagraphStyle()
        let lineHeight = baseFont.lineHeight + max(lineSpacing, 0)
        style.minimumLineHeight = lineHeight
        style.maximumLineHeight = lineHeight
        style.paragraphSpacing = 0
        style.paragraphSpacingBefore = 0
        style.lineBreakMode = lineBreakMode
        style.lineBreakStrategy = lineBreakStrategy
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
        return (result, Array(Set(missingImageURLs)))
    }
    var lineBreakMode: NSLineBreakMode {
        plainTextForLineBreaking.prefersCharacterWrappingForCJKText ? .byCharWrapping : .byWordWrapping
    }
    var lineBreakStrategy: NSParagraphStyle.LineBreakStrategy {
        plainTextForLineBreaking.prefersCharacterWrappingForCJKText ? [] : .standard
    }
    private var plainTextForLineBreaking: String {
        segments.map {
            switch $0 {
            case .text(let t), .emoji(let t, _), .link(let t, _), .mention(let t, _, _): t
            }
        }.joined()
    }
    private func attributedText(_ text: String) -> NSAttributedString {
        BiliMentionTextRenderer.attributedString(for: text, baseColor: textColor, font: baseFont, mentions: [])
    }
    private func emoteAttachment(for token: String, urlString: String?, missingImageURLs: inout [URL])
        -> NSAttributedString
    {
        guard let urlString, let url = URL(string: urlString) else { return attributedText(token) }
        let fontEnvelopeHeight = baseFont.ascender - baseFont.descender
        let resolvedEmoteSize = min(emoteSize, baseFont.lineHeight, fontEnvelopeHeight)
        let verticalInset = max((fontEnvelopeHeight - resolvedEmoteSize) / 2, 0)
        let attachment = NSTextAttachment()
        if let image = BiliEmoteImageStore.shared.cachedImage(for: url) {
            attachment.image = image
        } else {
            attachment.image = BiliEmoteImageStore.shared.placeholderImage(size: resolvedEmoteSize)
            missingImageURLs.append(url)
        }
        attachment.bounds = CGRect(
            x: 0, y: baseFont.descender + verticalInset, width: resolvedEmoteSize, height: resolvedEmoteSize)
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttributes(
            [.font: baseFont, .foregroundColor: textColor], range: NSRange(location: 0, length: result.length))
        return result
    }
}

// MARK: - TextKit Attributed Label

struct DynamicAttributedTextLabel: UIViewRepresentable {
    @Environment(\.appThemeTintColor) private var appTintColor
    let input: DynamicAttributedTextInput
    let preferredWidth: CGFloat?
    let onURLTap: (URL) -> Void
    let onNonLinkTap: (() -> Void)?
    let onContentLayoutChange: (() -> Void)?
    let onExpand: (() -> Void)?
    private static let sharedRenderCache = DynamicAttributedTextRenderCache()
    static func cachedRenderResult(for key: String) -> DynamicAttributedTextRenderResult? {
        sharedRenderCache.result(for: key)
    }
    static func storeCachedRenderResult(_ result: DynamicAttributedTextRenderResult, for key: String) {
        sharedRenderCache.set(result, for: key)
    }
    static func clearRenderCache() {
        sharedRenderCache.clear()
        DynamicAttributedTextInput.clearLineOverflowCache()
        InlineTextExpansion.clearCache()
    }
    init(
        input: DynamicAttributedTextInput, preferredWidth: CGFloat?, onURLTap: @escaping (URL) -> Void,
        onNonLinkTap: (() -> Void)?, onContentLayoutChange: (() -> Void)? = nil, onExpand: (() -> Void)? = nil
    ) {
        self.input = input
        self.preferredWidth = preferredWidth
        self.onURLTap = onURLTap
        self.onNonLinkTap = onNonLinkTap
        self.onContentLayoutChange = onContentLayoutChange
        self.onExpand = onExpand
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> DynamicTextKitAttributedLabel {
        let label = DynamicTextKitAttributedLabel()
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .vertical)
        return label
    }
    func updateUIView(_ label: DynamicTextKitAttributedLabel, context: Context) {
        label.onLinkTap = onURLTap
        label.onNonLinkTap = onNonLinkTap
        label.onContentLayoutChange = onContentLayoutChange
        label.onExpand = onExpand
        label.expansionTint = UIColor(appTintColor)
        label.numberOfLines = input.maxLines ?? 0
        label.lineBreakMode = input.lineBreakMode
        let renderResult = context.coordinator.render(input)
        if context.coordinator.appliedRenderKey != renderResult.key {
            label.attributedText = renderResult.attributedString
            label.overflowInputKey = renderResult.overflowCacheKey
            label.invalidateIntrinsicContentSize()
            context.coordinator.appliedRenderKey = renderResult.key
        } else if label.overflowInputKey != renderResult.overflowCacheKey {
            label.overflowInputKey = renderResult.overflowCacheKey
        }
        context.coordinator.currentInput = input
        context.coordinator.loadMissingImages(renderResult.missingImageURLs, into: label)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DynamicTextKitAttributedLabel, context: Context) -> CGSize?
    {
        guard
            let width = context.coordinator.measuredWidth(
                proposedWidth: proposal.width, preferredWidth: preferredWidth, boundsWidth: uiView.bounds.width)
        else {
            context.coordinator.lastMeasuredWidth = nil
            return nil
        }
        context.coordinator.lastMeasuredWidth = width
        return uiView.measuredSize(fittingWidth: width)
    }
    final class Coordinator {
        var currentInput: DynamicAttributedTextInput?
        var appliedRenderKey: String?
        var lastMeasuredWidth: CGFloat?
        private var cachedInputKey: String?
        private var cachedRenderResult: DynamicAttributedTextRenderResult?
        private var imageTasks: [URL: Task<Void, Never>] = [:]
        func measuredWidth(proposedWidth: CGFloat?, preferredWidth: CGFloat?, boundsWidth: CGFloat) -> CGFloat? {
            let valid: (CGFloat?) -> CGFloat? = { ($0?.isFinite == true && ($0 ?? 0) > 1) ? $0 : nil }
            let preferred = valid(preferredWidth)
            let proposed = valid(proposedWidth)
            if let preferred { return ceil(max(preferred, proposed ?? 0)) }
            if let proposed { return ceil(proposed) }
            if let bounds = valid(boundsWidth) { return ceil(bounds) }
            return valid(lastMeasuredWidth).map(ceil)
        }
        func render(_ input: DynamicAttributedTextInput) -> DynamicAttributedTextRenderResult {
            let inputKey = input.cacheKey
            if cachedInputKey == inputKey, let cachedRenderResult { return cachedRenderResult }
            if let result = DynamicAttributedTextLabel.sharedRenderCache.result(for: inputKey) {
                cachedInputKey = inputKey
                cachedRenderResult = result
                return result
            }
            let result = input.render()
            let missingSuffix =
                result.missingImageURLs.isEmpty
                ? "" : result.missingImageURLs.map(\.absoluteString).sorted().joined(separator: ",")
            let renderResult = DynamicAttributedTextRenderResult(
                key: inputKey + "|" + missingSuffix,
                attributedString: result.attributedString, missingImageURLs: result.missingImageURLs,
                overflowCacheKey: result.missingImageURLs.isEmpty ? inputKey : nil)
            if result.missingImageURLs.isEmpty {
                DynamicAttributedTextLabel.sharedRenderCache.set(renderResult, for: inputKey)
            }
            cachedInputKey = inputKey
            cachedRenderResult = renderResult
            return renderResult
        }
        func loadMissingImages(_ urls: [URL], into label: DynamicTextKitAttributedLabel) {
            let needed = Set(urls)
            for (url, task) in imageTasks where !needed.contains(url) {
                task.cancel()
                imageTasks[url] = nil
            }
            for url in urls where imageTasks[url] == nil {
                imageTasks[url] = Task { [weak self, weak label] in
                    _ = await BiliEmoteImageStore.shared.image(for: url)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard !Task.isCancelled, let self else { return }
                        self.imageTasks[url] = nil
                        guard let label, let currentInput = self.currentInput else { return }
                        self.cachedInputKey = nil
                        let renderResult = self.render(currentInput)
                        if renderResult.missingImageURLs.isEmpty {
                            DynamicAttributedTextLabel.sharedRenderCache.set(renderResult, for: currentInput.cacheKey)
                        }
                        self.appliedRenderKey = renderResult.key
                        label.attributedText = renderResult.attributedString
                        label.overflowInputKey = renderResult.overflowCacheKey
                        label.invalidateIntrinsicContentSize()
                        label.onContentLayoutChange?()
                    }
                }
            }
        }
        deinit { imageTasks.values.forEach { $0.cancel() } }
    }
}

final class DynamicTextKitAttributedLabel: UIView {
    var attributedText: NSAttributedString? {
        didSet {
            overflowInputKey = nil
            sourceRevision &+= 1
            appliedPreviewSignature = nil
            didApplyPreviewText = false
            textStorage.setAttributedString(attributedText ?? NSAttributedString())
            accessibilityLabel = attributedText?.string
            invalidateIntrinsicContentSize()
            setNeedsLayout()
            setNeedsDisplay()
        }
    }
    var overflowInputKey: String?
    private(set) var debugPreviewComputeCount = 0
    var numberOfLines = 0 {
        didSet {
            guard oldValue != numberOfLines else { return }
            appliedPreviewSignature = nil
            invalidateIntrinsicContentSize()
            setNeedsLayout()
            setNeedsDisplay()
        }
    }
    var lineBreakMode: NSLineBreakMode = .byWordWrapping {
        didSet {
            guard oldValue != lineBreakMode else { return }
            invalidateIntrinsicContentSize()
            setNeedsDisplay()
        }
    }
    var onLinkTap: ((URL) -> Void)?
    var onNonLinkTap: (() -> Void)?
    var onContentLayoutChange: (() -> Void)?
    var onExpand: (() -> Void)? {
        didSet {
            let wasEnabled = oldValue != nil
            let isEnabled = onExpand != nil
            if wasEnabled != isEnabled {
                appliedPreviewSignature = nil
                if !isEnabled {
                    expandButton?.isHidden = true
                    isAccessibilityElement = true
                    accessibilityElements = nil
                    if didApplyPreviewText {
                        didApplyPreviewText = false
                        textStorage.setAttributedString(attributedText ?? NSAttributedString())
                        accessibilityLabel = attributedText?.string
                    }
                }
                invalidateIntrinsicContentSize()
                setNeedsLayout()
                setNeedsDisplay()
            }
        }
    }
    var expansionTint: UIColor = .systemBlue {
        didSet {
            let newKey = expansionTint.rgbaCacheKey
            if expansionTintKey != newKey {
                expansionTintKey = newKey
                appliedPreviewSignature = nil
                setNeedsLayout()
                setNeedsDisplay()
            }
        }
    }
    private struct PreviewSignature: Equatable {
        let sourceRevision: UInt64
        let width: CGFloat
        let lineLimit: Int
        let tintKey: String
    }
    private var sourceRevision: UInt64 = 0
    private var expansionTintKey: String = UIColor.systemBlue.rgbaCacheKey
    private var appliedPreviewSignature: PreviewSignature?
    private var didApplyPreviewText = false
    private lazy var accessibleBody = UIAccessibilityElement(accessibilityContainer: self)
    private var expandButton: UIButton?
    private let textStorage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: .zero)
    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }
    private func setup() {
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        isUserInteractionEnabled = true
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        recognizer.cancelsTouchesInView = false
        addGestureRecognizer(recognizer)
    }
    private func makeExpandButton() -> UIButton {
        let button = UIButton(type: .custom)
        button.accessibilityLabel = InlineTextExpansion.title
        button.addAction(UIAction { [weak self] _ in self?.onExpand?() }, for: .touchUpInside)
        addSubview(button)
        expandButton = button
        return button
    }
    override var intrinsicContentSize: CGSize {
        guard bounds.width > 1 else { return CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric) }
        return measuredSize(fittingWidth: bounds.width)
    }
    override func draw(_ rect: CGRect) {
        super.draw(rect)
        guard textStorage.length > 0, bounds.width > 1 else { return }
        configureTextContainer(size: bounds.size)
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        layoutManager.drawBackground(forGlyphRange: glyphRange, at: .zero)
        layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard onExpand != nil || didApplyPreviewText || appliedPreviewSignature != nil else { return }
        configureTextContainer(size: bounds.size)
        var buttonFrame: CGRect?
        textStorage.enumerateAttribute(.biliMentionURL, in: NSRange(location: 0, length: textStorage.length)) {
            value, range, stop in
            guard value as? URL == InlineTextExpansion.link else { return }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            buttonFrame = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            stop.pointee = true
        }
        isAccessibilityElement = buttonFrame == nil
        if let buttonFrame {
            let button = expandButton ?? makeExpandButton()
            button.isHidden = false
            button.frame = buttonFrame.insetBy(dx: -3, dy: -2)
            accessibleBody.accessibilityLabel = textStorage.string
            accessibleBody.accessibilityTraits = .staticText
            accessibleBody.accessibilityFrameInContainerSpace = bounds
            accessibilityElements = [accessibleBody, button]
        } else {
            expandButton?.isHidden = true
            accessibilityElements = nil
        }
    }
    func measuredSize(fittingWidth width: CGFloat) -> CGSize {
        guard width.isFinite, width > 1, textStorage.length > 0 else {
            return CGSize(width: max(ceil(width), 0), height: 0)
        }
        configureTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        layoutManager.ensureLayout(for: textContainer)
        let usedRect = layoutManager.usedRect(for: textContainer)
        return CGSize(width: ceil(width), height: ceil(measuredHeight(usedRect: usedRect)))
    }
    private func configureTextContainer(size: CGSize) {
        if let attributedText, onExpand != nil, numberOfLines > 0, size.width.isFinite, size.width > 1 {
            let signature = PreviewSignature(
                sourceRevision: sourceRevision, width: size.width, lineLimit: numberOfLines, tintKey: expansionTintKey)
            if appliedPreviewSignature != signature {
                appliedPreviewSignature = signature
                let cacheKey = overflowInputKey.map {
                    DynamicAttributedTextInput.inlinePreviewCacheKey(
                        inputKey: $0, width: size.width, maxLines: numberOfLines, tintKey: expansionTintKey)
                }
                let preview = InlineTextExpansion.preview(
                    attributedText, width: size.width, lineLimit: numberOfLines, tint: expansionTint,
                    cacheKey: cacheKey)
                if let overflowInputKey {
                    DynamicAttributedTextInput.recordLineOverflow(
                        preview != nil, forInputKey: overflowInputKey, width: size.width, maxLines: numberOfLines)
                }
                didApplyPreviewText = preview != nil
                textStorage.setAttributedString(preview ?? attributedText)
                accessibilityLabel = textStorage.string
                debugPreviewComputeCount &+= 1
            }
        } else if didApplyPreviewText {
            didApplyPreviewText = false
            appliedPreviewSignature = nil
            textStorage.setAttributedString(attributedText ?? NSAttributedString())
            accessibilityLabel = attributedText?.string
        }
        textContainer.size = CGSize(width: max(size.width, 0), height: max(size.height, 0))
        textContainer.maximumNumberOfLines = numberOfLines
        textContainer.lineBreakMode = lineBreakMode
    }
    private func measuredHeight(usedRect: CGRect) -> CGFloat {
        guard numberOfLines > 0 else { return usedRect.height }
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        var lineCount = 0
        var visibleBottom = usedRect.minY
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { rect, _, _, _, stop in
            lineCount += 1
            if lineCount <= self.numberOfLines {
                visibleBottom = max(visibleBottom, rect.maxY)
            } else {
                stop.pointee = true
            }
        }
        return lineCount > numberOfLines ? max(visibleBottom - usedRect.minY, 0) : usedRect.height
    }
    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = recognizer.location(in: self)
        if let expandButton, !expandButton.isHidden, expandButton.frame.contains(point) { return }
        handleTap(at: point)
    }
    func handleTap(at point: CGPoint) {
        guard let characterIndex = characterIndex(at: point), characterIndex >= 0, characterIndex < textStorage.length
        else {
            onNonLinkTap?()
            return
        }
        let attribute = textStorage.attribute(.biliMentionURL, at: characterIndex, effectiveRange: nil)
        let url = (attribute as? URL) ?? (attribute as? String).flatMap(URL.init(string:))
        if let url, let onLinkTap { onLinkTap(url) } else { onNonLinkTap?() }
    }
    private func characterIndex(at point: CGPoint) -> Int? {
        guard textStorage.length > 0, bounds.width > 1 else { return nil }
        configureTextContainer(size: bounds.size)
        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.usedRect(for: textContainer).insetBy(dx: -8, dy: -8).contains(point) else { return nil }
        let glyphIndex = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        guard glyphRect.insetBy(dx: -10, dy: -8).contains(point) else { return nil }
        return layoutManager.characterIndexForGlyph(at: glyphIndex)
    }
}

private final class DynamicAttributedTextRenderCache {
    private final class Entry {
        let result: DynamicAttributedTextRenderResult
        let memoryCost: Int
        init(_ result: DynamicAttributedTextRenderResult) {
            self.result = result
            self.memoryCost = max(result.attributedString.length * 32, 64)
        }
    }
    private let cache = NSCache<NSString, Entry>()
    init() {
        cache.countLimit = 480
        cache.totalCostLimit = 16 * 1024 * 1024
    }
    func result(for key: String) -> DynamicAttributedTextRenderResult? { cache.object(forKey: key as NSString)?.result }
    func set(_ result: DynamicAttributedTextRenderResult, for key: String) {
        let entry = Entry(result)
        cache.setObject(entry, forKey: key as NSString, cost: entry.memoryCost)
    }
    func clear() { cache.removeAllObjects() }
}

struct DynamicAttributedTextRenderResult {
    let key: String
    let attributedString: NSAttributedString
    let missingImageURLs: [URL]
    var overflowCacheKey: String? = nil
}

// MARK: - SwiftUI Rich Text & Collapsible Feed Text

struct DynamicRichTextView: View {
    private let textInput: DynamicAttributedTextInput
    let preferredWidth: CGFloat?
    let onNonLinkTap: (() -> Void)?
    let usesTextKitLayout: Bool
    let onContentLayoutChange: (() -> Void)?
    let onExpand: (() -> Void)?
    @Environment(\.openAppURLAction) private var openAppURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    init(
        input: DynamicAttributedTextInput, preferredWidth: CGFloat? = nil, onNonLinkTap: (() -> Void)? = nil,
        usesTextKitLayout: Bool = false, onContentLayoutChange: (() -> Void)? = nil, onExpand: (() -> Void)? = nil
    ) {
        self.textInput = input
        self.preferredWidth = preferredWidth
        self.onNonLinkTap = onNonLinkTap
        self.usesTextKitLayout = usesTextKitLayout
        self.onContentLayoutChange = onContentLayoutChange
        self.onExpand = onExpand
    }
    var body: some View {
        let input = textInput.resolvingTypography(contentSizeCategory: dynamicTypeSize.uiContentSizeCategory)
        if let plainText = input.nativePlainText, !usesTextKitLayout {
            let appliesNativeLineSpacing = input.typographyRole == .dynamicBody
            let nativeInput = appliesNativeLineSpacing ? input.replacingLineSpacing(0) : input
            let text = Text(nativeInput.nativeAttributedPlainText(plainText)).font(input.nativeSwiftUIFont())
                .foregroundStyle(Color(input.textColor)).lineLimit(input.maxLines).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading).frame(width: preferredWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true).accessibilityLabel(plainText)
            let spacedText = Group { if appliesNativeLineSpacing { text.lineSpacing(input.lineSpacing) } else { text } }
            if let onNonLinkTap {
                spacedText.contentShape(Rectangle()).onTapGesture(perform: onNonLinkTap)
            } else {
                spacedText
            }
        } else {
            DynamicAttributedTextLabel(
                input: input, preferredWidth: preferredWidth, onURLTap: { openAppURL?($0) }, onNonLinkTap: onNonLinkTap,
                onContentLayoutChange: onContentLayoutChange, onExpand: onExpand
            ).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct DynamicFeedTextContent: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let collapsedInput, expandedInput: DynamicAttributedTextInput
    let copyText: String?
    let preferredWidth: CGFloat?
    let onOpenDetail: (() -> Void)?
    var allowsCollapsing = true
    var onCopiedText: (() -> Void)? = nil
    @Binding var isExpanded: Bool
    @State private var measuredShowsExpandButton: Bool?
    @State private var measuredTextWidth: CGFloat = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            DynamicRichTextView(
                input: allowsCollapsing && !isExpanded ? collapsedInput : expandedInput, preferredWidth: preferredWidth,
                onNonLinkTap: onOpenDetail, usesTextKitLayout: true,
                onContentLayoutChange: { updateExpansionVisibility(fittingWidth: measuredTextWidth) },
                onExpand: (allowsCollapsing && !isExpanded) ? { toggleExpanded() } : nil
            ).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true).transaction {
                $0.animation = nil
            }.dynamicCopyableText(copyText, onCopied: onCopiedText)
            if isExpanded && allowsCollapsing && measuredShowsExpandButton == true {
                Button(action: toggleExpanded) {
                    HStack(spacing: 4) {
                        Text("收起")
                        Image(systemName: "chevron.up").font(.caption2.weight(.bold))
                    }.appTypography(.action, fallback: .footnote.weight(.semibold)).foregroundStyle(appTintColor).frame(
                        maxWidth: .infinity, minHeight: 44, alignment: .leading
                    ).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.onGeometryChange(for: CGFloat.self) {
            floor($0.size.width)
        } action: { _, viewWidth in
            let textWidth = preferredWidth ?? viewWidth
            measuredTextWidth = textWidth
            updateExpansionVisibility(fittingWidth: textWidth)
        }.onChange(of: dynamicTypeSize) { _, _ in updateExpansionVisibility(fittingWidth: measuredTextWidth) }.onChange(
            of: preferredWidth
        ) { _, _ in updateExpansionVisibility(fittingWidth: measuredTextWidth) }.onChange(of: collapsedInput) { _, _ in
            updateExpansionVisibility(fittingWidth: measuredTextWidth)
        }
    }
    private func toggleExpanded() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { isExpanded.toggle() }
    }
    private func updateExpansionVisibility(fittingWidth width: CGFloat) {
        guard allowsCollapsing, width.isFinite, width > 1 else {
            measuredShowsExpandButton = nil
            return
        }
        measuredShowsExpandButton = collapsedInput.resolvingTypography(
            contentSizeCategory: dynamicTypeSize.uiContentSizeCategory
        ).exceedsMaximumLineCount(fittingWidth: width)
    }
}
