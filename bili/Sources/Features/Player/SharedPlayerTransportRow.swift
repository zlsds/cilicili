import SwiftUI

/// Composition extracted from PlayerNativeControlButtonRow. Keep each native player's
/// command bindings and hit testing, but never fork the control layout by platform.
struct SharedPlayerTransportRow<Leading: View, Trailing: View, Center: View>: View {
    let spacing, height: CGFloat
    var yieldsWidth = false
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let center: () -> Center

    var body: some View {
        ZStack {
            HStack(spacing: spacing) {
                leading()
                Spacer(minLength: 0).layoutPriority(yieldsWidth ? -2 : 0)
                trailing()
            }
            center()
        }.frame(maxWidth: .infinity).frame(height: height)
    }
}
