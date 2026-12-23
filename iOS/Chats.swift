import Foundation
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Root Entry View

struct Chats: View {
    let api: API
    let disconnect: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var store: ChatsStore
    @State private var searchText = ""
    @State private var showDisconnectConfirmation = false

    init(api: API, disconnect: @escaping () -> Void) {
        self.api = api
        self.disconnect = disconnect
        _store = State(initialValue: ChatsStore(api: api))
    }

    var body: some View {
        NavigationStack(path: $store.path) {
            SessionListView(
                store: store,
                searchText: $searchText,
                onNewChat: {
                    store.openNewChat()
                },
                onRequestDisconnect: {
                    showDisconnectConfirmation = true
                }
            )
            .navigationDestination(for: ChatRoute.self) { route in
                switch route {
                case .chat(let chatID):
                    ChatDetailView(store: store, chatID: chatID)
                case .newChat(let draftID):
                    NewChatView(store: store, draftID: draftID)
                case .archived:
                    ArchivedSessionsView(store: store)
                }
            }
        }
        .tint(Color.ink)
        .confirmationDialog(
            "Disconnect from Mac?",
            isPresented: $showDisconnectConfirmation,
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive) {
                store.cancelAllWork()
                store.forgetSaved()
                AppUpdate.shared.forget()
                disconnect()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if store.hasAnyBusyWork {
                Text("Sessions already running on your Mac will keep running there. You will need to pair again to reconnect.")
            } else {
                Text("You will need to pair again to view or continue chats on this Mac.")
            }
        }
        .task {
            await store.loadInitialDataIfNeeded()
            await AppUpdate.shared.refresh(api: store.api)
        }
        .task(id: listPollingKey) {
            guard scenePhase == .active, store.shouldPollSessionsList else { return }
            await store.pollSessionsLoop()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task {
                    await AppUpdate.shared.refresh(api: store.api) // at most once an hour, like Tally
                    await store.refreshSessions(userInitiated: false)
                    if let activeChatID = store.activeDetailChatID {
                        await store.loadHistory(for: activeChatID, userInitiated: false)
                    }
                }
            }
        }
    }

    private var listPollingKey: String {
        // hasActiveRun too: a run that starts mid-sleep switches to the fast cadence at once.
        "\(scenePhase == .active)-\(store.shouldPollSessionsList)-\(store.hasActiveRun)"
    }
}

// MARK: - Navigation & Domain Helpers

private enum ChatRoute: Hashable {
    case chat(String)
    case newChat(UUID)
    case archived
}

private enum ChatStatusKind: Equatable {
    case running
    case queued, suspended
    case idle
    case stopped
    case failed
    case unknown(String)

    init(rawStatus: String) {
        let normalized = rawStatus
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch normalized {
        case "running", "busy", "working", "in_progress", "in-progress", "streaming", "active", "thinking", "starting", "pending":
            self = .running
        case "suspended": self = .suspended
        case "queued":
            self = .queued
        case "idle", "ready", "done", "completed", "":
            self = .idle
        case "stopped", "cancelled", "canceled", "interrupted", "aborted":
            self = .stopped
        case "error", "failed", "errored":
            self = .failed
        default:
            self = .unknown(rawStatus.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    var isBusy: Bool {
        switch self {
        case .running, .queued, .suspended:
            return true
        case .idle, .stopped, .failed, .unknown:
            return false
        }
    }

    var label: String {
        switch self {
        case .running:
            return "Running"
        case .suspended: return "Waiting"
        case .queued:
            return "Queued"
        case .idle:
            return "Idle"
        case .stopped:
            return "Stopped"
        case .failed:
            return "Error"
        case .unknown(let raw):
            return raw.isEmpty ? "Idle" : raw.capitalized
        }
    }

    var tintColor: Color {
        switch self {
        case .running:
            return .ink
        case .queued, .suspended:
            return .orange
        case .idle:
            return .secondary
        case .stopped:
            return .secondary
        case .failed:
            return .red
        case .unknown:
            return .secondary
        }
    }
}

private enum ModelSelection: Hashable {
    case macDefault
    case discovered(ModelChoice)
    case manual(provider: String, id: String)

    var apiModel: ModelChoice? {
        switch self {
        case .macDefault:
            return nil
        case .discovered(let choice):
            return choice
        case .manual(let provider, let id):
            let trimmedProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedProvider.isEmpty, !trimmedID.isEmpty else { return nil }
            return ModelChoice(provider: trimmedProvider, id: trimmedID, name: trimmedID)
        }
    }

    var shortLabel: String {
        switch self {
        case .macDefault:
            return "Mac default"
        case .discovered(let choice):
            return choice.displayName
        case .manual(let provider, let id):
            let p = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            let i = id.trimmingCharacters(in: .whitespacesAndNewlines)
            return p.isEmpty ? i : "\(p) / \(i)"
        }
    }
}

private extension ModelChoice {
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? id : trimmed
    }

    var subtitleText: String? {
        let p = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let i = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty && i == displayName { return nil }
        if p.isEmpty { return i }
        if i == displayName { return p }
        return "\(p) · \(i)"
    }
}

private enum RunningActionMode: String, CaseIterable, Identifiable {
    case queue
    case steer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .steer: return "Steer"
        case .queue: return "Queue"
        }
    }

    var placeholder: String {
        switch self {
        case .steer: return "Steer current run…"
        case .queue: return "Queue next message…"
        }
    }

    var iconName: String {
        switch self {
        case .steer: return "arrow.triangle.branch"
        case .queue: return "text.append"
        }
    }

    var successNotice: String {
        switch self {
        case .steer: return "Steer sent"
        case .queue: return "Added to queue"
        }
    }
}

private enum DraftPhase: Equatable {
    case composing
    case sending(prompt: String)
    case failed(message: String)
}

private struct NewChatDraft: Identifiable, Equatable {
    // The session this one continues from. after: the reply to stop at, else all of it.
    struct Fork: Equatable { let id, title: String; let after: String? }
    let id: UUID
    var promptText: String = ""
    var photos: [Data] = []
    var modelSelection: ModelSelection = .macDefault
    var effort: String?
    var speed: String?
    var fullAccess = false   // Aside's "Full access" permission; Guard (ask first) otherwise
    var fork: Fork?
    var picksModel = false   // opens with the model list: the reason for this fork
    var phase: DraftPhase = .composing
    var createdAt: Date = Date()

    var isSending: Bool {
        if case .sending = phase { return true }
        return false
    }

    var isVisibleInList: Bool {
        switch phase {
        case .sending, .failed:
            return true
        case .composing:
            return !photos.isEmpty || !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var listTitle: String {
        switch phase {
        case .sending(let prompt):
            return prompt
        case .failed, .composing:
            let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? (photos.isEmpty ? "New session" : "Photo") : trimmed
        }
    }
}

private struct PendingResume: Equatable {
    var accepted: Bool = false
}

private struct ChatErrorState: Equatable {
    let message: String
    let restorablePrompt: String?
}

private struct DisplayMessage: Identifiable, Hashable {
    enum RoleKind: Hashable {
        case user
        case assistant
        case other(String)

        init(rawRole: String) {
            let trimmed = rawRole.trimmingCharacters(in: .whitespacesAndNewlines)
            switch trimmed.lowercased() {
            case "user", "human":
                self = .user
            case "assistant", "model", "agent", "ai":
                self = .assistant
            default:
                self = .other(trimmed.isEmpty ? "System" : trimmed.capitalized)
            }
        }
    }

    let id: String
    let role: RoleKind
    let text: String
    let isOptimistic: Bool
    let startedAt, endedAt: String?
    let canCopyReply: Bool
    let canFork: Bool   // a saved reply: the Mac finds it by its event
    let images: [String]
    var steps: [Step] = []
    var notice: Notice?
    var workedMs: Double?
}

@MainActor
private enum DateHelper {
    private static func parse(_ isoString: String) -> Date? {
        (try? Date(isoString, strategy: .iso8601.time(includingFractionalSeconds: true)))
            ?? (try? Date(isoString, strategy: .iso8601))
    }

    static func date(_ value: String) -> Date? { parse(value) }

    // Aside's list time: "now", "5m", "2h", "3d", then a short date.
    static func compact(_ value: String) -> String {
        guard let date = parse(value) else { return "" }
        let seconds = max(0, Date.now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 { return "\(Int(seconds / 3600))h" }
        if seconds < 7 * 86400 { return "\(Int(seconds / 86400))d" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    // "12s", "3m", "1h 5m": how long a run has been going.
    static func span(from start: Date) -> String {
        let s = Int(max(0, Date.now.timeIntervalSince(start)))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }

    static func turnTime(_ value: String?) -> String? {
        guard let value, let date = parse(value) else { return nil }
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .standard)
    }

    static func relativeString(for isoString: String) -> String {
        guard let date = parse(isoString) else { return "" }
        if abs(date.timeIntervalSinceNow) < 45 { return "Just now" }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}

// MARK: - Store

@MainActor
@Observable
private final class ChatsStore {
    let api: API

    var path: [ChatRoute] = []

    // Sessions list state
    var sessions: [Chat] = []
    var hasLoadedSessions = false
    var sessionsAttempted = false   // a first load finished, well or not: before that, the list shows a spinner
    var isRefreshingSessions = false
    var sessionsError: String?
    var backgroundSyncIssue: String?
    private var backgroundFailures = 0 // one dropped poll on shaky Wi-Fi shouldn't flash a banner

    // Models state
    var discoveredModels: [ModelChoice] = []
    var hasLoadedModels = false
    var isLoadingModels = false
    var modelsError: String?

    // New chat drafts (survive returning to list while pending)
    var drafts: [NewChatDraft] = []

    // Per-chat detail state
    var messagesByChat: [String: [Message]] = [:]
    var extendedHistory = Set<String>()
    var loadedHistoryIDs: Set<String> = []
    var loadingHistoryIDs: Set<String> = []
    var historyErrorByChat: [String: String] = [:]

    var composerTextByChat: [String: String] = [:] { didSet { saveSoon() } }
    var photosByChat: [String: [Data]] = [:]
    var runningModeByChat: [String: RunningActionMode] = [:]
    var pendingResumeByChat: [String: PendingResume] = [:]
    var pendingTurnByChat: [String: PendingTurn] = [:]
    var actionErrorByChat: [String: ChatErrorState] = [:]
    var submittingQuickActionChatIDs: Set<String> = []
    var stoppingChatIDs: Set<String> = []
    var noticeByChat: [String: String] = [:]

    // Internal non-observed bookkeeping
    @ObservationIgnored private var sessionsGeneration = 0
    @ObservationIgnored private var historyGenerationByChat: [String: Int] = [:]
    @ObservationIgnored private var historyByChat: [String: API.History] = [:] // the last replies, to ask only for changes
    @ObservationIgnored private var activeTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var noticeTasksByChat: [String: Task<Void, Never>] = [:]

    init(api: API) {
        self.api = api
        // Paint the last sessions list and your drafts at once, then refresh from the Mac.
        if let data = try? Data(contentsOf: Self.cacheURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            sessions = saved.sessions
            composerTextByChat = saved.drafts
            readOnPhone = saved.read ?? [:]
        }
    }

    // Sessions read on this phone, by the update that was read. Only Aside's apps can mark a session read, so without
    // this a session read here stays unread (dot, filter and badge) until it is opened on the Mac.
    var readOnPhone: [String: String] = [:]
    func isUnread(_ chat: Chat) -> Bool { chat.unread == true && readOnPhone[chat.id] != chat.updatedAt }
    var unreadCount: Int { sessions.filter { isUnread($0) && !ChatStatusKind(rawStatus: $0.status).isBusy }.count }
    func markRead(_ id: String) {
        guard let chat = chat(for: id), chat.unread == true, readOnPhone[id] != chat.updatedAt else { return }
        readOnPhone[id] = chat.updatedAt
        UNUserNotificationCenter.current().setBadgeCount(unreadCount)
        saveSoon()
    }

    // On the phone only, in the app's cache folder, readable only while the phone is unlocked.
    private struct Saved: Codable { var sessions: [Chat]; var drafts: [String: String]; var read: [String: String]? }
    private static let cacheURL = URL.cachesDirectory.appending(path: "farside-saved.json")
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private func saveSoon() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300)) // typing a draft writes once per pause, not per key
            guard let self, !Task.isCancelled, !self.disconnected else { return }
            let ids = Set(self.sessions.map(\.id))
            let saved = Saved(sessions: self.sessions, drafts: self.composerTextByChat.filter { !$0.value.isEmpty },
                              read: self.readOnPhone.filter { ids.contains($0.key) })
            try? JSONEncoder().encode(saved).write(to: Self.cacheURL, options: [.atomic, .completeFileProtection])
        }
    }

    // Disconnect forgets everything this phone kept about the Mac's sessions.
    func forgetSaved() {
        saveTask?.cancel()
        try? FileManager.default.removeItem(at: Self.cacheURL)
        UNUserNotificationCenter.current().setBadgeCount(0) // no Mac, no unread sessions to count
    }

    var visibleDraftsInList: [NewChatDraft] {
        drafts
            .filter { $0.isVisibleInList }
            .sorted { $0.createdAt > $1.createdAt }
    }

    var activeDetailChatID: String? {
        guard case .chat(let id) = path.last else { return nil }
        return id
    }

    var hasAnyBusyWork: Bool {
        if drafts.contains(where: { $0.isSending }) { return true }
        if !pendingResumeByChat.isEmpty { return true }
        return sessions.contains { ChatStatusKind(rawStatus: $0.status).isBusy }
    }

    // Something is working right now (not just waiting for you on the Mac).
    var hasActiveRun: Bool {
        drafts.contains(where: { $0.isSending }) || !pendingResumeByChat.isEmpty
            || sessions.contains { let kind = ChatStatusKind(rawStatus: $0.status); return kind.isBusy && kind != .suspended }
    }

    // The list keeps itself current whenever it is on screen: fast while a run works, slowly otherwise, so sessions
    // and routine runs started on the Mac appear without a pull.
    var shouldPollSessionsList: Bool {
        activeDetailChatID == nil
    }

    func chat(for id: String) -> Chat? {
        sessions.first { $0.id == id } ?? archivedSessions.first { $0.id == id }
    }

    // Archived sessions (Aside's Settings > Archived chats): opened read-only from the Archived screen.
    var archivedSessions: [Chat] = []
    // Subagent sessions opened from a step, with their parent: not in the list, read-only here.
    var childSessions: [String: String] = [:]
    // Routine runs opened from Routines: Aside's list leaves them out, and they don't take follow-ups.
    var routineRuns = Set<String>()

    func remove(_ id: String, delete: Bool) async throws {
        try await api.remove(id, permanently: delete)
        sessions.removeAll { $0.id == id }
        archivedSessions.removeAll { $0.id == id }
        pendingTurnByChat[id] = nil
        composerTextByChat[id] = nil
        photosByChat[id] = nil
        // Return now, so an open conversation closes at once instead of showing an empty one while the list reloads.
        Task {
            await refreshSessions(userInitiated: true, force: true)
            messagesByChat[id] = nil
            historyByChat[id] = nil
        }
    }

    func effectiveStatus(for chat: Chat) -> ChatStatusKind {
        if ChatStatusKind(rawStatus: chat.status) == .suspended { return .suspended }
        if pendingResumeByChat[chat.id] != nil {
            return .running
        }
        return ChatStatusKind(rawStatus: chat.status)
    }

    func isChatBusy(_ chatID: String) -> Bool {
        if pendingResumeByChat[chatID] != nil {
            return true
        }
        if let session = chat(for: chatID) {
            return ChatStatusKind(rawStatus: session.status).isBusy
        }
        // A subagent isn't in the list: it is live while its parent session runs, so keep polling it.
        if let parent = childSessions[chatID] { return isChatBusy(parent) }
        return false
    }

    func displayMessages(for chatID: String) -> [DisplayMessage] {
        let fetched = messagesByChat[chatID] ?? []
        let pending = pendingTurnByChat[chatID]?.overlay(on: fetched)
        let rows = pending?.messages ?? fetched
        // A previous helper may return only text. Never infer a clock time from session activity.
        var hasTurnStart = false
        let busy = isChatBusy(chatID)
        return rows.enumerated().map { index, message in
            if message.startedAt != nil { hasTurnStart = true }
            let next = index + 1 < rows.count ? rows[index + 1] : nil
            let endOfReply = message.endedAt != nil || next?.startedAt != nil ||
                (next == nil && !busy) || (!hasTurnStart && next?.role == "user")
            if message.endedAt != nil { hasTurnStart = false }
            return DisplayMessage(
                id: message.eventID ?? "msg-\(index)-\(message.role)",
                role: .init(rawRole: message.role),
                text: message.text,
                isOptimistic: pending?.inserted.contains(index) == true,
                startedAt: message.startedAt, endedAt: message.endedAt,
                canCopyReply: message.role == "assistant" && endOfReply,
                canFork: message.role == "assistant" && endOfReply && message.eventID != nil, images: message.images ?? [],
                steps: message.steps ?? [], notice: message.notice, workedMs: message.workedMs
            )
        }
    }

    // MARK: - Initial & Refresh Operations

    func loadInitialDataIfNeeded() async {
        guard !hasLoadedSessions else { return }
        await refreshSessions(userInitiated: false)
    }

    @discardableResult
    func refreshSessions(userInitiated: Bool, force: Bool = false) async -> Bool {
        if isRefreshingSessions && !userInitiated && !force {
            return true
        }
        sessionsGeneration += 1
        let generation = sessionsGeneration
        isRefreshingSessions = true
        defer {
            if generation == sessionsGeneration {
                isRefreshingSessions = false
                sessionsAttempted = true
            }
        }

        do {
            let fetched = try await api.sessions()
            guard generation == sessionsGeneration else { return true }
            let before = Dictionary(sessions.map { ($0.id, ChatStatusKind(rawStatus: $0.status)) }, uniquingKeysWith: { a, _ in a })
            sessions = fetched.sorted { $0.updatedAt > $1.updatedAt }
            saveSoon()
            Alerts.update(sessions: sessions, before: before, unread: unreadCount)
            // The Mac answered: hand this phone its update session now, so Update on iPhone works anywhere later.
            if !AppUpdate.shared.hasSession { Task { await AppUpdate.shared.refresh(api: api) } }
            hasLoadedSessions = true
            sessionsError = nil
            backgroundSyncIssue = nil
            backgroundFailures = 0
            for (id, pending) in pendingResumeByChat where pending.accepted {
                pendingResumeByChat[id] = nil
            }
            return true
        } catch {
            if isCancellation(error) { return false }
            guard generation == sessionsGeneration else { return false }
            let message = friendlyErrorMessage(error)
            if userInitiated || !hasLoadedSessions {
                sessionsError = message
            } else {
                backgroundFailures += 1
                if backgroundFailures >= 2 { backgroundSyncIssue = message }
            }
            return false
        }
    }

    func loadModelsIfNeeded() async {
        guard !hasLoadedModels, !isLoadingModels else { return }
        await refreshModels()
    }

    func refreshModels() async {
        guard !isLoadingModels else { return }
        isLoadingModels = true
        modelsError = nil
        defer { isLoadingModels = false }

        do {
            let fetched = try await api.models()
            discoveredModels = fetched
            hasLoadedModels = true
            modelsError = nil
        } catch {
            if isCancellation(error) { return }
            modelsError = friendlyErrorMessage(error)
        }
    }

    @discardableResult
    func loadHistory(for chatID: String, userInitiated: Bool, force: Bool = false) async -> Bool {
        if loadingHistoryIDs.contains(chatID) && !userInitiated && !force {
            return true
        }
        let nextGen = (historyGenerationByChat[chatID] ?? 0) + 1
        historyGenerationByChat[chatID] = nextGen
        loadingHistoryIDs.insert(chatID)
        defer {
            if historyGenerationByChat[chatID] == nextGen {
                loadingHistoryIDs.remove(chatID)
            }
        }

        do {
            let reply = try await api.history(chatID, limit: extendedHistory.contains(chatID) ? 1000 : 200,
                                              last: historyByChat[chatID])
            guard historyGenerationByChat[chatID] == nextGen else { return true }
            historyByChat[chatID] = reply
            let fetched = reply.messages
            if messagesByChat[chatID] != fetched { messagesByChat[chatID] = fetched } // unchanged: nothing to redraw
            loadedHistoryIDs.insert(chatID)
            historyErrorByChat[chatID] = nil

            if let pending = pendingTurnByChat[chatID], pending.overlay(on: fetched).inserted.isEmpty {
                pendingTurnByChat[chatID] = nil
            }
            return true
        } catch {
            if isCancellation(error) { return false }
            guard historyGenerationByChat[chatID] == nextGen else { return false }
            historyByChat[chatID] = nil // load all of it next time
            if userInitiated || !loadedHistoryIDs.contains(chatID) {
                historyErrorByChat[chatID] = friendlyErrorMessage(error)
            }
            return false
        }
    }

    // MARK: - Careful Polling Loops

    func pollSessionsLoop() async {
        var consecutiveFailures = 0
        while !Task.isCancelled && shouldPollSessionsList {
            // Idle: every 10 s, inside the Mac helper's 12 s idle exit, so it stays warm while Farside is on screen
            // instead of cold-starting for each poll.
            let delay = min((hasActiveRun ? 3.0 : 10.0) * pow(1.5, Double(consecutiveFailures)), hasActiveRun ? 12.0 : 30.0)
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                break
            }
            guard !Task.isCancelled, shouldPollSessionsList else { break }
            let ok = await refreshSessions(userInitiated: false)
            consecutiveFailures = ok ? 0 : min(consecutiveFailures + 1, 4)
        }
    }

    func pollDetailLoop(for chatID: String) async {
        var consecutiveFailures = 0

        while !Task.isCancelled && isChatBusy(chatID) {
            // A session waiting for you on the Mac changes only when you answer there: check it less often.
            let waiting = chat(for: chatID).map { ChatStatusKind(rawStatus: $0.status) == .suspended } ?? false
            let delay = min((waiting ? 10.0 : 2.0) * pow(1.5, Double(consecutiveFailures)), waiting ? 30.0 : 8.0)
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                break
            }
            guard !Task.isCancelled else { break }

            async let historyOK = loadHistory(for: chatID, userInitiated: false)
            async let sessionsOK = refreshSessions(userInitiated: false)
            let (hOK, sOK) = await (historyOK, sessionsOK)
            let ok = hOK && sOK
            consecutiveFailures = ok ? 0 : min(consecutiveFailures + 1, 4)
        }


    }

    // MARK: - New Chat Actions

    func openNewChat() {
        let draft = NewChatDraft(id: UUID())
        drafts.append(draft)
        path.append(.newChat(draft.id))
    }

    /// A new session that starts with another one's messages as background. That one stays as it is.
    func openFork(of id: String, title: String, after: String? = nil, picksModel: Bool = false) {
        var draft = NewChatDraft(id: UUID(), fork: .init(id: id, title: title, after: after), picksModel: picksModel)
        // The same model, but always Guard: you give each session Full access yourself.
        if let chat = chat(for: id) {
            if let provider = chat.provider, let model = chat.modelID {
                draft.modelSelection = discoveredModels.first { $0.provider == provider && $0.id == model }.map(ModelSelection.discovered)
                    ?? .manual(provider: provider, id: model)
            }
            (draft.effort, draft.speed) = (chat.effort, chat.speed)
        }
        drafts.append(draft)
        path.append(.newChat(draft.id))
    }

    func draftIndex(for id: UUID) -> Int? {
        drafts.firstIndex { $0.id == id }
    }

    func cleanupUnusedDraft(_ id: UUID) {
        guard let index = draftIndex(for: id) else { return }
        let draft = drafts[index]
        if case .composing = draft.phase, draft.photos.isEmpty,
           draft.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            drafts.remove(at: index)
        }
    }

    func dismissFailedDraft(_ id: UUID) {
        if let index = draftIndex(for: id) {
            drafts.remove(at: index)
        }
        path.removeAll { $0 == .newChat(id) }
    }

    func sendNewChat(draftID: UUID) {
        guard let index = draftIndex(for: draftID) else { return }
        guard !drafts[index].isSending else { return }

        let rawPrompt = drafts[index].promptText
        let photos = drafts[index].photos
        let trimmedPrompt = rawPrompt.caption(for: photos)
        guard !trimmedPrompt.isEmpty else { return }

        let modelChoice = drafts[index].modelSelection.apiModel
        let effort = drafts[index].effort, speed = drafts[index].speed
        let permission = drafts[index].fullAccess ? "full-access" : nil
        let fork = drafts[index].fork
        drafts[index].phase = .sending(prompt: trimmedPrompt)
        drafts[index].promptText = ""

        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.activeTasks[taskID] = nil }

            do {
                let receipt = try await self.api.act(fork == nil ? "new" : "fork", id: fork?.id, prompt: trimmedPrompt, model: modelChoice, effort: effort, speed: speed,
                                                     permission: permission, photos: photos, path: fork?.after)
                let chatID = receipt.id
                let answer = receipt.answer?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasAnswer = answer.map { !$0.isEmpty } ?? false

                self.pendingTurnByChat[chatID] = PendingTurn(prompt: trimmedPrompt, answer: answer, before: [])
                if !hasAnswer { self.pendingResumeByChat[chatID] = PendingResume() }

                // Transition active draft screen seamlessly to the created chat.
                if let routeIndex = self.path.lastIndex(of: .newChat(draftID)) {
                    self.path[routeIndex] = .chat(chatID)
                }
                if let idx = self.draftIndex(for: draftID) {
                    self.drafts.remove(at: idx)
                }

                async let sessionsOK = self.refreshSessions(userInitiated: false, force: true)
                async let historyOK = self.loadHistory(for: chatID, userInitiated: false, force: true)
                let (sOK, _) = await (sessionsOK, historyOK)
                if sOK || hasAnswer {
                    self.pendingResumeByChat[chatID] = nil
                } else {
                    self.pendingResumeByChat[chatID]?.accepted = true
                }
            } catch {
                if self.isCancellation(error) { return }
                guard let idx = self.draftIndex(for: draftID) else { return }
                // Retain prompt on error; never automatically retry writes.
                if self.drafts[idx].promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.drafts[idx].promptText = rawPrompt
                }
                self.drafts[idx].phase = .failed(message: self.friendlyErrorMessage(error))
            }
        }
        activeTasks[taskID] = task
    }

    // MARK: - Existing Chat Actions (resume, steer, queue, stop)

    func sendMessage(for chatID: String) {
        if isChatBusy(chatID) {
            let mode = runningModeByChat[chatID] ?? .queue
            sendRunningAction(mode, for: chatID)
        } else {
            sendResume(for: chatID)
        }
    }

    private func sendResume(for chatID: String) {
        // An empty loaded history is valid. An absent one has no reliable turn boundary yet.
        guard pendingResumeByChat[chatID] == nil, let before = messagesByChat[chatID] else { return }
        let rawPrompt = composerTextByChat[chatID] ?? ""
        let photos = photosByChat[chatID] ?? []
        let trimmedPrompt = rawPrompt.caption(for: photos)
        guard !trimmedPrompt.isEmpty else { return }

        photosByChat[chatID] = nil
        pendingResumeByChat[chatID] = PendingResume()
        pendingTurnByChat[chatID] = PendingTurn(prompt: trimmedPrompt, answer: nil, before: before)
        composerTextByChat[chatID] = ""
        actionErrorByChat[chatID] = nil

        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.activeTasks[taskID] = nil }

            do {
                let receipt = try await self.api.act("resume", id: chatID, prompt: trimmedPrompt, model: nil, photos: photos)
                let answer = receipt.answer?.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasAnswer = answer.map { !$0.isEmpty } ?? false

                self.pendingTurnByChat[chatID] = PendingTurn(prompt: trimmedPrompt, answer: answer, before: before)

                async let sessionsOK = self.refreshSessions(userInitiated: false, force: true)
                async let historyOK = self.loadHistory(for: chatID, userInitiated: false, force: true)
                let (sOK, _) = await (sessionsOK, historyOK)
                if sOK || hasAnswer {
                    self.pendingResumeByChat[chatID] = nil
                } else {
                    self.pendingResumeByChat[chatID]?.accepted = true
                }
            } catch {
                if self.isCancellation(error) { return }
                self.pendingResumeByChat[chatID] = nil
                self.pendingTurnByChat[chatID] = nil
                if !photos.isEmpty { self.photosByChat[chatID] = photos }

                // Retain prompt on error; never automatically retry writes.
                let currentDraft = (self.composerTextByChat[chatID] ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if currentDraft.isEmpty {
                    self.composerTextByChat[chatID] = rawPrompt
                    self.actionErrorByChat[chatID] = ChatErrorState(
                        message: self.friendlyErrorMessage(error),
                        restorablePrompt: nil
                    )
                } else {
                    self.actionErrorByChat[chatID] = ChatErrorState(
                        message: self.friendlyErrorMessage(error),
                        restorablePrompt: rawPrompt
                    )
                }
            }
        }
        activeTasks[taskID] = task
    }

    private func sendRunningAction(_ mode: RunningActionMode, for chatID: String) {
        guard !submittingQuickActionChatIDs.contains(chatID), photosByChat[chatID]?.isEmpty != false else { return }
        let rawPrompt = composerTextByChat[chatID] ?? ""
        let trimmedPrompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return }

        submittingQuickActionChatIDs.insert(chatID)
        actionErrorByChat[chatID] = nil

        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.submittingQuickActionChatIDs.remove(chatID)
                self.activeTasks[taskID] = nil
            }

            do {
                _ = try await self.api.act(mode.rawValue, id: chatID, prompt: trimmedPrompt, model: nil)
                // Only clear composer after quick action succeeds; on error it stays intact.
                if self.composerTextByChat[chatID] == rawPrompt {
                    self.composerTextByChat[chatID] = ""
                }
                self.showNotice(mode.successNotice, for: chatID)
                await self.refreshSessions(userInitiated: false)
                await self.loadHistory(for: chatID, userInitiated: false)
            } catch {
                if self.isCancellation(error) { return }
                self.actionErrorByChat[chatID] = ChatErrorState(
                    message: self.friendlyErrorMessage(error),
                    restorablePrompt: nil
                )
            }
        }
        activeTasks[taskID] = task
    }

    func stopChat(_ chatID: String) {
        guard !stoppingChatIDs.contains(chatID) else { return }
        stoppingChatIDs.insert(chatID)
        actionErrorByChat[chatID] = nil

        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.stoppingChatIDs.remove(chatID)
                self.activeTasks[taskID] = nil
            }

            do {
                _ = try await self.api.act("stop", id: chatID, prompt: nil, model: nil)
                self.showNotice("Stop requested", for: chatID)
                await self.refreshSessions(userInitiated: false)
                await self.loadHistory(for: chatID, userInitiated: false)
            } catch {
                if self.isCancellation(error) { return }
                self.actionErrorByChat[chatID] = ChatErrorState(
                    message: self.friendlyErrorMessage(error),
                    restorablePrompt: nil
                )
            }
        }
        activeTasks[taskID] = task
    }

    func restoreFailedPrompt(for chatID: String) {
        guard let prompt = actionErrorByChat[chatID]?.restorablePrompt else { return }
        composerTextByChat[chatID] = prompt
        actionErrorByChat[chatID] = nil
    }

    func showNotice(_ text: String, for chatID: String) {
        noticeTasksByChat[chatID]?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { noticeByChat[chatID] = text }
        noticeTasksByChat[chatID] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(2.5))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            if self.noticeByChat[chatID] == text {
                withAnimation(.easeOut(duration: 0.2)) { self.noticeByChat[chatID] = nil }
            }
            self.noticeTasksByChat[chatID] = nil
        }
    }

    private(set) var disconnected = false

    func cancelAllWork() {
        disconnected = true
        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()
        for task in noticeTasksByChat.values {
            task.cancel()
        }
        noticeTasksByChat.removeAll()
    }

    // MARK: - Error Helpers

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private func friendlyErrorMessage(_ error: Error) -> String {
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? "Could not reach your Mac." : description
    }
}

// MARK: - Session List View

private struct SessionListView: View {
    @Bindable var store: ChatsStore
    @Binding var searchText: String
    let onNewChat: () -> Void
    let onRequestDisconnect: () -> Void

    @State private var filter = "All"
    @State private var project: String?
    @State private var order = "Recent"
    @State private var removing: Chat?
    @State private var permanent = false
    @State private var pendingRemoval = Set<String>()
    @State private var problem: String?
    @State private var showRoutines = false
    @State private var showTabs = false
    @State private var showApp = false
    @State private var hideSigning = false
    @Environment(\.dynamicTypeSize) private var size
    @State private var showMemory = false
    @State private var pastArt = false
    @State private var pulling = false

    @FocusState private var searchFocused: Bool
    private var artHeight: CGFloat { size.isAccessibilitySize ? 330 : 286 }

    @State private var macMatches: Set<String> = []   // Aside's own search, run on the Mac
    @State private var nextRoutine: Routine?

    private func needsYou(_ chat: Chat) -> Bool { store.effectiveStatus(for: chat) == .suspended }
    // Aside dates and orders the list by the latest run's start, else the last update.
    private func when(_ chat: Chat) -> String { chat.lastRunAt ?? chat.updatedAt }

    private var sessions: [Chat] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.sessions.filter { chat in
            guard project == nil || project == chat.project,
                  query.isEmpty || macMatches.contains(chat.id)
                    || [chat.title, chat.preview?.text, chat.project, chat.modelID, chat.provider, chat.status, chat.id]
                    .compactMap({ $0 }).contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { return false }
            switch filter {
            case "Needs you": return needsYou(chat)
            case "Running": return store.isChatBusy(chat.id) && !needsYou(chat)
            case "Unread": return store.isUnread(chat) && !store.isChatBusy(chat.id) // as in Aside: finished ones only
            case "Failed": return store.effectiveStatus(for: chat) == .failed
            case "Pinned": return chat.pinned == true
            case "Temporary": return chat.temporary == true
            default: return true
            }
        }.sorted { a, b in
            if order == "Title" { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
            if order == "Oldest" { return when(a) < when(b) }
            // Aside's order: waiting on you first, then pinned, then the latest run.
            if needsYou(a) != needsYou(b) { return needsYou(a) }
            if (a.pinned == true) != (b.pinned == true) { return a.pinned == true }
            return when(a) > when(b)
        }
    }

    // Aside's sections: Needs your attention, Pinned, Today, Yesterday, Previous 7 days, Older.
    private func section(_ chat: Chat) -> String {
        if needsYou(chat) { return "Needs your attention" }
        if chat.pinned == true { return "Pinned" }
        guard let date = DateHelper.date(when(chat)) else { return "Older" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let week = calendar.date(byAdding: .day, value: -7, to: .now), date > week { return "Previous 7 days" }
        return "Older"
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                searchField.padding(.top, 12)
                filters.padding(.top, 6).padding(.bottom, 6)
                rows
            }
            // Rows slide into place when sessions arrive, finish or a filter changes, instead of jumping.
            .animation(.snappy(duration: 0.3), value: sessions.map(\.id))
            .padding(.horizontal, 18).padding(.bottom, 30)
        }
        // The art runs under the status and navigation bars. Everything else is ordinary content below it, so the
        // title and search field can never overlap at any text size.
        .ignoresSafeArea(edges: .top)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { pulling = true; await store.refreshSessions(userInitiated: true); pulling = false }
        .background(Color.paper.ignoresSafeArea())
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > artHeight - 120
        } action: { _, past in pastArt = past }
        .clearTopEdge(!pastArt)
        .toolbarBackgroundVisibility(pastArt ? .automatic : .hidden, for: .navigationBar)
        .toolbarColorScheme(pastArt ? nil : .dark, for: .navigationBar)
        .navigationTitle(pastArt ? "Sessions" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refreshSessions(userInitiated: true) } }
                    Button("Routines", systemImage: "clock.arrow.circlepath") { showRoutines = true }
                    Button("Watch a Tab", systemImage: "play.rectangle") { showTabs = true }
                    Button("Archived", systemImage: "archivebox") { store.path.append(.archived) }
                    Button("Search Memory", systemImage: "brain") { showMemory = true }
                    Button("Farside App", systemImage: "arrow.down.app") { showApp = true }
                    Button("Disconnect", systemImage: "macbook", role: .destructive, action: onRequestDisconnect)
                } label: { Image(systemName: "ellipsis") }.accessibilityLabel("More")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("New session", systemImage: "square.and.pencil", action: onNewChat)
            }
        }
        .task(id: searchText) {
            // Aside's own search (titles, the latest prompt and reply) on the Mac, after a short pause in typing.
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard query.count >= 2 else { macMatches = []; return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            // A failed search clears the last query's matches, so they don't linger in the results.
            macMatches = Set((try? await store.api.search(query)) ?? [])
        }
        .task {
            // "Up next": the next scheduled routine, as Aside's tasks panel shows it. Fetched again after it fires (and
            // every 10 minutes), so it moves on to the next one and recovers from a Mac that was asleep at launch.
            while !Task.isCancelled {
                if let routines = try? await store.api.routines() {
                    nextRoutine = routines.filter { $0.status == "active" }
                        .compactMap { r in r.nextRunAt.flatMap(DateHelper.date).map { (r, $0) } }
                        .filter { $0.1 > .now }.min { $0.1 < $1.1 }?.0
                }
                let due = nextRoutine?.nextRunAt.flatMap(DateHelper.date)?.timeIntervalSinceNow ?? 600
                try? await Task.sleep(for: .seconds(min(600, max(30, due + 30))))
            }
        }
        .sheet(isPresented: $showRoutines) {
            Routines(api: store.api) { id in store.routineRuns.insert(id); store.path.append(.chat(id)) }
        }
        .sheet(isPresented: $showTabs) { MacTabs(api: store.api) }
        .sheet(isPresented: $showApp) { AppUpdates(api: store.api) }
        .sheet(isPresented: $showMemory) { MemorySearch(api: store.api) }
        .alert(permanent ? "Delete session permanently?" : "Archive session?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { session in
            Button(permanent ? "Delete" : "Archive", role: .destructive) { remove(session, delete: permanent) }
            Button("Cancel", role: .cancel) {}
        } message: { session in
            Text(permanent ? "This deletes “\(session.title)” and its history on the Mac." : "“\(session.title)” will move to the archive on the Mac.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            let height = artHeight
            Horizon(height: height).padding(.horizontal, -18)
                // Pulling down stretches the art up to the top edge, so no empty band opens above it.
                .visualEffect { content, proxy in
                    let pull = max(0, proxy.frame(in: .scrollView).minY)
                    return content.scaleEffect((height + pull) / height, anchor: .bottom)
                }
                // The stretched art covers the system refresh spinner, so show one on top of it.
                .overlay(alignment: .top) {
                    if pulling { ProgressView().tint(.white).controlSize(.large).padding(.top, 8).transition(.opacity) }
                }
                .animation(.easeOut(duration: 0.2), value: pulling)
            HStack(alignment: .firstTextBaseline) {
                Text("Sessions").font(.custom("Baskerville-Italic", size: 40, relativeTo: .largeTitle)).tracking(-1.2)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if store.hasLoadedSessions {
                    Text(store.sessions.count == 1 ? "1 session" : "\(store.sessions.count) sessions")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }.padding(.top, -6)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search sessions", text: $searchText)
                .focused($searchFocused).submitLabel(.search).autocorrectionDisabled()
            if !searchText.isEmpty {
                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill").frame(width: 32, height: 44) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14).frame(minHeight: 44)
        .glass(Capsule(), interactive: true, fill: .ink.opacity(0.06))
        .contentShape(Capsule()).onTapGesture { searchFocused = true }
    }

    // Quick filters as chips; project and order live in the menu at the end.
    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["All", "Needs you", "Running", "Unread", "Failed", "Pinned", "Temporary"], id: \.self) { name in
                    Button { filter = name } label: {
                        Text(name).font(.subheadline.weight(.medium))
                            .foregroundStyle(filter == name ? Color.white : Color.ink)
                            .padding(.horizontal, 14).frame(minHeight: 34)
                            .glass(Capsule(), tint: filter == name ? .signal : nil, interactive: true, fill: filter == name ? .signal : .ink.opacity(0.06))
                            .frame(minHeight: 44).contentShape(Rectangle()) // 44pt tap target around a 34pt chip
                    }.buttonStyle(.plain).accessibilityAddTraits(filter == name ? .isSelected : [])
                }
                Menu {
                    let projects = Set(store.sessions.compactMap(\.project)).sorted()
                    if !projects.isEmpty || project != nil {
                        Picker("Project", selection: $project) {
                            Text("All projects").tag(nil as String?)
                            ForEach(projects, id: \.self) { Text($0).tag(Optional($0)) }
                        }.pickerStyle(.menu)
                    }
                    Picker("Order", selection: $order) {
                        ForEach(["Recent", "Oldest", "Title"], id: \.self) { Text($0) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease")
                        if let project { Text(project).lineLimit(1) }
                    }.font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
                        .padding(.horizontal, 12).frame(minWidth: 44, minHeight: 34)
                        .glass(Capsule(), tint: project == nil ? nil : .activity.opacity(0.18), interactive: true, fill: .ink.opacity(project == nil ? 0.06 : 0.14))
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.accessibilityLabel("Project and order").accessibilityValue([project ?? "All projects", order].joined(separator: ", "))
            }.glassGroup().padding(.vertical, 2).padding(.horizontal, 18)
        }.padding(.horizontal, -18) // scroll edge to edge, aligned with the list
    }

    @ViewBuilder private var rows: some View {
        // A published update, found by the hourly check: one tap away, from anywhere.
        if let update = AppUpdate.shared.available, AppUpdate.shared.progress == nil {
            Button { showApp = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.app.fill").foregroundStyle(Color.activity)
                    Text("Farside \(update.version) is ready").font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    Text("Update").font(.subheadline.weight(.semibold)).foregroundStyle(Color.activity)
                }
                .padding(.horizontal, 12).frame(minHeight: 44)
                .glass(RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: true)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.bottom, 6)
            .accessibilityLabel("Farside \(update.version) is ready. Update")
        }
        if Signing.endingSoon, !hideSigning, let expires = Signing.expires {
            ErrorBanner(message: "Farside stops opening \(expires.formatted(.relative(presentation: .named))) unless your Mac renews it.",
                        actionTitle: "Details", onAction: { showApp = true }, onDismiss: { hideSigning = true })
        }
        if let error = problem ?? store.sessionsError ?? store.backgroundSyncIssue {
            ErrorBanner(message: error, actionTitle: "Refresh", onAction: {
                problem = nil
                Task { await store.refreshSessions(userInitiated: true) }
            }, onDismiss: { problem = nil; store.sessionsError = nil; store.backgroundSyncIssue = nil })
        }
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let drafts = store.visibleDraftsInList.filter { term.isEmpty || $0.listTitle.localizedCaseInsensitiveContains(term) }
        ForEach(drafts) { draft in
            Button { store.path.append(.newChat(draft.id)) } label: {
                HStack {
                    if draft.isSending { ProgressView().controlSize(.small) } else { Image(systemName: "pencil") }
                    Text(draft.listTitle).lineLimit(1)
                    Spacer()
                    if case .failed = draft.phase { Text("Failed").foregroundStyle(.red) }
                    else { Text(draft.isSending ? "Starting…" : "Draft").foregroundStyle(.secondary) }
                }.font(.subheadline).frame(minHeight: 52).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Divider()
        }
        if let routine = nextRoutine, term.isEmpty, filter == "All", project == nil,
           routine.nextRunAt.flatMap(DateHelper.date).map({ $0 > .now }) ?? false {
            Button { showRoutines = true } label: {
                // Stacked at accessibility sizes, like the session rows, so the name stays readable.
                let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 8))
                layout {
                    Label { Text("Up next").font(.subheadline.weight(.semibold)) }
                        icon: { Image(systemName: "clock.arrow.circlepath").foregroundStyle(Color.activity) }
                    Text(routine.name).font(.subheadline).lineLimit(size.isAccessibilitySize ? 2 : 1)
                    if !size.isAccessibilitySize { Spacer(minLength: 4) }
                    if let at = routine.nextRunAt.flatMap(DateHelper.date) {
                        Text(at, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, size.isAccessibilitySize ? 10 : 0).frame(minHeight: 44)
                .glass(RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: true)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).padding(.bottom, 6)
            .accessibilityLabel("Up next: \(routine.name)")
        }
        let items = sessions
        if items.isEmpty && drafts.isEmpty {
            if !store.hasLoadedSessions {
                // Not loaded yet: a spinner while loading, else a retry (the error banner may have been dismissed).
                if store.isRefreshingSessions || !store.sessionsAttempted { ProgressView().frame(maxWidth: .infinity).padding(30) }
                else if store.sessionsError == nil && problem == nil {
                    ContentUnavailableView {
                        Label("Couldn’t Load Sessions", systemImage: "wifi.exclamationmark")
                    } description: { Text("Check that your Mac is awake and on the same network.") } actions: {
                        Button("Try Again") { Task { await store.refreshSessions(userInitiated: true) } }
                    }.padding(.top, 40)
                }
            } else if store.sessionsError == nil {
                ContentUnavailableView {
                    Label(store.sessions.isEmpty ? "No Sessions Yet" : "No Matching Sessions", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text(store.sessions.isEmpty ? "Ask Aside something and your sessions from the Mac’s side panel appear here."
                                                : "Try another search or filter.")
                } actions: {
                    if store.sessions.isEmpty { Button("New Session", action: onNewChat) }
                    else if filter != "All" || project != nil || !term.isEmpty {
                        Button("Clear Filters") { filter = "All"; project = nil; searchText = "" }
                    }
                }.padding(.top, 40)
            }
        }
        // Sections only in Aside's own order; Oldest and Title are one flat list.
        let grouped = order == "Recent"
        ForEach(Array(items.enumerated()), id: \.element.id) { index, chat in
            let busy = store.isChatBusy(chat.id) || pendingRemoval.contains(chat.id)
            if grouped, index == 0 || section(items[index - 1]) != section(chat) {
                Text(section(chat)).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    .textCase(nil).padding(.top, index == 0 ? 6 : 18).padding(.bottom, 2)
                    .accessibilityAddTraits(.isHeader)
            }
            Button {
                store.path.append(.chat(chat.id))
            } label: {
                SessionRow(chat: chat, status: store.effectiveStatus(for: chat), unread: store.isUnread(chat))
            }.buttonStyle(.plain)
            .contextMenu {
                Button("Copy title", systemImage: "doc.on.doc") { UIPasteboard.copyLocally(chat.title) }
                Button("Copy session ID", systemImage: "number") { UIPasteboard.copyLocally(chat.id) }
                Button("Fork", systemImage: "arrow.triangle.branch") { store.openFork(of: chat.id, title: chat.title) }
                Button("Archive", systemImage: "archivebox") { permanent = false; removing = chat }.disabled(busy)
                Button("Delete", systemImage: "trash", role: .destructive) { permanent = true; removing = chat }.disabled(busy)
            } preview: {
                SessionPreviewCard(chat: chat)
            }
            .disabled(pendingRemoval.contains(chat.id))
        }
    }

    private func remove(_ session: Chat, delete: Bool) {
        guard !store.isChatBusy(session.id), pendingRemoval.insert(session.id).inserted else { return }
        Task {
            defer { pendingRemoval.remove(session.id) }
            do {
                try await store.remove(session.id, delete: delete)
            } catch { problem = error.localizedDescription }
        }
    }
}

// One conversation in the list, like a messages app: title and time, then the last message.
private struct SessionRow: View {
    @Environment(\.dynamicTypeSize) private var size
    let chat: Chat
    let status: ChatStatusKind
    let unread: Bool

    private var line: String {
        switch status {
        case .running:
            guard let since = chat.runningSince.flatMap(DateHelper.date) else { return "Working…" }
            return "Working for \(DateHelper.span(from: since))"
        case .queued: return "Queued…"
        case .suspended:
            // What Aside is waiting for, as its list says it.
            switch chat.pending {
            case "approval": return "Needs your approval on the Mac"
            case "ask-user-question": return "Asked you a question on the Mac"
            case "action-confirmation": return "Needs you to confirm on the Mac"
            case "secure-form": return "Needs a secure form on the Mac"
            default: return "Waiting for you on the Mac"
            }
        case .failed: return chat.preview.map { "Failed · \($0.text)" } ?? "Failed"
        case .stopped: return chat.preview.map { "Stopped · \($0.text)" } ?? "Stopped"
        default:
            guard let preview = chat.preview else { return "No preview available" } // the project shows below
            return preview.role == "user" ? "You: \(preview.text)" : preview.text
        }
    }

    private var originSymbol: String? {
        switch chat.origin {
        case "routine": return "clock.arrow.circlepath"
        case "subagent": return "person.2"
        case "sidechat": return "bubble.left.and.text.bubble.right"
        default: return nil
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // A fixed slot, empty or not, so every title lines up.
            Color.clear.frame(width: 12, height: 20).overlay {
                if status == .running { ProgressView().controlSize(.mini).tint(Color.activity) }
                else if status == .suspended { Image(systemName: "hand.raised.circle.fill").font(.caption).foregroundStyle(.orange) }
                else if unread { Circle().fill(Color.activity).frame(width: 9, height: 9) }
                else if status == .failed || status == .stopped {
                    Image(systemName: status == .failed ? "exclamationmark.circle.fill" : "stop.circle")
                        .font(.caption).foregroundStyle(status.tintColor)
                }
            }.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                                                     : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
                layout {
                    HStack(spacing: 5) {
                        if let symbol = originSymbol {
                            Image(systemName: symbol).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        Text(chat.title).font(.body.weight(unread ? .bold : .semibold)).tracking(-0.3)
                            .foregroundStyle(Color.ink).lineLimit(size.isAccessibilitySize ? 2 : 1)
                    }
                    if !size.isAccessibilitySize { Spacer(minLength: 4) }
                    HStack(spacing: 6) {
                        if chat.pinned == true { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                        Text(DateHelper.compact(chat.lastRunAt ?? chat.updatedAt)).font(.caption).monospacedDigit()
                            .foregroundStyle(unread ? Color.activity : .secondary)
                    }
                }
                Text(line).font(.subheadline).foregroundStyle(status == .running ? Color.activity : .secondary)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                let tags = [chat.project, chat.temporary == true ? "Temporary" : nil].compactMap { $0 }
                if !tags.isEmpty { Text(tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.ink.opacity(0.1)).frame(height: 0.5).padding(.leading, 22) }
        .contentShape(Rectangle()).accessibilityElement(children: .combine)
        .accessibilityLabel([chat.title, status.label, unread ? "Unread" : nil, chat.pinned == true ? "Pinned" : nil, line,
                             chat.project, chat.temporary == true ? "Temporary" : nil, chat.origin == "routine" ? "Routine run" : nil,
                             DateHelper.relativeString(for: chat.lastRunAt ?? chat.updatedAt)].compactMap { $0 }.joined(separator: ", "))
    }
}

// The long-press preview: title, a few lines of the latest message, and the exact time.
private struct SessionPreviewCard: View {
    let chat: Chat
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(chat.title).font(.headline).foregroundStyle(Color.ink)
            if let preview = chat.preview {
                Text(preview.role == "user" ? "You: \(preview.text)" : preview.text)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(5)
            }
            if let date = DateHelper.date(chat.lastRunAt ?? chat.updatedAt) {
                Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(16).frame(width: 320, alignment: .leading).background(Color.paper)
    }
}

// Aside's Settings > Archived chats: read-only conversations you can open or delete. Unarchive needs Aside on the Mac.
private struct ArchivedSessionsView: View {
    @Bindable var store: ChatsStore
    @State private var loading = true
    @State private var problem: String?
    @State private var deleting: Chat?

    var body: some View {
        List {
            if let problem { Text(problem).foregroundStyle(.secondary) }
            ForEach(store.archivedSessions) { chat in
                Button { store.path.append(.chat(chat.id)) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(chat.title).font(.body.weight(.semibold)).foregroundStyle(Color.ink).lineLimit(1)
                        if let preview = chat.preview {
                            Text(preview.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if let at = chat.archivedAt.flatMap(DateHelper.date) {
                            Text("Archived \(at.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.tertiary)
                        }
                    }.padding(.vertical, 2)
                }
                .swipeActions { Button("Delete", systemImage: "trash", role: .destructive) { deleting = chat } }
                .contextMenu {
                    Button("Copy session ID", systemImage: "number") { UIPasteboard.copyLocally(chat.id) }
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = chat }
                }
            }
        }
        .overlay {
            if loading && store.archivedSessions.isEmpty { ProgressView() }
            else if !loading && store.archivedSessions.isEmpty && problem == nil {
                ContentUnavailableView("No Archived Sessions", systemImage: "archivebox",
                                       description: Text("Sessions you archive appear here."))
            }
        }
        .navigationTitle("Archived").navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .alert("Delete session permanently?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { chat in
            Button("Delete", role: .destructive) {
                Task {
                    do { try await store.api.remove(chat.id, permanently: true); store.archivedSessions.removeAll { $0.id == chat.id } }
                    catch { problem = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { chat in Text("This deletes “\(chat.title)” and its history on the Mac.") }
        .safeAreaInset(edge: .bottom) {
            Text("To unarchive a session, use Aside on your Mac.").font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(10).background(.bar)
        }
    }

    @MainActor private func load() async {
        defer { loading = false }
        do { store.archivedSessions = try await store.api.archived(); problem = nil }
        catch { problem = error.localizedDescription }
    }
}

// A new session looks like an empty conversation: the composer sits at the bottom, and the first message becomes
// a bubble until the Mac answers, then this screen turns into that session.
private struct NewChatView: View {
    @Bindable var store: ChatsStore
    let draftID: UUID
    @State private var pastArt = false
    @State private var pull: CGFloat = 0
    @State private var confirmDiscard = false

    var body: some View {
        let draft = store.draftIndex(for: draftID).map { store.drafts[$0] }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let draft, draft.isSending {
                    Text(verbatim: draft.listTitle).padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color.activity.opacity(0.13), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    HStack(spacing: 8) { ProgressView().controlSize(.mini); Text("Starting…").font(.subheadline).foregroundStyle(.secondary) }
                } else {
                    // Pulling down stretches the art to the top edge instead of opening a band above it.
                    Horizon(height: 248).scaleEffect((248 + pull) / 248, anchor: .bottom)
                        .padding(.horizontal, -18).padding(.top, -130).padding(.bottom, -16)
                    if let fork = draft?.fork {
                        Label("Fork of \(Text(fork.title).fontWeight(.semibold))", systemImage: "arrow.triangle.branch")
                            .font(.title3).lineLimit(3)
                        Text("Aside starts a new session that knows the last messages \(fork.after == nil ? "of this one" : "up to that reply"), but not its files or open tabs. The original stays as it is.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("Ask Aside \(Text("anything").font(.custom("Baskerville-Italic", size: 39, relativeTo: .largeTitle)))")
                            .font(.largeTitle.weight(.medium)).tracking(-1.4)
                        Text("This conversation also appears in Aside on your Mac.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let draft, case .failed(let message) = draft.phase {
                        Text(message).font(.subheadline).foregroundStyle(.red)
                    }
                }
            }.padding(.horizontal, 18).padding(.vertical, 14)
        }
        .scrollDismissesKeyboard(.interactively)
        // Light title over the dark art; the standard bar once the art scrolls away.
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 90 } action: { _, past in pastArt = past }
        .onScrollGeometryChange(for: CGFloat.self) { max(0, -($0.contentOffset.y + $0.contentInsets.top)) } action: { _, value in pull = value }
        .background(Color.paper.ignoresSafeArea())
        .floatingBar {
            if let index = store.draftIndex(for: draftID), !store.drafts[index].isSending {
                // Discard removes the draft while this view is still being torn down: fall back to a captured copy,
                // never to an index that may no longer exist.
                let current = store.drafts[index]
                TaskComposer(store: store, draft: Binding(
                    get: { store.drafts.first(where: { $0.id == draftID }) ?? current },
                    set: { if let i = store.draftIndex(for: draftID) { store.drafts[i] = $0 } }
                )).padding(.horizontal, 14).padding(.bottom, 8)
            }
        }
        .clearTopEdge(draft?.isSending == false && !pastArt)
        .toolbarBackgroundVisibility(draft?.isSending == false && !pastArt ? .hidden : .automatic, for: .navigationBar)
        .toolbarColorScheme(draft?.isSending == false && !pastArt ? .dark : nil, for: .navigationBar)
        .navigationTitle(draft?.fork == nil ? "New session" : "Fork").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let draft, !draft.isSending {
                // One tap shouldn't lose a typed prompt or chosen photos: ask first when there is something to lose.
                Button("Discard draft", systemImage: "trash", role: .destructive) {
                    if draft.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.photos.isEmpty {
                        store.dismissFailedDraft(draftID)
                    } else { confirmDiscard = true }
                }
            }
        }
        .confirmationDialog("Discard this draft?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { store.dismissFailedDraft(draftID) }
        }
        .onDisappear { store.cleanupUnusedDraft(draftID) }
    }
}

private struct TaskComposer: View {
    @Bindable var store: ChatsStore
    @Binding var draft: NewChatDraft
    @State private var ask = true
    @State private var search = ""
    @State private var models = false
    @State private var tabs = false
    @State private var pickingPhoto = false
    @State private var loadingPhoto = false
    @State private var checking = false
    @State private var temporary = false
    @State private var preflight: Task<Void, Never>?
    @State private var destination: URL?
    @State private var error: String?
    @State private var opened = false
    @State private var confirmFullAccess = false
    @FocusState private var editing: Bool
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 10) {
                if ask {
                    PhotoSelection(photos: $draft.photos, picking: $pickingPhoto, loading: $loadingPhoto)
                }
                let hint = ask ? "Ask Aside…" : "Search or type a URL"
                TextField(hint, text: ask ? $draft.promptText : $search,
                          prompt: Text(hint).foregroundStyle(Color.ink.opacity(0.58)), axis: .vertical)
                    .font(.body.weight(.medium)).lineLimit(2...7).focused($editing)
                    .textInputAutocapitalization(ask ? .sentences : .never)
                    .submitLabel(ask ? .return : .go)
                    // In Search mode, Return opens it on the Mac instead of adding a line the address can't have.
                    .onChange(of: search) { _, value in
                        guard !ask, value.contains(where: \.isNewline) else { return }
                        search = value.filter { !$0.isNewline }
                        guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        editing = false; error = nil; opened = false
                        do { destination = try API.destination(search) } catch { self.error = error.localizedDescription }
                    }
                    .padding(.horizontal, 6).padding(.top, 5)
                if ask {
                    HStack(spacing: 8) {
                        Button { models = true } label: {
                            HStack(spacing: 5) {
                                Text(draft.modelSelection.shortLabel).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption2.bold())
                            }
                        }.frame(minHeight: 44).accessibilityLabel("Model, \(draft.modelSelection.shortLabel)")
                        Spacer()
                        Menu {
                            Picker("Effort", selection: $draft.effort) {
                                Text("Mac default").tag(nil as String?)
                                ForEach(["off", "minimal", "low", "medium", "high", "xhigh", "max", "ultrabrowse"], id: \.self) {
                                    Text($0.capitalized).tag(Optional($0))
                                }
                            }.pickerStyle(.menu)
                            Picker("Speed", selection: $draft.speed) {
                                Text("Mac default").tag(nil as String?)
                                ForEach(["default", "fast", "ultrafast"], id: \.self) { Text($0.capitalized).tag(Optional($0)) }
                            }.pickerStyle(.menu)
                            // Aside's permission modes: Guard asks before sensitive actions; Full access never asks.
                            Picker("Permission", selection: Binding(get: { draft.fullAccess },
                                                                    set: { if $0 { confirmFullAccess = true } else { draft.fullAccess = false } })) {
                                Label("Guard", systemImage: "shield").tag(false)
                                Label("Full access", systemImage: "exclamationmark.shield").tag(true)
                            }.pickerStyle(.menu)
                        } label: {
                            HStack(spacing: 5) {
                                Text(([draft.fullAccess ? "Full access" : nil] + [draft.effort, draft.speed].map { $0?.capitalized })
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .lineLimit(1)
                                Image(systemName: "slider.horizontal.3")
                            }.frame(minWidth: 44, minHeight: 44)
                        }.accessibilityLabel("Effort, speed and permission")
                    }.foregroundStyle(.secondary).font(.subheadline.weight(.medium)).padding(.leading, 6)
                } else {
                    Label("Opens in Aside on your Mac", systemImage: "macbook").font(.footnote)
                        .foregroundStyle(.secondary).padding(.leading, 5)
                }
                let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                layout {
                    if draft.fork == nil { HStack(spacing: 0) {
                        ForEach([false, true], id: \.self) { mode in
                            Button {
                                ask = mode; opened = false; error = nil
                            } label: {
                                Text(mode ? "Ask" : "Search").font(.subheadline.weight(.medium))
                                    .foregroundStyle(ask == mode ? Color.ink : .secondary)
                                    .padding(.horizontal, 10).frame(minWidth: 64, minHeight: 31)
                                    .background {
                                        if ask == mode { Capsule().fill(Color.selectedMode).shadow(color: .black.opacity(0.12), radius: 1, y: 1) }
                                    }
                            }.disabled(loadingPhoto || (!mode && !draft.photos.isEmpty)).accessibilityAddTraits(ask == mode ? .isSelected : [])
                        }
                    }.padding(3).background(.primary.opacity(0.065), in: Capsule()) }
                    HStack(spacing: 6) {
                        Spacer()
                        if ask {
                            AddContext(api: store.api, text: $draft.promptText, picking: $pickingPhoto, canAttach: draft.photos.count < 4 && !loadingPhoto)
                            Button { tabs = true } label: { Image(systemName: "at").frame(width: 44, height: 44).contentShape(Rectangle()) }
                                .accessibilityLabel("Add Mac tab")
                        }
                        Button {
                            editing = false; error = nil; opened = false
                            if ask { checkBeforeSend() }
                            else {
                                do { destination = try API.destination(search) }
                                catch { self.error = error.localizedDescription }
                            }
                        } label: {
                            Group {
                                if checking { ProgressView().tint(.white).controlSize(.small) }
                                else { Image(systemName: ask ? "arrow.up" : "arrow.up.forward").font(.body.bold()) }
                            }.frame(width: 36, height: 36).foregroundStyle(.white)
                                .background(Color.signal, in: Circle()).frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .disabled(loadingPhoto || (ask ? draft.promptText.caption(for: draft.photos) : search.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty)
                        .accessibilityLabel(ask ? "Send" : "Open on Mac")
                    }
                }
            }
            .buttonStyle(.plain).padding(10).modifier(ComposerSurface()).disabled(checking)
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            if opened { Label("Opened in Aside on the Mac", systemImage: "checkmark").font(.footnote) }
        }
        .onAppear { if draft.picksModel { draft.picksModel = false; models = true } }
        .onDisappear { preflight?.cancel(); preflight = nil; checking = false }
        .sheet(isPresented: $models) { ModelPickerSheet(store: store, selection: $draft.modelSelection) }
        .sheet(isPresented: $tabs) { MacTabs(api: store.api) { draft.promptText.addReference($0) } }
        .alert("Give this session full access?", isPresented: $confirmFullAccess) {
            Button("Full access", role: .destructive) { draft.fullAccess = true }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Aside won’t ask before it buys, sends, deletes or signs in on your Mac. Use Guard to approve those on the Mac first.")
        }
        .alert("Start a temporary session?", isPresented: $temporary) {
            Button("Start temporary session") { send() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Aside may delete this session after 15 minutes of inactivity. To keep sessions, turn on Save tasks in Aside’s Developer settings on your Mac.")
        }
        .alert("Open in Aside on the Mac?", isPresented: Binding(
            get: { destination != nil }, set: { if !$0 { destination = nil } }
        ), presenting: destination) { address in
            Button("Open") {
                guard preflight == nil, !store.disconnected else { return }
                checking = true
                preflight = Task {
                    defer { if !Task.isCancelled { checking = false; preflight = nil } }
                    guard !Task.isCancelled, !store.disconnected else { return }
                    do {
                        try await store.api.openOnMac(address)
                        guard !Task.isCancelled else { return }
                        search = ""; opened = true
                    } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { address in Text(verbatim: address.absoluteString) }
    }

    private func checkBeforeSend() {
        guard preflight == nil, !store.disconnected else { return }
        checking = true
        preflight = Task {
            defer { if !Task.isCancelled { checking = false; preflight = nil } }
            do {
                let saved = try await store.api.savesChats()
                guard !Task.isCancelled, !store.disconnected else { return }
                guard store.path.last == .newChat(draft.id) else { return }
                if saved { send() } else { temporary = true }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func send() {
        guard !store.disconnected else { return }
        store.sendNewChat(draftID: draft.id)
    }
}

private extension String {
    func caption(for photos: [Data]) -> String {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty, !photos.isEmpty else { return value }
        return photos.count == 1 ? "Photo" : "Photos"
    }

    mutating func addReference(_ tab: BrowserTab) {
        self += (isEmpty ? "" : "\n") + "@\(tab.title) \(tab.url)\n"
    }
}

// "Read-only" where the composer would be. It has its own surface: messages scroll beneath it on iOS 26.
private struct ReadOnlyLine: ViewModifier {
    func body(content: Content) -> some View {
        content.font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 10)
            .glass(RoundedRectangle(cornerRadius: 20, style: .continuous), fill: .clear)
            .frame(maxWidth: .infinity).padding(.horizontal, 14).padding(.bottom, 8)
    }
}

// The feed fades into this under the composer, and the glass picks up its color. The art is soft already: no live blur,
// which would redraw on every scrolled frame. Solid on iOS 18, where the cards above the composer are see-through.
struct ComposerGlow: View {
    var body: some View {
        Color.paper.overlay {
            Image(decorative: "Afterglow").resizable().scaledToFill().opacity(0.22)
        }
        .clipped()
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.6)],
                             startPoint: .top, endPoint: .bottom))
        .background { if #unavailable(iOS 26) { Color.paper } }
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
    }
}

private struct ComposerSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        if #available(iOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
                .overlay(shape.stroke(.primary.opacity(0.15), lineWidth: 0.6))
                .shadow(color: .black.opacity(0.08), radius: 6, y: 3)
        }
    }
}

private struct ModelPickerSheet: View {
    @Bindable var store: ChatsStore
    @Binding var selection: ModelSelection
    @Environment(\.dismiss) private var dismiss

    @State private var filterText = ""
    @State private var manualProvider = ""
    @State private var manualModelID = ""

    private var filteredModels: [ModelChoice] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.discoveredModels }
        return store.discoveredModels.filter { model in
            model.displayName.localizedCaseInsensitiveContains(query) ||
            model.id.localizedCaseInsensitiveContains(query) ||
            model.provider.localizedCaseInsensitiveContains(query)
        }
    }

    private var canApplyManual: Bool {
        !manualProvider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !manualModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        selection = .macDefault
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Mac default")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text("Use the default model configured on your Mac.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selection == .macDefault {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Color.ink)
                            }
                        }
                    }
                }

                Section {
                    if store.isLoadingModels && store.discoveredModels.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading models from Mac…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else if let error = store.modelsError, store.discoveredModels.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(error)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("Retry") {
                                Task { await store.refreshModels() }
                            }
                            .font(.subheadline.weight(.medium))
                        }
                        .padding(.vertical, 4)
                    } else if store.discoveredModels.isEmpty {
                        Text("No discovered models reported by your Mac.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if filteredModels.isEmpty {
                        Text("No models match \"\(filterText)\".")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredModels, id: \.self) { choice in
                            Button {
                                selection = .discovered(choice)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(choice.displayName)
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                        if let subtitle = choice.subtitleText {
                                            Text(subtitle)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if selection == .discovered(choice) {
                                        Image(systemName: "checkmark")
                                            .fontWeight(.semibold)
                                            .foregroundStyle(Color.ink)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Discovered on Mac")
                        Spacer()
                        if store.isLoadingModels {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Button("Refresh") {
                                Task { await store.refreshModels() }
                            }
                            .font(.caption.weight(.medium))
                            .textCase(nil)
                        }
                    }
                } footer: {
                    Text("From the Mac’s cache and recent sessions. Aside checks access when you send.").font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    TextField("Provider (e.g. anthropic)", text: $manualProvider)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Model ID", text: $manualModelID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())

                    Button {
                        let provider = manualProvider.trimmingCharacters(in: .whitespacesAndNewlines)
                        let modelID = manualModelID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !provider.isEmpty, !modelID.isEmpty else { return }
                        selection = .manual(provider: provider, id: modelID)
                        dismiss()
                    } label: {
                        HStack {
                            Text("Use Manual Model")
                                .fontWeight(.medium)
                            Spacer()
                            if case .manual = selection {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                    .disabled(!canApplyManual)
                } header: {
                    Text("Manual")
                } footer: {
                    Text("Enter an unlisted model from the Mac.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $filterText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Filter models")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if case .manual(let provider, let id) = selection {
                    manualProvider = provider
                    manualModelID = id
                }
            }
            .task {
                await store.loadModelsIfNeeded()
            }
        }
        .tint(Color.ink)
        .presentationDetents([.large])
    }
}

// MARK: - Chat Detail View

private struct ChatDetailView: View {
    @Bindable var store: ChatsStore
    let chatID: String

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isComposerFocused: Bool

    @State private var query = ""
    @State private var searching = false
    @State private var showTabs = false
    @State private var pickingPhoto = false
    @State private var loadingPhoto = false
    @State private var showExtras = false
    @State private var showModelInfo = false
    @State private var removing: Bool?   // true: delete, false: archive
    @State private var removeError: String?
    @State private var openStep: Step?
    @State private var liveTabs = LiveTabs()
    @State private var watching = false
    @State private var cardVisible = false
    private enum FeedEdge { case short, top, middle, bottom }
    private struct ScrollSpot: Equatable { let offset, size, top, bottom, end: CGFloat }
    // Keep the visible window steady if a poll drops its first rows at the 200/1,000 limit.
    @State private var reading: [DisplayMessage]?
    private var followingLatest: Bool { reading == nil }
    @State private var dragging = false
    @State private var wasBackgrounded = false
    @State private var appeared = false
    private static let pageSize = 32
    // A long reply takes the main thread 40 ms to lay out, so a session opens with its newest rows. The rest of the page
    // is added above them while you are at the end, where that moves nothing.
    @State private var visibleLimit = 8
    @State private var jumps = 0
    @State private var scrollingToEnd = false   // our own animated jump to the end, not the reader's scroll
    @State private var sends = 0

    private var chat: Chat? {
        store.chat(for: chatID)
    }

    private var status: ChatStatusKind {
        if let chat {
            return store.effectiveStatus(for: chat)
        }
        return store.pendingResumeByChat[chatID] != nil ? .running : .idle
    }

    private var isBusy: Bool {
        store.isChatBusy(chatID)
    }

    private var messages: [DisplayMessage] {
        store.displayMessages(for: chatID)
    }

    // When the current turn started: the newest saved turn start that has no end yet.
    private var runningSince: Date? {
        guard let row = (store.messagesByChat[chatID] ?? []).last(where: { $0.startedAt != nil || $0.endedAt != nil }),
              row.endedAt == nil, let start = row.startedAt else { return nil }
        return (try? Date(start, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date(start, strategy: .iso8601))
    }

    private var displayTitle: String {
        let trimmed = chat?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Session" : trimmed
    }

    private var composerTextBinding: Binding<String> {
        Binding(
            get: { store.composerTextByChat[chatID] ?? "" },
            set: { store.composerTextByChat[chatID] = $0 }
        )
    }

    private var runningModeBinding: Binding<RunningActionMode> {
        Binding(
            get: { store.runningModeByChat[chatID] ?? .queue },
            set: { store.runningModeByChat[chatID] = $0 }
        )
    }

    private var detailPollingKey: String {
        "\(chatID)-\(scenePhase == .active)-\(isBusy)"
    }

    // Only while you can see it, or could: the card is at the end of the conversation.
    private var watchesTabs: Bool {
        scenePhase == .active && isBusy && status != .queued && (watching || ((followingLatest || cardVisible) && !searching))
    }

    var body: some View {
        let live = self.messages
        let messages = searching ? live : reading ?? live
        let justSaved = messages.last?.isOptimistic == true && messages.last?.role == live.last?.role &&
            (messages.last?.role == .user || messages.last?.text == live.last?.text)
        let hasNewMessages = messages.last?.id != live.last?.id && !justSaved
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty ? messages : messages.filter { $0.text.localizedCaseInsensitiveContains(term) }
        let visible = matches.suffix(visibleLimit)
        let adding = visibleLimit < Self.pageSize && matches.count > visibleLimit && followingLatest && !dragging
        ScrollViewReader { proxy in
            ScrollView {
                // Measure the actual rows. LazyVStack can loop adjusting its estimated offset on long replies.
                VStack(alignment: .leading, spacing: 14) {
                    if matches.count > visibleLimit {
                        Button(term.isEmpty ? "Load earlier messages" : "Show earlier matches") {
                            visibleLimit += Self.pageSize
                        }.font(.subheadline).frame(maxWidth: .infinity)
                    } else if store.extendedHistory.contains(chatID) && messages.count >= 1000 {
                        Text("Showing the latest 1,000 messages. Older ones are in Aside on your Mac.")
                            .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                    } else if messages.count >= 200 && !store.extendedHistory.contains(chatID) {
                        Button("Load earlier messages") {
                            store.extendedHistory.insert(chatID)
                            Task {
                                if !(await store.loadHistory(for: chatID, userInitiated: true)) {
                                    store.extendedHistory.remove(chatID)
                                } else {
                                    if !followingLatest { reading = self.messages }
                                    visibleLimit += Self.pageSize
                                }
                            }
                        }.font(.subheadline).frame(maxWidth: .infinity)
                    }
                    if matches.count <= visibleLimit, let chat { OriginLine(chat: chat) { store.path.append(.chat($0)) } }
                    if let historyError = store.historyErrorByChat[chatID], !messages.isEmpty {
                        ErrorBanner(
                            message: historyError,
                            actionTitle: "Retry",
                            onAction: {
                                Task { await store.loadHistory(for: chatID, userInitiated: true) }
                            },
                            onDismiss: {
                                store.historyErrorByChat[chatID] = nil
                            }
                        )
                    }

                    if !store.loadedHistoryIDs.contains(chatID) && store.loadingHistoryIDs.contains(chatID) && messages.isEmpty {
                        ProgressView("Loading history…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 48)
                    } else if let historyError = store.historyErrorByChat[chatID], messages.isEmpty {
                        ContentUnavailableView {
                            Label("Unable to Load History", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(historyError)
                        } actions: {
                            Button("Try Again") {
                                Task { await store.loadHistory(for: chatID, userInitiated: true) }
                            }
                            .foregroundStyle(Color.paper).buttonStyle(.borderedProminent)
                        }
                        .padding(.top, 32)
                    } else if messages.isEmpty && !isBusy {
                        ContentUnavailableView(
                            "No Messages Yet",
                            systemImage: "text.bubble",
                            description: Text(chat?.status == "archived" ? "This archived session has no saved messages."
                                                                       : "Send a follow-up to continue this chat on your Mac.")
                        )
                        .padding(.top, 32)
                    } else {
                        if !term.isEmpty && matches.isEmpty { Text("No matching messages").foregroundStyle(.secondary) }
                        ForEach(visible) { message in
                            if let notice = message.notice {
                                NoticeRow(notice: notice)
                            } else if !message.steps.isEmpty {
                                // The newest group of a running session stays open and shows the live step.
                                StepsFold(steps: message.steps, live: isBusy && message.id == visible.last?.id) { step in
                                    if let child = step.child {
                                        store.childSessions[child] = chatID
                                        store.path.append(.chat(child))
                                    } else if step.callId != nil { openStep = step }
                                }
                            } else {
                            MessageBubbleView(message: message, api: store.api, chatID: chatID, fork: {
                                store.openFork(of: chatID, title: displayTitle, after: message.id)
                            }) {
                                let draft = composerTextBinding.wrappedValue
                                composerTextBinding.wrappedValue = draft.isEmpty ? message.text : draft + "\n\n" + message.text
                                isComposerFocused = true
                            }
                            }
                        }
                    }

                    if isBusy && !searching {
                        LiveTabsCard(live: liveTabs) { watching = true }.onScrollVisibilityChange(threshold: 0.1) { cardVisible = $0 }
                    }

                    if isBusy && status != .suspended {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            // A ticking timer would suggest live updates that aren't arriving.
                            if store.backgroundSyncIssue != nil { Label("Can’t reach your Mac · retrying", systemImage: "wifi.exclamationmark").labelStyle(.titleOnly) }
                            else if status == .queued { Text("Queued") }
                            else if let since = runningSince {
                                // Ticks on whole seconds, like the Mac: "Working for 12s", "Working for 4m 3s".
                                TimelineView(.periodic(from: since, by: 1)) { context in
                                    Text("Working for \(Duration.seconds(max(0, context.date.timeIntervalSince(since))).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))")
                                        .monospacedDigit()
                                }
                            } else { Text("Working…") }
                        }
                        .font(.subheadline).foregroundStyle(.secondary)
                        .id("running-indicator")
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("bottom-anchor")
                }
                .padding(.horizontal, 16)
                .padding(.top, 14) // The final spacer already has 14pt of stack spacing.
            }
            .scrollDismissesKeyboard(.interactively)
            .softTopEdge(!searching)
            .background(Color.paper.ignoresSafeArea())
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .task(id: adding) {
                while adding && visibleLimit < Self.pageSize {
                    try? await Task.sleep(for: .milliseconds(100))
                    if Task.isCancelled { return }
                    visibleLimit += 2
                }
            }
            // Opening the keyboard or resolving a thumbnail changes the end without adding a row.
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                endOffset(geometry)
            } action: { _, _ in
                if followingLatest && !dragging && !searching {
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
            }
            // Only a scroll the reader made can stop following: their drag, or the system's scroll-to-top animation
            // after a status-bar tap. Layout changes (the bars arriving, rows growing) never do.
            .onScrollPhaseChange { old, phase, context in
                if phase == .interacting { dragging = true }
                guard phase == .idle, dragging || (old == .animating && !scrollingToEnd) else {
                    if phase == .idle { scrollingToEnd = false }
                    return
                }
                dragging = false
                scrollingToEnd = false
                guard !searching else { return }
                if isAtEnd(context.geometry) { reading = nil }
                else if followingLatest && !live.isEmpty { reading = live }
            }
            .onScrollGeometryChange(for: FeedEdge.self) { geometry in
                if endOffset(geometry) <= -geometry.contentInsets.top + 1 { return .short }
                if isAtEnd(geometry) { return .bottom }
                return geometry.contentOffset.y <= -geometry.contentInsets.top + 1 ? .top : .middle
            } action: { _, edge in
                guard !dragging && !searching else { return }
                if edge == .bottom || edge == .short { reading = nil }
            }
            // A status-bar tap scrolls toward the top with no scroll phase. Catch its first step: the feed leaves the
            // end with no drag while the end itself stays put. (When the bars arrive on open, or the keyboard opens, the
            // end moves, with or without the insets; our own jumps only ever go to the end.)
            .onScrollGeometryChange(for: ScrollSpot.self) { geometry in
                ScrollSpot(offset: geometry.contentOffset.y, size: geometry.contentSize.height,
                           top: geometry.contentInsets.top, bottom: geometry.contentInsets.bottom,
                           end: endOffset(geometry))
            } action: { old, new in
                guard !dragging, !searching, followingLatest, !live.isEmpty, old.end == new.end, old.size == new.size,
                      old.top == new.top, old.bottom == new.bottom, old.offset >= old.end - 48, new.offset < new.end - 48 else { return }
                reading = live
            }
            .overlay(alignment: .bottom) {
                if !followingLatest && !messages.isEmpty && !searching {
                    Button { jumps += 1; scrollToBottom(proxy: proxy, animated: !reduceMotion) } label: {
                        Label(hasNewMessages ? "New messages" : "Latest", systemImage: "arrow.down")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                            .padding(.horizontal, 16).frame(minHeight: 44)
                            .contentShape(Capsule())
                            .glass(Capsule(), interactive: true, fill: .clear)
                            .background {
                                if #unavailable(iOS 26) {
                                    Capsule().fill(.regularMaterial)
                                        .overlay(Capsule().stroke(Color.ink.opacity(0.12), lineWidth: 0.5))
                                        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain).padding(.bottom, 10)
                    .accessibilityLabel(hasNewMessages ? "Jump to new messages" : "Jump to latest message")
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .refreshable {
                async let h = store.loadHistory(for: chatID, userInitiated: true)
                async let s = store.refreshSessions(userInitiated: false)
                _ = await (h, s)
                if !followingLatest { reading = self.messages }
            }
            .onChange(of: visibleLimit) { before, after in
                if after > max(before, Self.pageSize) && matches.count > before { // a button, not the rest of the first page
                    let boundary = matches[matches.count - before]
                    proxy.scrollTo(boundary.id, anchor: .center)
                }
            }
            .onChange(of: messages.last?.id) { _, last in
                if last != nil && !searching && followingLatest && !dragging {
                    scrollToBottom(proxy: proxy, animated: false)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { wasBackgrounded = true }
                if phase == .active && wasBackgrounded {
                    wasBackgrounded = false
                    if !searching { scrollToBottom(proxy: proxy, animated: false) }
                }
            }
            // Only the first time: coming back from a subagent, a source or a photo keeps your place.
            // Reading a finished session here clears its unread dot and badge on this phone.
            // Only once its messages loaded: opening it offline doesn't count as reading it.
            .task(id: "\(chat?.updatedAt ?? "")-\(isBusy)-\(store.loadedHistoryIDs.contains(chatID))") {
                if !isBusy && store.loadedHistoryIDs.contains(chatID) { store.markRead(chatID) }
            }
            .onAppear {
                guard !appeared else { return }
                appeared = true
                scrollToBottom(proxy: proxy, animated: false)
            }
            .sensoryFeedback(.selection, trigger: jumps)
            .sensoryFeedback(.impact(weight: .light), trigger: sends)
            .sensoryFeedback(.success, trigger: isBusy) { was, now in was && !now } // the run you're watching finished
            .floatingBar {
                if chat?.status == "archived" {
                    // Archived on the Mac: read it here; only Aside's app can unarchive it.
                    Label("Archived. Unarchive it in Aside on your Mac to continue.", systemImage: "archivebox")
                        .modifier(ReadOnlyLine())
                } else if chat == nil && store.childSessions[chatID] != nil {
                    // A subagent works for its parent session; Aside doesn't take messages in it either.
                    Label("Subagent session. Read-only.", systemImage: "person.2")
                        .modifier(ReadOnlyLine())
                } else { detailBottomBar(proxy: proxy) }
            }
        }
        .navigationTitle(chat == nil && store.childSessions[chatID] != nil ? "Subagent"
                         : chat == nil && store.routineRuns.contains(chatID) ? "Routine run" : displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(StatusSubtitle(text: isBusy ? (status == .queued ? "Queued" : status == .suspended ? "Waiting for you on the Mac" : "Working")
                                     : chat?.project ?? chat?.modelID))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let chat {
                        if let project = chat.project { Text(project) }
                        if let model = chat.modelID { Text([chat.provider, model].compactMap { $0 }.joined(separator: " / ")) }
                        if chat.effort != nil || chat.speed != nil {
                            Text([chat.effort.map { "Effort: \($0)" }, chat.speed.map { "Speed: \($0)" }].compactMap { $0 }.joined(separator: " · "))
                        }
                        Text(status.label)
                        if let permission = chat.permission {
                            Label(permission == "full-access" ? "Full access: never asks first" : permission == "guard" ? "Guard: asks before sensitive actions" : "Permission: \(permission)",
                                  systemImage: permission == "full-access" ? "exclamationmark.shield" : "checkmark.shield")
                        }
                        if let context = chat.context, context.total > 0 {
                            Text("Context: \(Int((context.used / context.total * 100).rounded()))% used (\(context.used.compactTokens) of \(context.total.compactTokens))")
                        }
                    }
                    Button("Outputs & Links", systemImage: "doc.richtext") { showExtras = true }
                    Button("Find in session", systemImage: "magnifyingglass") { searching = true }
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task {
                            async let h = store.loadHistory(for: chatID, userInitiated: true)
                            async let s = store.refreshSessions(userInitiated: false)
                            _ = await (h, s)
                            if !followingLatest { reading = self.messages }
                        }
                    }
                    if !messages.isEmpty {
                        ShareLink(item: messages.filter { ($0.role == .user || $0.role == .assistant) && !$0.text.isEmpty }
                            .map { ($0.role == .user ? "You" : "Aside") + "\n" + $0.text }.joined(separator: "\n\n")) { Label("Share loaded messages", systemImage: "square.and.arrow.up") }
                    }
                    Button("Copy session ID", systemImage: "number") { UIPasteboard.copyLocally(chatID) }
                    if !messages.isEmpty {
                        Button("Fork", systemImage: "arrow.triangle.branch") { store.openFork(of: chatID, title: displayTitle) }
                    }
                    if let chat {
                        Section {
                            if chat.status != "archived" {
                                Button("Archive", systemImage: "archivebox") { removing = false }.disabled(isBusy)
                            }
                            Button("Delete", systemImage: "trash", role: .destructive) { removing = true }.disabled(isBusy)
                        }
                    }
                } label: { Image(systemName: "ellipsis") }.accessibilityLabel("Session options")
            }
        }
        .safeAreaInset(edge: .top) {
            if searching {
                HStack {
                    Image(systemName: "magnifyingglass")
                    TextField("Find in loaded messages", text: $query)
                    Button("Done") { query = ""; searching = false }
                }
                .padding(.horizontal, 16).frame(minHeight: 44).glass(Capsule(), fill: .ink.opacity(0.06))
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background { if #unavailable(iOS 26) { Color.paper } }
            }
        }
        .sheet(isPresented: $showTabs) {
            MacTabs(api: store.api) { tab in composerTextBinding.wrappedValue.addReference(tab) }
        }
        .sheet(isPresented: $showExtras) {
            TaskExtras(api: store.api, chatID: chatID, messages: messages.map(\.text))
        }
        .sheet(item: $openStep) { step in StepDetailSheet(api: store.api, chatID: chatID, step: step) }
        .confirmationDialog(removing == true ? "Delete this session?" : "Archive this session?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button(removing == true ? "Delete" : "Archive", role: removing == true ? .destructive : nil) {
                let delete = removing == true
                Task {
                    do {
                        try await store.remove(chatID, delete: delete)
                        store.path.removeAll { $0 == .chat(chatID) }
                    } catch { removeError = error.localizedDescription }
                }
            }
        } message: {
            Text(removing == true ? "Aside deletes it on your Mac. This can’t be undone." : "It moves to Archived. Unarchive it in Aside on your Mac.")
        }
        .alert("Couldn’t update the session", isPresented: Binding(get: { removeError != nil }, set: { if !$0 { removeError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(removeError ?? "") }
        .alert(chat?.modelID ?? "Mac default model", isPresented: $showModelInfo) {
            Button("Continue with Another Model") { store.openFork(of: chatID, title: displayTitle, picksModel: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Aside keeps a session on the model it started with. You can continue this one on another model in a new session: it knows the last messages, but not the files or open tabs.")
        }
        .task(id: chatID) {
            await store.loadHistory(for: chatID, userInitiated: false)
        }
        .task(id: detailPollingKey) {
            guard scenePhase == .active, isBusy else { return }
            await store.pollDetailLoop(for: chatID)
        }
        .modifier(LiveTabsWatch(live: liveTabs, open: $watching, active: watchesTabs, running: isBusy, api: store.api, chatID: chatID))
        .onChange(of: isBusy) { wasBusy, nowBusy in
            if wasBusy && !nowBusy {
                Task {
                    await store.loadHistory(for: chatID, userInitiated: false)
                }
            }
        }
    }

    // A follow-up in a routine run fails on the Mac; it belongs in the routine's own session. Its plan, question and
    // Stop still show while it runs.
    private var isRoutineRun: Bool { chat?.origin == "routine" || (chat == nil && store.routineRuns.contains(chatID)) }

    private func detailBottomBar(proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 8) {
            // While you type, the keyboard and composer need the room: the cards come back when it closes.
            if let todos = chat?.todos, !todos.isEmpty, !isComposerFocused {
                PlanCard(todos: todos).padding(.horizontal, 14)
            }
            if let chat, !isComposerFocused, !(chat.queued ?? []).isEmpty || !(chat.steering ?? []).isEmpty {
                QueueCard(steering: chat.steering ?? [], queued: chat.queued ?? []).padding(.horizontal, 14)
            }
            if let notice = store.noticeByChat[chatID] {
                NoticePill(text: notice)
                    .padding(.horizontal, 12)
                    .transition(.opacity)
            }

            if let errorState = store.actionErrorByChat[chatID] {
                ErrorBanner(
                    message: errorState.message,
                    actionTitle: errorState.restorablePrompt != nil ? "Restore Prompt" : nil,
                    onAction: errorState.restorablePrompt != nil ? {
                        store.restoreFailedPrompt(for: chatID)
                    } : nil,
                    onDismiss: {
                        store.actionErrorByChat[chatID] = nil
                    }
                )
                .padding(.horizontal, 12)
            }

            if isBusy {
                runningControlsBar
                    .padding(.horizontal, 12)
            }

            if !isBusy && store.messagesByChat[chatID] == nil && store.historyErrorByChat[chatID] != nil {
                Button(isRoutineRun ? "Load history" : "Load history to send a follow-up") {
                    Task { await store.loadHistory(for: chatID, userInitiated: true) }
                }.font(.footnote)
            }
            let activeMode = runningModeBinding.wrappedValue
            let placeholder = status == .suspended ? "Waiting for Mac…" : isBusy ? activeMode.placeholder : "Ask Aside…"
            let sendLabel = isBusy ? "Send \(activeMode.title.lowercased())" : "Send follow-up"
            let isSubmittingQuick = store.submittingQuickActionChatIDs.contains(chatID)
            let photos = Binding(get: { store.photosByChat[chatID] ?? [] },
                                 set: { store.photosByChat[chatID] = $0 })

            if isRoutineRun {
                Label("Routine run. Follow up in Aside on your Mac.", systemImage: "clock.arrow.circlepath")
                    .modifier(ReadOnlyLine())
            } else {
            VStack(alignment: .leading, spacing: 5) {
                PhotoSelection(photos: photos, picking: $pickingPhoto, loading: $loadingPhoto)
                if isBusy && !photos.wrappedValue.isEmpty {
                    Text("Send photos when this turn finishes.").font(.footnote).foregroundStyle(.secondary)
                }
                TextField(placeholder, text: composerTextBinding,
                          prompt: Text(placeholder).foregroundStyle(Color.ink.opacity(0.58)), axis: .vertical).lineLimit(1...6)
                    .focused($isComposerFocused).padding(.horizontal, 6).padding(.top, 5)
                HStack {
                    AddContext(api: store.api, text: composerTextBinding, picking: $pickingPhoto, canAttach: !isBusy && !loadingPhoto && photos.wrappedValue.count < 4)
                    Button { showTabs = true } label: { Image(systemName: "at").frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .accessibilityLabel("Add Mac tab")
                    Button { showModelInfo = true } label: {
                        Text(chat?.modelID ?? "Mac default").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            .frame(minHeight: 44)
                    }.accessibilityLabel("Model, \(chat?.modelID ?? "Mac default")")
                    .accessibilityHint("Continues this session on another model")
                    Spacer()
                    Button {
                        if searching { query = ""; searching = false }
                        isComposerFocused = false // as in T3: the keyboard closes and the feed goes to the end
                        sends += 1
                        scrollToBottom(proxy: proxy, animated: false)
                        store.sendMessage(for: chatID)
                    } label: {
                        Group {
                            if isSubmittingQuick { ProgressView().tint(.white).controlSize(.small) }
                            else {
                                // The icon says what Send will do: follow up, steer the run, or queue after it.
                                Image(systemName: !isBusy ? "arrow.up" : activeMode == .steer ? "arrow.turn.left.up" : "list.number")
                                    .font(.body.bold())
                            }
                        }.frame(width: 36, height: 36).foregroundStyle(.white)
                            .background(Color.signal, in: Circle()).frame(width: 44, height: 44).contentShape(Rectangle())
                    }.disabled(loadingPhoto || isSubmittingQuick || (!isBusy && store.messagesByChat[chatID] == nil)
                               || (isBusy && !photos.wrappedValue.isEmpty)
                               || composerTextBinding.wrappedValue.caption(for: photos.wrappedValue).isEmpty)
                    .accessibilityLabel(sendLabel)
                }
            }
            .buttonStyle(.plain).disabled(status == .suspended)
            .padding(10).modifier(ComposerSurface()).padding(.horizontal, 14).padding(.bottom, 8)
            }
        }
    }

    private var pendingText: String {
        switch chat?.pending {
        case "approval": "Aside is waiting for your approval on the Mac."
        case "ask-user-question": "Aside has a question for you on the Mac."
        case "action-confirmation": "Aside needs you to confirm an action on the Mac."
        case "secure-form": "Aside needs you to fill in a secure form on the Mac."
        default: "Handle the pending request in Aside on your Mac."
        }
    }

    private var runningControlsBar: some View {
        // A waiting session's question can wrap to several lines: keep Stop level with its first line.
        HStack(alignment: status == .suspended ? .top : .center, spacing: 10) {
            if status == .suspended {
                // The same card as the queue, so the question reads as part of the controls, not loose text.
                Group {
                    if let ask = chat?.ask { AskCard(ask: ask) }
                    else { Label(pendingText, systemImage: "macbook").font(.footnote) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                .glass(RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else if isRoutineRun {
                Spacer(minLength: 0) // no composer to queue or steer from: only Stop
            } else {
                Picker("Running action", selection: runningModeBinding) {
                    ForEach(RunningActionMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.iconName)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Running message mode")
            }
            Button(role: .destructive) {
                store.stopChat(chatID)
            } label: {
                HStack(spacing: 5) {
                    if store.stoppingChatIDs.contains(chatID) {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "stop.fill")
                            .font(.caption2.weight(.bold))
                    }
                    Text("Stop")
                        .font(.subheadline.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glass(Capsule(), tint: .red.opacity(0.14), interactive: true, fill: .red.opacity(0.14))
                .foregroundStyle(.red)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.stoppingChatIDs.contains(chatID))
            .accessibilityLabel("Stop running chat")
        }
    }

    // "At the latest" means within reach of the end, not exactly on it: the Working row, the plan card and the
    // composer change the end by tens of points, and a 2pt rule left the Latest button showing at the bottom.
    // The furthest the feed can scroll. containerSize already excludes the bars and the composer (the insets), so the
    // end is size - container - top. Adding the bottom inset again (as before) put "the end" past where the feed can
    // go: at the real bottom it read as scrolled up, showed Latest and froze new messages. When the messages don't
    // fill the space, the end is the top.
    private nonisolated func endOffset(_ geometry: ScrollGeometry) -> CGFloat {
        max(-geometry.contentInsets.top,
            geometry.contentSize.height - geometry.containerSize.height - geometry.contentInsets.top)
    }
    private nonisolated func isAtEnd(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentOffset.y >= endOffset(geometry) - 48
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        reading = nil
        visibleLimit = min(visibleLimit, Self.pageSize)
        store.extendedHistory.remove(chatID) // back to the latest page: stop fetching 1,000 messages on every poll
        if animated {
            scrollingToEnd = true
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo("bottom-anchor", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("bottom-anchor", anchor: .bottom)
        }
    }
}

// MARK: - Reusable Components

// Like Aside's notifications: when a session finishes, fails or starts waiting for you while Farside is in the
// background, say so; the app icon badge counts unread sessions. Local only: Farside has no push server, so this
// works while iOS keeps Farside running.

@MainActor
private enum Alerts {
    private static var asked = false

    static func update(sessions: [Chat], before: [String: ChatStatusKind], unread: Int) {
        let center = UNUserNotificationCenter.current()
        if !asked {
            asked = true
            center.requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
        }
        center.setBadgeCount(unread)
        guard UIApplication.shared.applicationState != .active else { return }
        for chat in sessions {
            guard let was = before[chat.id], was == .running || was == .queued else { continue }
            let now = ChatStatusKind(rawStatus: chat.status)
            let body: String
            switch now {
            case .suspended: body = "Aside needs you on the Mac."
            case .failed: body = "The session failed."
            case .idle, .stopped: body = chat.preview?.text ?? "Aside finished."
            default: continue
            }
            let content = UNMutableNotificationContent()
            content.title = chat.title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: "farside-\(chat.id)-\(chat.updatedAt)", content: content, trigger: nil))
        }
    }
}

struct StatusSubtitle: ViewModifier {
    let text: String?
    func body(content: Content) -> some View {
        if #available(iOS 26, *), let text { content.navigationSubtitle(text) } else { content }
    }
}

// What Aside did between messages, the same steps its side panel lists. Open while live, folded when done.
private struct StepsFold: View {
    let steps: [Step]
    let live: Bool
    var open: (Step) -> Void = { _ in }
    @State private var unfolded: Bool?
    @State private var all = false

    private var summary: String {
        if live, let now = steps.last(where: { $0.status == "running" }) ?? steps.last {
            return now.kind == "thinking" ? "Thinking" : "\(now.action) \(now.detail)"
        }
        let total = steps.compactMap(\.ms).reduce(0, +)
        let failed = steps.filter { $0.status == "failed" }.count
        return [steps.count == 1 ? "1 step" : "\(steps.count) steps",
                total >= 1000 ? Duration.milliseconds(Int(total)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)) : nil,
                failed > 0 ? "\(failed) failed" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        let expanded = unfolded ?? live
        let shown = live && !all ? Array(steps.suffix(6)) : steps
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.2)) { unfolded = !expanded } } label: {
                HStack(spacing: 7) {
                    if live { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "checklist").font(.caption.weight(.semibold)).accessibilityHidden(true) }
                    Text(summary).font(.subheadline.weight(.medium)).lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0)).accessibilityHidden(true)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary).frame(minHeight: 36).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(summary).accessibilityHint(expanded ? "Hides the steps" : "Shows the steps")
            if expanded {
                VStack(alignment: .leading, spacing: 9) {
                    if shown.count < steps.count {
                        Button("\(steps.count - shown.count) earlier steps") { withAnimation { all = true } }
                            .font(.caption.weight(.semibold)).foregroundStyle(Color.activity).buttonStyle(.plain)
                    }
                    // Absolute positions as ids: a new step must not shift an opened row onto another step.
                    ForEach(Array(steps.enumerated()).suffix(shown.count), id: \.offset) { _, step in StepRow(step: step, open: open) }
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(Color.ink.opacity(0.1)).frame(width: 1.5).padding(.leading, 3) }
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct StepRow: View {
    let step: Step
    var open: (Step) -> Void = { _ in }
    @State private var more = false

    private var symbol: String {
        if step.kind == "thinking" { return "brain" }
        // Icon names from the Mac helper, which follows Aside's own step labels.
        switch step.icon ?? "" {
        case "terminal": return "terminal"
        case "code": return "chevron.left.forwardslash.chevron.right"
        case "browser": return "globe"
        case "computer": return "macwindow"
        case "search": return "magnifyingglass"
        case "file": return "doc.text"
        case "edit": return "pencil"
        case "skill": return "sparkles"
        case "mcp": return "puzzlepiece.extension"
        case "memory": return "brain.head.profile"
        case "history": return "clock.arrow.circlepath"
        case "subagent": return "person.2"
        case "question": return "questionmark.bubble"
        case "routine": return "calendar.badge.clock"
        default: return "wrench.and.screwdriver"
        }
    }

    private func tap() {
        if step.kind != "thinking" && (step.child != nil || step.callId != nil) { open(step) }
        else { withAnimation(.easeOut(duration: 0.2)) { more.toggle() } }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                if step.status == "running" { ProgressView().controlSize(.mini) }
                else if step.status == "failed" { Image(systemName: "xmark.circle.fill").foregroundStyle(.red) }
                else { Image(systemName: symbol).foregroundStyle(.secondary) }
            }.font(.caption).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if step.kind == "thinking" {
                    Text(step.status == "running" ? "Thinking" : "Thought").font(.footnote.weight(.semibold))
                    if !step.detail.isEmpty {
                        Text(step.detail).font(.footnote).foregroundStyle(.secondary).lineLimit(more ? nil : 2)
                    }
                } else {
                    Text("\(Text(step.action).fontWeight(.semibold)) \(step.detail)").font(.footnote).lineLimit(more ? nil : 2)
                }
            }
            Spacer(minLength: 4)
            if step.kind != "thinking" && (step.child != nil || step.callId != nil) {
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            if let ms = step.ms, step.status != "running" {
                Text(ms < 1000 ? "\(Int(ms)) ms" : Duration.milliseconds(Int(ms)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow)))
                    .font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
            }
        }
        .foregroundStyle(step.status == "failed" ? Color.red : Color.ink)
        // The whole row answers a tap, chevron and duration included, and so does VoiceOver's double-tap.
        .contentShape(Rectangle())
        .onTapGesture(perform: tap)
        .accessibilityElement(children: .combine)
        .accessibilityAction { tap() }
        .accessibilityLabel([step.kind == "thinking" ? "Thought" : step.action, step.detail,
                             step.status == "failed" ? "failed" : step.status == "running" ? "in progress" : nil]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(step.child != nil ? "Opens the subagent session" : step.callId != nil && step.kind != "thinking" ? "Shows the output" : "")
        .accessibilityAddTraits(step.kind != "thinking" && (step.child != nil || step.callId != nil) ? .isButton : [])
    }
}

private struct MessageBubbleView: View {
    let message: DisplayMessage
    let api: API
    let chatID: String
    let fork: () -> Void
    let reuse: () -> Void
    @State private var copied = false
    @State private var unfolded = false

    var body: some View {
        let user = message.role == .user
        VStack(alignment: user ? .trailing : .leading, spacing: 4) {
            if let time = DateHelper.turnTime(message.startedAt) {
                Text("Started \(time)").font(.caption).foregroundStyle(.secondary)
            }
            if let ms = message.workedMs, ms >= 1000 {
                Label("Worked for \(Duration.milliseconds(Int(ms)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))",
                      systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(message.images, id: \.self) { path in
                SessionPhoto(api: api, chatID: chatID, path: path)
            }
            if !message.text.isEmpty { bubble }
            let ended = DateHelper.turnTime(message.endedAt)
            if message.canCopyReply || ended != nil {
                HStack(spacing: 14) {
                    if let time = ended {
                        Text("Ended \(time)").foregroundStyle(.secondary)
                    }
                    if message.canCopyReply {
                        Button {
                            UIPasteboard.copyLocally(message.text)
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(copied ? Color.activity : .secondary)
                                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(copied ? "Response copied" : "Copy response")
                        .sensoryFeedback(.success, trigger: copied) { _, now in now }
                        .onChange(of: message.text) { copied = false }
                        .task(id: copied) {
                            guard copied else { return }
                            try? await Task.sleep(for: .seconds(1.5))
                            if !Task.isCancelled { copied = false }
                        }
                        if message.canFork {
                            Button(action: fork) {
                                Label("Fork", systemImage: "arrow.triangle.branch").font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).accessibilityLabel("Fork from this response")
                        }
                    }
                }
                .font(.caption)
            }
        }
        .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
    }

    private var bubble: some View {
        let user = message.role == .user
        return Group {
            if user {
                // A very long prompt folds, as in T3, so it doesn't push the reply off screen.
                let long = message.text.count > 600 || message.text.filter(\.isNewline).count > 12
                VStack(alignment: .trailing, spacing: 6) {
                    Text(verbatim: message.text).lineLimit(long && !unfolded ? 10 : nil)
                    if long {
                        Button(unfolded ? "Show less" : "Show full message") { withAnimation(.easeOut(duration: 0.2)) { unfolded.toggle() } }
                            .font(.footnote.weight(.semibold)).foregroundStyle(Color.activity).buttonStyle(.plain)
                    }
                }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color.activity.opacity(0.13), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.leading, 33)
                    .accessibilityElement(children: .contain).accessibilityLabel("You, " + message.text)
            } else {
                MarkdownBlocks(text: message.text).padding(.vertical, 3)
            }
        }
        .font(.body).foregroundStyle(Color.ink).textSelection(.enabled)
        .opacity(message.isOptimistic ? 0.68 : 1)
        .animation(.easeOut(duration: 0.25), value: message.isOptimistic) // fades in when the Mac confirms it
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.copyLocally(message.text) }
            if user { Button("Add to draft", systemImage: "text.badge.plus", action: reuse) }
            ShareLink(item: message.text)
        }
    }
}

extension Step: Identifiable { public var id: String { callId ?? "\(action) \(detail)" } }

private extension Double {
    // 84000 -> "84K", 1200000 -> "1.2M", in every region (not lakh): Aside's context meter numbers.
    var compactTokens: String {
        formatted(.number.notation(.compactName).locale(Locale(identifier: "en_US")).precision(.significantDigits(1...3)))
    }
}

// Where a session came from, as Aside heads it: a branch, a routine run or a parent session's subagent.
private struct OriginLine: View {
    let chat: Chat
    let open: (String) -> Void

    var body: some View {
        if let from = chat.branchedFrom {
            link("Branched from", from, icon: "arrow.triangle.branch")
        } else if let parent = chat.parent {
            link("Started by", parent, icon: "person.2")
        } else if let routine = chat.routineName {
            Label("Routine run of \(routine)", systemImage: "clock.arrow.circlepath")
                .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
    }

    private func link(_ lead: String, _ ref: Chat.Ref, icon: String) -> some View {
        Button { open(ref.id) } label: {
            Label("\(lead) \(Text(ref.title ?? "a session").fontWeight(.semibold))", systemImage: icon)
                .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(minHeight: 44)
        }
        .buttonStyle(.plain).accessibilityHint("Opens that session")
    }
}

// Aside's in-feed notices: a failed turn, an interrupted one, context compaction and provider retries.
private struct NoticeRow: View {
    let notice: Notice

    var body: some View {
        switch notice.kind {
        case "error":
            VStack(alignment: .leading, spacing: 4) {
                Label(notice.title, systemImage: "exclamationmark.triangle.fill").font(.subheadline.weight(.semibold))
                if let detail = notice.detail { Text(detail).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            .foregroundStyle(Color.ink)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.red.opacity(0.25), lineWidth: 0.5))
            .accessibilityElement(children: .combine)
        default:
            HStack(spacing: 8) {
                Rectangle().fill(Color.ink.opacity(0.12)).frame(height: 1)
                Label(notice.detail.map { "\(notice.title) · \($0)" } ?? notice.title,
                      systemImage: notice.kind == "stopped" ? "stop.circle" : notice.kind == "compaction" ? "rectangle.compress.vertical" : "arrow.clockwise")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                Rectangle().fill(Color.ink.opacity(0.12)).frame(height: 1)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

// Caps the height without stretching to it, as .frame(maxHeight:) does when there is room.
private struct AtMost: Layout {
    let height: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(.init(width: proposal.width, height: min(proposal.height ?? height, height))) ?? .zero
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

// Messages waiting for the running turn, as Aside's composer lists them. Read-only: only Aside edits its queue.
private struct QueueCard: View {
    let steering, queued: [String]

    var body: some View {
        let rows = VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(steering.enumerated()), id: \.offset) { _, text in row(text, icon: "arrow.turn.left.up", label: "Steering") }
            ForEach(Array(queued.enumerated()), id: \.offset) { _, text in row(text, icon: "list.number", label: "Queued") }
        }.frame(maxWidth: .infinity, alignment: .leading)
        VStack(alignment: .leading, spacing: 6) {
            // A long queue scrolls inside the card instead of pushing the conversation off screen.
            AtMost(height: 110) { ViewThatFits(in: .vertical) { rows; ScrollView { rows } } }
            Text("Edit or remove these in Aside on your Mac.").font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .glass(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func row(_ text: String, icon: String, label: String) -> some View {
        Label { Text(verbatim: text).lineLimit(2) } icon: { Image(systemName: icon).foregroundStyle(.secondary) }
            .font(.footnote).accessibilityLabel("\(label): \(text)")
    }
}

// What a suspended session is waiting for. Answer it in Aside: the CLI can't approve, answer or confirm.
private struct AskCard: View {
    let ask: Chat.Ask

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(ask.title, systemImage: ask.kind == "ask-user-question" ? "questionmark.bubble" : "hand.raised")
                .font(.footnote.weight(.semibold)).lineLimit(3)
            if let detail = ask.detail { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(4) }
            if let options = ask.options, !options.isEmpty {
                Text(options.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Label("Answer in Aside on your Mac", systemImage: "macbook").font(.caption2).foregroundStyle(.tertiary)
        }
        .accessibilityElement(children: .combine)
    }
}

// A step's output or diff, fetched on tap, as Aside's side panel shows it.
private struct StepDetailSheet: View {
    let api: API
    let chatID: String
    let step: Step
    @State private var detail: StepDetail?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(Text(step.action).fontWeight(.semibold)) \(step.detail)").font(.subheadline).textSelection(.enabled)
                    if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                    else if let detail {
                        if let code = detail.exitCode { Text("Exit code \(code)").font(.caption).foregroundStyle(code == 0 ? Color.secondary : Color.red) }
                        if let diff = detail.diff { block(diff, diff: true) }
                        if let output = detail.output { block(output, diff: false) }
                        if detail.diff == nil && detail.output == nil {
                            Text("This step has no saved output.").font(.footnote).foregroundStyle(.secondary)
                        }
                    } else { ProgressView().frame(maxWidth: .infinity).padding(.top, 24) }
                }.padding(16)
            }
            .background(Color.paper)
            .navigationTitle(detail?.title ?? step.action).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if let text = detail?.diff ?? detail?.output {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.copyLocally(text) }
                    }
                }
            }
        }
        .task {
            guard let callId = step.callId else { return }
            do { detail = try await api.stepDetail(chatID, callId: callId) }
            catch { self.error = error.localizedDescription }
        }
        .presentationDetents([.medium, .large])
    }

    private func block(_ text: String, diff: Bool) -> some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: String(line).isEmpty ? " " : String(line))
                        .foregroundStyle(diff && line.hasPrefix("+") ? Color.green : diff && line.hasPrefix("-") ? Color.red : Color.ink)
                }
            }
            .font(.caption.monospaced()).textSelection(.enabled).padding(10)
        }
        .background(Color.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// Aside's task checklist (its side panel's Plan card), collapsed to one line until opened.
private struct PlanCard: View {
    let todos: [Todo]
    @State private var open = false

    var body: some View {
        let done = todos.filter { $0.status == "completed" }.count
        let list = VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(todos.enumerated()), id: \.offset) { _, todo in
                Label {
                    Text(todo.text).strikethrough(todo.status == "completed").foregroundStyle(todo.status == "completed" ? .secondary : .primary)
                } icon: {
                    Image(systemName: todo.status == "completed" ? "checkmark.circle.fill" : todo.status == "in_progress" ? "circle.dotted.circle" : "circle")
                        .foregroundStyle(todo.status == "in_progress" ? Color.activity : .secondary)
                }.font(.subheadline)
            }
        }.padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
        DisclosureGroup(isExpanded: $open) {
            // A short plan keeps its own height; a long one scrolls instead of covering the chat and its controls.
            ViewThatFits(in: .vertical) { list; ScrollView { list } }.frame(maxHeight: 180)
        } label: {
            Text("Plan · \(done) of \(todos.count) done").font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glass(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct ErrorBanner: View {
    let message: String
    let actionTitle: String?
    let onAction: (() -> Void)?
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if let actionTitle, let onAction {
                    Button(actionTitle, action: onAction)
                        .font(.footnote.weight(.semibold))
                }
            }

            Spacer(minLength: 4)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -12).padding(.trailing, -10) // a full-size target without making the banner taller
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .glass(RoundedRectangle(cornerRadius: 20, style: .continuous), tint: .red.opacity(0.14), fill: .red.opacity(0.10))
    }
}

private struct NoticePill: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(Color.ink)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glass(Capsule(), fill: .ink.opacity(0.12))
        .accessibilityElement(children: .combine)
    }
}

private struct AddContext: View {
    let api: API
    @Binding var text: String
    @Binding var picking: Bool
    let canAttach: Bool
    @State private var showFile = false
    @State private var showSkills = false
    @State private var skills: [SiteSkill] = []
    @State private var fileError: String?
    @State private var skillsError: String?
    @State private var requested = 0
    @State private var query = ""

    var body: some View {
        Menu {
            Button("Choose photos", systemImage: "photo.on.rectangle") { picking = true }.disabled(!canAttach)
            Button("Insert text file", systemImage: "doc") { showFile = true }
            Button("Choose a skill", systemImage: "wand.and.stars") { showSkills = true }
        } label: { Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle()) }
        .accessibilityLabel("Add context")
        .fileImporter(isPresented: $showFile, allowedContentTypes: [.plainText, .json, .sourceCode]) { result in
            do {
                let url = try result.get()
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let data = try file.read(upToCount: 32769) ?? Data()
                guard data.count <= 32768 else { throw ConnectionError("The message and file must fit in 32 KB.") }
                guard !data.isEmpty, let body = String(data: data, encoding: .utf8),
                      !body.contains("\0") else { throw ConnectionError("Choose a nonempty UTF-8 text file.") }
                let prompt = text + (text.isEmpty ? "" : "\n\n") + url.lastPathComponent + "\n" + body
                guard prompt.utf8.count <= 32768 else { throw ConnectionError("The message and file must fit in 32 KB.") }
                text = prompt
            } catch { fileError = error.localizedDescription }
        }
        .alert("Couldn’t attach file", isPresented: Binding(get: { fileError != nil },
               set: { if !$0 { fileError = nil } })) { Button("OK") {} } message: { Text(fileError ?? "") }
        .sheet(isPresented: $showSkills, onDismiss: { query = ""; skillsError = nil }) {
            NavigationStack {
                List {
                    if let skillsError {
                        Text(skillsError).foregroundStyle(.secondary)
                        Button("Retry") { requested += 1 }
                    }
                    else {
                        let matches = skills.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                            $0.description.localizedCaseInsensitiveContains(query) }
                        if matches.isEmpty && !skills.isEmpty { Text("No matching skills").foregroundStyle(.secondary) }
                        ForEach(matches, id: \.name) { skill in
                            Button {
                                text += (text.isEmpty ? "" : "\n") + "Use the \(skill.name) skill. "
                                showSkills = false
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(skill.name).font(.body.weight(.medium))
                                    Text(skill.description).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain).navigationTitle("Skills").navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, prompt: "Find a skill")
                .toolbar { Button("Done") { showSkills = false } }
                .overlay { if skills.isEmpty && skillsError == nil { ProgressView() } }
                .task(id: requested) {
                    skillsError = nil
                    do {
                        skills = try await api.skills()
                        if skills.isEmpty { skillsError = "No skills available on the Mac." }
                    } catch where !Task.isCancelled { skillsError = error.localizedDescription }
                    catch {}
                }
            }.tint(Color.ink)
        }
    }
}
