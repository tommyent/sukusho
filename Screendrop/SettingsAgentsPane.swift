//
//  SettingsAgentsPane.swift
//  Screendrop
//
//  Settings › Apps & Agents: the switch that lets other apps use Sukusho through
//  its MCP helper, how to add it, who is connected, and the activity log.
//

import AppKit
import SwiftUI

struct AgentsSettingsPane: View {
    @State private var access = AgentAccess.shared
    @State private var commandCopied = ActionFeedback()

    var body: some View {
        Form {
            Section {
                Toggle("Let other apps use Sukusho", isOn: $access.isEnabled)
                if let error = access.errorMessage {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                if access.needsReapproval {
                    Text("Turn access back on and approve each app again. Previous approvals have expired.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Apps such as Claude Code or Codex can add screenshots, share them, request files, read feedback and use your clipboard history. Sukusho asks in its own window before an app shares, deletes, captures, downloads files clients sent, reads clipboard history, or exports or reads Agent Prompt evidence. Apps never get your Cloud token or original Library files.")
            }

            if access.isEnabled {
                Section("Add Sukusho to an App") {
                    HStack(alignment: .firstTextBaseline) {
                        Text(access.addCommand)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(access.addCommand, forType: .string)
                            commandCopied.show()
                        } label: {
                            Image(systemName: commandCopied.isShowing ? "checkmark" : "doc.on.doc")
                                .foregroundStyle(commandCopied.isShowing ? Color.green : .secondary)
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(.borderless)
                        .actionFeedback(commandCopied, label: "Copy Command")
                    }
                    Text("Use the same helper in Contents/Helpers for Codex and other MCP apps. Session approvals end when the app disconnects.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Connected Now") {
                    if access.server.sessions.isEmpty {
                        Text("No app is connected.").foregroundStyle(.secondary)
                    }
                    ForEach(access.server.sessions) { session in
                        let groups = access.server.toolbox.helperGrants(for: session)
                        HStack {
                            let detail = groups.isEmpty ? "No session approvals"
                                : "Allowed for this session: " + groups.map(\.title).sorted().joined(separator: ", ")
                            AgentRow(agent: session.agent, detail: detail)
                            if !groups.isEmpty {
                                Spacer()
                                Button("Revoke") { access.server.toolbox.revoke(session) }
                            }
                        }
                    }
                }

                Section {
                    if access.log.entries.isEmpty {
                        Text("No calls yet.").foregroundStyle(.secondary)
                    }
                    ForEach(access.log.entries.prefix(100)) { entry in
                        // Two lines, so a narrow Settings window keeps every part readable.
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(entry.tool)
                                    .font(.system(.callout, design: .monospaced))
                                    .lineLimit(1)
                                    .layoutPriority(1)
                                Spacer(minLength: 8)
                                Text(entry.result)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .help(entry.result)
                            }
                            Text(entry.time.formatted(date: .numeric, time: .shortened) + " · " + entry.agent)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                } header: {
                    HStack {
                        Text("Activity")
                        Spacer()
                        if !access.log.entries.isEmpty {
                            Button("Clear") { access.log.clear() }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        // As every other pane: the form's own ground would cover Glass's picture.
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }
}

private struct AgentRow: View {
    let agent: AgentIdentity
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(agent.displayName)
            Text(agent.signerName + " · " + detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
