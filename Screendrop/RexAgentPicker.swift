import AppKit
import SwiftUI

/// The agents in Rex's panes, by Mac, with a message to send one. It opens on the last list and asks Rex again,
/// since agents retitle their panes as they work. Nothing is picked for the owner.
struct RexAgentPicker: View {
    /// Kept by the host, so a message survives a send that failed.
    @Binding var message: String
    let list: RexAgentList
    /// Why nothing can be sent just now, such as the Library at work on something else: Send is off, the list
    /// stays open, and this line says why.
    let busy: String?
    let onSend: (RexAgent) -> Void

    @State private var pickedID: RexAgent.ID?
    @FocusState private var isMessageFocused: Bool

    /// `picked` and `list` are for drawings: in the app nothing is picked and the list is the shared one.
    init(message: Binding<String>, busy: String? = nil, picked: RexAgent.ID? = nil, list: RexAgentList? = nil,
         onSend: @escaping (RexAgent) -> Void) {
        _message = message
        _pickedID = State(initialValue: picked)
        self.list = list ?? .shared
        self.busy = busy
        self.onSend = onSend
    }

    /// The picked agent as Rex last listed it: one that closed meanwhile is no longer picked.
    private var picked: RexAgent? { list.agent(pickedID) }

    /// Fourteen agents on two Macs, or what the screen leaves beside the rest of the popover and its window's bars.
    private var listLimit: CGFloat {
        let rows = 14 * RexAgentList.Row.agent.height + 2 * RexAgentList.Row.heading.height
        return min(rows, (NSScreen.main?.visibleFrame.height ?? 800) - 200)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            HStack {
                Text("Send to Rex").font(DS.TypeScale.headline)
                Spacer()
                if list.isRefreshing { ProgressView().controlSize(.small) }
            }
            .frame(height: 16)
            .padding(.horizontal, DS.Space.m)
            if !list.isRefreshing, list.hosts.allSatisfy({ $0.agents.isEmpty && $0.failure == nil }) {
                Text("No agents are running in Rex. Start one in a Rex pane and it appears here.")
                    .font(DS.TypeScale.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DS.Space.m)
            }
            ScrollView {
                // Each row at its own fixed height, which `shownHeight` adds up.
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(list.shownHosts) { host in
                        Text(host.name)
                            .font(DS.TypeScale.labelSemibold)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, DS.Space.m)
                            .padding(.bottom, DS.Space.xs)
                            .frame(height: RexAgentList.Row.heading.height, alignment: .bottomLeading)
                        if let failure = host.failure {
                            Text(failure)
                                .font(DS.TypeScale.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .help(failure)
                                .padding(.horizontal, DS.Space.m)
                                .frame(height: RexAgentList.Row.failure.height, alignment: .topLeading)
                        }
                        ForEach(host.agents) { agent in
                            RexAgentRow(agent: agent, isPicked: agent.id == picked?.id) { pickedID = agent.id }
                                .frame(height: RexAgentList.Row.agent.height)
                        }
                    }
                }
            }
            .frame(height: RexAgentList.shownHeight(of: list.rows, limit: listLimit))
            HStack(alignment: .bottom, spacing: DS.Space.m) {
                // Return sends, as it does in the agent's own prompt; Option-Return starts a new line.
                TextField("Message", text: $message, prompt: Text("Message (optional)"), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .focused($isMessageFocused)
                    .onSubmit(send)
                Button("Send", action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(picked == nil || busy != nil)
                    .help(busy ?? (picked == nil
                        ? "Pick an agent first"
                        : "Put it in that agent’s prompt with your message and press Return there, now or once it’s ready"))
            }
            .padding(.horizontal, DS.Space.m)
            if let busy {
                Text(busy)
                    .font(DS.TypeScale.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, DS.Space.m)
            }
        }
        .padding(DS.Space.m)
        .frame(width: 340)
        .onAppear { isMessageFocused = true }
        .task { await list.refresh() }
    }

    private func send() {
        guard let picked, busy == nil else { return }
        onSend(picked)
    }
}

private struct RexAgentRow: View {
    let agent: RexAgent
    let isPicked: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Space.m) {
                Circle().fill(stateColor).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    Text(agent.name)
                        .font(DS.TypeScale.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(agent.appName) · \(agent.stateName)")
                        .font(DS.TypeScale.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isPicked {
                    Image(systemName: "checkmark")
                        .font(DS.TypeScale.headline)
                        .foregroundStyle(Palette.accent)
                }
            }
            .padding(.horizontal, DS.Space.m)
            .frame(maxHeight: .infinity)
            .background(isPicked ? Palette.selectedFill : isHovering ? Palette.hoverFill : .clear,
                        in: RoundedRectangle(cornerRadius: DS.Radius.s))
            .padding(.vertical, 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }

    private var stateColor: Color {
        switch agent.state {
        case "working": Palette.accent
        case "blocked": Palette.warning
        case "error": Palette.record
        case "done": Palette.success
        default: Palette.tertiaryLabel
        }
    }
}

extension Rex {
    /// The Rex app's own icon, in colour as macOS shows it, at the toolbar's 18 pt: read from the installed Rex app
    /// once a launch, found by its bundle ID, and never copied into Sukusho; nil without the app.
    static let appIcon: NSImage? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.superlogical.rex").map {
        let icon = NSWorkspace.shared.icon(forFile: $0.path)
        icon.size = NSSize(width: 18, height: 18)
        return icon
    }
}

/// Send to Rex's toolbar label: the Rex app's icon alone, or without the Rex app the paper plane and the words.
/// A spinner takes the icon's place while a send runs.
struct RexToolbarLabel: View {
    var icon: NSImage? = Rex.appIcon
    var sending = false

    var body: some View {
        if let icon {
            Label {
                Text("Send to Rex")
            } icon: {
                if sending { ProgressView().controlSize(.small) } else { Image(nsImage: icon) }
            }
            .labelStyle(.iconOnly)
        } else if sending {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Sending…")
            }
            .padding(.horizontal, 6)
        } else {
            Label("Send to Rex", systemImage: "paperplane")
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 6)
        }
    }
}

/// Where a toolbar button is drawn, to tell whether it's on screen: one the toolbar had no room for sits in its
/// overflow (») menu, and a popover attached to it has nothing to open from.
final class ToolbarButtonPlace {
    fileprivate weak var view: NSView?

    var isOnScreen: Bool {
        guard let view, view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return false }
        return !view.visibleRect.isEmpty
    }
}

/// Put behind a toolbar button's label, to keep its `ToolbarButtonPlace`.
struct ToolbarButtonPlaceProbe: NSViewRepresentable {
    let place: ToolbarButtonPlace

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        place.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { place.view = view }
}

extension CaptureTextFeedbackPresenter {
    /// After a Send to Rex: where it went, or that Return is the owner's, as the agent's prompt held a draft or
    /// couldn't be read.
    func showSent(to agent: RexAgent, returnPressed: Bool) {
        showDone(returnPressed ? "Sent to Rex" : "Added to the prompt in Rex",
                 detail: returnPressed ? "\(agent.name) on \(agent.place)" : "Press Return in \(agent.name) to send it",
                 displayID: ActiveDisplayResolver.activeDisplayID())
    }
}

extension RexOutbox {
    /// Send to Rex's sends: a held one gets its card where screenshot previews appear (`RexOutboxColumn`), and a
    /// toast says when one goes in or stops waiting. They wait across a quit in the app's own support folder,
    /// Sukusho Dev's for Sukusho Dev.
    static let shared = RexOutbox(folder: ScreendropStorage.applicationSupportDirectory.appendingPathComponent(
        "Rex Outbox", isDirectory: true), tell: { send, news in
        let toast = CaptureTextFeedbackPresenter.shared
        let reason = send.waitingFor.reason(for: send.agent)
        switch news {
        case .waiting: showCards()
        case .sent(let returnPressed): toast.showSent(to: send.agent, returnPressed: returnPressed)
        case .ended:
            toast.showFailed("Couldn’t send to \(send.agent.name)", detail: reason,
                             displayID: ActiveDisplayResolver.activeDisplayID())
        }
    })

    /// Brings up the waiting sends' cards, as Sukusho opens with sends kept from before a quit.
    static func showCards() {
        guard !shared.sends.isEmpty else { return }
        PreviewPanelPresenter.shared.show(displayID: ActiveDisplayResolver.activeDisplayID())
    }
}
