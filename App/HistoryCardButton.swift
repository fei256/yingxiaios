#if os(iOS)
import SwiftUI
import UIKit

struct HistoryCardButton<Label: View>: View {
    @Binding var actionsShown: Bool
    let resume: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        label()
            .overlay { HistoryCardTouchSurface(resume: resume, showActions: { actionsShown = true }) }
            .accessibilityRepresentation {
                Button(action: resume, label: label)
                    .accessibilityAction(named: Text("更多操作")) { actionsShown = true }
            }
    }
}

private struct HistoryCardTouchSurface: UIViewRepresentable {
    let resume: () -> Void
    let showActions: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.accessibilityIdentifier = "YingxiaHistoryTouchSurfaceProbe71"
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.5
        hold.allowableMovement = 10
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.require(toFail: hold)
        view.addGestureRecognizer(hold)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.actions = self
        view.isUserInteractionEnabled = context.environment.isEnabled
    }

    @MainActor final class Coordinator: NSObject {
        var actions: HistoryCardTouchSurface
        init(_ actions: HistoryCardTouchSurface) { self.actions = actions }
        @objc func tapped() { actions.resume() }
        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { actions.showActions() }
        }
    }
}
#endif
