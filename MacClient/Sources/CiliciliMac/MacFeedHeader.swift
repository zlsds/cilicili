import SwiftUI

struct MacFeedHeader: View {
    let page: SharedFeedHeaderLayout.Page
    var typography: AppTypography.Preference = .system
    var density: Binding<Int>? = nil
    var isRefreshing = false
    let onRefresh: () -> Void

    var body: some View {
        HStack(spacing: SharedFeedHeaderLayout.itemSpacing) {
            Text(page.rawValue)
                .font(.system(
                    size: AppTypography.MacPointSizes(preference: typography)
                        .pointSize(for: SharedFeedHeaderLayout.titleRole),
                    weight: .semibold
                ))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if page.allowsColumnDensity, let density {
                Picker("列密度", selection: density) {
                    Text("宽松").tag(0)
                    Text("标准").tag(1)
                    Text("紧凑").tag(2)
                }
                .pickerStyle(.menu)
                .frame(height: SharedFeedHeaderLayout.macRefreshDiameter)
            }
            refreshButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SharedFeedHeaderLayout.horizontalInset)
        .padding(.vertical, SharedFeedHeaderLayout.verticalInset)
        .frame(maxWidth: SharedFeedHeaderLayout.maxWidth)
        .frame(maxWidth: .infinity)
    }

    private var refreshButton: some View {
        let diameter = SharedFeedHeaderLayout.macRefreshDiameter
        return Button(action: onRefresh) {
            Label("刷新", systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
                .frame(width: diameter, height: diameter)
                .background(.quaternary, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isRefreshing)
        .help("刷新")
    }
}
