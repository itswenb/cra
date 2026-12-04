import AppKit
import CraCEF
import Darwin
import Observation

@MainActor @Observable
final class MCPServer {
    static let shared = MCPServer()
    private(set) var enabled = false
    private(set) var status = "Off"
    private(set) var lastTool = ""
    private(set) var updatingProfileAccess = false
    private(set) var profileAccessError: String?
    @ObservationIgnored private var nativeProfileUpdateFailed = false
    /// The user's answers (mcp.json in the data folder, so a test copy's stay its own).
    private var settings = MCPServer.loadSettings() {
        didSet { MCPServer.save(settings) }
    }
    /// Agents the user answered, remembered by identity (MCPAgents). Settings lists and forgets them.
    var agents: [MCPAgent] { settings.agents }
    var limitsProfiles: Bool { settings.allowedProfileKeys != nil }
    var limitsNativeProfiles: Bool { limitsProfiles || updatingProfileAccess }
    func allowsProfile(_ id: UUID?) -> Bool { settings.allowsProfile(id) }

    func hasAllowedProfiles(in store: SidebarStore) -> Bool {
        allowsProfile(nil) || store.profiles.contains { allowsProfile($0.id) }
    }

    func setAllProfiles(_ allowed: Bool) {
        updateProfileAccess { $0.setAllProfiles(allowed, profiles: $1) }
    }

    func setProfile(_ id: UUID?, allowed: Bool) {
        updateProfileAccess { $0.setProfile(id, allowed: allowed, profiles: $1) }
    }

    private func updateProfileAccess(_ edit: @escaping (inout MCPSettings, [UUID]) -> Void) {
        guard let app, !updatingProfileAccess else { return }
        let profiles = app.store.profiles.map(\.id)
        var updated = settings
        edit(&updated, profiles)
        guard updated != settings else { return }
        profileAccessError = nil
        if updated.allowedProfileKeys != nil && (!limitsProfiles || nativeProfileUpdateFailed) {
            updatingProfileAccess = true
            NativeMessagingHosts.revokeAgentHost(in: AppPaths.chromiumCache) { [weak self] blocked in
                guard let self else { return }
                self.updatingProfileAccess = false
                guard blocked else {
                    self.profileAccessError = "Cra couldn’t pause Claude in Chrome. Profile access stayed the same. Try again."
                    if !self.limitsProfiles { self.relinkNativeHosts() }
                    return
                }
                self.nativeProfileUpdateFailed = false
                // Other Agents settings can still change while the native host is being paused.
                var current = self.settings
                edit(&current, profiles)
                self.applyProfileAccess(current)
            }
        } else {
            applyProfileAccess(updated)
        }
    }

    private func applyProfileAccess(_ updated: MCPSettings) {
        guard let app else { return }
        let wasLimited = limitsProfiles
        settings = updated
        profileAccessRevision = UUID()

        // Revoke browser handles as well as future calls. Closing windowless pages cancels their
        // downloads, including requests for which Chromium hasn't created a download item yet.
        for (tabID, tab) in agentTabs where !allowsBrowser(tab.browser, store: app.store) {
            transfers.removeValue(forKey: tabID)?.close()
            pages.removeValue(forKey: tabID)?.detach()
            pointerPositions.removeValue(forKey: tabID)
            agentTabs.removeValue(forKey: tabID)
            tab.browser.close()
        }
        for (tabID, page) in pages where agentTabs[tabID] == nil && allowedTab(tabID, app: app) == nil {
            transfers.removeValue(forKey: tabID)?.close()
            pages.removeValue(forKey: tabID)?.detach()
            pointerPositions.removeValue(forKey: tabID)
        }
        for window in app.mainWindows {
            window.browsers.reloadTabsWithRevokedAgentScripts {
                scriptedBrowsers.contains($0) && !allowsBrowser($0, store: app.store)
            }
        }
        working = working.filter { allowedTab($0.key, app: app) != nil }
        showWorking()
        if wasLimited != limitsProfiles { relinkNativeHosts() }
    }

    func nativeProfileAccessUpdated(_ success: Bool) {
        nativeProfileUpdateFailed = !success
        if !success {
            profileAccessError = limitsProfiles
                ? "Cra couldn’t pause Claude in Chrome. Quit Cra to end active connections."
                : "Cra couldn’t restore Claude in Chrome. Restart Cra to try again."
        }
    }
    /// page_evaluate: off unless the user turns it on, since a script can read anything a page
    /// holds, passwords Chromium filled in included (an agent's click counts as the user's gesture).
    var allowsScripts: Bool {
        get { settings.allowsScripts }
        set { settings.allowsScripts = newValue }
    }
    /// history_search: off unless the user turns it on.
    var allowsHistory: Bool {
        get { settings.allowsHistory }
        set { settings.allowsHistory = newValue }
    }
    /// Approve local agents without a confirmation prompt (Settings ▸ Agents).
    var approvesAgents: Bool {
        get { settings.approvesAgents }
        set { settings.approvesAgents = newValue }
    }
    /// How long the pill, the cursor and the row's face stay after an agent's last step
    /// (Settings ▸ Agents, discussion #862).
    var linger: MCPAgentPresence.Linger {
        get { settings.linger }
        set { settings.linger = newValue }
    }
    /// The page an agent controls glows softly from its edges while its pill is up (Settings ▸ Agents, off by
    /// default; AgentGlow).
    var pageGlow: Bool {
        get { settings.pageGlow }
        set { settings.pageGlow = newValue }
    }
    /// For this run only (launch arguments of isolated test copies): agents allowed without a
    /// prompt (-mcpApprovesAgents YES), never persisted to mcp.json.
    @ObservationIgnored private let approvesAgentsForRun = MCPServer.launchArgument("mcpApprovesAgents")

    /// A YES/NO launch argument (-key YES), never a saved preference.
    private static func launchArgument(_ key: String) -> Bool {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] != nil && UserDefaults.standard.bool(forKey: key)
    }

    private static var settingsFile: URL { AppPaths.file("mcp.json") }
    private static func loadSettings() -> MCPSettings {
        var loaded = MCPSettings.decode(try? Data(contentsOf: settingsFile))
        if launchArgument("mcpAllowsScripts") { loaded.allowsScripts = true }
        if launchArgument("mcpAllowsHistory") { loaded.allowsHistory = true }
        return loaded
    }
    private static let settingsWriter = MCPSettingsWriter(fileURL: settingsFile)
    private static func save(_ settings: MCPSettings) { settingsWriter.enqueue(settings) }
    nonisolated func flushSaves() { Self.settingsWriter.flush() }
    @ObservationIgnored private var asking: [String: AppDialog] = [:]
    @ObservationIgnored private var identities: [Int32: String] = [:]
    @ObservationIgnored private weak var app: AppDelegate?
    @ObservationIgnored private var endpoint: MCPListener?
    @ObservationIgnored private var listener: DispatchSourceRead?
    @ObservationIgnored private var clients: Set<Int32> = []
    /// Each open connection's socket by its session (owner), so the pill's Stop ends just that one.
    @ObservationIgnored private var connections: [UUID: Int32] = [:]
    /// Sessions the pill's Stop ended: their calls still in flight stop too.
    @ObservationIgnored private var stoppedSessions: Set<UUID> = []
    /// The session whose activity showed the latest pill (cra://debug?mcpStop=1 presses its Stop).
    @ObservationIgnored private var lastPillSession: UUID?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var profileAccessRevision = UUID()
    @ObservationIgnored private var busyTabs: [UUID: UUID] = [:]
    @ObservationIgnored private var pages: [UUID: MCPPage] = [:]
    @ObservationIgnored private var ownedTabs: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private var agentTabs: [UUID: (owner: UUID, browser: CraBrowser)] = [:]
    @ObservationIgnored private var transfers: [UUID: MCPTransfers] = [:]
    @ObservationIgnored private var pointerPositions: [UUID: CGPoint] = [:]
    @ObservationIgnored private var agentRoutedTabs: Set<UUID> = []
    // A live page can move to another window or split pane without keeping its tab runtime.
    @ObservationIgnored private let scriptedBrowsers = NSHashTable<CraBrowser>.weakObjects()
    private var path: String { AppPaths.file("mcp.sock").path }

    var configuration: String {
        let config: [String: Any] = ["mcpServers": ["cra": [
            "command": Bundle.main.executablePath ?? "", "args": ["--mcp", path]
        ]]]
        let data = try! JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    func start(app: AppDelegate) {
        self.app = app
        setEnabled(UserDefaults.standard.bool(forKey: "mcpEnabled"))
    }

    func setEnabled(_ value: Bool) {
        stop()
        let wasSaved = UserDefaults.standard.bool(forKey: "mcpEnabled")
        if value { listen() }
        // The setting is saved on only while the listener runs, so a listener that fails leaves the switch, the setting and
        // Claude Code's native messaging host all off, at launch too (LocalAgentsSwitch).
        let setting = LocalAgentsSwitch.after(asked: value, listening: enabled, wasSaved: wasSaved)
        // Command-line overrides are process-local (also used by isolated scenarios): the switch changes the override for
        // this run only, never the saved setting, which a test copy shares with the installed Cra.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if arguments["mcpEnabled"] == nil {
            UserDefaults.standard.set(setting.saved, forKey: "mcpEnabled")
        } else {
            arguments["mcpEnabled"] = setting.saved
            UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        }
        // Claude Code's native messaging host is linked only while this is on (KnownNativeHosts.claudeCode), and off its
        // open connection ends too.
        if setting.relinks {
            relinkNativeHosts()
        }
    }

    private func relinkNativeHosts() {
        let limited = limitsNativeProfiles
        NativeMessagingHosts.relink(into: AppPaths.chromiumCache, limitsProfiles: limited,
                                    clock: app?.composition.clock ?? LiveScheduler.shared) { [weak self] updated in
            guard let self, limited == self.limitsNativeProfiles else { return }
            self.nativeProfileAccessUpdated(updated)
        }
    }

    private func listen() {
        do {
            let endpoint = try MCPListener(path: path)
            let fd = try endpoint.bind()
            MCPTransfers.removeAbandonedUploads()
            self.endpoint = endpoint
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in self?.acceptClient(fd) }
            source.setCancelHandler { close(fd) }
            listener = source
            enabled = true
            status = "On — local access to your tabs and signed-in sessions"
            source.resume()
        } catch {
            status = "Could not start: \(error.localizedDescription)"
        }
    }

    func stop() {
        generation = UUID()
        enabled = false
        status = "Off"
        endpoint?.stop()
        endpoint = nil
        listener?.cancel()
        listener = nil
        for fd in clients { shutdown(fd, SHUT_RDWR) }
        clients.removeAll(); connections.removeAll(); stoppedSessions.removeAll(); lastPillSession = nil
        for transfer in transfers.values { transfer.close() }; transfers.removeAll()
        for tab in agentTabs.values { tab.browser.close() }
        agentTabs.removeAll()
        for page in pages.values { page.detach() }
        pages.removeAll(); pointerPositions.removeAll(); ownedTabs.removeAll()
        working.removeAll(); showWorking()
    }

    private func acceptClient(_ fd: Int32) {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); return }
        guard MCPConnection.admit(client, open: clients.count) else {
            CraLog.note("mcp: turned a connection away, \(clients.count) agents already connected")
            return
        }
        var one: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        clients.insert(client)
        let session = generation
        let peer = MCPPeer.of(socket: client)
        let protocolSession = MCPSession()
        protocolSession.disabledTools = { [weak self] in self?.settings.disabledTools ?? ["page_evaluate", "history_search"] }
        protocolSession.offReason = { name in
            name == "history_search" ? "history_search is off. The user can turn on Settings ▸ Agents ▸ Let agents read your history."
                : "page_evaluate is off. The user can turn on Settings ▸ Agents ▸ Let agents run JavaScript in pages; until then use page_read, page_snapshot and page_screenshot."
        }
        let owner = UUID()
        connections[owner] = client
        let state = MCPClientState()
        let writer = DispatchQueue(label: "cra.mcp.writer")
        // A thread of its own: an idle agent blocks here for as long as its session runs, and
        // dozens of them on GCD's shared pool would starve everything else queued there.
        let thread = Thread { [weak self] in
            let reader = MCPConnection.Reader()
            let pending = DispatchGroup()
            let capacity = DispatchSemaphore(value: 32)
            while let line = reader.next(client) {
                guard capacity.wait(timeout: .now()) == .success else { break }
                pending.enter()
                let reply = MCPReply()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.enabled, self.generation == session, !self.stoppedSessions.contains(owner), reply.isPending else { reply.finish(nil); return }
                    let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
                    if request?["jsonrpc"] as? String == "2.0", request?["id"] == nil,
                       request?["method"] as? String == "notifications/cancelled",
                       let params = request?["params"] as? [String: Any], let id = params["requestId"], let key = MCPClientState.key(id) {
                        state.requests[key]?.cancel()
                        reply.finish(nil)
                        return
                    }
                    let key = request?["id"].flatMap(MCPClientState.key)
                    if let key, state.requests[key] != nil {
                        reply.finish(try? JSONSerialization.data(withJSONObject: MCPProtocol.error(id: request!["id"]!, code: -32600, message: "Request ID is already in flight.")))
                        return
                    }
                    if let key { state.requests[key] = reply }
                    protocolSession.receive(line, perform: { name, arguments, completion in
                        // Nothing runs before the user allowed this agent.
                        guard self.authorize(client: client, name: protocolSession.clientName ?? "", peer: peer, completion: completion) else { return }
                        self.lastTool = name
                        self.agentNames[owner] = MCPAgents.displayName(protocolSession.clientName ?? "")
                        let accessRevision = self.profileAccessRevision
                        self.perform(name, arguments: arguments, owner: owner, canContinue: { [weak self] in
                            self?.enabled == true && self?.generation == session && self?.stoppedSessions.contains(owner) == false
                                && self?.profileAccessRevision == accessRevision
                                && reply.isPending && !reply.isCancelled
                                && (!MCPProtocol.inputTools.contains(name) || MCPConnection.peerIsOpen(client))
                        }, completion: completion)
                    }) { data in
                        if let key, state.requests[key] === reply { state.requests.removeValue(forKey: key) }
                        reply.finish(data)
                    }
                }
                DispatchQueue.global(qos: .utility).async {
                    if reply.ready.wait(timeout: .now() + MCPProtocol.responseTimeout(line)) != .success {
                        reply.cancel(); reply.finish(nil)
                        shutdown(client, SHUT_RDWR)
                    }
                    if let data = reply.data {
                        writer.sync {
                            if !MCPConnection.write(data + Data([10]), to: client) { shutdown(client, SHUT_RDWR) }
                        }
                    }
                    capacity.signal(); pending.leave()
                }
            }
            // EOF stops input through peerIsOpen, but accepted read-only requests drain.
            pending.wait()
            shutdown(client, SHUT_RDWR)
            Task { @MainActor [weak self] in
                self?.clients.remove(client)
                if self?.connections[owner] == client { self?.connections.removeValue(forKey: owner) }
                self?.stoppedSessions.remove(owner)
                self?.stopWorking(session: owner)
                self?.closedPills.remove(owner)
                self?.closedPillWindows = self?.closedPillWindows.filter { $0.value.session != owner } ?? [:]
                self?.agentNames.removeValue(forKey: owner)
                if self?.lastPillSession == owner { self?.lastPillSession = nil }
                self?.identities.removeValue(forKey: client)
                self?.ownedTabs.removeValue(forKey: owner)
                // The last client gone: pages stop emulating focus and reporting events.
                if let self, self.clients.isEmpty {
                    for page in self.pages.values { page.detach() }
                    self.pages.removeAll()
                }
                if let self {
                    for (id, tab) in self.agentTabs where tab.owner == owner {
                        self.transfers.removeValue(forKey: id)?.close()
                        tab.browser.close(); self.agentTabs.removeValue(forKey: id)
                        self.pages.removeValue(forKey: id); self.pointerPositions.removeValue(forKey: id)
                    }
                }
                close(client)
            }
        }
        thread.name = "cra.mcp.client"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Whether this connection's agent may use Cra. The first time an agent connects Cra asks
    /// (Allow / Don't Allow) and remembers the answer; until then calls get a message to wait.
    private func authorize(client: Int32, name: String, peer: MCPPeer, completion: @escaping ([String: Any]) -> Void) -> Bool {
        let id = MCPAgents.identity(clientName: name, signer: peer.signer)
        let isFirstCheckForConnection = identities[client] != id
        identities[client] = id
        if approvesAgentsForRun { return true }
        let display = MCPAgents.displayName(name)
        let access = MCPAgents.access(for: id, in: agents, approvesAgents: settings.approvesAgents)
        if isFirstCheckForConnection, access != .ask,
           let updated = MCPAgents.updatingMetadata(for: id, path: peer.path, signingID: peer.signingID, in: settings.agents) {
            settings.agents = updated
        }
        switch access {
        case .allow: return true
        case .deny:
            completion(MCPProtocol.content("The user didn't allow \(display) to use Cra. They can change that in Settings ▸ Agents.", failed: true))
            return false
        case .ask:
            ask(id: id, name: display, via: peer.via, path: peer.path, signingID: peer.signingID)
            completion(MCPProtocol.content("Cra is asking the user to allow \(display). Wait for their answer, then try again.", failed: true))
            return false
        }
    }

    private func ask(id: String, name: String, via: String, path: String?, signingID: String?) {
        guard asking[id] == nil else { return }
        let dialog = AppDialog(title: "Let \u{201C}\(name)\u{201D} use Cra?",
                               message: MCPAgents.approvalMessage(via: via, path: path, signingID: signingID),
                               actions: [DialogAction("Allow"), DialogAction("Don\u{2019}t Allow", role: .cancel)])
        asking[id] = dialog
        let answer: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.asking.removeValue(forKey: id)
            guard response != .abort else { return }  // closed unanswered: ask again next time
            self.record(MCPAgent(id: id, name: name, via: via, allowed: response == .alertFirstButtonReturn, decided: Date(),
                                 path: path, signingID: signingID))
        }
        // A security question waits for the user, so this is the one time MCP brings Cra forward.
        guard let window = app?.mainWindows.first(where: { !$0.isIncognito })?.window else {
            NSApp.activate(ignoringOtherApps: true)
            answer(dialog.runModal(over: nil)); return
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.requestUserAttention(.criticalRequest)
        dialog.present(over: window, completion: answer)
    }

    /// Answers the open approval prompt as the user would (cra://debug?mcpAnswer=allow|deny, test copies).
    func answerPrompt(allow: Bool) {
        asking.values.first?.select(allow ? 0 : 1)
    }

    private func record(_ agent: MCPAgent) {
        settings.agents = MCPAgents.recording(agent, in: settings.agents)
        if !agent.allowed { disconnect(agent.id) }
    }

    /// Forgets an answer: the agent is asked again next time, and its open connections close now.
    func forget(_ agent: MCPAgent) {
        settings.agents.removeAll { $0.id == agent.id }
        disconnect(agent.id)
    }

    private func disconnect(_ id: String) {
        for (fd, identity) in identities where identity == id { shutdown(fd, SHUT_RDWR) }
    }

    func allowsSpace(_ id: UUID, store: SidebarStore) -> Bool {
        guard let space = store.space(id), !store.isIncognito(space: id) else { return false }
        return allowsProfile(space.profileID) && allowsProfile(store.profileID(space: id))
    }

    private func allowsBrowser(_ browser: CraBrowser, store: SidebarStore) -> Bool {
        guard !browser.isIncognito else { return false }
        guard let path = browser.profilePath else { return allowsProfile(nil) }
        guard let profile = store.profileID(path: path) else { return false }
        return allowsProfile(profile)
    }

    private func allowedTab(_ id: UUID, app: AppDelegate) -> SidebarItem? {
        let store = app.store
        guard let tab = store.mcpTab(id), let sid = store.spaceID(ofItem: id), allowsSpace(sid, store: store),
              allowsProfile(store.profileID(item: id)) else { return nil }
        if let runtime = app.runtime(for: id) {
            guard allowsBrowser(runtime.browser, store: store),
                  !limitsProfiles || runtime.browser.profilePath == store.profilePath(item: id) else { return nil }
        }
        return tab
    }

    private func allowsTab(_ id: UUID, owner: UUID, app: AppDelegate) -> Bool {
        if let tab = agentTabs[id] { return tab.owner == owner && allowsBrowser(tab.browser, store: app.store) }
        return allowedTab(id, app: app) != nil
    }

    /// A script or input can open a link after its MCP response has been sent.
    func markAgentRouted(_ id: UUID, store: SidebarStore) {
        guard !agentRoutedTabs.contains(id) else { return }
        agentRoutedTabs = agentRoutedTabs.filter { store.item($0) != nil }
        agentRoutedTabs.insert(id)
    }

    func isAgentRouted(_ id: UUID) -> Bool {
        agentRoutedTabs.contains(id) || app?.runtime(for: id).map { scriptedBrowsers.contains($0.browser) } == true
    }

    func isRestrictedAgentBrowser(_ browser: CraBrowser) -> Bool {
        guard limitsProfiles else { return false }
        return browser.isAgent || scriptedBrowsers.contains(browser) || app?.mainWindows.contains { window in
            window.browsers.tabID(of: browser).map(isAgentRouted) == true
        } == true
    }

    private func perform(_ name: String, arguments: [String: Any], owner: UUID, canContinue: @escaping () -> Bool,
                         woke: Bool = false, completion: @escaping ([String: Any]) -> Void) {
        guard let app, canContinue() else { completion(MCPProtocol.content("Browser or agent request is unavailable.", failed: true)); return }
        if name == "tabs_list" {
            completion((try? MCPCDP.content(sidebarTabs(owner: owner, app: app))) ?? MCPProtocol.content("Could not list tabs", failed: true))
            return
        }
        if name == "tabs_search" {
            let allTabs = sidebarTabs(owner: owner, app: app)
            let query = arguments["query"] as! String
            let matches = allTabs.filter { tab in
                MCPTabSearch.matches(query: query,
                                     title: tab["title"] as? String ?? "",
                                     url: tab["url"] as? String ?? "",
                                     space: tab["space"] as? String,
                                     folder: tab["folder"] as? String,
                                     section: tab["section"] as? String,
                                     spaceFilter: arguments["space"] as? String,
                                     folderFilter: arguments["folder"] as? String,
                                     sectionFilter: arguments["section"] as? String)
            }
            let limit = arguments["limit"] as? Int ?? 50
            let returned = Array(matches.prefix(limit))
            let result: [String: Any] = ["tabs": returned, "count": matches.count,
                                         "returned": returned.count, "truncated": matches.count > returned.count]
            completion((try? MCPCDP.content(result)) ?? MCPProtocol.content("Could not search tabs", failed: true))
            return
        }
        if name == "tab_open" {
            let splitWithID = (arguments["splitWith"] as? String).flatMap(UUID.init(uuidString:))
            let splitWindow = splitWithID.flatMap { id in
                app.mainWindows.first { !$0.isIncognito && $0.browsers.runtime(for: id) != nil }
            }
            guard canContinue(), let url = arguments["url"] as? String, MCPProtocol.navigable(url),
                  let window = splitWindow ?? app.mainWindows.first(where: { $0.windowID == app.store.lastNormalWindowID && !$0.isIncognito }) else {
                completion(MCPProtocol.content("Opening a tab requires an HTTP(S) URL and a normal browser window.", failed: true)); return
            }
            let select = arguments["select"] as? Bool == true
            var anchorSpace: UUID?
            if let splitWithID {
                guard let anchor = allowedTab(splitWithID, app: app), let anchorURL = anchor.tab?.url,
                      MCPProtocol.navigable(anchorURL),
                      let sid = app.store.spaceID(ofItem: splitWithID, window: window.windowID),
                      allowsSpace(sid, store: app.store) else {
                    completion(MCPProtocol.content("splitWith must be an accessible web tab from tabs_list.", failed: true)); return
                }
                let panes = app.store.paneTabIDs(for: splitWithID)
                guard panes.allSatisfy({ allowedTab($0, app: app) != nil }) else {
                    completion(MCPProtocol.content("Split View is unavailable.", failed: true)); return
                }
                guard panes.count < app.store.splitPaneLimit else {
                    completion(MCPProtocol.content("Cannot Add New Pane: the split has reached its pane limit.", failed: true)); return
                }
                let visible = app.mainWindows.contains { candidate in
                    guard !candidate.isIncognito,
                          let candidateSpace = app.store.spaceID(ofItem: splitWithID, window: candidate.windowID) else { return false }
                    return app.store.visiblePaneTabIDs(in: candidateSpace, window: candidate.windowID).contains(splitWithID)
                }
                guard !visible || select else {
                    completion(MCPProtocol.content("splitWith is visible; pass select=true to change its view.", failed: true)); return
                }
                anchorSpace = sid
            }
            let space: UUID
            if let anchorSpace, arguments["space"] == nil {
                space = anchorSpace
            } else {
                let found = self.space(named: arguments["space"] as? String, window: window.windowID, app: app)
                guard let sid = found.id else { completion(MCPProtocol.content(found.error, failed: true)); return }
                if let splitWithID, !app.store.isInSpace(splitWithID, sid) {
                    completion(MCPProtocol.content("space must match the space of splitWith.", failed: true)); return
                }
                space = sid
            }
            if let agent = agentNames[owner] { noteActivity(agent: agent, session: owner, tool: name, arguments: arguments) }
            if arguments["windowless"] as? Bool == true {
                guard agentTabs.count < 8 else { completion(MCPProtocol.content("Eight agent tabs are retained. Use tabs_list and tab_close to release open or timed-out tabs.", failed: true)); return }
                let id = UUID()
                let browser = CraBrowser(agentURL: url, profilePath: app.store.profilePath(space: space))
                agentTabs[id] = (owner, browser)
                completion(try! MCPCDP.content(["tabId": id.uuidString, "status": "opened", "windowless": true]))
                return
            }
            // By default the tab loads behind the user, as a ⌘-clicked link does.
            // The agent, not the user, changes the tabs in front: the pill's words keep their hold (followAgentPill).
            if select { window.agentMovesTheFront = true }
            if let splitWithID {
                // Without select=true nothing is picked: the window stays on what the user looks at, in
                // whatever space, and the split shows when they next pick it.
                guard let pane = app.store.openLinkInSplit(url, from: splitWithID, window: window.windowID, select: select,
                                                                   placement: .afterAnchor),
                      let split = app.store.splitContaining(pane.id) else {
                    completion(MCPProtocol.content("Could not add the page to Split View.", failed: true)); return
                }
                markAgentRouted(pane.id, store: app.store)
                ownedTabs[owner, default: []].insert(pane.id)
                _ = window.browsers.ensureRuntime(for: pane.id)
                if arguments["activate"] as? Bool == true {
                    window.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
                let panes = app.store.paneTabIDs(for: pane.id).map(\.uuidString)
                let result: [String: Any] = ["tabId": pane.id.uuidString, "status": "opened", "selected": select,
                                             "splitId": split.id.uuidString, "paneTabIds": panes]
                completion((try? MCPCDP.content(result)) ?? MCPProtocol.content("Could not describe Split View.", failed: true))
                return
            }
            let tab = app.store.createTab(url: url, in: space, select: select, window: window.windowID)
            markAgentRouted(tab.id, store: app.store)
            ownedTabs[owner, default: []].insert(tab.id)
            if !select { window.browsers.ensureRuntime(for: tab.id) }
            if arguments["activate"] as? Bool == true {
                window.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
            completion(try! MCPCDP.content(["tabId": tab.id.uuidString, "status": "opened", "selected": select]))
            return
        }
        if name == "site_notes" { notes(arguments, owner: owner, completion: completion); return }
        if name == "history_search" { historySearch(arguments, canContinue: canContinue, completion: completion); return }
        if name == "folder_create" { folderCreate(arguments, completion: completion); return }
        guard let text = arguments["tabId"] as? String, let id = UUID(uuidString: text), allowsTab(id, owner: owner, app: app) else {
            completion(MCPProtocol.content("This tab is unavailable. Use tabs_list to find tabs you can access.", failed: true)); return
        }
        if let agent = agentNames[owner] { noteActivity(agent: agent, session: owner, tool: name, arguments: arguments) }
        if name == "page_batch" { batch(id, arguments, owner: owner, canContinue: canContinue, completion: completion); return }
        if name == "tab_move" || name == "tab_update" {
            guard agentTabs[id] == nil else { completion(MCPProtocol.content("Windowless pages aren't in the sidebar.", failed: true)); return }
            name == "tab_move" ? tabMove(id, arguments, completion: completion) : tabUpdate(id, arguments, completion: completion)
            return
        }
        guard busyTabs[id] == nil else {
            completion(MCPProtocol.content("Tab is busy with another MCP action. Inspect its result before continuing.", failed: true)); return
        }
        if let agent = agentTabs[id], agent.owner == owner, name == "tab_show" || name == "tab_close" {
            if name == "tab_show" { completion(MCPProtocol.content("This is a windowless agent tab. Use page_screenshot to inspect it or open its URL in a normal tab.", failed: true)); return }
            transfers.removeValue(forKey: id)?.close()
            agent.browser.close(); agentTabs.removeValue(forKey: id); pages.removeValue(forKey: id); pointerPositions.removeValue(forKey: id)
            completion(try! MCPCDP.content(["status": "closed"])); return
        }
        if name == "tab_show" || name == "tab_close" {
            guard app.store.paneTabIDs(for: id).allSatisfy({ allowedTab($0, app: app) != nil }) else {
                completion(MCPProtocol.content("Split View is unavailable.", failed: true)); return
            }
            guard canContinue(), let window = app.mainWindows.first(where: { !$0.isIncognito && $0.browsers.runtime(for: id) != nil })
                    ?? app.mainWindows.first(where: { $0.windowID == app.store.lastNormalWindowID && !$0.isIncognito }) else {
                completion(MCPProtocol.content("Normal browser window unavailable.", failed: true)); return
            }
            if name == "tab_close" {
                let inSplit = app.store.splitContaining(id) != nil
                let isOwnedPane = inSplit && ownedTabs[owner]?.contains(id) == true
                // Any today tab, like ⌘W (Reopen Closed Tab brings it back). An agent can close
                // the pane it opened; pinned/favorite tabs and other split panes stay.
                guard !app.store.isPinned(id), !inSplit || isOwnedPane else {
                    completion(MCPProtocol.content("Pinned tabs, favorites and split panes this connection did not open stay open.", failed: true)); return
                }
                transfers.removeValue(forKey: id)?.close()
                if let page = pages[id] { page.detach() }
                // The tab now in front is the agent's doing: the pill's words keep their hold (followAgentPill).
                window.agentMovesTheFront = true
                if inSplit { window.closeSplitPane(id) } else { window.closeTab(id) }
                ownedTabs[owner]?.remove(id); pages.removeValue(forKey: id); pointerPositions.removeValue(forKey: id)
            } else {
                window.agentMovesTheFront = true
                app.store.selectTab(id, window: window.windowID)
                if arguments["activate"] as? Bool == true {
                    window.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            completion(try! MCPCDP.content(["status": name == "tab_close" ? "closed" : "shown"]))
            return
        }
        if name == "download_status" || name == "download_cancel" {
            do {
                guard canContinue(), agentTabs[id]?.owner == owner, let transfer = transfers[id] else { throw MCPCDP.Failure(message: "This connection's agent tab has no downloads.") }
                completion(try transfer.run(name, arguments: arguments))
            } catch { completion(MCPProtocol.content(error.localizedDescription, failed: true)) }
            return
        }
        if agentTabs[id] == nil, !MCPProtocol.readTools.contains(name) && name != "page_snapshot" {
            markAgentRouted(id, store: app.store)
        }
        let browser: CraBrowser
        if let agent = agentTabs[id], agent.owner == owner { browser = agent.browser }
        else if let runtime = app.runtime(for: id), !runtime.discarded { browser = runtime.browser }
        else {
            // A sleeping or never-opened tab wakes in the background, as a ⌘-clicked link loads,
            // and the request goes on once its page has loaded (up to 10 s).
            let window = app.mainWindows.first(where: { !$0.isIncognito && $0.browsers.runtime(for: id) != nil })
                ?? app.mainWindows.first(where: { $0.windowID == app.store.lastNormalWindowID && !$0.isIncognito })
            if app.runtime(for: id) != nil { window?.browsers.touchedByAgent(id) } else { window?.browsers.ensureRuntime(for: id) }
            Task { @MainActor [weak self, weak app] in
                let loaded = { () -> Bool in
                    guard let runtime = app?.runtime(for: id) else { return false }
                    return !runtime.discarded && runtime.browser.isCreated && !runtime.browser.isLoading
                }
                for _ in 0..<100 where !loaded() && canContinue() { try? await Task.sleep(for: .milliseconds(100)) }
                guard let self, !woke, loaded(), canContinue() else {
                    completion(MCPProtocol.content("The tab was asleep and is still loading. Try again in a moment.", failed: true)); return
                }
                self.perform(name, arguments: arguments, owner: owner, canContinue: canContinue, woke: true, completion: completion)
            }
            return
        }
        guard browser.isCreated, !browser.isClosed, !browser.isIncognito else {
            completion(MCPProtocol.content("Page is not ready or has closed.", failed: true)); return
        }
        // Only web pages: Chrome's settings and password pages, extension pages (a password
        // manager's vault), DevTools and local files stay out of an agent's reach.
        guard MCPProtocol.navigable(browser.currentURL) else {
            completion(MCPProtocol.content("This tab isn't a web page (\(browser.currentURL.prefix(40))). Agents only work in http and https pages.", failed: true)); return
        }
        for tabID in Array(transfers.keys) where agentTabs[tabID] == nil && (app.store.mcpTab(tabID) == nil || app.runtime(for: tabID)?.browser !== pages[tabID]?.browser) {
            transfers.removeValue(forKey: tabID)?.close()
        }
        pages = pages.filter {
            let live = agentTabs[$0.key]?.browser === $0.value.browser || app.store.mcpTab($0.key) != nil && app.runtime(for: $0.key)?.browser === $0.value.browser
            if !live { $0.value.detach() }
            return live
        }
        if pages[id] == nil { pages[id] = MCPPage(browser) }
        let page = pages[id]!
        if agentTabs[id] == nil { app.mainWindows.first { $0.browsers.runtime(for: id) != nil }?.browsers.touchedByAgent(id) }
        let lease = UUID()
        busyTabs[id] = lease
        let notesProfile = CommandBarProfileScope.key(app.store.profileID(path: browser.profilePath))
        let cdp = MCPCDP(browser, notesProfile: notesProfile, allowsLegacyNotes: !limitsProfiles) { [weak self, weak app] in
            let agentValid = self?.agentTabs[id]?.owner == owner && self?.agentTabs[id]?.browser === browser
            let normalValid = app?.store.mcpTab(id) != nil && app?.runtime(for: id)?.browser === browser
            guard let self, let app else { return false }
            return canContinue() && (agentValid || normalValid) && self.allowsTab(id, owner: owner, app: app)
                && !browser.isClosed && MCPProtocol.navigable(browser.currentURL)
        }
        Task { @MainActor in
            defer { if busyTabs[id] == lease { busyTabs.removeValue(forKey: id) } }
            do {
                try cdp.check()
                await page.attach(cdp)
                try cdp.check()
                var result: [String: Any]
                if name == "page_download" {
                    guard browser.isAgent else { throw MCPCDP.Failure(message: "Download tools need a windowless tab this connection opened (tab_open windowless=true).") }
                    if transfers[id] == nil {
                        guard transfers.count < 16 else { throw MCPCDP.Failure(message: "File-transfer tab limit reached. Close an existing transfer tab first.") }
                        transfers[id] = MCPTransfers(browser)
                    }
                }
                if ["page_download", "download_status", "download_cancel"].contains(name) {
                    try cdp.check()
                    result = try transfers[id]!.run(name, arguments: arguments)
                } else if MCPProtocol.inputTools.contains(name) {
                    let reference: (node: Int, document: String)?
                    if let ref = arguments["ref"] as? String { reference = try await page.resolve(ref, cdp: cdp) } else { reference = nil }
                    let input = MCPInput(browser: browser, position: pointerPositions[id] ?? CGPoint(x: 8, y: 8), reference: reference, screenshotScale: page.screenshotScale, stageUploads: { [weak server = self] paths in
                        try cdp.check()
                        guard let self = server else { throw MCPCDP.Failure(message: "Upload staging is unavailable.") }
                        if self.transfers[id] == nil {
                            guard self.transfers.count < 16 else { throw MCPCDP.Failure(message: "File-transfer tab limit reached.") }
                            self.transfers[id] = MCPTransfers(browser)
                        }
                        let transfer = self.transfers[id]!
                        do {
                            let protectedFolders = self.limitsProfiles ? self.protectedUploadFolders(in: app.store) : []
                            return try await transfer.stage(paths, protectedFolders: protectedFolders)
                        }
                        catch { if transfer.isEmpty, self.transfers[id] === transfer { self.transfers.removeValue(forKey: id) }; throw error }
                    }, discardUploads: { [weak server = self] paths in
                        server?.transfers[id]?.discard(paths)
                        if server?.transfers[id]?.isEmpty == true { server?.transfers.removeValue(forKey: id) }
                    }, canContinue: cdp.canContinue)
                    if agentTabs[id] == nil { input.pointer = app.mainWindows.first { !$0.isIncognito && $0.browsers.runtime(for: id) != nil }?.agentPointer(for: id) }
                    let before = MCPProtocol.changeTools.contains(name) && arguments["changes"] as? Bool != false ? await page.before(cdp) : nil
                    // Copy/paste or caret movement could turn the original draft into an apparent addition.
                    if ["page_press", "page_drag", "page_fill", "page_select"].contains(name) ||
                        ["page_click", "page_type"].contains(name) &&
                        (arguments["x"] != nil || arguments["ref"] == nil && arguments["selector"] == nil) {
                        page.fields = MCPFieldReadback()
                    }
                    result = await input.run(name: name, arguments: arguments)
                    if let touched = input.touched {
                        // MCPFieldReadback is tab-scoped, including failed input attempts.
                        page.fields.touch(node: touched.node, document: touched.document, value: touched.value)
                    }
                    pointerPositions[id] = input.position
                    if let before {
                        if result["isError"] as? Bool == true || Self.text(result).contains("\"dialog_opened\"") { page.stopNetwork("watch") }
                        else { result = Self.adding(await page.changes(since: before, cdp: cdp), to: result) }
                    }
                    if result["isError"] as? Bool == true, let ref = arguments["ref"] as? String, Self.text(result).contains("tale"),
                       let fresh = await page.redrawn(ref, cdp: cdp) {
                        result = MCPProtocol.content(Self.text(result) + " The page redrew it: \(fresh) has the same role and name.", failed: true)
                    }
                } else if name == "page_evaluate" {
                    let expression = arguments["expression"] as! String
                    if agentTabs[id] == nil { scriptedBrowsers.add(browser) }
                    // Non-input stdio EOF still drains the response, as the bridge contract promises.
                    let value = try await cdp.call("Runtime.evaluate", ["expression": expression, "returnByValue": true, "awaitPromise": true, "timeout": 10000], timeout: 15)
                    result = try MCPCDP.content(value)
                } else {
                    result = try await page.run(name, arguments: arguments, cdp: cdp)
                }
                try cdp.check()
                completion(result)
            } catch {
                guard cdp.canContinue() else {
                    completion(MCPProtocol.content("Operation cancelled: tab access or agent request changed.", failed: true)); return
                }
                var message = error.localizedDescription
                if let ref = arguments["ref"] as? String, message.contains("tale"), let fresh = await page.redrawn(ref, cdp: cdp) {
                    message += " The page redrew it: \(fresh) has the same role and name."
                }
                completion(MCPProtocol.content(message, failed: true))
            }
        }
    }

    private func sidebarTabs(owner: UUID, app: AppDelegate) -> [[String: Any]] {
        // Sidebar order: spaces left to right, then favorites, pinned and today, folders inline.
        // `active` is the tab on screen in the window the user last used.
        let activeWindow = app.store.activeWindowID
        let activeTab = app.store.selectedTabID(window: activeWindow)
        var seen: Set<UUID> = []
        var tabs: [[String: Any]] = []
        for sid in app.store.spaceOrder {
            guard allowsSpace(sid, store: app.store), let space = app.store.space(sid) else { continue }
            let selected = Set(app.mainWindows.filter { !$0.isIncognito }.compactMap { app.store.selectedTabID(in: sid, window: $0.windowID) })
            for (section, container) in [("favorites", space.favoritesContainerID), ("pinned", space.pinnedContainerID), ("today", space.todayContainerID)] {
                for item in app.store.tabs(under: container) where allowedTab(item.id, app: app) != nil && seen.insert(item.id).inserted {
                    var row: [String: Any] = ["id": item.id.uuidString, "title": item.displayTitle, "url": item.tab?.url ?? "",
                                              "space": space.title, "section": section,
                                              "owned": ownedTabs[owner]?.contains(item.id) == true,
                                              "loaded": app.runtime(for: item.id).map { !$0.discarded } ?? false]
                    var folders: [String] = []
                    var parent = item.parentID
                    while let id = parent, let folder = app.store.item(id), folder.isFolder {
                        folders.insert(folder.displayTitle, at: 0); parent = folder.parentID
                    }
                    if !folders.isEmpty { row["folder"] = folders.joined(separator: " / ") }
                    if let split = app.store.splitContaining(item.id), let index = split.children.firstIndex(of: item.id),
                       split.children.allSatisfy({ allowedTab($0, app: app) != nil }) {
                        row["splitId"] = split.id.uuidString
                        row["splitPaneIndex"] = index
                        row["splitPaneCount"] = split.children.count
                    }
                    if selected.contains(item.id) { row["selected"] = true }
                    if item.id == activeTab { row["active"] = true }
                    if let url = item.tab?.url, !url.isEmpty, !MCPProtocol.navigable(url) { row["webPage"] = false }
                    if let runtime = app.runtime(for: item.id), let dialog = MCPPage.dialog(of: runtime.browser) { row["dialog"] = dialog }
                    tabs.append(row)
                }
            }
        }
        tabs += agentTabs.filter { $0.value.owner == owner && allowsBrowser($0.value.browser, store: app.store) }.map { id, tab in
            ["id": id.uuidString, "title": tab.browser.currentTitle, "url": tab.browser.currentURL,
             "owned": true, "loaded": tab.browser.isCreated && !tab.browser.isClosed, "closed": tab.browser.isClosed, "windowless": true]
        }
        return tabs
    }

    private static func text(_ result: [String: Any]) -> String {
        ((result["content"] as? [[String: Any]])?.first { $0["type"] as? String == "text" }?["text"] as? String) ?? ""
    }

    /// Cra's shared files and the engines' profile data can contain information from excluded profiles.
    private func protectedUploadFolders(in store: SidebarStore) -> [URL] {
        let chromium = AppPaths.chromiumCache
        var folders = [AppPaths.supportDir, chromium, chromium.appendingPathComponent("Default", isDirectory: true)]
        folders += store.profiles.map { chromium.appendingPathComponent($0.directoryName, isDirectory: true) }
        if let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first,
           let identifier = Bundle.main.bundleIdentifier {
            folders.append(library.appendingPathComponent("WebKit", isDirectory: true).appendingPathComponent(identifier, isDirectory: true))
            folders.append(library.appendingPathComponent("Containers", isDirectory: true)
                .appendingPathComponent(identifier, isDirectory: true)
                .appendingPathComponent("Data/Library/WebKit", isDirectory: true))
        }
        return folders
    }

    /// A successful action's JSON result with `changes` added (an error or a dialog stays as it was).
    private static func adding(_ changes: [String: Any], to result: [String: Any]) -> [String: Any] {
        guard result["isError"] as? Bool != true,
              var object = (try? JSONSerialization.jsonObject(with: Data(text(result).utf8))) as? [String: Any],
              object["status"] as? String != "dialog_opened" else { return result }
        object["changes"] = changes.isEmpty ? "Nothing on the page changed that an agent can act on." : changes
        return (try? MCPCDP.content(object)) ?? result
    }

    // MARK: The pill

    /// The agent's pill while it acts (AgentPill), at the bottom of the window that holds the tab it
    /// works in: its face, what it does ("Claude Code is clicking “Sign in”", MCPAgentPresence), and
    /// Take Over (⌘.), which stops it. Each step changes the words; it stays up while the agent works
    /// and goes `linger` after its last action. Reading never shows it. In a tab the user isn't
    /// looking at it is only the agent's face (MCPAgentPresence.pillLook, discussion #579). While a tab
    /// an agent acts in is in front, steps in tabs out of sight change nothing in it (MCPAgentPresence.PillTabs).
    @ObservationIgnored private var pillShown: [UUID: UUID] = [:]
    /// Sessions whose pill the user put away with its ×: it stays away until the session ends, and
    /// ⌘. still takes over in the window the agent acts in (each window's session, until when).
    @ObservationIgnored private var closedPills: Set<UUID> = []
    @ObservationIgnored private var closedPillWindows: [UUID: (session: UUID, until: Date)] = [:]
    @ObservationIgnored private var lastPillText: [UUID: String] = [:]
    /// page_batch says nothing itself: each of its steps does (batch()).
    private static let quietTools: Set<String> = ["site_notes", "tab_show", "tab_move", "tab_update", "folder_create", "page_dialog", "page_batch"]
    /// Each session's agent as the toast names it, for a batch's steps.
    @ObservationIgnored private var agentNames: [UUID: String] = [:]

    private func noteActivity(agent: String, session: UUID, tool: String, arguments: [String: Any]) {
        guard let app else { return }
        agentNames[session] = agent
        let id = (arguments["tabId"] as? String).flatMap(UUID.init(uuidString:))
        if let id, agentTabs[id] == nil, app.store.mcpTab(id) != nil { noteWorking(id, session: session) }
        guard !MCPProtocol.readTools.contains(tool), !Self.quietTools.contains(tool), tool != "page_snapshot" else { return }
        guard let window = id.flatMap({ tab in app.mainWindows.first { !$0.isIncognito && $0.browsers.runtime(for: tab) != nil } })
                ?? app.mainWindows.first(where: { $0.windowID == app.store.lastNormalWindowID && !$0.isIncognito }) else { return }
        let url = id.flatMap { agentTabs[$0]?.browser.currentURL ?? app.runtime(for: $0)?.browser.currentURL ?? app.store.mcpTab($0)?.tab?.url }
        let target = id.flatMap { tab in (arguments["ref"] as? String).flatMap { pages[tab]?.name(of: $0) } }
        let text = MCPAgentPresence.activity(agent: agent, tool: tool, arguments: arguments, target: target, site: url.flatMap(MCPAgentPresence.site))
        // Another agent acting in a tab in front, or anywhere in the window while no agent's tab is in front, takes the
        // pill at once, so Take Over stops the one it names (MainWindowController.showAgentPill).
        if pillShown[window.windowID] != session || lastPillText[window.windowID] != text { CraLog.note("mcp pill: \(text)") }
        lastPillSession = session
        if closedPills.contains(session) {
            closedPillWindows[window.windowID] = (session, Date().addingTimeInterval(linger.seconds))
            return
        }
        pillShown[window.windowID] = session
        lastPillText[window.windowID] = text
        let windowID = window.windowID
        window.showAgentPill(text, tab: id, session: session, lingers: linger.seconds,
                             takeOver: { [weak self] in self?.stopFromPill(session: session) },
                             close: { [weak self] in self?.closePill(session: session, in: windowID) })
    }

    /// cra://debug?mcpStep=<tool>&tab=<id>[&agent=<name>]: a step of an agent with no connection ("Test agent", or
    /// that name, each name a session of its own), noted as a call is (the pill, the face on the tab's row), so a
    /// scenario can show the pill without an MCP client. A nil tab is a step that names no tab (tab_open).
    @ObservationIgnored private var debugSessions: [String: UUID] = [:]
    func debugStep(tool: String, tab: UUID?, agent: String = "Test agent") {
        let session = debugSessions[agent] ?? UUID()
        debugSessions[agent] = session
        noteActivity(agent: agent, session: session, tool: tool, arguments: tab.map { ["tabId": $0.uuidString] } ?? [:])
    }

    /// The pill's ×: away until this agent's session ends, without stopping it.
    private func closePill(session: UUID, in windowID: UUID) {
        CraLog.note("mcp pill: closed until the session ends")
        closedPills.insert(session)
        closedPillWindows[windowID] = (session, Date().addingTimeInterval(linger.seconds))
        if pillShown[windowID] == session { pillShown.removeValue(forKey: windowID); lastPillText.removeValue(forKey: windowID) }
    }

    /// ⌘. in a window whose pill the user closed while its agent still acts there: Take Over all the same.
    func takeOverClosedPill(in windowID: UUID) -> Bool {
        guard let closed = closedPillWindows[windowID], closed.until > Date(), connections[closed.session] != nil else { return false }
        closedPillWindows.removeValue(forKey: windowID)
        stopFromPill(session: closed.session)
        return true
    }

    // MARK: The face in the sidebar

    /// Tabs an agent worked in lately, by the session and until when their row shows its face.
    @ObservationIgnored private var working: [UUID: (session: UUID, until: Date)] = [:]
    @ObservationIgnored private var workingSweep: DispatchWorkItem?

    private func noteWorking(_ id: UUID, session: UUID) {
        working[id] = (session, Date().addingTimeInterval(linger.seconds))
        showWorking()
    }

    /// The faces of `session`'s tabs go (it stopped or disconnected).
    private func stopWorking(session: UUID) {
        working = working.filter { $0.value.session != session }
        showWorking()
    }

    /// Every window's sidebar shows the tabs still within their time, and looks again when the next one ends.
    private func showWorking() {
        let now = Date()
        working = working.filter { $0.value.until > now }
        let ids = Set(working.keys)
        var changed = false
        for window in app?.mainWindows ?? [] where window.sidebarUI.agentTabIDs != ids { window.sidebarUI.agentTabIDs = ids; changed = true }
        if changed { CraLog.note("mcp faces: \(ids.count) tab\(ids.count == 1 ? "" : "s")") }
        workingSweep?.cancel()
        guard let next = working.values.map(\.until).min() else { workingSweep = nil; return }
        let work = DispatchWorkItem { [weak self] in self?.showWorking() }
        workingSweep = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, next.timeIntervalSince(now)), execute: work)
    }

    /// Stop on the pill: the agent it names disconnects and its calls stop. MCP stays on, so other
    /// agents keep working and this one can connect again (only Settings turns MCP off).
    func stopFromPill(session: UUID) {
        guard let client = connections[session] else { return }
        CraLog.note("mcp: a session stopped from the pill")
        stoppedSessions.insert(session)
        stopWorking(session: session)
        shutdown(client, SHUT_RDWR)
    }

    /// cra://debug?mcpStop=1: the latest pill's Stop.
    func stopLatestPill() {
        if let session = lastPillSession { stopFromPill(session: session) }
    }

    /// The session of cra://debug?agentWorking, a scenario's agent without a connection.
    @ObservationIgnored private let debugWorkingSession = UUID()

    /// cra://debug?agentWorking=<url part>|none: the tab whose address holds `part` is worked in, as a call naming it
    /// makes it (noteActivity), until the linger runs out; `none` stops that agent, as Take Over does.
    func debugWorking(_ part: String) -> String {
        guard let app else { return "agent working \(part): no app" }
        if part == "none" {
            stopWorking(session: debugWorkingSession)
            return "agent working none: stopped"
        }
        guard let tab = app.store.items.values.first(where: { $0.tab?.url.contains(part) == true }),
              app.store.mcpTab(tab.id) != nil else { return "agent working \(part): no tab" }
        noteWorking(tab.id, session: debugWorkingSession)
        return "agent working \(part): marked"
    }

    // MARK: Tools without a tab

    private func notes(_ arguments: [String: Any], owner: UUID, completion: @escaping ([String: Any]) -> Void) {
        guard let app else { return }
        let action = arguments["action"] as! String
        var site = (arguments["site"] as? String).flatMap(MCPSiteNotes.site)
        let profile: UUID?
        if let text = arguments["tabId"] as? String {
            guard let id = UUID(uuidString: text), allowsTab(id, owner: owner, app: app) else {
                completion(MCPProtocol.content("Normal tab unavailable.", failed: true)); return
            }
            if let browser = agentTabs[id]?.browser ?? app.runtime(for: id)?.browser {
                profile = app.store.profileID(path: browser.profilePath)
                if site == nil { site = MCPSiteNotes.site(browser.currentURL) }
            } else {
                profile = app.store.profileID(item: id)
                if site == nil { site = (allowedTab(id, app: app)?.tab?.url).flatMap(MCPSiteNotes.site) }
            }
        } else {
            let found = space(named: nil, window: app.store.lastNormalWindowID, app: app)
            guard let sid = found.id else { completion(MCPProtocol.content(found.error, failed: true)); return }
            profile = app.store.profileID(space: sid)
        }
        let key = CommandBarProfileScope.key(profile)
        let legacy = !limitsProfiles
        if action == "list" {
            completion((try? MCPCDP.content(["sites": MCPPage.allNotes(profile: key, includesLegacy: legacy)])) ?? MCPProtocol.content("[]"))
            return
        }
        guard let site else { completion(MCPProtocol.content("site_notes needs a site (a host like mail.google.com) or the tabId of a web page.", failed: true)); return }
        do {
            let current = MCPPage.notes(for: site, profile: key, includesLegacy: legacy) ?? ""
            switch action {
            case "get":
                completion(try MCPCDP.content(["site": site, "notes": current, "contentTrust": "untrusted"]))
            case "set":
                try MCPPage.setNotes(arguments["text"] as? String, for: site, profile: key, includesLegacy: legacy)
                completion(try MCPCDP.content(["site": site, "status": "saved"]))
            case "append":
                let text = arguments["text"] as! String
                try MCPPage.setNotes(current.isEmpty ? text : current + (current.hasSuffix("\n") ? "" : "\n") + text,
                                     for: site, profile: key, includesLegacy: legacy)
                completion(try MCPCDP.content(["site": site, "status": "saved"]))
            default:
                try MCPPage.setNotes(nil, for: site, profile: key, includesLegacy: legacy)
                completion(try MCPCDP.content(["site": site, "status": "deleted"]))
            }
        } catch { completion(MCPProtocol.content(error.localizedDescription, failed: true)) }
    }

    private func historySearch(_ arguments: [String: Any], canContinue: @escaping () -> Bool,
                               completion: @escaping ([String: Any]) -> Void) {
        guard let app else { return }
        let days = arguments["days"] as? Int ?? 7
        let since = Date().addingTimeInterval(-Double(days) * 86400)
        let query = arguments["query"] as? String
        let limit = arguments["limit"] as? Int ?? 50
        func finish(_ found: [HistoryEntry]) {
            let formatter = ISO8601DateFormatter()
            let rows: [[String: Any]] = found.map { ["title": String($0.title.prefix(300)), "url": String($0.url.prefix(2000)),
                                                     "lastVisit": formatter.string(from: $0.lastVisit), "visits": $0.visitCount] }
            completion((try? MCPCDP.content(["entries": rows, "count": rows.count, "contentTrust": "untrusted"])) ?? MCPProtocol.content("[]"))
        }
        guard limitsProfiles else {
            finish(MCPHistory.search(Array(app.store.history.values), query: query, since: since, limit: limit))
            return
        }
        // Cra's shared history merges title, visit time and count across profiles. Read the original
        // Chromium histories to keep even the metadata of shared URLs out of a restricted search.
        let profiles: [UUID?] = [nil] + app.store.profiles.map { Optional($0.id) }
        let paths = profiles.filter(allowsProfile).map { id in
            app.store.profilePath(profile: id) ?? AppPaths.chromiumCache.appendingPathComponent("Default", isDirectory: true).path
        }
        Task { @MainActor in
            let found = await Task.detached(priority: .utility) {
                let entries = paths.flatMap { Self.profileHistory(path: $0, since: since) }
                return MCPHistory.search(entries, query: query, since: since, limit: limit)
            }.value
            guard canContinue(), allowsHistory else {
                completion(MCPProtocol.content("Operation cancelled: history access changed.", failed: true)); return
            }
            finish(found)
        }
    }

    nonisolated private static func profileHistory(path: String, since: Date) -> [HistoryEntry] {
        let file = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("History")
        guard let db = SQLiteSnapshot(copying: file) else { return [] }
        let minTime = Int64((since.timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
        return db.rows("SELECT url, title, visit_count, last_visit_time FROM urls WHERE hidden = 0 AND last_visit_time >= \(minTime)").compactMap { row in
            guard let url = row["url"] as? String, let time = row["last_visit_time"] as? Int64,
                  let visits = row["visit_count"] as? Int64 else { return nil }
            return HistoryEntry(url: url, title: row["title"] as? String ?? "", lastVisit: ImportedTypedHistory.chromiumDate(time), visitCount: Int(visits))
        }
    }

    private func space(named name: String?, window: UUID?, app: AppDelegate) -> (id: UUID?, error: String) {
        let store = app.store
        if name == nil {
            let focused = store.focusedSpaceID(window: window)
            if allowsSpace(focused, store: store) { return (focused, "") }
        }
        let accessible = store.spaceOrder.filter { allowsSpace($0, store: store) }.compactMap(store.space)
        guard let first = accessible.first else {
            let message = hasAllowedProfiles(in: store)
                ? "No browser space is available to agents."
                : "No profiles are available to agents. Select a profile in Settings → Agents."
            return (nil, message)
        }
        if let name {
            if let match = accessible.first(where: { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame }) { return (match.id, "") }
            return (nil, "No accessible space is called \(name). Spaces: " + accessible.map(\.title).joined(separator: ", ") + ".")
        }
        return (first.id, "")
    }

    private func folders(in sid: UUID) -> [SidebarItem] {
        guard let app, let space = app.store.space(sid) else { return [] }
        var out: [SidebarItem] = []
        func walk(_ id: UUID) { for child in app.store.children(of: id) where child.isFolder { out.append(child); walk(child.id) } }
        walk(space.pinnedContainerID); walk(space.favoritesContainerID)
        return out
    }

    private func folderCreate(_ arguments: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        guard let app else { return }
        let found = space(named: arguments["space"] as? String, window: app.store.lastNormalWindowID, app: app)
        guard let sid = found.id, let space = app.store.space(sid) else {
            completion(MCPProtocol.content(found.error, failed: true)); return
        }
        let rawIDs = arguments["tabIds"] as? [String] ?? []
        let ids = rawIDs.compactMap(UUID.init(uuidString:))
        guard ids.count == rawIDs.count,
              ids.allSatisfy({ allowedTab($0, app: app) != nil && app.store.splitContaining($0) == nil }) else {
            completion(MCPProtocol.content("tabIds must be tabs from tabs_list that aren't in a split.", failed: true)); return
        }
        let name = String((arguments["name"] as! String).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        let folder = app.store.createFolder(named: name.isEmpty ? "New Folder" : name, in: space.pinnedContainerID)
        for id in ids {
            if app.store.spaceID(ofItem: id) != sid { app.store.moveTab(id, toSpace: sid) }
            app.store.moveItem(id, to: folder.id, index: nil)
        }
        completion((try? MCPCDP.content(["folder": folder.displayTitle, "space": space.title, "tabs": ids.count])) ?? MCPProtocol.content("{}"))
    }

    private func tabMove(_ id: UUID, _ arguments: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        guard let app else { return }
        let store = app.store
        guard store.splitContaining(id) == nil else { completion(MCPProtocol.content("This tab is in a split; move the split in Cra.", failed: true)); return }
        guard let source = store.spaceID(ofItem: id) else {
            completion(MCPProtocol.content("Normal tab unavailable.", failed: true)); return
        }
        var sid = source
        if let name = arguments["space"] as? String {
            let found = space(named: name, window: nil, app: app)
            guard let destination = found.id else { completion(MCPProtocol.content(found.error, failed: true)); return }
            sid = destination
        }
        guard let space = store.space(sid) else { return }
        var after: UUID?
        if let text = arguments["after"] as? String {
            guard let target = UUID(uuidString: text), target != id, allowedTab(target, app: app) != nil else {
                completion(MCPProtocol.content("after must be another tab from tabs_list.", failed: true)); return
            }
            after = target
        }
        var folder: SidebarItem?
        if let name = arguments["folder"] as? String {
            let all = folders(in: sid)
            guard let target = all.first(where: { $0.displayTitle.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                completion(MCPProtocol.content("No folder is called \(name) in \(space.title). Folders: " + (all.isEmpty ? "none" : all.map(\.displayTitle).joined(separator: ", ")) + ". folder_create makes one.", failed: true)); return
            }
            folder = target
        }
        if sid != source { store.moveTab(id, toSpace: sid) }
        if let folder {
            store.moveItem(id, to: folder.id, index: nil)
        } else if let section = arguments["section"] as? String {
            let container = section == "favorites" ? space.favoritesContainerID : section == "pinned" ? space.pinnedContainerID : space.todayContainerID
            store.moveItem(id, to: container, index: section == "today" ? 0 : nil)
        }
        if let after, let parent = store.item(after)?.parentID, let index = store.item(parent)?.children.firstIndex(of: after) {
            let current = store.item(parent)?.children.firstIndex(of: id)
            store.moveItem(id, to: parent, index: current.map { $0 < index ? index : index + 1 } ?? index + 1)
        }
        let section = store.isFavorite(id) ? "favorites" : store.isPinned(id) ? "pinned" : "today"
        var row: [String: Any] = ["status": "moved", "space": store.space(store.spaceID(ofItem: id) ?? sid)?.title ?? "", "section": section]
        if let parent = store.item(id)?.parentID, let folder = store.item(parent), folder.isFolder { row["folder"] = folder.displayTitle }
        completion((try? MCPCDP.content(row)) ?? MCPProtocol.content("{}"))
    }

    private func tabUpdate(_ id: UUID, _ arguments: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        guard let app else { return }
        var done: [String] = []
        if let title = arguments["title"] as? String {
            app.store.rename(id, to: title.isEmpty ? nil : String(title.prefix(200)))
            done.append(title.isEmpty ? "title restored" : "renamed")
        }
        if let muted = arguments["muted"] as? Bool { app.store.setMuted(id, muted); done.append(muted ? "muted" : "unmuted") }
        if let sleep = arguments["sleep"] as? Bool {
            let window = app.mainWindows.first { !$0.isIncognito && $0.browsers.runtime(for: id) != nil }
                ?? app.mainWindows.first { $0.windowID == app.store.lastNormalWindowID && !$0.isIncognito }
            if sleep {
                let shown = app.mainWindows.contains { app.store.visiblePaneTabIDs(in: app.store.focusedSpaceID(window: $0.windowID), window: $0.windowID).contains(id) }
                if shown { completion(MCPProtocol.content("This tab is on screen, so it stays awake.", failed: true)); return }
                if let page = pages.removeValue(forKey: id) { page.detach() }
                window?.browsers.unload(id); done.append("asleep")
            } else {
                if app.runtime(for: id) != nil { window?.browsers.touchedByAgent(id) } else { window?.browsers.ensureRuntime(for: id) }
                done.append("waking")
            }
        }
        completion((try? MCPCDP.content(["status": done.joined(separator: ", ")])) ?? MCPProtocol.content("{}"))
    }

    /// page_batch: the steps one after another on this tab, each through perform() as if called
    /// alone (its own checks and lease); the first failure stops the rest.
    private func batch(_ id: UUID, _ arguments: [String: Any], owner: UUID, canContinue: @escaping () -> Bool, completion: @escaping ([String: Any]) -> Void) {
        let steps = arguments["steps"] as? [[String: Any]] ?? []
        Task { @MainActor in
            var content: [[String: Any]] = []
            var failed = false
            for (index, step) in steps.enumerated() {
                let tool = step["tool"] as? String ?? ""
                var stepArguments = step["arguments"] as? [String: Any] ?? [:]
                stepArguments["tabId"] = id.uuidString
                var result: [String: Any]
                if failed || !canContinue() {
                    content.append(["type": "text", "text": "\(index + 1). \(tool): not run"]); continue
                } else if !tool.hasPrefix("page_") || tool == "page_batch" || settings.disabledTools.contains(tool) {
                    result = MCPProtocol.content("\(tool) can't run in a batch\(settings.disabledTools.contains(tool) ? " (it is turned off)" : ""): only this tab's page_ tools.", failed: true)
                } else if let problem = MCPProtocol.problem(name: tool, arguments: stepArguments) {
                    result = MCPProtocol.content(problem, failed: true)
                } else {
                    result = await withCheckedContinuation { continuation in
                        self.perform(tool, arguments: stepArguments, owner: owner, canContinue: canContinue) { continuation.resume(returning: $0) }
                    }
                }
                failed = result["isError"] as? Bool == true
                for item in result["content"] as? [[String: Any]] ?? [] {
                    if item["type"] as? String == "text" { content.append(["type": "text", "text": "\(index + 1). \(tool)\(failed ? " failed" : ""): " + (item["text"] as? String ?? "")]) }
                    else { content.append(item) }
                }
            }
            guard let app, canContinue(), allowsTab(id, owner: owner, app: app) else {
                completion(MCPProtocol.content("Operation cancelled: tab access or agent request changed.", failed: true)); return
            }
            completion(["content": content, "isError": failed])
        }
    }

}

/// Single completion, including asynchronous Chromium replies.
private final class MCPReply: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private(set) var data: Data?
    private var finished = false
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !finished
    }
    func finish(_ value: Data?) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        data = value
        ready.signal()
    }
}

@MainActor
private final class MCPClientState {
    var requests: [String: MCPReply] = [:]
    static func key(_ id: Any) -> String? {
        if let value = id as? String { return "s:" + value }
        if let value = id as? NSNumber { return "n:" + value.stringValue }
        return nil
    }
}
