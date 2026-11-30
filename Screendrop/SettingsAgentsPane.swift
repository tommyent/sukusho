//
//  SettingsAgentsPane.swift
//  Screendrop
//
//  Settings › Apps & Agents: the switch that lets other apps (coding agents,
//  Unleash) use Sukusho through its MCP helper, how to add it, who is
//  connected, what each app may do without asking, and every call they made.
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
                Text("Apps such as Claude Code or Codex can add screenshots, share them, request files, read feedback and use your clipboard history. Sukusho asks you first, in its own window, before anything is shared, deleted or captured, and before an app reads your clipboard history. Apps never get your Cloud token or Library files.")
            }

            if access.isEnabled {
                Section("Add Sukusho to an app") {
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
                    Text("Codex can use sukusho-mcp-codex in Contents/MacOS. Other apps can use sukusho-mcp in Contents/Helpers for access that ends when they disconnect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Connected now") {
                    if access.server.sessions.isEmpty {
                        Text("No app is connected.").foregroundStyle(.secondary)
                    }
                    ForEach(access.server.sessions) { session in
                        AgentRow(agent: session.agent, detail: access.grants.connectedDetail(
                            agent: session.agent, helperGrants: access.server.toolbox.helperGrants(for: session)))
                    }
                }

                if !access.grants.sessions.isEmpty {
                    // Kept after a helper ends, so an app that isn’t connected now still has one (Astra #3).
                    Section("Allowed until Sukusho quits") {
                        ForEach(access.grants.sessions) { grant in
                            HStack {
                                AgentRow(agent: grant.agent, detail: grant.groups.map(\.title).sorted().joined(separator: ", "))
                                Spacer()
                                Button("Revoke") { access.grants.revokeSession(grant.agent.key) }
                            }
                        }
                    }
                }

                Section {
                    if access.grants.grants.isEmpty {
                        Text("No app is always allowed anything.").foregroundStyle(.secondary)
                    }
                    ForEach(access.grants.grants) { grant in
                        HStack {
                            AgentRow(agent: grant.agent, detail: grant.groups.map(\.title).sorted().joined(separator: ", ")
                                        + " · since " + grant.granted.formatted(date: .abbreviated, time: .omitted))
                            Spacer()
                            Button("Revoke") { access.grants.revoke(grant.agent.key) }
                        }
                    }
                } header: {
                    Text("Always allowed")
                } footer: {
                    Text("For sharing and deleting, “Always” covers only what that app added or created; anything else from the Library still asks. For the clipboard, it covers the whole history.")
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
