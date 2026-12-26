import SwiftUI

struct MacFeedHeader: View {
    let page: SharedFeedHeaderLayout.Page
    var typography: AppTypography.Preference = .system
    var density: Binding<Int>? = nil
    var isRefreshing = false
    let onRefresh: () -> Void

    var body: some View {
        Color.clear.frame(height: 0)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Text(page.rawValue).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if page.allowsColumnDensity, let density { MacFeedDensityMenu(density: density) }
                    MacRefreshButton(isRefreshing: isRefreshing, action: onRefresh)
                }
            }
    }
}

struct MacFeedDensityMenu: View {
    @Binding var density: Int
    var body: some View {
        // Toolbar supplies the native glass group; do not place glass on glass.
        Menu {
            Picker("列密度", selection: $density) {
                Text("宽松").tag(0)
                Text("标准").tag(1)
                Text("紧凑").tag(2)
            }
        } label: { Label("列密度", systemImage: "square.grid.2x2") }
        .menuIndicator(.hidden).accessibilityLabel("列密度")
    }
}
