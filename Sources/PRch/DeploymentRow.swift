import SwiftUI
import ReviewCore

/// A workflow run waiting for the viewer's approval. PRch stays read-only: the row opens
/// the run on GitHub, where the deployment is approved or rejected.
struct DeploymentRow: View {
    @Environment(\.l10n) private var l10n
    let deployment: PendingDeployment
    let repositoryName: String
    let open: () -> Void
    var select: () -> Void = {}
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 2) {
            Button(action: select) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: "shippingbox").foregroundStyle(Palette.amber).font(.system(size: 13))
                        Text(verbatim: "\(deployment.workflow) → \(deployment.environment)")
                            .font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 2)
                        Text(l10n.age(deployment.waitingSince)).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: "\(repositoryName) · #\(deployment.runNumber)・\(deployment.title)")
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                        Label(l10n.text("deployments.waiting"), systemImage: "hand.raised")
                            .foregroundStyle(Palette.amber)
                            .padding(.horizontal, 5).padding(.vertical, 3)
                            .background(Palette.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
                            .fixedSize()
                    }.font(.system(size: 11)).padding(.leading, 17)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
                .highPriorityGesture(TapGesture(count: 2).onEnded { open() })
                .help(l10n.text("deployments.rowHelp"))
                .accessibilityLabel(Text(l10n.text("deployments.accessibility", deployment.workflow, deployment.environment, repositoryName)))
                .accessibilityAction(named: Text(l10n.text("common.openGitHub")), open)
            Button(action: open) {
                Image(systemName: "arrow.up.right").font(.system(size: 11)).frame(width: 22, height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.tertiary)
                .help(l10n.text("deployments.open"))
                .accessibilityLabel(l10n.text("deployments.openAccessibility", deployment.workflow, deployment.environment))
        }.padding(.horizontal, 8).frame(height: 60)
            .background(hovered ? Color.primary.opacity(0.035) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .onHover { hovered = $0 }
            .contextMenu { Button(l10n.text("common.openGitHub"), action: open) }
    }
}
