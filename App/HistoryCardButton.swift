#if os(iOS)
import SwiftUI

struct HistoryCardButton<Label: View>: View {
    @Binding var actionsShown: Bool
    let resume: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button {
            if !actionsShown { resume() }
        } label: {
            label().contentShape(Rectangle())
        }
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.5, maximumDistance: 10).onEnded { _ in
            actionsShown = true
        })
        .accessibilityAction(named: Text("更多操作")) { actionsShown = true }
    }
}
#endif
