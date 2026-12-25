import SwiftUI
import UIKit

nonisolated enum DynamicSelectedUPHeaderPolicy {
    static func pinsHeaderAboveScrollContent(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        hasSelectedUP: Bool
    ) -> Bool {
        userInterfaceIdiom == .phone && hasSelectedUP
    }

    static func showsInlineHeader(
        userInterfaceIdiom: UIUserInterfaceIdiom,
        hasSelectedUP: Bool
    ) -> Bool {
        hasSelectedUP && !pinsHeaderAboveScrollContent(userInterfaceIdiom: userInterfaceIdiom, hasSelectedUP: hasSelectedUP)
    }
}

nonisolated enum DynamicFollowingRailLayoutPolicy {
    // Reserve room for two readable media cards after the rail, its divider, and feed margins.
    static let minimumReadableCardWidth: CGFloat = 280
    static let regularFeedInset: CGFloat = 20
    static let compactFeedInset: CGFloat = 16
    static let feedColumnSpacing: CGFloat = 12
    static let sidebarMinimumContainerWidth: CGFloat = sidebarStandardWidth + 1
        + 2 * minimumReadableCardWidth + feedColumnSpacing + 2 * regularFeedInset
    static let sidebarStandardWidth: CGFloat = 216
    static let sidebarAccessibilityWidth: CGFloat = 252
    static let horizontalItemWidth: CGFloat = 64
    static let horizontalAccessibilityItemWidth: CGFloat = 86
    static let horizontalAvatarDiameter: CGFloat = 46
    static let sidebarAvatarDiameter: CGFloat = 34
    static let horizontalUnreadDotDiameter: CGFloat = 10
    static let sidebarUnreadDotDiameter: CGFloat = 8.5
    static let rowMinimumHeight: CGFloat = 44
    static let paginationPrefetchThreshold = 8

    static let unreadPinkHex = "#FB7299"
    static let unreadPinkHighContrastLightHex = "#C82860"
    static let unreadPinkHighContrastDarkHex = "#FF85A8"

    static func usesSidebar(
        containerWidth: CGFloat,
        horizontalSizeClass: UserInterfaceSizeClass?,
        userInterfaceIdiom: UIUserInterfaceIdiom,
        isAccessibilitySize: Bool = false
    ) -> Bool {
        userInterfaceIdiom == .pad
            && !isAccessibilitySize
            && containerWidth >= sidebarMinimumContainerWidth
    }

    static func sidebarWidth(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? sidebarAccessibilityWidth : sidebarStandardWidth
    }

    static func horizontalItemWidth(isAccessibilitySize: Bool) -> CGFloat {
        isAccessibilitySize ? horizontalAccessibilityItemWidth : horizontalItemWidth
    }

    static func nameLineLimit(isAccessibilitySize: Bool) -> Int {
        isAccessibilitySize ? 2 : 1
    }

    static func feedContainerSize(totalSize: CGSize, usesSidebar: Bool, sidebarWidth: CGFloat) -> CGSize {
        guard usesSidebar else { return totalSize }
        let remainingWidth = max(totalSize.width - sidebarWidth - 1, 0)
        return CGSize(width: remainingWidth, height: totalSize.height)
    }

    static func unreadDotUIColor() -> UIColor {
        UIColor { traits in
            if traits.accessibilityContrast == .high {
                return traits.userInterfaceStyle == .dark
                    ? AppThemeTintColor.staticUIColor(hex: unreadPinkHighContrastDarkHex)
                    : AppThemeTintColor.staticUIColor(hex: unreadPinkHighContrastLightHex)
            }
            return AppThemeTintColor.staticUIColor(hex: unreadPinkHex)
        }
    }
}

private struct DynamicFollowingAvatarBadge: View {
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    let faceURL: String?
    let diameter: CGFloat
    let dotDiameter: CGFloat
    let isSelected: Bool
    let hasUnreadUpdate: Bool
    let dotStrokeColor: Color

    var body: some View {
        AvatarRemoteImage(urlString: faceURL, pixelSize: 96) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: diameter * 0.88))
                .foregroundStyle(.tertiary)
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay {
            Circle().stroke(
                isSelected ? appTintFillColor : Color(.separator).opacity(0.32),
                lineWidth: isSelected ? 2 : 0.75)
        }
        .overlay(alignment: .topTrailing) {
            if hasUnreadUpdate {
                Circle()
                    .fill(Color(uiColor: DynamicFollowingRailLayoutPolicy.unreadDotUIColor()))
                    .frame(width: dotDiameter, height: dotDiameter)
                    .overlay {
                        Circle().stroke(dotStrokeColor, lineWidth: 1.5)
                    }
                    .offset(x: 1, y: -1)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct DynamicOnlyVideoFilterToggle: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let isOn: Bool
    let onToggle: () -> Void
    var accessibilityID: String = "dynamic.filter.onlyVideo"
    @Environment(\.iPadDynamicCornerTreatment) private var unifiedCorners

    var body: some View {
        Button {
            Haptics.light()
            onToggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "play.rectangle.fill" : "play.rectangle")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text("仅投稿")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isOn ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background {
                let fill = isOn ? appTintFillColor : Color(.secondarySystemFill)
                if unifiedCorners {
                    RoundedRectangle(cornerRadius: DynamicFeedMediaMetrics.sidebarControlRadius, style: .continuous).fill(fill)
                } else {
                    Capsule().fill(fill)
                }
            }
            .overlay {
                if !isOn, colorSchemeContrast == .increased {
                    let border = Color(.separator).opacity(0.5)
                    if unifiedCorners {
                        RoundedRectangle(cornerRadius: DynamicFeedMediaMetrics.sidebarControlRadius, style: .continuous)
                            .strokeBorder(border, lineWidth: 1)
                    } else {
                        Capsule().strokeBorder(border, lineWidth: 1)
                    }
                }
            }
            .contentShape(Rectangle().inset(by: -8))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: true)
        .accessibilityLabel("仅看视频投稿")
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
        .accessibilityIdentifier(accessibilityID)
    }
}

struct DynamicFollowingHorizontalBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.oledPureBlackEnabled) private var oledPureBlackEnabled
    @Environment(\.openVideoOwnerRouteAction) private var openVideoOwnerRoute

    @ObservedObject var store: DynamicFollowingListStore
    let selectedUPMID: Int?
    let isAllSelected: Bool
    let layoutMode: DynamicFeedLayoutMode
    let onSelectAll: () -> Void
    let onSelectUP: (VideoOwner) -> Void
    var onlyVideoPosts: Bool = false
    var onToggleOnlyVideo: (() -> Void)? = nil

    private var selectedScrollTarget: Int {
        isAllSelected ? 0 : (selectedUPMID ?? 0)
    }

    private var dotStrokeColor: Color {
        if AppOLEDBackgroundPolicy.usesPureBlack(enabled: oledPureBlackEnabled, colorScheme: colorScheme) {
            return .black
        }
        return layoutMode == .list ? Color(.systemBackground) : Color(.systemGroupedBackground)
    }

    private var headerTitle: String {
        DynamicFollowingCountDisplayPolicy.headerTitle(
            loadedCount: store.entries.count,
            totalReported: store.totalCount,
            hasMore: store.hasMore,
            isIncompleteTermination: store.isIncompleteTermination)
    }

    var body: some View {
        let itemWidth = DynamicFollowingRailLayoutPolicy.horizontalItemWidth(
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        let lineLimit = DynamicFollowingRailLayoutPolicy.nameLineLimit(
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
        let barTransition: AnyTransition =
            reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top))

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(headerTitle)
                    .appTypography(.homeCardAuthor, fallback: .footnote.weight(.semibold))
                    .foregroundStyle(CommentPalette.authorName)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 2)

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        allDynamicsButton(itemWidth: itemWidth, lineLimit: lineLimit)
                            .id(0)

                        if store.entries.isEmpty && store.isLoadingInitial {
                            SkeletonLoadingContainer {
                                HStack(spacing: 10) {
                                    ForEach(0..<8, id: \.self) { _ in
                                        VStack(spacing: 6) {
                                            SkeletonBlock(
                                                width: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter,
                                                height: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter,
                                                shape: .circle)
                                            SkeletonBlock(width: 42, height: 10, shape: .capsule)
                                        }
                                        .frame(width: itemWidth)
                                    }
                                }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("正在加载关注列表")
                        } else if store.entries.isEmpty, store.initialErrorMessage != nil {
                            Button {
                                Haptics.light()
                                store.triggerRetryInitial()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption.weight(.bold))
                                    Text("关注列表加载失败，点按重试")
                                        .font(.footnote.weight(.medium))
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: DynamicFollowingRailLayoutPolicy.rowMinimumHeight)
                                .background(Color(.secondarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("dynamic.following.retryInitial")
                        } else {
                            ForEach(store.entries) { entry in
                                uploaderItemButton(entry, itemWidth: itemWidth, lineLimit: lineLimit)
                                    .id(entry.mid)
                                    .onAppear { store.loadMoreIfNeeded(currentMID: entry.mid) }
                            }

                            if store.isLoadingMore {
                                ProgressView()
                                    .controlSize(.small)
                                    .frame(width: 44, height: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter)
                                    .accessibilityLabel("正在加载更多关注")
                            } else if store.loadMoreErrorMessage != nil {
                                Button {
                                    Haptics.light()
                                    store.triggerRetryLoadMore()
                                } label: {
                                    VStack(spacing: 4) {
                                        Image(systemName: "arrow.clockwise")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(appTintColor)
                                            .frame(
                                                width: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter,
                                                height: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter)
                                            .background(Color(.secondarySystemFill), in: Circle())
                                        Text("重试")
                                            .appTypography(.compactAuthor, fallback: .caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(width: itemWidth)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("加载更多关注失败，点按重试")
                                .accessibilityIdentifier("dynamic.following.retryMore")
                            } else if store.hasLoadedInitialPage && store.hasMore {
                                Color.clear
                                    .frame(width: 1, height: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter)
                                    .onAppear { store.triggerLoadMore() }
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.top, 2)
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: selectedScrollTarget) { _, target in
                    scrollToSelection(target, proxy: proxy)
                }
                .onAppear {
                    if selectedScrollTarget != 0 {
                        scrollToSelection(selectedScrollTarget, proxy: proxy)
                    }
                }
            }

            if let onToggleOnlyVideo {
                HStack(spacing: 8) {
                    DynamicOnlyVideoFilterToggle(isOn: onlyVideoPosts, onToggle: onToggleOnlyVideo)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 2)
                .padding(.top, 2)
            }
        }
        .padding(.bottom, 10)
        .fixedSize(horizontal: false, vertical: true)
        .transition(barTransition)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dynamic.following.horizontalBar")
    }

    private func scrollToSelection(_ target: Int, proxy: ScrollViewProxy) {
        if target > 0 {
            store.loadMoreIfNeeded(currentMID: target)
        }
        if reduceMotion {
            proxy.scrollTo(target, anchor: .center)
        } else {
            withAnimation(.snappy(duration: 0.28)) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }

    private func allDynamicsButton(itemWidth: CGFloat, lineLimit: Int) -> some View {
        Button {
            Haptics.light()
            onSelectAll()
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(isAllSelected ? appTintFillColor : Color(.secondarySystemFill))
                        .frame(
                            width: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter,
                            height: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter)
                    Image(systemName: "sparkles")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(isAllSelected ? .white : .primary)
                }
                .overlay {
                    Circle().stroke(
                        isAllSelected ? appTintFillColor : Color(.separator).opacity(0.32),
                        lineWidth: isAllSelected ? 2 : 0.75)
                }

                Text("全部动态")
                    .appTypography(.compactAuthor, fallback: .caption2.weight(.semibold))
                    .foregroundStyle(isAllSelected ? appTintColor : .primary)
                    .lineLimit(lineLimit)
                    .multilineTextAlignment(.center)
                    .frame(width: max(itemWidth - 2, 60))
            }
            .frame(width: itemWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("全部动态")
        .accessibilityAddTraits(isAllSelected ? [.isSelected] : [])
        .accessibilityIdentifier("dynamic.following.all")
    }

    private func uploaderItemButton(
        _ entry: DynamicFollowingEntry, itemWidth: CGFloat, lineLimit: Int
    ) -> some View {
        let isSelected = selectedUPMID == entry.mid
        return Button {
            Haptics.light()
            onSelectUP(entry.owner)
        } label: {
            VStack(spacing: 6) {
                DynamicFollowingAvatarBadge(
                    faceURL: entry.face,
                    diameter: DynamicFollowingRailLayoutPolicy.horizontalAvatarDiameter,
                    dotDiameter: DynamicFollowingRailLayoutPolicy.horizontalUnreadDotDiameter,
                    isSelected: isSelected,
                    hasUnreadUpdate: entry.hasUnreadUpdate,
                    dotStrokeColor: dotStrokeColor)
                Text(entry.displayName)
                    .appTypography(.compactAuthor, fallback: .caption2.weight(.semibold))
                    .foregroundStyle(isSelected ? appTintColor : .primary)
                    .lineLimit(lineLimit)
                    .multilineTextAlignment(.center)
                    .frame(width: max(itemWidth - 2, 60))
            }
            .frame(width: itemWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if isSelected {
                Button {
                    Haptics.light()
                    onSelectAll()
                } label: {
                    Label("查看全部动态", systemImage: "sparkles")
                }
            } else {
                Button {
                    Haptics.light()
                    onSelectUP(entry.owner)
                } label: {
                    Label("只看 TA 的动态", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
            if let openVideoOwnerRoute {
                Button {
                    Haptics.light()
                    openVideoOwnerRoute(entry.owner)
                } label: {
                    Label("进入个人空间", systemImage: "person.crop.rectangle")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.hasUnreadUpdate ? "\(entry.displayName)，有新动态" : entry.displayName)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("dynamic.following.up.\(entry.mid)")
    }
}

struct DynamicFollowingSidebar: View {
    @Environment(\.appThemeTintColor) private var appTintColor
    @Environment(\.appThemeTintFillColor) private var appTintFillColor
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openVideoOwnerRouteAction) private var openVideoOwnerRoute

    @ObservedObject var store: DynamicFollowingListStore
    let selectedUPMID: Int?
    let isAllSelected: Bool
    let layoutMode: DynamicFeedLayoutMode
    let onSelectAll: () -> Void
    let onSelectUP: (VideoOwner) -> Void
    var onSearchUP: (() -> Void)? = nil
    var onlyVideoPosts: Bool = false
    var onToggleOnlyVideo: (() -> Void)? = nil

    private var sidebarBackgroundColor: Color {
        layoutMode.usesMultiColumnFeed ? Color(.secondarySystemGroupedBackground) : Color(.secondarySystemBackground)
    }

    private var headerTitle: String {
        DynamicFollowingCountDisplayPolicy.headerTitle(
            loadedCount: store.entries.count,
            totalReported: store.totalCount,
            hasMore: store.hasMore,
            isIncompleteTermination: store.isIncompleteTermination)
    }

    var body: some View {
        let lineLimit = DynamicFollowingRailLayoutPolicy.nameLineLimit(
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(headerTitle)
                    .appTypography(.homeCardAuthor, fallback: .footnote.weight(.semibold))
                    .foregroundStyle(CommentPalette.authorName)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if let onSearchUP {
                    Button {
                        Haptics.light()
                        onSearchUP()
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("搜索已关注 UP 主")
                    .accessibilityIdentifier("dynamic.following.sidebarSearch")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.top, 8)
            .padding(.bottom, 4)

            if let onToggleOnlyVideo {
                DynamicOnlyVideoFilterToggle(isOn: onlyVideoPosts, onToggle: onToggleOnlyVideo)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            allDynamicsSidebarRow
                .padding(.horizontal, 10)
                .padding(.bottom, 8)

            Divider()
                .padding(.horizontal, 10)

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if store.entries.isEmpty && store.isLoadingInitial {
                        SkeletonLoadingContainer {
                            VStack(spacing: 10) {
                                ForEach(0..<10, id: \.self) { _ in
                                    HStack(spacing: 10) {
                                        SkeletonBlock(
                                            width: DynamicFollowingRailLayoutPolicy.sidebarAvatarDiameter,
                                            height: DynamicFollowingRailLayoutPolicy.sidebarAvatarDiameter,
                                            shape: .circle)
                                        SkeletonBlock(width: 112, height: 13, shape: .capsule)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: DynamicFollowingRailLayoutPolicy.rowMinimumHeight)
                                }
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("正在加载关注列表")
                    } else if store.entries.isEmpty, let error = store.initialErrorMessage {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                            Button {
                                Haptics.light()
                                store.triggerRetryInitial()
                            } label: {
                                Label("重新加载", systemImage: "arrow.clockwise")
                                    .font(.footnote.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.roundedRectangle(radius: DynamicFeedMediaMetrics.sidebarControlRadius))
                            .tint(appTintColor)
                            .frame(minHeight: DynamicFollowingRailLayoutPolicy.rowMinimumHeight)
                            .accessibilityIdentifier("dynamic.following.retryInitial")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 12)
                    } else if store.entries.isEmpty && store.hasLoadedInitialPage {
                        Text("暂无关注的 UP 主")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 16)
                    } else {
                        ForEach(store.entries) { entry in
                            sidebarUploaderRow(entry, lineLimit: lineLimit)
                                .onAppear { store.loadMoreIfNeeded(currentMID: entry.mid) }
                        }

                        if store.isLoadingMore {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在加载更多")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: DynamicFollowingRailLayoutPolicy.rowMinimumHeight)
                        } else if store.loadMoreErrorMessage != nil {
                            Button {
                                Haptics.light()
                                store.triggerRetryLoadMore()
                            } label: {
                                Label("加载失败，点按重试", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(appTintColor)
                                    .frame(maxWidth: .infinity, minHeight: DynamicFollowingRailLayoutPolicy.rowMinimumHeight)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("dynamic.following.retryMore")
                        } else if store.hasLoadedInitialPage && store.hasMore {
                            Color.clear
                                .frame(height: 1)
                                .onAppear { store.triggerLoadMore() }
                        } else if store.hasLoadedInitialPage,
                            let footerText = DynamicFollowingCountDisplayPolicy.completionFooterText(
                                loadedCount: store.entries.count,
                                isIncompleteTermination: store.isIncompleteTermination)
                        {
                            Text(footerText)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 10)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .scrollIndicators(.automatic)
            .modifier(DynamicAdaptiveBottomPadding(isRegularWidth: true))
        }
        .background(sidebarBackgroundColor.opacity(0.6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dynamic.following.sidebar")
    }

    private var allDynamicsSidebarRow: some View {
        Button {
            Haptics.light()
            onSelectAll()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(isAllSelected ? appTintFillColor : Color(.secondarySystemFill))
                        .frame(
                            width: DynamicFollowingRailLayoutPolicy.sidebarAvatarDiameter,
                            height: DynamicFollowingRailLayoutPolicy.sidebarAvatarDiameter)
                    Image(systemName: "sparkles")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isAllSelected ? .white : .primary)
                }
                Text("全部动态")
                    .font(.subheadline.weight(isAllSelected ? .semibold : .medium))
                    .foregroundStyle(isAllSelected ? appTintColor : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isAllSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(appTintColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: DynamicFollowingRailLayoutPolicy.rowMinimumHeight, alignment: .leading)
            .background(
                isAllSelected ? appTintColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: DynamicFeedMediaMetrics.sidebarControlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("全部动态")
        .accessibilityAddTraits(isAllSelected ? [.isSelected] : [])
        .accessibilityIdentifier("dynamic.following.all")
    }

    private func sidebarUploaderRow(_ entry: DynamicFollowingEntry, lineLimit: Int) -> some View {
        let isSelected = selectedUPMID == entry.mid
        return Button {
            Haptics.light()
            onSelectUP(entry.owner)
        } label: {
            HStack(spacing: 10) {
                DynamicFollowingAvatarBadge(
                    faceURL: entry.face,
                    diameter: DynamicFollowingRailLayoutPolicy.sidebarAvatarDiameter,
                    dotDiameter: DynamicFollowingRailLayoutPolicy.sidebarUnreadDotDiameter,
                    isSelected: isSelected,
                    hasUnreadUpdate: entry.hasUnreadUpdate,
                    dotStrokeColor: sidebarBackgroundColor)
                Text(entry.displayName)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? appTintColor : .primary)
                    .lineLimit(lineLimit)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(appTintColor)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: DynamicFollowingRailLayoutPolicy.rowMinimumHeight, alignment: .leading)
            .background(
                isSelected ? appTintColor.opacity(0.14) : Color.clear,
                in: RoundedRectangle(cornerRadius: DynamicFeedMediaMetrics.sidebarControlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if isSelected {
                Button {
                    Haptics.light()
                    onSelectAll()
                } label: {
                    Label("查看全部动态", systemImage: "sparkles")
                }
            } else {
                Button {
                    Haptics.light()
                    onSelectUP(entry.owner)
                } label: {
                    Label("只看 TA 的动态", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
            if let openVideoOwnerRoute {
                Button {
                    Haptics.light()
                    openVideoOwnerRoute(entry.owner)
                } label: {
                    Label("进入个人空间", systemImage: "person.crop.rectangle")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(entry.hasUnreadUpdate ? "\(entry.displayName)，有新动态" : entry.displayName)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("dynamic.following.up.\(entry.mid)")
    }
}
