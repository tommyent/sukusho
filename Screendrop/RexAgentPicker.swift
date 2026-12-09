import SwiftUI

/// The agents in Rex's panes, by Mac, with a message to send one. It opens on the last list and asks Rex again,
/// since agents retitle their panes as they work. Nothing is picked for the owner.
struct RexAgentPicker: View {
    /// Kept by the host, so a message survives a send that failed.
    @Binding var message: String
    let list: RexAgentList
    let onSend: (RexAgent) -> Void

    @State private var pickedID: RexAgent.ID?
    @FocusState private var isMessageFocused: Bool

    /// `picked` and `list` are for drawings: in the app nothing is picked and the list is the shared one.
    init(message: Binding<String>, picked: RexAgent.ID? = nil, list: RexAgentList? = nil,
         onSend: @escaping (RexAgent) -> Void) {
        _message = message
        _pickedID = State(initialValue: picked)
        self.list = list ?? .shared
        self.onSend = onSend
    }

    /// The picked agent as Rex last listed it: one that closed or started waiting for an answer meanwhile
    /// is no longer picked.
    private var picked: RexAgent? {
        list.hosts.flatMap(\.agents).first { $0.id == pickedID && $0.refusal == nil }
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
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    ForEach(list.hosts.filter { !$0.agents.isEmpty || $0.failure != nil }) { host in
                        Text(host.name)
                            .font(DS.TypeScale.labelSemibold)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, DS.Space.m)
                            .padding(.top, DS.Space.s)
                        if let failure = host.failure {
                            Text(failure)
                                .font(DS.TypeScale.secondary)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, DS.Space.m)
                                .padding(.vertical, DS.Space.xs)
                        }
                        ForEach(host.agents) { agent in
                            RexAgentRow(agent: agent, isPicked: agent.id == picked?.id) { pickedID = agent.id }
                        }
                    }
                }
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .bottom, spacing: DS.Space.m) {
                // Return sends, as it does in the agent's own prompt; Option-Return starts a new line.
                TextField("Message", text: $message, prompt: Text("Message (optional)"), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .focused($isMessageFocused)
                    .onSubmit(send)
                Button("Send", action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(picked == nil)
                    .help(picked == nil
                        ? "Pick an agent first"
                        : "Put it in that agent’s prompt with your message and press Return there")
            }
            .padding(.horizontal, DS.Space.m)
        }
        .padding(DS.Space.m)
        .frame(width: 340)
        .onAppear { isMessageFocused = true }
        .task { await list.refresh() }
    }

    private func send() {
        guard let picked else { return }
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
                    Text(agent.title.isEmpty ? agent.appName : agent.title)
                        .font(DS.TypeScale.body)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // An agent that can't take a message says why in place of its state.
                    Text("\(agent.appName) · \(agent.refusal ?? agent.stateName)")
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
            .padding(.vertical, DS.Space.s)
            .background(isPicked ? Palette.selectedFill : isHovering ? Palette.hoverFill : .clear,
                        in: RoundedRectangle(cornerRadius: DS.Radius.s))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(agent.refusal != nil)
        .opacity(agent.refusal == nil ? 1 : 0.55)
        .onHover { isHovering = $0 && agent.refusal == nil }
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
