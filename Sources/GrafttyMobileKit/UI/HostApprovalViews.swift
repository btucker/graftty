#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// List rows for the requests waiting on paired hosts.
struct HostApprovalRows: View {
    let entries: [HostApprovalsModel.Entry]
    var theme: GhosttyThemeColors?
    let onOpen: (HostApprovalsModel.Entry) -> Void

    private var primary: Color { theme?.foreground ?? .primary }
    private var secondary: Color { theme?.sidebarSecondaryText ?? .secondary }
    private var background: Color {
        theme?.foreground.opacity(0.08) ?? Color(uiColor: .secondarySystemGroupedBackground)
    }

    var body: some View {
        ForEach(entries) { entry in
            Button { onOpen(entry) } label: { label(entry) }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Shows the full request and lets you approve or deny it")
                .accessibilityIdentifier("approval.row.\(entry.card.id.uuidString)")
                .listRowInsets(EdgeInsets(top: 5, leading: theme == nil ? 16 : 10, bottom: 5, trailing: theme == nil ? 16 : 10))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .moveDisabled(true)
        }
    }

    private func label(_ entry: HostApprovalsModel.Entry) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.card.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(primary)
                Text([entry.host.label, entry.card.source].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                Text(entry.card.reason.prefix(300))
                    .font(.footnote)
                    .foregroundStyle(secondary)
                    .lineLimit(2)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(secondary)
                .accessibilityHidden(true)
        }
        .padding(13)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
    }
}

/// UIKit presents one sheet at a time, so an approval in the app's own window would wait for an open form to close.
struct HostApprovalSheetPresenter: ViewModifier {
    let approvals: HostApprovalsModel
    /// Outlasts the request while the sheet animates away.
    @State private var sheetIsUp = false

    func body(content: Content) -> some View {
        content
            .background {
                CoveringWindow(isShown: approvals.presented != nil || sheetIsUp, level: .hostApproval) {
                    HostApprovalSheetHost(approvals: approvals) { sheetIsUp = approvals.presented != nil }
                }
            }
            .onChange(of: approvals.presented != nil, initial: true) { _, isOpen in if isOpen { sheetIsUp = true } }
    }
}

private struct HostApprovalSheetHost: View {
    let approvals: HostApprovalsModel
    let onClosed: () -> Void

    var body: some View {
        let shown = approvals.presented
        Color.clear.sheet(item: Binding(
            get: { shown },
            set: { if $0 == nil, let shown { approvals.dismiss(shown.id) } }
        ), onDismiss: onClosed) { request in
            HostApprovalSheet(approvals: approvals, request: request)
                .id(request.id)
        }
    }
}

private struct HostApprovalSheet: View {
    let approvals: HostApprovalsModel
    let request: HostApprovalsModel.Presentation
    /// Nil until the person changes it, because the card and its default can arrive after the sheet.
    @State private var chosenRemember: Bool?

    private var remembers: Bool { chosenRemember ?? request.card?.rememberByDefault ?? false }

    var body: some View {
        NavigationStack {
            Group {
                switch request.phase {
                case .closed(let message):
                    ContentUnavailableView("Request closed", systemImage: "clock", description: Text(message))
                case .loading where request.card == nil:
                    ProgressView("Loading request from \(request.host.label)…")
                case .loading, .ready, .authenticating, .sending:
                    if let card = request.card { details(card) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(request.host.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { approvals.dismiss(request.id) }.disabled(request.isAnswering)
                }
            }
        }
        .interactiveDismissDisabled(request.isAnswering)
    }

    private func details(_ card: HostApprovalCard) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(card.title)
                        .font(.title3.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    if let source = card.source {
                        Text("From: \(source)").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                LongText(card.reason)
                if !card.commandIsWaiting {
                    Text("The command stopped waiting. If you approve, it can run once when the agent tries again.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if card.offersRemember {
                    Toggle("Remember until Graftty quits", isOn: Binding(
                        get: { remembers }, set: { chosenRemember = $0 }
                    ))
                    .disabled(request.isAnswering)
                }
                if let scope = card.scope {
                    Text(scope).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .safeAreaInset(edge: .bottom) { actions }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            status
            HStack(spacing: 12) {
                Button(role: .destructive) {
                    Task { await approvals.deny(request.id) }
                } label: {
                    Text("Deny").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                Button {
                    Task { await approvals.approve(request.id, remember: remembers) }
                } label: {
                    Text("Approve").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Asks for Face ID, Touch ID or your passcode")
            }
            .disabled(!request.canAnswer)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar)
    }

    @ViewBuilder
    private var status: some View {
        switch request.phase {
        case .ready(let problem?):
            Text(problem).font(.footnote).foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .loading:
            ProgressView("Waiting for \(request.host.label)…").font(.footnote)
        case .sending:
            ProgressView("Sending…").font(.footnote)
        case .ready(nil), .authenticating, .closed:
            EmptyView()
        }
    }
}

/// Core Animation leaves a single SwiftUI `Text` blank once it is about 80,000 points tall. TextKit 1 draws in tiles.
struct LongText: UIViewRepresentable {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textColor = .label
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: fitting.height)
    }
}
#endif
