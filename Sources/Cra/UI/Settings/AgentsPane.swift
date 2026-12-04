import SwiftUI

/// Settings ▸ Agents, Cra's own tab (Arc has no agents), beside Max: AI agents on this Mac use Cra's tabs through MCP.
/// It was a section at the foot of Advanced, under import and export, and its "Add Cra to an agent" tiles showed only
/// once its switch was on, so people didn't find it (Victor, 1 Dec 2026). Now a band like Max's heads it, a card says
/// whether agents can use Cra and holds the switch, and the agents' cards always show: a click adds Cra to that agent
/// and turns the switch on (MCPAgentInstaller.connect). What agents may do and the agents that asked follow. Victor
/// picked this design from four on 2 Dec 2026.
struct AgentsPane: View {
    let actions: SettingsActions
    @Environment(SidebarStore.self) private var store
    private var server: MCPServer { MCPServer.shared }

    var body: some View {
        SettingsScrollView {
            VStack(alignment: .leading, spacing: 0) {
                AgentsBanner()
                VStack(alignment: .leading, spacing: 0) {
                    SettingsBlurb("Agents like Claude, Codex and Cursor can open tabs, read pages and act as you. Choose the profiles they can use, then connect your agent.")
                        .padding(.top, 20)
                    statusCard.padding(.top, 16)
                    SettingsHeader("Profiles agents can access").padding(.top, 20).accessibilityAddTraits(.isHeader)
                    profileAccess
                    SettingsHeader("Connect an agent").padding(.top, 20)
                    SettingsCard { MCPAgentTiles() }
                    SettingsHeader("What agents may do").padding(.top, 20)
                    access
                    answered
                    guide
                }
                .padding(.horizontal, SettingsMetrics.paneInset)
                .padding(.bottom, SettingsMetrics.paneBottom)
            }
        }
    }

    private var profileAccess: some View {
        let profiles = [nil] + store.profiles.map { Optional($0.id) }
        let names = profiles.map(store.profileName)
        let counts = Dictionary(grouping: names, by: { $0.lowercased() }).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 0) {
            SettingsFootnote("With All profiles checked, agents can also use profiles you add later. Claude in Chrome requires All profiles.")
            SettingsFootnote("Removing access closes windowless agent pages and reloads tabs where agents ran JavaScript. Unsaved changes in those tabs may be lost.")
                .padding(.bottom, 8)
            SettingsCard {
                profileCheckbox("All profiles", isOn: Binding(get: { !server.limitsProfiles }, set: { server.setAllProfiles($0) }))
                ForEach(Array(profiles.enumerated()), id: \.element) { index, id in
                    SettingsCardDivider()
                    let name = names[index]
                    let detail = (counts[name.lowercased()] ?? 0) > 1 ? profileDetail(id, index: index) : nil
                    profileCheckbox(name, detail: detail,
                                    isOn: Binding(get: { server.allowsProfile(id) }, set: { server.setProfile(id, allowed: $0) }))
                        .disabled(!server.limitsProfiles)
                }
            }
            .disabled(server.updatingProfileAccess)
            if server.updatingProfileAccess {
                SettingsFootnote("Pausing Claude in Chrome…")
            } else if let error = server.profileAccessError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11)).foregroundStyle(.red)
                    .padding(.leading, SettingsMetrics.cardRowInset).padding(.top, 6)
            } else if server.enabled && server.limitsProfiles {
                SettingsFootnote("Claude in Chrome is paused. You can still connect Claude Code through MCP.")
            }
        }
    }

    private func profileDetail(_ id: UUID?, index: Int) -> String {
        guard let id else { return "Default profile" }
        let spaces = store.spaces(usingProfile: id).map(\.title)
        return "Profile \(index + 1) · " + (spaces.isEmpty ? "No Spaces" : spaces.joined(separator: ", "))
    }

    private func profileCheckbox(_ name: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13))
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel(detail.map { "\(name), \($0)" } ?? name)
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
    }

    /// Allow local agents to control Cra, as a card that says whether agents can use Cra and which ones asked, with
    /// a big switch.
    private var statusCard: some View {
        let on = server.enabled
        let noProfiles = on && !server.hasAllowedProfiles(in: store)
        let ready = on && !noProfiles
        let allowed = server.agents.filter(\.allowed)
        return HStack(alignment: .center, spacing: 16) {
            ZStack {
                Circle().fill(ready ? Color.green.opacity(0.18) : Color.primary.opacity(0.07)).frame(width: 64, height: 64)
                ArtAgentFace(size: 34, fill: ready ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color.gray, rim: .white)
                    .offset(x: 2, y: 1)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(noProfiles ? "No profiles available to agents" : (on ? "Agents can use Cra" : "Agents can’t use Cra yet"))
                    .font(.system(size: 17, weight: .semibold))
                if server.status.hasPrefix("Could not start") {
                    // The server's own words when it couldn't listen, as the switch row used to show them.
                    Text(server.status).font(.system(size: 12)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                } else if noProfiles {
                    Text("Select a profile to let agents use Cra.").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text(on ? ((allowed.isEmpty && !server.approvesAgents) ? "Pick your agent below, then ask it to do something in Cra." : "Last tool: \(server.lastTool.isEmpty ? "none yet" : server.lastTool)")
                            : "Pick your agent below and Cra turns this on.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if !allowed.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(allowed.prefix(4)) { agent in
                            HStack(spacing: 4) {
                                ArtAgentFace(size: 10, rim: nil)
                                Text(agent.name).font(.system(size: 11, weight: .medium))
                            }
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                        }
                    }
                    .padding(.top, 3)
                }
            }
            Spacer(minLength: 8)
            Toggle("Allow local agents to control Cra", isOn: Binding(get: { server.enabled }, set: { server.setEnabled($0) }))
                .toggleStyle(.arcSwitch).labelsHidden().scaleEffect(1.35).padding(.trailing, 6)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(ready ? Color.green.opacity(0.06) : Color(nsColor: SettingsPalette.card)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(ready ? Color.green.opacity(0.35) : Color.settingsHairline, lineWidth: 1))
    }

    /// JavaScript, history, auto-approval, how long an agent stays on screen and the glow on its page, each with its
    /// picture. They wait for the switch.
    @ViewBuilder private var access: some View {
        let on = server.enabled
        SettingsFeatureCard {
            SettingsSwitchRow("Let agents run JavaScript in pages",
                              detail: "A script can read anything a page holds, including passwords Cra fills in.",
                              isOn: Binding(get: { server.allowsScripts }, set: { server.allowsScripts = $0 }), enabled: on) {
                AgentsArt.scripts
            }
            SettingsCardDivider()
            SettingsSwitchRow("Let agents read your history",
                              detail: "Agents can search browsing history in the profiles you allow.",
                              isOn: Binding(get: { server.allowsHistory }, set: { server.allowsHistory = $0 }), enabled: on) {
                AgentsArt.history
            }
            SettingsCardDivider()
            SettingsSwitchRow("Approve local agents without asking",
                              detail: "Any program on this Mac can use Cra right away, without asking you first.",
                              isOn: Binding(get: { server.approvesAgents }, set: { server.approvesAgents = $0 }), enabled: on) {
                AgentsArt.approvesAgents
            }
            SettingsCardDivider()
            // Discussion #862: agents think for seconds between steps.
            SettingsFeatureRow("Keep an agent on screen for",
                               detail: "How long the agent’s pill, cursor and face stay after its last step, so they don’t come and go while it thinks.",
                               picture: { AgentsArt.linger }) {
                Picker("Keep an agent on screen for", selection: Binding(get: { server.linger }, set: { server.linger = $0 })) {
                    ForEach(MCPAgentPresence.Linger.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().fixedSize().disabled(!on)
            }
            SettingsCardDivider()
            // Arc never had an agent, so this is off until turned on (MCPAgentPresence.PageGlow).
            SettingsSwitchRow("Glow on the page an agent controls",
                              detail: "The page an agent works in glows softly at its edges while the agent works.",
                              isOn: Binding(get: { server.pageGlow }, set: { server.pageGlow = $0 }), enabled: on) {
                AgentsArt.glow
            }
        }
    }

    @ViewBuilder private var answered: some View {
        if !server.agents.isEmpty {
            SettingsHeader("Agents that asked").padding(.top, 20)
            SettingsCard {
                ForEach(Array(server.agents.enumerated()), id: \.element.id) { index, agent in
                    if index > 0 { SettingsCardDivider() }
                    AnsweredAgentRow(agent: agent) { server.forget(agent) }
                }
            }
            SettingsFootnote(server.approvesAgents
                             ? "Forgetting an agent clears its saved answer; while auto-approval is on, it can use Cra right away."
                             : "An agent you forget asks again the next time it wants to use Cra.")
        }
    }

    private var guide: some View {
        HStack {
            Spacer()
            Button("How agents use Cra") { actions.openURL(AgentsPane.guide) }
                .buttonStyle(.link)
                .font(.system(size: 11))
        }
        .padding(.top, 14)
    }

    /// The tools agents get and what each may reach (docs/mcp.md).
    static let guide = "https://github.com/VictorKildahl/cra/blob/main/docs/mcp.md"
}

