import AppKit
import SwiftUI

/// Send to Rex's waiting sends, a card each, in the corner where screenshot previews appear, oldest at the top. A
/// card stays until its send goes or is taken back; one whose wait ended stays with the reason.
struct RexOutboxColumn: View {
    let outbox: RexOutbox
    /// The most height the cards take: more of them scroll, so they never run off the screen or push the previews
    /// out.
    var maxHeight: CGFloat = .infinity
    var standInForGlass: Color?

    var body: some View {
        ViewThatFits(in: .vertical) {
            cards
            ScrollView {
                // Room for the cards' shadows to fade out before the scroll view's edges, which would cut them
                // into a grey box (seen in a drawing, 2026-12-09); only the sides reach past the column, where
                // nothing else is.
                cards
                    .padding(.horizontal, Self.shadowRoom)
                    .padding(.vertical, DS.Space.xl)
            }
            .defaultScrollAnchor(.bottom)
            .padding(.horizontal, -Self.shadowRoom)
        }
        .frame(maxHeight: maxHeight, alignment: .bottom)
        .animation(previewStackAnimation, value: outbox.sends.map(\.id))
    }

    private static let shadowRoom = DS.Space.xxl + DS.Space.m

    private var cards: some View {
        VStack(alignment: .trailing, spacing: DS.Space.m) {
            ForEach(outbox.sends) { send in
                RexOutboxCard(send: send, outbox: outbox, standInForGlass: standInForGlass)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }
}

struct RexOutboxCard: View {
    static let width: CGFloat = 256

    let send: RexHeldSend
    let outbox: RexOutbox
    /// For drawings: the message field as it looks while being changed, and a plain plate where the glass goes,
    /// which a drawing made off screen doesn't show.
    var editing = false
    var standInForGlass: Color?

    @State private var draft: String
    @State private var isSending = false
    @FocusState private var isEditing: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(send: RexHeldSend, outbox: RexOutbox, editing: Bool = false, standInForGlass: Color? = nil) {
        self.send = send
        self.outbox = outbox
        self.editing = editing
        self.standInForGlass = standInForGlass
        _draft = State(initialValue: send.message)
    }

    private var ended: Bool { send.waitingFor.ended }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            HStack(alignment: .top, spacing: DS.Space.m) {
                if let icon = Rex.appIcon {
                    Image(nsImage: icon)
                } else {
                    Image(systemName: "paperplane").frame(width: 18, height: 18)
                }
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    // Only a long name is shortened, in its middle as the list does it, never the words before it.
                    HStack(spacing: 0) {
                        Text(ended ? "Couldn’t send to " : "Waiting for ").layoutPriority(1)
                        Text(send.agent.name).truncationMode(.middle)
                    }
                    .font(DS.TypeScale.cardTitle)
                    .lineLimit(1)
                    Text(subtitle)
                        .font(DS.TypeScale.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Label {
                Text(goingIn ? "It’s going in now." : send.waitingFor.reason(for: send.agent))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: ended ? "exclamationmark.triangle.fill" : "clock")
                    .foregroundStyle(ended ? Palette.warning : .secondary)
            }
            .font(DS.TypeScale.secondary)
            .foregroundStyle(.secondary)
            .lineLimit(3)
            message
            HStack(spacing: DS.Space.s) {
                Spacer(minLength: 0)
                GlassCapsuleButton(title: "Take Back", height: 24) { outbox.takeBack(send.id) }
                    .disabled(goingIn)
                    .help(goingIn ? "It’s going in now" : ended ? "Close this; nothing is sent" : "Don’t send it")
                GlassCapsuleButton(title: ended ? "Try Again" : "Send Now", height: 24, action: sendNow)
                    .disabled(sendNowOff != nil || isSending || goingIn)
                    .help(sendNowOff ?? (ended
                        ? "Try sending it again"
                        : "Put it in now: an agent at work takes it into what it’s doing"))
            }
        }
        .padding(DS.Space.l)
        .frame(width: Self.width, alignment: .leading)
        .background(standInForGlass ?? .clear, in: .rect(cornerRadius: DS.Radius.card))
        .glassEffect(standInForGlass == nil ? .regular : .identity, in: .rect(cornerRadius: DS.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: DS.Radius.card)
                .strokeBorder(.white.opacity(0.25), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.18), radius: 16, x: 0, y: 6)
        .shadow(color: .black.opacity(0.10), radius: 4, x: 0, y: 1)
        .onAppear { isEditing = editing }
        .onChange(of: send.message) { _, message in
            if !isEditing { draft = message }
        }
    }

    private var goingIn: Bool { outbox.goingIn.contains(send.id) }

    private var subtitle: String {
        let what = send.prompt != nil ? "Agent Prompt" : send.pictures.isEmpty ? "Text"
            : send.pictures.count == 1 ? "1 picture" : "\(send.pictures.count) pictures"
        // Where it runs only when that's another Mac, as the list says it with its headings.
        return "\(send.agent.appName)\(send.agent.host.map { " on \($0)" } ?? "") · \(what)"
    }

    /// Why Send Now is off, nil when it's on: Return into a pane that waits for an answer would answer it, and a
    /// closed pane is gone for good.
    private var sendNowOff: String? {
        switch send.waitingFor {
        case .answer, .closed: send.waitingFor.reason(for: send.agent)
        default: nil
        }
    }

    /// The message, which a click lets the owner change: Return keeps the change, as leaving the field does,
    /// and Escape puts the message back.
    private var message: some View {
        TextField("Message", text: $draft, prompt: Text("Add a message"), axis: .vertical)
            .textFieldStyle(.plain)
            .font(DS.TypeScale.secondary)
            .lineLimit(1...3)
            .focused($isEditing)
            .onSubmit(commit)
            .onExitCommand {
                draft = send.message
                isEditing = false
            }
            .onChange(of: isEditing) { _, editing in
                // The send waits while its message is being changed, so it never goes with half a change.
                if editing { outbox.editing.insert(send.id) } else {
                    commit()
                    outbox.editing.remove(send.id)
                }
            }
            .onDisappear { outbox.editing.remove(send.id) }
            .padding(.horizontal, DS.Space.m)
            .padding(.vertical, DS.Space.s)
            // The app's own field, a shade deeper while it's being changed, with no focus ring (sd-b5n1).
            .focusEffectDisabled()
            .background(isEditing || editing ? InspectorControlPalette.selectionFill(for: colorScheme)
                                             : InspectorControlPalette.trackFill(for: colorScheme),
                        in: .rect(cornerRadius: DS.Radius.m, style: .continuous))
            .help("Click to change the message")
    }

    private func commit() {
        isEditing = false
        // Left without a change: the message stays as it was, a clip's indents and all (Sol's review).
        guard draft != send.message else { return }
        let message = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // A send of text alone can't go empty (`RexOutbox.changeMessage`): its text comes back.
        if message.isEmpty, send.pictures.isEmpty, send.prompt == nil { draft = send.message; return }
        if message != send.message { outbox.changeMessage(of: send.id, to: message) }
    }

    private func sendNow() {
        commit()
        isSending = true
        Task {
            defer { isSending = false }
            do { try await outbox.sendNow(send.id) } catch {
                CaptureTextFeedbackPresenter.shared.showFailed("Couldn’t send to \(send.agent.name)",
                                                               detail: error.localizedDescription,
                                                               displayID: ActiveDisplayResolver.activeDisplayID())
            }
        }
    }
}
