import SwiftUI

/// The existing Mac title + horizontally scrollable selection pills; iPhone/iPad
/// retain their larger hit targets and their own complete-list presentation host.
struct SharedVideoSelectionHeaderLabel: View {
    let title: String
    var minimumHitHeight: CGFloat = 0

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.headline).lineLimit(1)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: minimumHitHeight, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct SharedVideoSelectionRailItem<ID: Hashable>: Identifiable, Equatable {
    let id: ID
    let title: String
    let isSelected: Bool
    var isSelectable: Bool = true
}

struct SharedVideoSelectionPillButtonStyle: ButtonStyle {
    let selected: Bool
    var minimumHitHeight: CGFloat = 30
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let isDark = colorScheme == .dark
        let selectedFill: Color = isDark ? .white : Color(white: 0.10)
        let selectedText: Color = isDark ? .black : .white
        let unselectedFill: Color = (reduceTransparency || contrast == .increased)
            ? Color.secondary.opacity(0.22) : Color.secondary.opacity(0.14)
        configuration.label
            .font(.callout.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? selectedText : .primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .frame(minHeight: 30)
            .background(selected ? selectedFill : unselectedFill, in: Capsule())
            .frame(minHeight: minimumHitHeight)
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1.0) : 0.48)
            .contentShape(Rectangle())
    }
}

/// Selection identity and playback stay in the existing caller. The selected
/// pill never restarts an already-playing part, and the rail doesn't auto-open a list.
struct SharedVideoSelectionRail<ID: Hashable>: View {
    let items: [SharedVideoSelectionRailItem<ID>]
    var minimumHitHeight: CGFloat = 30
    var maximumTitleWidth: CGFloat? = nil
    let onSelect: (ID) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedID: ID? { items.first(where: \.isSelected)?.id }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(items) { item in
                        Button {
                            guard item.isSelectable, !item.isSelected else { return }
                            onSelect(item.id)
                        } label: {
                            Text(item.title)
                                .lineLimit(1)
                                .frame(maxWidth: maximumTitleWidth)
                        }
                        .buttonStyle(SharedVideoSelectionPillButtonStyle(selected: item.isSelected,
                            minimumHitHeight: minimumHitHeight))
                        .disabled(!item.isSelectable)
                        .accessibilityLabel(item.title)
                        .accessibilityAddTraits(item.isSelected ? .isSelected : [])
                        .id(item.id)
                    }
                }.padding(.vertical, minimumHitHeight > 30 ? 0 : 2)
            }
            .onAppear { if let selectedID { proxy.scrollTo(selectedID, anchor: .center) } }
            .onChange(of: selectedID) { _, next in
                guard let next else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    proxy.scrollTo(next, anchor: .center)
                }
            }
        }
    }
}
