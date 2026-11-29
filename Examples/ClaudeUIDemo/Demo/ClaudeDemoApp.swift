import AVFoundation
import ClaudeUI
import ClaudeWidgets
import Foundation
import NaturalLanguage
import Security
import Speech
import SwiftUI
import UIKit
import WidgetKit

@main
struct ClaudeDemoApp: App {
    @State private var widgetPreview = ProcessInfo.processInfo.arguments.contains("--widgets")
    @State private var widgetCamera = false
    @State private var announcement = ProcessInfo.processInfo.arguments.contains("--announcement")
    @State private var configured = false
    @State private var isDemoFixtureMode = false
    @State private var state = SessionState()
    @State private var persistence = BYOKPersistence.fromProcessEnvironment()
    @State private var workspaceStore = ClaudeWorkspaceStore(
        isEphemeral: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
    @State private var persistedProjects: [ClaudePersistedProject] = []
    @State private var persistedArtifacts: [ClaudePersistedArtifact] = []
    @State private var persistedMemoryNotes: [ClaudePersistedMemoryNote] = []
    @State private var persistedRepositories: [ClaudePersistedRepository] = []
    @State private var persistedEnvironments: [ClaudePersistedEnvironment] = []
    @State private var attachedImages: [String: UIImage] = [:]
    @State private var speechController = SpeechSynthesizerController()
    @State private var dictationController = LiveSpeechDictationController()
    @State private var voiceSilenceTask: Task<Void, Never>?
    @State private var voiceLatestSpoken = ""
    @State private var dispatchTask: Task<Void, Never>?
    @State private var dispatchStreamTask: Task<Void, Never>?
    @State private var codeAgentTask: Task<Void, Never>?
    @State private var routineDraftTask: Task<Void, Never>?
    @State private var accountTask: Task<Void, Never>?
    @State private var responseTask: Task<Void, Never>?
    @State private var providerTestTask: Task<Void, Never>?
    @State private var modelsFetchTask: Task<Void, Never>?

    var body: some Scene {
        WindowGroup {
            Group {
                if let screen = DemoScreen(launchArguments: ProcessInfo.processInfo.arguments) {
                    DemoScreenView(
                        screen: screen,
                        appearance: ProcessInfo.processInfo.arguments.contains("--light") ? .light : .dark)
                } else if widgetPreview {
                    WidgetPreview().environment(
                        \.openURL,
                        OpenURLAction { url in
                            routeWidget(url)
                            return .handled
                        })
                } else {
                    ClaudeSessionView(
                        state: $state,
                        mediaContent: renderMediaContent,
                        onAction: handle)
                }
            }
            .onAppear {
                if !configured {
                    configureInitialState()
                    configured = true
                }
            }
            .onOpenURL(perform: routeWidget)
            .sheet(isPresented: $announcement) {
                ClaudeWorkAnnouncementView(onDismiss: { announcement = false }) { ClaudeWorkAnnouncementStill() }
                    .presentationDetents([.large]).presentationCornerRadius(40).presentationDragIndicator(.hidden)
            }
            .fullScreenCover(isPresented: $widgetCamera) {
                ClaudeUI_WidgetImagePicker { image in
                    widgetCamera = false
                    Task { @MainActor in
                        let stamp = Int(Date().timeIntervalSince1970)
                        if let payload = await ClaudeAttachmentExtractor.encodeImagePayload(
                            image, fileName: "Capture-\(stamp).jpg")
                        {
                            handle(.newSession)
                            handle(.attachPayload(payload))
                        }
                    }
                } onCancel: {
                    widgetCamera = false
                }
            }
        }
    }

    private func renderMediaContent(_ item: ClaudeMedia, _ presentation: ClaudeMediaPresentation) -> AnyView {
        if let image = attachedImages[item.id] {
            return AnyView(Image(uiImage: image).resizable().scaledToFill())
        }
        return demoMediaContent(item, presentation)
    }

    private func routeWidget(_ url: URL) {
        guard let destination = ClaudeWidgetDestination(url: url) else { return }
        widgetPreview = false
        switch destination {
        case .chat: handle(.newSession)
        case .camera: widgetCamera = true
        case .voice:
            handle(.newSession)
            handle(.startVoice)
        case .code: handle(.openCode)
        case .dispatch: handle(.openDispatch)
        case .newCodeSession:
            handle(.openCode)
            handle(.code(.newSession))
        case .searchCode:
            handle(.openCode)
            handle(.code(.search))
        }
    }

    private static func shouldInstallDemoFixtures(arguments: [String], environment: [String: String]) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return true }
        let fixtureFlags: Set<String> = [
            "--demo-fixtures", "--video", "--markdown", "--typed", "--complete", "--editing",
            "--dictation", "--waveform", "--artifacts", "--artifact-document", "--code",
            "--code-new-session", "--dispatch", "--voice", "--long-draft"
        ]
        return arguments.contains { fixtureFlags.contains($0) }
    }

    private func configureInitialState() {
        WidgetCenter.shared.reloadAllTimelines()
        let args = ProcessInfo.processInfo.arguments
        let env = ProcessInfo.processInfo.environment
        let demoMode = Self.shouldInstallDemoFixtures(arguments: args, environment: env)
        isDemoFixtureMode = demoMode

        if demoMode {
            state.installDemoFixtures()
            if let savedBYOK = persistence.load() {
                state.settings.apiProvider.configuration = savedBYOK
            }
            applyLaunchFlags(args)
            return
        }

        let snapshot = workspaceStore.load()
        if let savedBYOK = persistence.load() {
            state.settings.apiProvider.configuration = savedBYOK
        }
        if let savedAppearance = ClaudeAppearance(rawValue: snapshot.appearanceRaw) {
            state.appearance = savedAppearance
        }
        if args.contains("--light") { state.appearance = .light }
        state.settings.hapticsEnabled = snapshot.hapticsEnabled
        state.settings.profile = ClaudeProfile(
            initials: Self.computeInitials(fullName: snapshot.fullName, fallback: snapshot.initials),
            fullName: snapshot.fullName,
            nickname: snapshot.nickname,
            instructions: snapshot.instructions)
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let buildVer = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        state.settings.versionLabel = "\(shortVer) (\(buildVer))"
        refreshAccountSummary()

        state.settings.capabilities = ClaudeCapabilitiesState(
            values: Dictionary(
                uniqueKeysWithValues: ClaudeCapability.allCases.map { key in
                    (key, ClaudeCapabilityValue(isEnabled: key != .sensitiveMemory, isEditable: true))
                }))

        state.conversations = snapshot.conversations.sorted { $0.updatedAt > $1.updatedAt }
        persistedProjects = snapshot.projects
        state.projects.projects = snapshot.projects.map { $0.toClaudeProject() }
        state.activeProjectID = snapshot.activeProjectID
        persistedArtifacts = snapshot.artifacts
        state.artifacts.items = snapshot.artifacts.map { $0.toClaudeArtifact() }
        persistedMemoryNotes = snapshot.memoryNotes
        rebuildMemoryFilesState()

        // Code environments & repositories & sessions & routines
        persistedEnvironments =
            snapshot.codeEnvironments.isEmpty
            ? [.init(id: "default", name: "Default", networkRaw: CodeNetworkAccess.full.rawValue, variables: "")]
            : snapshot.codeEnvironments
        syncCodeDraftConfiguration()
        persistedRepositories = snapshot.codeRepositories
        syncCodeRepositoriesState()
        state.code.agentSessions = snapshot.codeAgentSessions
        state.code.syncSessionSummaries()
        state.code.routines.savedRoutines = snapshot.routines

        // Dispatch state
        let restoredDispatch = snapshot.dispatchMessages.map {
            DispatchMessage(id: $0.id, text: $0.text, isUser: $0.isUser)
        }
        state.dispatch.replaceHostMessages(restoredDispatch)
        syncDispatchConnectionStatus()
    }

    private func syncCodeDraftConfiguration() {
        guard !isDemoFixtureMode else { return }
        state.code.draft.greetingName = state.settings.profile.nickname
        state.code.draft.environments = persistedEnvironments.map {
            CodeEnvironment(id: $0.id, name: $0.name)
        }
        var envVars: [String: String] = [:]
        for item in persistedEnvironments { envVars[item.id] = item.variables }
        state.code.draft.environmentVariablesByID = envVars
        if state.code.draft.selectedEnvironmentID == nil, let first = persistedEnvironments.first {
            state.code.draft.selectedEnvironmentID = first.id
            state.code.draft.environment = first.name
        }
        let byok = state.settings.apiProvider.configuration
        state.code.draft.activeBYOKModelID = (byok.isEnabled && byok.isReady) ? byok.trimmedModelID : ""
        state.code.draft.discoveredBYOKModels = state.settings.apiProvider.discoveredModels
    }

    private func syncCodeRepositoriesState() {
        guard !isDemoFixtureMode else { return }
        state.code.draft.repositories = persistedRepositories.map {
            CodeRepository(id: $0.id, name: $0.name, owner: $0.owner, branch: $0.defaultBranch)
        }
        var map: [String: [CodeBranch]] = [:]
        for repo in persistedRepositories {
            map[repo.id] = repo.branches.map {
                CodeBranch(id: $0, name: $0, isDefault: $0 == repo.defaultBranch)
            }
        }
        state.code.draft.branchesByRepository = map
    }

    private func syncDispatchConnectionStatus() {
        guard !isDemoFixtureMode else { return }
        let byok = state.settings.apiProvider.configuration
        state.dispatch.connection = (byok.isEnabled && byok.isReady) ? .online : .offline
        if byok.isEnabled && byok.isReady {
            state.devices.rows = [.init(id: "byok-host", name: byok.displayName, status: .connected)]
            state.code.devices = [.init(id: "sandbox", name: "On-device XML Sandbox", detail: byok.shortModelLabel)]
        } else {
            state.devices.rows = []
            state.code.devices = [.init(id: "sandbox", name: "On-device XML Sandbox", detail: "Configure API key")]
        }
    }

    private func applyLaunchFlags(_ args: [String]) {
        if args.contains("--video") {
            state.media.draft = [
                .init(
                    id: "garden-video", fileName: "Garden-Motion.mp4",
                    accessibilityDescription: "Garden motion video", aspectRatio: 240.0 / 426, kind: .video)
            ]
        }
        if args.contains("--markdown") { state.messages = [.init(role: .assistant, text: MarkdownFixture.source)] }
        if args.contains("--light") { state.appearance = .light }
        if args.contains("--typed") { state.draft = "Reply with a short greeting." }
        if args.contains("--complete") {
            state.messages = [
                .init(role: .user, text: "Reply with a short greeting."),
                .init(role: .assistant, text: "Hey Jordan! What's on your mind tonight?")
            ]
        }
        if args.contains("--editing"), let message = state.messages.first { state.reduce(.beginEditing(message.id)) }
        if args.contains("--dictation") { state.reduce(.startDictation) }
        if args.contains("--waveform") {
            state.reduce(.startDictation)
            state.dictationLevels = [0, 0.1, 0.3, 0.8, 1, 0.5, 0.2, 0, 0.4, 0.7, 1, 0.3, 0.1, 0]
        }
        if args.contains("--artifacts") { handle(.openArtifacts) }
        if args.contains("--artifact-document") {
            handle(.openArtifacts)
            handle(.artifacts(.open("garden")))
        }
        if args.contains("--code") { handle(.openCode) }
        if args.contains("--code-new-session") {
            handle(.openCode)
            handle(.code(.newSession))
        }
        if args.contains("--dispatch") { handle(.openDispatch) }
        if args.contains("--voice") { state.reduce(.startVoice) }
        if args.contains("--long-draft") {
            state.draft = String(repeating: "A thoughtful interface makes room for the details. ", count: 32)
        }
    }

    private static func computeInitials(fullName: String, fallback: String = "AI") -> String {
        let parts = fullName.split(whereSeparator: \.isWhitespace)
        if parts.count >= 2, let f = parts.first?.first, let l = parts.last?.first {
            return String([f, l]).uppercased()
        }
        if let first = parts.first?.prefix(2), !first.isEmpty {
            return String(first).uppercased()
        }
        let cleaned = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "AI" : cleaned
    }

    private func refreshAccountSummary() {
        guard !isDemoFixtureMode else { return }
        let byok = state.settings.apiProvider.configuration
        if byok.isEnabled, byok.isReady {
            state.settings.account = ClaudeAccountSummary(
                email: byok.shortModelLabel, accountLabel: byok.displayName, planLabel: "BYOK")
        } else {
            state.settings.account = ClaudeAccountSummary(
                email: "", accountLabel: "On-device workspace", planLabel: "Local")
        }
        syncCodeDraftConfiguration()
        syncDispatchConnectionStatus()
    }

    private func rebuildMemoryFilesState() {
        guard !isDemoFixtureMode else { return }
        let fmt = DateFormatter()
        fmt.dateStyle = .medium
        fmt.timeStyle = .short
        let files = persistedMemoryNotes.map { note in
            ClaudeMemoryFile(
                id: note.id, title: note.title, updatedLabel: fmt.string(from: note.updatedAt),
                summary: String(note.markdown.prefix(80)), markdown: note.markdown)
        }
        state.settings.memoryFiles = ClaudeMemoryFilesState(
            groups: files.isEmpty ? [] : [.init(id: "notes", title: "Saved Notes", files: files)])
    }

    private func persistWorkspace() {
        guard !isDemoFixtureMode else { return }
        let dispatchPersisted = state.dispatch.messages.map {
            ClaudePersistedDispatchMessage(id: $0.id, isUser: $0.isUser, text: $0.text)
        }
        let snap = ClaudeWorkspaceSnapshot(
            fullName: state.settings.profile.fullName,
            nickname: state.settings.profile.nickname,
            initials: state.settings.profile.initials,
            instructions: state.settings.profile.instructions,
            appearanceRaw: state.appearance.rawValue,
            hapticsEnabled: state.settings.hapticsEnabled,
            activeProjectID: state.activeProjectID,
            conversations: state.conversations,
            projects: persistedProjects,
            artifacts: persistedArtifacts,
            memoryNotes: persistedMemoryNotes,
            codeAgentSessions: state.code.agentSessions,
            codeRepositories: persistedRepositories,
            codeEnvironments: persistedEnvironments,
            routines: state.code.routines.savedRoutines,
            dispatchMessages: dispatchPersisted)
        workspaceStore.save(snap)
    }

    private func saveActiveConversationIfNeeded() {
        guard !isDemoFixtureMode, !state.temporary, !state.messages.isEmpty else { return }
        let persistedMessages = state.messages.map { ClaudePersistedMessage(from: $0) }
        if let activeID = state.activeConversationID,
            let index = state.conversations.firstIndex(where: { $0.id == activeID })
        {
            state.conversations[index].messages = persistedMessages
            state.conversations[index].updatedAt = Date()
            state.conversations[index].projectID = state.activeProjectID
        } else {
            let firstMsg = state.messages.first(where: { $0.role == .user })
            let rawTitle =
                firstMsg?.text.isEmpty == false
                ? (firstMsg?.text ?? "Conversation")
                : (firstMsg?.attachmentPayloads.first?.fileName ?? "Attachment analysis")
            let newConv = ClaudeConversationSummary(
                id: state.activeConversationID ?? UUID(),
                title: ClaudeConversationSummary.makeTitle(from: rawTitle),
                updatedAt: Date(),
                pinned: false,
                projectID: state.activeProjectID,
                messages: persistedMessages)
            state.activeConversationID = newConv.id
            state.conversations.insert(newConv, at: 0)
        }
        state.conversations.sort { $0.updatedAt > $1.updatedAt }
        persistWorkspace()
    }

    private func triggerLightHaptic() {
        guard state.settings.hapticsEnabled, !isDemoFixtureMode else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func handle(_ action: ClaudeAction) {
        if action == .stop || action == .newSession {
            responseTask?.cancel()
            responseTask = nil
            speechController.stop()
            dictationController.stop()
            voiceSilenceTask?.cancel()
        }

        if case .attachPayload(let payload) = action, payload.kind == .image,
            let data = Data(base64Encoded: payload.base64Data), let img = UIImage(data: data)
        {
            attachedImages[payload.id] = img
        }

        state.reduce(action)

        switch action {
        case .send:
            triggerLightHaptic()
            startAssistantTurn()
        case .retry:
            triggerLightHaptic()
            startAssistantTurn()
        case .selectBYOKModel:
            persistence.save(state.settings.apiProvider.configuration)
            refreshAccountSummary()
        case .startDictation:
            guard !isDemoFixtureMode else { return }
            dictationController.start(
                onLevel: { level in state.dictationLevels.append(level) },
                onTranscript: { text in state.transcript = text },
                onError: { _ in state.reduce(.cancelDictation) })
        case .stopDictation, .cancelDictation, .commitDictation:
            dictationController.stop()
        case .startVoice:
            guard !isDemoFixtureMode else { return }
            beginHandsFreeVoiceListening()
        case .endVoice:
            voiceSilenceTask?.cancel()
            dictationController.stop()
            speechController.stop()
        case .toggleVoiceInput:
            guard !isDemoFixtureMode else { return }
            if state.voiceInputEnabled {
                beginHandsFreeVoiceListening()
            } else {
                voiceSilenceTask?.cancel()
                dictationController.stop()
            }
        case .toggleVoiceOutput:
            if state.voiceOutputMuted {
                speechController.stop()
            }
        case .selectConversation(let id):
            responseTask?.cancel()
            responseTask = nil
            if let conv = state.conversations.first(where: { $0.id == id }) {
                state.openConversation(conv)
            }
        case .deleteConversation(let id):
            state.conversations.removeAll { $0.id == id }
            if state.activeConversationID == id {
                state.reduce(.newSession)
            }
            persistWorkspace()
        case .togglePinConversation(let id):
            if let idx = state.conversations.firstIndex(where: { $0.id == id }) {
                state.conversations[idx].pinned.toggle()
                persistWorkspace()
            }
        case .renameConversation(let id, let newTitle):
            if let idx = state.conversations.firstIndex(where: { $0.id == id }) {
                state.conversations[idx].title = newTitle
                persistWorkspace()
            }
        case .selectActiveProject:
            persistWorkspace()
        case .settings(.apiProvider(let byokAction)):
            persistence.save(state.settings.apiProvider.configuration)
            refreshAccountSummary()
            handleBYOKAction(byokAction)
        case .settings(.setAppearance), .settings(.setHaptics):
            persistWorkspace()
        case .settings(.capability(.requestEnabled(let capability, let enabled))):
            var current = state.settings.capabilities[capability]
            if current.isEditable {
                current.isEnabled = enabled
                state.settings.capabilities.values[capability] = current
            }
        case .settings(.memory(.submitInstruction(let fileID, let text))):
            handleMemoryInstruction(fileID: fileID, text: text)
        case .settings(.memory(.confirmDelete)):
            if let request = state.settings.memoryFiles.pendingDeletion {
                persistedMemoryNotes.removeAll { $0.id == request.fileID }
                state.settings.memoryFiles.acknowledgeDeletion(requestID: request.id)
                persistWorkspace()
            }
        case .settings(.submitProfile):
            if let submission = state.settings.pendingProfile {
                var updated = submission.profile
                updated.initials = Self.computeInitials(fullName: updated.fullName, fallback: updated.initials)
                state.settings.acknowledgeProfile(requestID: submission.id, profile: updated)
                syncCodeDraftConfiguration()
                persistWorkspace()
            }
        case .settings(.requestLogOut):
            state.reduce(.settings(.apiProvider(.clearCredentials)))
            persistence.save(state.settings.apiProvider.configuration)
            refreshAccountSummary()
        case .settings(.requestDeleteAccount):
            guard !isDemoFixtureMode else { return }
            workspaceStore.clearAll()
            state.conversations = []
            persistedProjects = []
            persistedArtifacts = []
            persistedMemoryNotes = []
            state.code.agentSessions = []
            state.code.syncSessionSummaries()
            state.code.routines.savedRoutines = []
            state.dispatch.replaceHostMessages([])
            state.projects.projects = []
            state.artifacts.items = []
            rebuildMemoryFilesState()
            state.reduce(.newSession)
        case .projects(.create(let draft)):
            let cleanedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedName.isEmpty else { return }
            let persisted = ClaudePersistedProject(
                name: cleanedName,
                goal: draft.goal.trimmingCharacters(in: .whitespacesAndNewlines),
                icon: draft.icon,
                pinned: false,
                contextItems: draft.context)
            persistedProjects.insert(persisted, at: 0)
            state.projects.acknowledgeCreated(persisted.toClaudeProject())
            state.activeProjectID = persisted.id
            persistWorkspace()
        case .projects(.openProject(let id)):
            state.reduce(.newSession)
            state.activeProjectID = id
            persistWorkspace()
        case .artifacts(.togglePin(let id)):
            state.artifacts.togglePinned(id: id)
            if let idx = persistedArtifacts.firstIndex(where: { $0.id == id }) {
                persistedArtifacts[idx].pinned.toggle()
                persistWorkspace()
            }
        case .artifacts(.delete(let id)):
            state.artifacts.remove(id: id)
            persistedArtifacts.removeAll { $0.id == id }
            persistWorkspace()
        case .openDispatch, .dispatch(.reload):
            guard let requestID = state.dispatch.loadID else { return }
            dispatchTask?.cancel()
            if isDemoFixtureMode {
                dispatchTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    state.dispatch.finishLoading(DemoHostResponses.dispatchWelcome, requestID: requestID)
                }
            } else {
                syncDispatchConnectionStatus()
                state.dispatch.finishLoading(state.dispatch.messages, requestID: requestID)
            }
        case .dispatch(.submit(let text)):
            guard !isDemoFixtureMode else { return }
            submitDispatchTask(text)
        case .dispatch(.stop):
            dispatchStreamTask?.cancel()
            state.dispatch.isStreaming = false
        case .dispatch(.clearHistory):
            guard !isDemoFixtureMode else { return }
            dispatchStreamTask?.cancel()
            state.dispatch.isStreaming = false
            state.dispatch.replaceHostMessages([])
            persistWorkspace()
        case .code(let codeAction):
            handleCodeAction(codeAction)
        case .devices(.openManage):
            guard let requestID = state.devices.accountRequestID else { return }
            accountTask?.cancel()
            if isDemoFixtureMode {
                accountTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    state.devices.finishAccountLoad(DemoHostResponses.accountProfile, requestID: requestID)
                }
            } else {
                let localProfile = DeviceAccountProfile(
                    initials: state.settings.profile.initials,
                    fullName: state.settings.profile.fullName,
                    nickname: state.settings.profile.nickname,
                    work: "",
                    workChoices: ["Software Engineering", "Design", "Research", "Product", "Education", "Other"],
                    organizationID: "local-device",
                    deletionUnavailableReason: "")
                state.devices.finishAccountLoad(localProfile, requestID: requestID)
            }
        case .devices(.closeManage):
            accountTask?.cancel()
            accountTask = nil
        case .devices(.copyOrganizationID):
            UIPasteboard.general.string = state.devices.profile.organizationID
        case .markdown(_, .copyCode(let text)), .artifacts(.markdown(.copyCode(let text))):
            UIPasteboard.general.string = text
            triggerLightHaptic()
        case .markdown(_, .openLink(let url)), .artifacts(.markdown(.openLink(let url))):
            UIApplication.shared.open(url)
        case .markdown(_, .saveArtifact(let language, let content)),
            .artifacts(.markdown(.saveArtifact(let language, let content))):
            saveArtifactFromCode(language: language, content: content)
            triggerLightHaptic()
        case .media(.copyFileName(let item)):
            UIPasteboard.general.string = item.fileName
        case .copy(let id):
            if let message = state.messages.first(where: { $0.id == id }) {
                UIPasteboard.general.string = message.text
                triggerLightHaptic()
            }
        case .readAloud(let id):
            if let message = state.messages.first(where: { $0.id == id }) {
                speechController.toggleSpeak(id: id, text: message.text)
            }
        default:
            break
        }
    }

    // MARK: - Hands-Free Voice Conversation Mode

    private func beginHandsFreeVoiceListening() {
        guard state.voiceActive, state.voiceInputEnabled, state.phase == .idle else { return }
        voiceLatestSpoken = ""
        dictationController.start(
            onLevel: { _ in },
            onTranscript: { partial in
                let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed != voiceLatestSpoken else { return }
                voiceLatestSpoken = trimmed
                voiceSilenceTask?.cancel()
                voiceSilenceTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, state.voiceActive, state.phase == .idle else { return }
                    let spokenToSubmit = voiceLatestSpoken
                    voiceLatestSpoken = ""
                    dictationController.stop()
                    handle(.send(spokenToSubmit))
                }
            },
            onError: { _ in })
    }

    // MARK: - Dispatch Execution

    private func submitDispatchTask(_ rawText: String) {
        let prompt = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        state.dispatch.draft = ""
        state.dispatch.appendHostMessage(.init(text: prompt, isUser: true))

        let byok = state.settings.apiProvider.configuration
        let replyID = UUID()
        guard byok.isEnabled, byok.isReady else {
            state.dispatch.appendHostMessage(
                .init(
                    id: replyID,
                    text: "Configure an API provider in **Settings → API provider** to dispatch autonomous tasks.",
                    isUser: false))
            persistWorkspace()
            return
        }

        state.dispatch.appendHostMessage(.init(id: replyID, text: "", isUser: false))
        state.dispatch.isStreaming = true
        let chatHistory = state.dispatch.messages.dropLast().map {
            ChatMessage(role: $0.isUser ? .user : .assistant, text: $0.text)
        }
        let sysPrompt = buildWorkspaceSystemPrompt(byok: byok)
        dispatchStreamTask?.cancel()
        dispatchStreamTask = Task { @MainActor in
            do {
                try await OpenAICompatibleClient.complete(
                    configuration: byok,
                    messages: chatHistory,
                    systemPrompt: sysPrompt,
                    onStatus: { _ in },
                    onSources: { _ in },
                    onProgress: { _, accumulated in
                        state.dispatch.updateHostMessage(id: replyID, text: accumulated)
                    })
            } catch is CancellationError {
                return
            } catch {
                let currentText =
                    state.dispatch.messages.first(where: { $0.id == replyID })?.text ?? ""
                let nextText =
                    currentText + (currentText.isEmpty ? "" : "\n\n") + "Error: " + error.localizedDescription
                state.dispatch.updateHostMessage(id: replyID, text: nextText)
            }
            state.dispatch.isStreaming = false
            persistWorkspace()
        }
    }

    // MARK: - Code Area + Custom XML Tool Calling Agent

    private func handleCodeAction(_ codeAction: CodeAction) {
        guard !isDemoFixtureMode else { return }
        switch codeAction {
        case .search:
            state.code.showingSearchBar.toggle()
            if !state.code.showingSearchBar { state.code.searchQuery = "" }
        case .openSession(let id):
            if state.code.agentSessions.contains(where: { $0.id == id }) {
                state.code.activeAgentSessionID = id
            }
        case .openDevice:
            state.code.reduce(.newSession)
        case .deleteSession(let id):
            if state.code.activeAgentSessionID == id {
                codeAgentTask?.cancel()
                state.code.isAgentRunning = false
                state.code.activeAgentSessionID = nil
            }
            let ws = ClaudeCodeSandboxWorkspace(sessionID: id)
            try? FileManager.default.removeItem(at: ws.rootDirectory)
            state.code.agentSessions.removeAll { $0.id == id }
            state.code.syncSessionSummaries()
            persistWorkspace()
        case .toggleArchiveSession(let id):
            if let idx = state.code.agentSessions.firstIndex(where: { $0.id == id }) {
                state.code.agentSessions[idx].archived.toggle()
                state.code.syncSessionSummaries()
                persistWorkspace()
            }
        case .copyRemoteCommand:
            UIPasteboard.general.string = state.settings.apiProvider.configuration.baseURL
        case .editor(let draftAction):
            handleCodeDraftAction(draftAction)
        case .routines(let routineAction):
            handleRoutineAction(routineAction)
        case .agentSession(let sessionAction):
            handleActiveCodeSessionAction(sessionAction)
        default:
            break
        }
    }

    private func handleCodeDraftAction(_ draftAction: CodeDraftAction) {
        switch draftAction {
        case .selectBYOKModel(let modelID):
            state.settings.apiProvider.configuration.modelID = modelID
            persistence.save(state.settings.apiProvider.configuration)
            refreshAccountSummary()
        case .dictate:
            dictationController.start(
                onLevel: { _ in },
                onTranscript: { spoken in state.code.draft.text = spoken },
                onError: { _ in })
        case .environment(.create(let envDraft)):
            let cleaned = envDraft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            let newEnv = ClaudePersistedEnvironment(
                name: cleaned, networkRaw: envDraft.network.rawValue, variables: envDraft.variables)
            persistedEnvironments.append(newEnv)
            syncCodeDraftConfiguration()
            state.code.draft.selectedEnvironmentID = newEnv.id
            state.code.draft.environment = newEnv.name
            state.code.draft.environmentForm.reduce(.cancel)
            persistWorkspace()
        case .connectGitHubRepo(let rawInput):
            connectGitHubRepository(rawInput)
        case .submit(let submittedDraft):
            dictationController.stop()
            startNewCodeAgentSession(from: submittedDraft)
        default:
            break
        }
    }

    private func connectGitHubRepository(_ rawInput: String) {
        let cleaned =
            rawInput
            .replacingOccurrences(of: "https://github.com/", with: "")
            .replacingOccurrences(of: ".git", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ \n\t"))
        let parts = cleaned.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return }
        let owner = parts[0]
        let name = parts[1]
        let repoID = "\(owner)/\(name)".lowercased()
        Task { @MainActor in
            let branches = await ClaudeCodeSandboxWorkspace.fetchGitHubBranches(repo: "\(owner)/\(name)")
            let branchNames = branches.map(\.name)
            let defBranch = branches.first(where: \.isDefault)?.name ?? branchNames.first ?? "main"
            let persisted = ClaudePersistedRepository(
                id: repoID, owner: owner, name: name, defaultBranch: defBranch, branches: branchNames)
            persistedRepositories.removeAll { $0.id == repoID }
            persistedRepositories.insert(persisted, at: 0)
            syncCodeRepositoriesState()
            state.code.draft.repository = CodeRepository(
                id: repoID, name: name, owner: owner, branch: defBranch)
            persistWorkspace()
        }
    }

    private func startNewCodeAgentSession(from submitted: CodeDraftState) {
        let prompt = submitted.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty || !submitted.pendingAttachments.isEmpty else { return }
        let sessionID = UUID().uuidString
        let workspace = ClaudeCodeSandboxWorkspace(sessionID: sessionID)
        for att in submitted.pendingAttachments {
            workspace.importAttachment(att)
        }
        let envVars = submitted.selectedEnvironmentID.flatMap { submitted.environmentVariablesByID[$0] } ?? ""
        let titleSource =
            !prompt.isEmpty
            ? prompt : (submitted.pendingAttachments.first?.fileName ?? "Workspace task")
        let session = ClaudeCodeAgentSession(
            id: sessionID,
            title: ClaudeConversationSummary.makeTitle(from: titleSource),
            updatedAt: Date(),
            statusRaw: "working",
            archived: false,
            permissionRaw: submitted.permission.rawValue,
            environmentName: submitted.environment,
            environmentVariables: envVars,
            repositoryOwner: submitted.repository?.owner ?? "",
            repositoryName: submitted.repository?.name ?? "",
            repositoryBranch: submitted.repository?.branch ?? "main",
            effortRaw: submitted.effort.rawValue,
            turns: [
                ClaudeCodeAgentTurn(
                    role: .user, text: prompt, attachments: submitted.pendingAttachments)
            ])

        state.code.draft.text = ""
        state.code.draft.pendingAttachments = []
        state.code.reduce(.closeNewSession)
        state.code.agentSessions.insert(session, at: 0)
        state.code.activeAgentSessionID = session.id
        state.code.syncSessionSummaries()
        persistWorkspace()
        launchCodeAgentLoop(sessionID: session.id)
    }

    private func handleActiveCodeSessionAction(_ sessionAction: ClaudeCodeSessionAction) {
        guard let activeID = state.code.activeAgentSessionID,
            let sIdx = state.code.agentSessions.firstIndex(where: { $0.id == activeID })
        else { return }

        switch sessionAction {
        case .back:
            state.code.activeAgentSessionID = nil
        case .stop:
            codeAgentTask?.cancel()
            state.code.isAgentRunning = false
            state.code.agentStreamingThinking = ""
            state.code.agentStreamingProse = ""
            state.code.agentStreamingStatus = nil
            state.code.agentSessions[sIdx].statusRaw = "idle"
            state.code.syncSessionSummaries()
            persistWorkspace()
        case .setPermission(let mode):
            state.code.agentSessions[sIdx].permission = mode
            persistWorkspace()
        case .sendFollowUp(let text, let attachments):
            let ws = ClaudeCodeSandboxWorkspace(sessionID: activeID)
            for att in attachments { ws.importAttachment(att) }
            state.code.agentSessions[sIdx].turns.append(
                ClaudeCodeAgentTurn(
                    role: .user,
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                    attachments: attachments))
            state.code.agentSessions[sIdx].updatedAt = Date()
            state.code.agentSessions[sIdx].statusRaw = "working"
            state.code.syncSessionSummaries()
            persistWorkspace()
            launchCodeAgentLoop(sessionID: activeID)
        case .approvePendingTools:
            Task { @MainActor in
                await executeApprovedCodeToolsAndResume(sessionID: activeID)
            }
        case .rejectPendingTools:
            for tIdx in state.code.agentSessions[sIdx].turns.indices {
                for eIdx in state.code.agentSessions[sIdx].turns[tIdx].toolExecutions.indices
                where state.code.agentSessions[sIdx].turns[tIdx].toolExecutions[eIdx].status == .awaitingApproval {
                    state.code.agentSessions[sIdx].turns[tIdx].toolExecutions[eIdx].status = .rejected
                    state.code.agentSessions[sIdx].turns[tIdx].toolExecutions[eIdx].output =
                        "User rejected this file modification."
                }
            }
            state.code.agentSessions[sIdx].statusRaw = "idle"
            state.code.syncSessionSummaries()
            persistWorkspace()
        case .saveFileToArtifacts(let path, let content):
            let ext = (path as NSString).pathExtension.lowercased()
            saveArtifactFromCode(language: ext.isEmpty ? "html" : ext, content: content)
            triggerLightHaptic()
        case .openExternalURL(let url):
            UIApplication.shared.open(url)
        }
    }

    @MainActor
    private func executeApprovedCodeToolsAndResume(sessionID: String) async {
        guard let sIdx = state.code.agentSessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let workspace = ClaudeCodeSandboxWorkspace(sessionID: sessionID)
        let repoSlug = state.code.agentSessions[sIdx].fullRepositorySlug
        let branch = state.code.agentSessions[sIdx].repositoryBranch
        for tIdx in state.code.agentSessions[sIdx].turns.indices {
            for eIdx in state.code.agentSessions[sIdx].turns[tIdx].toolExecutions.indices {
                guard state.code.agentSessions[sIdx].turns[tIdx].toolExecutions[eIdx].status == .awaitingApproval else {
                    continue
                }
                let call = state.code.agentSessions[sIdx].turns[tIdx].toolExecutions[eIdx].call
                let res = await workspace.executeTool(call, defaultRepoSlug: repoSlug, defaultBranch: branch)
                state.code.agentSessions[sIdx].turns[tIdx].toolExecutions[eIdx].status =
                    res.succeeded ? .succeeded : .failed
                state.code.agentSessions[sIdx].turns[tIdx].toolExecutions[eIdx].output = res.output
            }
        }
        persistWorkspace()
        launchCodeAgentLoop(sessionID: sessionID)
    }

    private func launchCodeAgentLoop(sessionID: String) {
        codeAgentTask?.cancel()
        codeAgentTask = Task { @MainActor in
            await runCodeAgentLoop(sessionID: sessionID)
        }
    }

    @MainActor
    private func runCodeAgentLoop(sessionID: String) async {
        let byok = state.settings.apiProvider.configuration
        guard let sIdx = state.code.agentSessions.firstIndex(where: { $0.id == sessionID }) else { return }

        guard byok.isEnabled, byok.isReady else {
            state.code.agentSessions[sIdx].turns.append(
                ClaudeCodeAgentTurn(
                    role: .assistant,
                    text: "Configure an **OpenAI-compatible API provider** in **Settings → API provider** "
                        + "to run the autonomous XML Code Agent."))
            state.code.agentSessions[sIdx].statusRaw = "needsInput"
            state.code.syncSessionSummaries()
            persistWorkspace()
            return
        }

        state.code.isAgentRunning = true
        let workspace = ClaudeCodeSandboxWorkspace(sessionID: sessionID)

        for step in 0..<8 {
            if Task.isCancelled { break }
            guard let curIdx = state.code.agentSessions.firstIndex(where: { $0.id == sessionID }) else { break }
            let sessionSnapshot = state.code.agentSessions[curIdx]
            let files = workspace.listEntries().map(\.relativePath)
            let sysPrompt = ClaudeXMLToolParser.buildSystemPrompt(
                permission: sessionSnapshot.permission,
                repositorySlug: sessionSnapshot.fullRepositorySlug,
                branch: sessionSnapshot.repositoryBranch,
                environmentName: sessionSnapshot.environmentName,
                environmentVariables: sessionSnapshot.environmentVariables,
                workspaceFiles: files)

            state.code.agentStreamingThinking = ""
            state.code.agentStreamingProse = ""
            state.code.agentStreamingStatus =
                step == 0 ? "Reasoning with XML tools…" : "Step \(step + 1): analyzing tool results…"

            let wireMessages = Self.buildCodeAgentWireHistory(
                turns: sessionSnapshot.turns, includeImageURLs: true)
            let rawOutput: String

            do {
                rawOutput = try await OpenAICompatibleClient.completeWireConversation(
                    configuration: byok,
                    systemPrompt: sysPrompt,
                    wireMessages: wireMessages,
                    fallbackWireMessagesWithoutImages: Self.buildCodeAgentWireHistory(
                        turns: sessionSnapshot.turns, includeImageURLs: false)
                ) { _, accumulated in
                    state.code.agentStreamingThinking = ClaudeXMLToolParser.extractThinking(accumulated)
                    state.code.agentStreamingProse = ClaudeXMLToolParser.extractVisibleProse(accumulated)
                }
            } catch is CancellationError {
                break
            } catch {
                if let idx = state.code.agentSessions.firstIndex(where: { $0.id == sessionID }) {
                    state.code.agentSessions[idx].turns.append(
                        ClaudeCodeAgentTurn(role: .assistant, text: "Provider error: \(error.localizedDescription)"))
                    state.code.agentSessions[idx].statusRaw = "needsInput"
                }
                break
            }

            if Task.isCancelled { break }
            let thinking = ClaudeXMLToolParser.extractThinking(rawOutput)
            let prose = ClaudeXMLToolParser.extractVisibleProse(rawOutput)
            let calls = ClaudeXMLToolParser.extractToolCalls(rawOutput)

            if calls.isEmpty {
                if let idx = state.code.agentSessions.firstIndex(where: { $0.id == sessionID }) {
                    state.code.agentSessions[idx].turns.append(
                        ClaudeCodeAgentTurn(
                            role: .assistant,
                            text: prose.isEmpty ? rawOutput : prose,
                            thinking: thinking,
                            rawModelOutput: rawOutput))
                    state.code.agentSessions[idx].updatedAt = Date()
                    state.code.agentSessions[idx].statusRaw = "completed"
                }
                break
            }

            var executions: [ClaudeXMLToolExecution] = []
            var pausedForApproval = false
            let activePerm = sessionSnapshot.permission

            for call in calls {
                if ClaudeXMLToolParser.isMutatingTool(call.name) && activePerm == .plan {
                    executions.append(
                        ClaudeXMLToolExecution(
                            call: call, status: .rejected,
                            output: "Plan mode is active: file mutations are disabled. Present a plan instead."))
                } else if ClaudeXMLToolParser.isMutatingTool(call.name) && activePerm == .acceptEdits {
                    executions.append(
                        ClaudeXMLToolExecution(
                            call: call, status: .awaitingApproval,
                            output: "Waiting for user approval in Accept edits mode."))
                    pausedForApproval = true
                } else {
                    state.code.agentStreamingStatus = "Running XML <\(call.summaryLabel)>…"
                    let res = await workspace.executeTool(
                        call,
                        defaultRepoSlug: sessionSnapshot.fullRepositorySlug,
                        defaultBranch: sessionSnapshot.repositoryBranch)
                    executions.append(
                        ClaudeXMLToolExecution(
                            call: call, status: res.succeeded ? .succeeded : .failed, output: res.output))
                }
            }

            if let idx = state.code.agentSessions.firstIndex(where: { $0.id == sessionID }) {
                state.code.agentSessions[idx].turns.append(
                    ClaudeCodeAgentTurn(
                        role: .assistant,
                        text: prose,
                        thinking: thinking,
                        toolExecutions: executions,
                        rawModelOutput: rawOutput))
                state.code.agentSessions[idx].updatedAt = Date()
                state.code.agentSessions[idx].statusRaw = pausedForApproval ? "needsInput" : "working"
                state.code.syncSessionSummaries()
                persistWorkspace()
            }

            if pausedForApproval {
                break
            }
        }

        state.code.isAgentRunning = false
        state.code.agentStreamingThinking = ""
        state.code.agentStreamingProse = ""
        state.code.agentStreamingStatus = nil
        if let idx = state.code.agentSessions.firstIndex(where: { $0.id == sessionID }),
            state.code.agentSessions[idx].statusRaw == "working"
        {
            state.code.agentSessions[idx].statusRaw = "readyForReview"
        }
        state.code.syncSessionSummaries()
        persistWorkspace()
    }

    private static func buildCodeAgentWireHistory(
        turns: [ClaudeCodeAgentTurn], includeImageURLs: Bool
    ) -> [[String: Any]] {
        var wire: [[String: Any]] = []
        for turn in turns {
            switch turn.role {
            case .user:
                let msgText =
                    turn.text.isEmpty && !turn.attachments.isEmpty
                    ? "Inspect the attached file(s)/image(s) imported into the workspace."
                    : turn.text
                wire.append(
                    OpenAICompatibleClient.buildWireMessage(
                        role: "user", text: msgText, payloads: turn.attachments,
                        includeImageURLs: includeImageURLs))
            case .assistant:
                let rawContent = turn.rawModelOutput.isEmpty ? turn.text : turn.rawModelOutput
                wire.append(["role": "assistant", "content": rawContent])
                let finishedExecs = turn.toolExecutions.filter { $0.status != .awaitingApproval }
                if !finishedExecs.isEmpty {
                    let xmlFeedback = ClaudeXMLToolParser.formatToolResults(finishedExecs)
                    wire.append(["role": "user", "content": xmlFeedback])
                }
            }
        }
        return wire
    }

    // MARK: - Routines Management & Execution

    private func handleRoutineAction(_ routineAction: RoutineAction) {
        switch routineAction {
        case .draftRoutine(let description):
            draftRoutineWithAI(description: description)
        case .create(let draft):
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let inst = draft.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !inst.isEmpty else { return }
            let schedText: String
            if let sched = draft.schedule {
                schedText = String(format: "%@ at %02d:%02d", sched.repeats.rawValue, sched.hour, sched.minute)
            } else {
                schedText = "Manual trigger"
            }
            let routine = ClaudePersistedRoutine(
                name: name, instructions: inst, repository: draft.repository, scheduleSummary: schedText)
            state.code.routines.savedRoutines.insert(routine, at: 0)
            state.code.routines.reduce(.cancel)
            persistWorkspace()
        case .toggleActive(let id):
            if let idx = state.code.routines.savedRoutines.firstIndex(where: { $0.id == id }) {
                state.code.routines.savedRoutines[idx].active.toggle()
                persistWorkspace()
            }
        case .deleteRoutine(let id):
            state.code.routines.savedRoutines.removeAll { $0.id == id }
            persistWorkspace()
        case .runNow(let id):
            guard let idx = state.code.routines.savedRoutines.firstIndex(where: { $0.id == id }) else { return }
            let routine = state.code.routines.savedRoutines[idx]
            let fmt = DateFormatter()
            fmt.timeStyle = .short
            state.code.routines.savedRoutines[idx].lastRunSummary = "Last run at \(fmt.string(from: Date()))"
            state.code.reduce(.closeRoutines)
            var taskDraft = state.code.draft
            taskDraft.text = "[Routine: \(routine.name)]\n\(routine.instructions)"
            taskDraft.pendingAttachments = []
            startNewCodeAgentSession(from: taskDraft)
        default:
            break
        }
    }

    private func draftRoutineWithAI(description: String) {
        let cleaned = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let byok = state.settings.apiProvider.configuration
        var defaultSchedule = RoutineSchedule()
        defaultSchedule.repeats = .weekdays
        defaultSchedule.setTime(hour: 9, minute: 0)
        guard byok.isEnabled, byok.isReady else {
            var fallback = RoutineDraft()
            fallback.name = ClaudeConversationSummary.makeTitle(from: cleaned)
            fallback.instructions = cleaned
            fallback.schedule = defaultSchedule
            state.code.routines.populateDraftAndOpenManual(fallback)
            return
        }
        state.code.routines.isDraftingWithAI = true
        routineDraftTask?.cancel()
        routineDraftTask = Task { @MainActor in
            var generated = RoutineDraft()
            generated.name = ClaudeConversationSummary.makeTitle(from: cleaned)
            generated.instructions = cleaned
            generated.schedule = defaultSchedule
            let prompt =
                "Convert this automation request into concise, actionable software agent instructions "
                + "(plain text, 2-4 sentences, no markdown headings):\n\n\(cleaned)"
            if let refined = try? await OpenAICompatibleClient.completeWireConversation(
                configuration: byok,
                systemPrompt: "You write concise automation prompts for a coding agent.",
                wireMessages: [["role": "user", "content": prompt]],
                fallbackWireMessagesWithoutImages: nil,
                onProgress: { _, _ in }),
                !refined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                generated.instructions = refined.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            state.code.routines.isDraftingWithAI = false
            state.code.routines.populateDraftAndOpenManual(generated)
        }
    }

    // MARK: - BYOK, Memory & Chat Assistant Execution

    private func handleBYOKAction(_ byokAction: ClaudeBYOKAction) {
        switch byokAction {
        case .testConnection:
            guard let requestID = state.settings.apiProvider.pendingTestID else { return }
            let config = state.settings.apiProvider.configuration
            providerTestTask?.cancel()
            providerTestTask = Task { @MainActor in
                do {
                    let summary = try await OpenAICompatibleClient.testConnection(configuration: config)
                    guard !Task.isCancelled else { return }
                    state.settings.apiProvider.finishConnectionTest(requestID: requestID, summary: summary)
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    state.settings.apiProvider.failConnectionTest(
                        requestID: requestID, message: error.localizedDescription)
                }
            }
        case .fetchModels:
            guard let requestID = state.settings.apiProvider.modelsFetchID else { return }
            let config = state.settings.apiProvider.configuration
            modelsFetchTask?.cancel()
            modelsFetchTask = Task { @MainActor in
                do {
                    let models = try await OpenAICompatibleClient.fetchModels(configuration: config)
                    guard !Task.isCancelled else { return }
                    state.settings.apiProvider.finishModelsFetch(requestID: requestID, models: models)
                    persistence.save(state.settings.apiProvider.configuration)
                    refreshAccountSummary()
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    state.settings.apiProvider.failModelsFetch(
                        requestID: requestID, message: error.localizedDescription)
                }
            }
        case .back, .clearCredentials:
            providerTestTask?.cancel()
            modelsFetchTask?.cancel()
        default:
            break
        }
    }

    private func handleMemoryInstruction(fileID: String?, text: String) {
        if isDemoFixtureMode {
            if ProcessInfo.processInfo.arguments.contains("--memory-clear-after-submit") {
                state.reduce(.settings(.memory(.replaceDraft(""))))
            }
            return
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if let fileID, let idx = persistedMemoryNotes.firstIndex(where: { $0.id == fileID }) {
            persistedMemoryNotes[idx].markdown += "\n\n" + cleaned
            persistedMemoryNotes[idx].updatedAt = Date()
        } else {
            let title = ClaudeConversationSummary.makeTitle(from: cleaned)
            persistedMemoryNotes.insert(
                ClaudePersistedMemoryNote(title: title, markdown: cleaned), at: 0)
        }
        state.reduce(.settings(.memory(.replaceDraft(""))))
        rebuildMemoryFilesState()
        persistWorkspace()
    }

    private func saveArtifactFromCode(language: String?, content: String) {
        guard !isDemoFixtureMode else { return }
        let lang = (language ?? "html").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLang = lang.isEmpty ? "text" : lang
        let isHTML = ClaudeHTMLPreviewSupport.isPreviewableCode(language: effectiveLang, content: content)
        let title =
            isHTML
            ? ClaudeHTMLPreviewSupport.extractTitle(from: content, language: effectiveLang)
            : "\(effectiveLang.uppercased()) Snippet"
        let persisted = ClaudePersistedArtifact(
            title: title, language: effectiveLang, content: content, isHTML: isHTML)
        persistedArtifacts.insert(persisted, at: 0)
        state.artifacts.items.insert(persisted.toClaudeArtifact(), at: 0)
        persistWorkspace()
    }

    private func startAssistantTurn() {
        guard let responseID = state.responseID else { return }
        responseTask?.cancel()

        let byok = state.settings.apiProvider.configuration
        if isDemoFixtureMode && !byok.isEnabled {
            responseTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(800))
                let response = "Hey Jordan! What's on your mind tonight?"
                for word in response.split(separator: " ") {
                    guard !Task.isCancelled else { return }
                    state.appendResponse(
                        (state.messages.last?.role == .assistant ? " " : "") + word, responseID: responseID)
                    try? await Task.sleep(for: .milliseconds(140))
                }
                guard !Task.isCancelled else { return }
                state.finishResponse(responseID: responseID)
            }
            return
        }

        let history = state.messages
        let forceWebSearch = state.webSearchEnabled
        let systemPrompt = buildWorkspaceSystemPrompt(byok: byok)

        responseTask = Task { @MainActor in
            await runRealAssistantTurn(
                byok: byok,
                messages: history,
                forceWebSearch: forceWebSearch,
                workspaceSystemPrompt: systemPrompt,
                responseID: responseID)
            saveActiveConversationIfNeeded()
            if state.voiceActive {
                if !state.voiceOutputMuted, let lastAssistant = state.messages.last(where: { $0.role == .assistant }) {
                    speechController.speakAndNotify(id: lastAssistant.id, text: lastAssistant.text) {
                        if state.voiceActive && state.voiceInputEnabled {
                            beginHandsFreeVoiceListening()
                        }
                    }
                } else if state.voiceInputEnabled {
                    beginHandsFreeVoiceListening()
                }
            }
        }
    }

    private func buildWorkspaceSystemPrompt(byok: ClaudeBYOKConfiguration) -> String {
        var sections: [String] = []
        let base = byok.trimmedSystemPrompt
        if !base.isEmpty { sections.append(base) }
        let profileInst = state.settings.profile.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !profileInst.isEmpty {
            sections.append("User profile instructions:\n\(profileInst)")
        }
        if let activeID = state.activeProjectID,
            let project = persistedProjects.first(where: { $0.id == activeID })
        {
            var projLines = ["Active project: \(project.name)"]
            if !project.goal.isEmpty { projLines.append("Project goal: \(project.goal)") }
            if !project.contextItems.isEmpty {
                projLines.append("Project context:\n" + project.contextItems.joined(separator: "\n"))
            }
            sections.append(projLines.joined(separator: "\n"))
        }
        if !persistedMemoryNotes.isEmpty {
            let notes = persistedMemoryNotes.prefix(8).map { "- \($0.title): \($0.markdown)" }
                .joined(separator: "\n")
            sections.append("Saved user memory notes:\n\(notes)")
        }
        sections.append(
            "Current device date/time: \(ClaudeAgentTools.currentDateTimeSummary()). "
                + "When creating HTML pages, dashboards, games, SVG graphics, or interactive demos, "
                + "always output a complete self-contained single-file HTML5 document inside a ```html code block "
                + "so the iOS app renders a live interactive WebView preview directly in the chat.")
        return sections.joined(separator: "\n\n")
    }

    @MainActor
    private func runRealAssistantTurn(
        byok: ClaudeBYOKConfiguration,
        messages: [ChatMessage],
        forceWebSearch: Bool,
        workspaceSystemPrompt: String,
        responseID: UUID
    ) async {
        let latestRaw = messages.last(where: { $0.role == .user })?.text ?? ""

        guard byok.isEnabled, byok.isReady else {
            await handleWithoutBYOK(latestRaw: latestRaw, responseID: responseID)
            return
        }

        var extraContextBlocks: [String] = []
        let hasAttachments = messages.last(where: { $0.role == .user })?.attachmentPayloads.isEmpty == false

        // Automatic URL reader when user pastes an http(s) link directly in chat
        if let detectedURL = Self.extractFirstHTTPURL(in: latestRaw) {
            state.setStreamingStatus("Reading \(detectedURL)…", responseID: responseID)
            if let page = try? await ClaudeDuckDuckGoSearch.fetchWebpageExcerpt(urlString: detectedURL) {
                state.setResponseSources(
                    [.init(title: page.title, url: detectedURL, snippet: String(page.content.prefix(180)))],
                    responseID: responseID)
                extraContextBlocks.append(
                    "Webpage content from \(detectedURL) (Title: \(page.title)):\n\n\(page.content)")
            }
        }

        let shouldSearch: Bool = {
            if byok.webSearchMode == .off && !forceWebSearch { return false }
            if forceWebSearch || byok.webSearchMode == .always { return !latestRaw.isEmpty }
            if hasAttachments { return false }
            return ClaudeDuckDuckGoSearch.shouldAutoSearch(prompt: latestRaw)
        }()

        if shouldSearch {
            let query = ClaudeDuckDuckGoSearch.optimizedSearchQuery(from: latestRaw)
            if !query.isEmpty {
                state.setStreamingStatus("Searching DuckDuckGo for “\(query)”…", responseID: responseID)
                if let results = try? await ClaudeDuckDuckGoSearch.search(query: query, maxResults: 6),
                    !results.isEmpty
                {
                    state.setResponseSources(results, responseID: responseID)
                    extraContextBlocks.append(
                        ClaudeDuckDuckGoSearch.formatContextPrompt(query: query, results: results))
                }
            }
        }

        state.setStreamingStatus("Generating response…", responseID: responseID)
        let fullSystemPrompt = ([workspaceSystemPrompt] + extraContextBlocks).filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        do {
            try await OpenAICompatibleClient.complete(
                configuration: byok,
                messages: messages,
                systemPrompt: fullSystemPrompt,
                onStatus: { status in
                    state.setStreamingStatus(status, responseID: responseID)
                },
                onSources: { newSources in
                    state.setResponseSources(newSources, responseID: responseID)
                },
                onProgress: { chunk, _ in
                    state.setStreamingStatus(nil, responseID: responseID)
                    state.appendResponse(chunk, responseID: responseID)
                })
            guard !Task.isCancelled else { return }
            state.finishResponse(responseID: responseID)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            let prefix = state.messages.last?.role == .assistant ? "\n\n" : ""
            state.appendResponse(prefix + "Provider error: " + error.localizedDescription, responseID: responseID)
            state.finishResponse(responseID: responseID)
        }
    }

    private static func extractFirstHTTPURL(in text: String) -> String? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return nil
        }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches {
            if let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return url.absoluteString
            }
        }
        return nil
    }

    @MainActor
    private func handleWithoutBYOK(latestRaw: String, responseID: UUID) async {
        let trimmed = latestRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if state.webSearchEnabled, !trimmed.isEmpty {
            state.setStreamingStatus("Searching DuckDuckGo for “\(trimmed)”…", responseID: responseID)
            do {
                let results = try await ClaudeDuckDuckGoSearch.search(query: trimmed, maxResults: 6)
                if results.isEmpty {
                    state.appendResponse("No DuckDuckGo results found for **\(trimmed)**.", responseID: responseID)
                } else {
                    state.setResponseSources(results, responseID: responseID)
                    var md = "### DuckDuckGo Results for “\(trimmed)”\n\n"
                    for (idx, r) in results.enumerated() {
                        md += "\(idx + 1). **[\(r.title)](\(r.url))** — *\(r.domain)*\n"
                        if !r.snippet.isEmpty { md += "   \(r.snippet)\n" }
                        md += "\n"
                    }
                    md += "_Connect an API key in **Settings → API provider** for AI synthesis._"
                    state.appendResponse(md, responseID: responseID)
                }
            } catch {
                state.appendResponse("DuckDuckGo search error: \(error.localizedDescription)", responseID: responseID)
            }
            state.finishResponse(responseID: responseID)
            return
        }

        let setupGuide = """
            ### Configure an AI Provider

            Connect any **OpenAI-compatible** endpoint in **Settings → API provider** to enable full AI chat, \
            multimodal image & document analysis, Voice conversation, Dispatch, and the XML Code Agent:
            - **OpenAI**, **OpenRouter**, **Google Gemini**, **Groq**, **DeepSeek**, **Mistral**, **Together AI**, \
            or local **Ollama / LM Studio**.
            """
        state.appendResponse(setupGuide, responseID: responseID)
        state.finishResponse(responseID: responseID)
    }
}

private struct ClaudeUI_WidgetImagePicker: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onCapture: (UIImage) -> Void
        let onCancel: () -> Void

        init(onCapture: @escaping (UIImage) -> Void, onCancel: @escaping () -> Void) {
            self.onCapture = onCapture
            self.onCancel = onCancel
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = info[.originalImage] as? UIImage {
                onCapture(image)
            } else {
                onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onCancel()
        }
    }
}

@MainActor
final class SpeechSynthesizerController: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var activeMessageID: UUID?
    private var onFinishSpeaking: (@MainActor () -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func toggleSpeak(id: UUID, text: String) {
        if synthesizer.isSpeaking, activeMessageID == id {
            stop()
            return
        }
        speakAndNotify(id: id, text: text, onFinish: nil)
    }

    func speakAndNotify(id: UUID, text: String, onFinish: (@MainActor () -> Void)?) {
        stop()
        let plain = Self.stripMarkdown(text)
        guard !plain.isEmpty else {
            onFinish?()
            return
        }
        activeMessageID = id
        onFinishSpeaking = onFinish
        try? AVAudioSession.sharedInstance().setCategory(
            .playAndRecord, mode: .default, options: [.defaultToSpeaker, .duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        let utterance = AVSpeechUtterance(string: plain)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(plain)
        if let lang = recognizer.dominantLanguage?.rawValue {
            utterance.voice = AVSpeechSynthesisVoice(language: lang)
        }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    func stop() {
        onFinishSpeaking = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        activeMessageID = nil
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance
    ) {
        Task { @MainActor in
            let cb = self.onFinishSpeaking
            self.onFinishSpeaking = nil
            self.activeMessageID = nil
            cb?()
        }
    }

    private static func stripMarkdown(_ source: String) -> String {
        source
            .replacingOccurrences(of: "```[\\s\\S]*?```", with: " Code block omitted. ", options: .regularExpression)
            .replacingOccurrences(of: "[#*`_>~]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^\\)]+\\)", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class UncheckedAudioBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

@MainActor
final class LiveSpeechDictationController {
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    func start(
        onLevel: @escaping @MainActor @Sendable (Double) -> Void,
        onTranscript: @escaping @MainActor @Sendable (String) -> Void,
        onError: @escaping @MainActor @Sendable (String) -> Void
    ) {
        stop()
        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor in
                guard let self else { return }
                guard authStatus == .authorized else {
                    onError("Speech recognition permission not granted.")
                    return
                }
                let granted = await AVAudioApplication.requestRecordPermission()
                guard granted else {
                    onError("Microphone permission not granted.")
                    return
                }
                self.beginSession(onLevel: onLevel, onTranscript: onTranscript, onError: onError)
            }
        }
    }

    private func beginSession(
        onLevel: @escaping @MainActor @Sendable (Double) -> Void,
        onTranscript: @escaping @MainActor @Sendable (String) -> Void,
        onError: @escaping @MainActor @Sendable (String) -> Void
    ) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(),
            recognizer.isAvailable
        else {
            onError("Speech recognizer unavailable.")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let engine = AVAudioEngine()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            let requestBox = UncheckedAudioBox(request)

            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                requestBox.value.append(buffer)
                let rms = Self.computeNormalizedLevel(buffer: buffer)
                Task { @MainActor in onLevel(rms) }
            }

            engine.prepare()
            try engine.start()
            self.audioEngine = engine
            self.recognitionRequest = request

            self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let text = result?.bestTranscription.formattedString
                let shouldStop = (error != nil && result?.isFinal != true)
                Task { @MainActor in
                    if let text {
                        onTranscript(text)
                    }
                    if shouldStop {
                        self?.stop()
                    }
                }
            }
        } catch {
            stop()
            onError(error.localizedDescription)
        }
    }

    func stop() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
    }

    nonisolated private static func computeNormalizedLevel(buffer: AVAudioPCMBuffer) -> Double {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count {
            let s = channelData[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(count))
        let db = 20 * log10(max(rms, 0.000_01))
        return Double(min(1, max(0, (db + 50) / 45)))
    }
}

struct DemoPhoto: View {
    let item: ClaudeMedia
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                LinearGradient(
                    colors: [.init(red: 0.6, green: 0.77, blue: 0.78), .init(red: 0.93, green: 0.87, blue: 0.64)],
                    startPoint: .top, endPoint: .bottom)
                Circle().fill(.white.opacity(0.85)).frame(width: geometry.size.width * 0.18).offset(
                    x: geometry.size.width * 0.23, y: -geometry.size.height * 0.25)
                Ellipse().fill(Color(red: 0.3, green: 0.5, blue: 0.35)).frame(
                    width: geometry.size.width * 1.7, height: geometry.size.height * 0.7
                ).offset(x: -geometry.size.width * 0.25, y: geometry.size.height * 0.4)
                Ellipse().fill(Color(red: 0.17, green: 0.36, blue: 0.24)).frame(
                    width: geometry.size.width * 1.5, height: geometry.size.height * 0.8
                ).offset(x: geometry.size.width * 0.45, y: geometry.size.height * 0.45)
            }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
    }
}

struct BYOKPersistence: Sendable {
    private let suiteName: String?
    private let keychainService: String
    private let isEphemeral: Bool
    private static let defaultsKey = "claude.byok.configuration"
    private static let keychainAccount = "openai-compatible-api-key"

    static func fromProcessEnvironment() -> BYOKPersistence {
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--byok-suite"), index + 1 < args.count {
            let suite = args[index + 1]
            let store = BYOKPersistence(
                suiteName: suite, keychainService: "org.community.claudeui.demo.byok." + suite, isEphemeral: false)
            if args.contains("--byok-reset") { store.reset() }
            return store
        }
        let underXCTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        return BYOKPersistence(
            suiteName: nil, keychainService: "org.community.claudeui.demo.byok", isEphemeral: underXCTest)
    }

    func load() -> ClaudeBYOKConfiguration? {
        guard !isEphemeral, let defaults = resolvedDefaults(),
            let data = defaults.data(forKey: Self.defaultsKey),
            var config = try? JSONDecoder().decode(ClaudeBYOKConfiguration.self, from: data)
        else { return nil }
        config.apiKey = loadAPIKey()
        return config
    }

    func save(_ configuration: ClaudeBYOKConfiguration) {
        guard !isEphemeral, let defaults = resolvedDefaults() else { return }
        if let data = try? JSONEncoder().encode(configuration.withoutAPIKey) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        saveAPIKey(configuration.apiKey)
    }

    func reset() {
        if let suiteName {
            UserDefaults().removePersistentDomain(forName: suiteName)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        }
        saveAPIKey("")
    }

    private func resolvedDefaults() -> UserDefaults? {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    private func loadAPIKey() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func saveAPIKey(_ apiKey: String) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: Self.keychainAccount
        ]
        SecItemDelete(baseQuery as CFDictionary)
        guard !apiKey.isEmpty, let data = apiKey.data(using: .utf8) else { return }
        var insert = baseQuery
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(insert as CFDictionary, nil)
    }
}

enum OpenAICompatibleError: LocalizedError {
    case invalidEndpoint
    case missingModel
    case httpStatus(Int, String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Invalid HTTP or HTTPS base URL."
        case .missingModel: "Enter a model identifier first."
        case .httpStatus(let code, let detail):
            detail.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(detail)"
        case .emptyResponse: "Endpoint returned an empty response."
        }
    }
}

enum OpenAICompatibleClient {
    static func fetchModels(configuration: ClaudeBYOKConfiguration) async throws -> [String] {
        guard let url = configuration.resolvedModelsURL else { throw OpenAICompatibleError.invalidEndpoint }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        applyHeaders(to: &request, configuration: configuration)
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTP(response: response, data: data)
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        if let dict = root as? [String: Any], let items = dict["data"] as? [[String: Any]] {
            return items.compactMap { $0["id"] as? String }.sorted()
        }
        if let items = root as? [[String: Any]] {
            return items.compactMap { $0["id"] as? String }.sorted()
        }
        return []
    }

    static func testConnection(configuration: ClaudeBYOKConfiguration) async throws -> String {
        guard let chatURL = configuration.resolvedChatCompletionsURL else {
            throw OpenAICompatibleError.invalidEndpoint
        }
        let model = configuration.trimmedModelID
        guard !model.isEmpty else { throw OpenAICompatibleError.missingModel }
        if let models = try? await fetchModels(configuration: configuration), !models.isEmpty {
            return "Connected · \(models.count) models available"
        }
        var request = URLRequest(url: chatURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        applyHeaders(to: &request, configuration: configuration)
        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 4,
            "stream": false,
            "messages": [["role": "user", "content": "ping"]]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        try validateHTTP(response: response, data: data)
        return "Connected to \(configuration.displayName) (\(configuration.shortModelLabel))"
    }

    static func complete(
        configuration: ClaudeBYOKConfiguration,
        messages: [ChatMessage],
        systemPrompt: String,
        onStatus: @escaping @MainActor @Sendable (String) -> Void,
        onSources: @escaping @MainActor @Sendable ([ClaudeWebSearchResult]) -> Void,
        onProgress: @escaping @MainActor @Sendable (_ delta: String, _ accumulated: String) -> Void
    ) async throws {
        guard let url = configuration.resolvedChatCompletionsURL else { throw OpenAICompatibleError.invalidEndpoint }
        let model = configuration.trimmedModelID
        guard !model.isEmpty else { throw OpenAICompatibleError.missingModel }

        let hasAnyImagePayload = messages.contains { msg in
            msg.attachmentPayloads.contains { $0.kind == .image && $0.dataURL != nil }
        }

        var wireMessages: [[String: Any]] = []
        if !systemPrompt.isEmpty {
            wireMessages.append(["role": "system", "content": systemPrompt])
        }
        for message in messages {
            let role = message.role == .user ? "user" : "assistant"
            wireMessages.append(
                buildWireMessage(
                    role: role, text: message.text, payloads: message.attachmentPayloads, includeImageURLs: true))
        }

        // Only probe OpenAI JSON function-calling when there are NO multimodal image_url blocks
        var collectedSources: [ClaudeWebSearchResult] = []
        let promptText = messages.last(where: { $0.role == .user })?.text ?? ""
        let wantsToolProbe =
            !hasAnyImagePayload
            && configuration.enableAgentTools
            && (!configuration.streamResponses || Self.promptMayBenefitFromTools(promptText))
        if wantsToolProbe {
            switch try await runAgentToolRoundsIfSupported(
                url: url,
                model: model,
                configuration: configuration,
                initialMessages: wireMessages,
                collectedSources: &collectedSources,
                onStatus: onStatus,
                onSources: onSources)
            {
            case .updatedMessages(let updated):
                wireMessages = updated
            case .directAnswer(let content):
                await onProgress(content, content)
                return
            }
        }

        let fallbackWithoutImages: [[String: Any]]? =
            hasAnyImagePayload
            ? {
                var fb: [[String: Any]] = []
                if !systemPrompt.isEmpty { fb.append(["role": "system", "content": systemPrompt]) }
                for message in messages {
                    let role = message.role == .user ? "user" : "assistant"
                    fb.append(
                        buildWireMessage(
                            role: role, text: message.text, payloads: message.attachmentPayloads,
                            includeImageURLs: false))
                }
                return fb
            }()
            : nil

        _ = try await executeStreamingOrSingleRequest(
            url: url,
            model: model,
            configuration: configuration,
            wireMessages: wireMessages,
            fallbackWireMessagesWithoutImages: fallbackWithoutImages,
            onProgress: onProgress)
    }

    static func completeWireConversation(
        configuration: ClaudeBYOKConfiguration,
        systemPrompt: String,
        wireMessages: [[String: Any]],
        fallbackWireMessagesWithoutImages: [[String: Any]]?,
        onProgress: @escaping @MainActor @Sendable (_ delta: String, _ accumulated: String) -> Void
    ) async throws -> String {
        guard let url = configuration.resolvedChatCompletionsURL else { throw OpenAICompatibleError.invalidEndpoint }
        let model = configuration.trimmedModelID
        guard !model.isEmpty else { throw OpenAICompatibleError.missingModel }

        var fullMessages: [[String: Any]] = []
        if !systemPrompt.isEmpty {
            fullMessages.append(["role": "system", "content": systemPrompt])
        }
        fullMessages.append(contentsOf: wireMessages)

        let fullFallback: [[String: Any]]? = fallbackWireMessagesWithoutImages.map { fb in
            var arr: [[String: Any]] = []
            if !systemPrompt.isEmpty { arr.append(["role": "system", "content": systemPrompt]) }
            arr.append(contentsOf: fb)
            return arr
        }

        return try await executeStreamingOrSingleRequest(
            url: url,
            model: model,
            configuration: configuration,
            wireMessages: fullMessages,
            fallbackWireMessagesWithoutImages: fullFallback,
            onProgress: onProgress)
    }

    private static func executeStreamingOrSingleRequest(
        url: URL,
        model: String,
        configuration: ClaudeBYOKConfiguration,
        wireMessages: [[String: Any]],
        fallbackWireMessagesWithoutImages: [[String: Any]]?,
        onProgress: @escaping @MainActor @Sendable (_ delta: String, _ accumulated: String) -> Void
    ) async throws -> String {
        do {
            return try await performSingleAttempt(
                url: url, model: model, configuration: configuration, wireMessages: wireMessages,
                onProgress: onProgress)
        } catch OpenAICompatibleError.httpStatus(let code, _)
            where (code == 400 || code == 415 || code == 422) && fallbackWireMessagesWithoutImages != nil
        {
            // Automatic fallback for text-only models using on-device Vision OCR text!
            return try await performSingleAttempt(
                url: url, model: model, configuration: configuration,
                wireMessages: fallbackWireMessagesWithoutImages!, onProgress: onProgress)
        }
    }

    private static func performSingleAttempt(
        url: URL,
        model: String,
        configuration: ClaudeBYOKConfiguration,
        wireMessages: [[String: Any]],
        onProgress: @escaping @MainActor @Sendable (_ delta: String, _ accumulated: String) -> Void
    ) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        applyHeaders(to: &request, configuration: configuration)
        let body: [String: Any] = [
            "model": model,
            "temperature": configuration.temperature,
            "stream": configuration.streamResponses,
            "messages": wireMessages
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        if configuration.streamResponses {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                var errorBytes = Data()
                for try await byte in bytes {
                    errorBytes.append(byte)
                    if errorBytes.count >= 4096 { break }
                }
                throw OpenAICompatibleError.httpStatus(http.statusCode, extractErrorMessage(from: errorBytes))
            }
            var fullText = ""
            for try await rawLine in bytes.lines {
                try Task.checkCancellation()
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let dataPart = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if dataPart == "[DONE]" { break }
                guard let jsonData = dataPart.data(using: .utf8),
                    let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
                else { continue }
                if let err = (obj["error"] as? [String: Any])?["message"] as? String {
                    throw OpenAICompatibleError.httpStatus(500, err)
                }
                if let delta = extractContent(from: obj), !delta.isEmpty {
                    fullText += delta
                    await onProgress(delta, fullText)
                }
            }
            if fullText.isEmpty { throw OpenAICompatibleError.emptyResponse }
            return fullText
        } else {
            let (data, response) = try await URLSession.shared.data(for: request)
            try validateHTTP(response: response, data: data)
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let content = extractContent(from: obj), !content.isEmpty
            else {
                throw OpenAICompatibleError.emptyResponse
            }
            await onProgress(content, content)
            return content
        }
    }

    static func buildWireMessage(
        role: String, text: String, payloads: [ClaudeAttachmentPayload], includeImageURLs: Bool
    ) -> [String: Any] {
        guard role == "user", !payloads.isEmpty else {
            return ["role": role, "content": text]
        }
        let textFiles = payloads.filter { $0.kind == .textFile && !$0.textContent.isEmpty }
        let images = payloads.filter { $0.kind == .image && $0.dataURL != nil }
        var sections: [String] = []
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append(text)
        }
        for file in textFiles {
            sections.append(
                "--- Attached File: \(file.fileName) (\(file.mimeType)) ---\n\(file.textContent)")
        }
        for img in images {
            let ocr = img.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ocr.isEmpty {
                sections.append(
                    "--- Text recognized via on-device OCR in \(img.fileName) ---\n\(ocr)")
            } else if !includeImageURLs {
                sections.append(
                    "[Attached image: \(img.fileName) — selected model does not accept image_url inputs "
                        + "and no readable OCR text was found in the image.]")
            }
        }
        let combinedText = sections.isEmpty ? "Analyze the attached content." : sections.joined(separator: "\n\n")
        guard includeImageURLs, !images.isEmpty else {
            return ["role": role, "content": combinedText]
        }
        var parts: [[String: Any]] = [
            ["type": "text", "text": combinedText]
        ]
        for img in images {
            if let dataURL = img.dataURL {
                parts.append(["type": "image_url", "image_url": ["url": dataURL]])
            }
        }
        return ["role": role, "content": parts]
    }

    private enum ToolProbeOutcome {
        case updatedMessages([[String: Any]])
        case directAnswer(String)
    }

    private static func promptMayBenefitFromTools(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("http://") || lower.contains("https://") { return true }
        let triggers = [
            "calculate", "calcular", "calcule", "quanto é", "sqrt(", "current time", "what time",
            "que horas", "data de hoje", "today's date", "search the web", "pesquise na web"
        ]
        return triggers.contains { lower.contains($0) }
    }

    private static func runAgentToolRoundsIfSupported(
        url: URL,
        model: String,
        configuration: ClaudeBYOKConfiguration,
        initialMessages: [[String: Any]],
        collectedSources: inout [ClaudeWebSearchResult],
        onStatus: @escaping @MainActor @Sendable (String) -> Void,
        onSources: @escaping @MainActor @Sendable ([ClaudeWebSearchResult]) -> Void
    ) async throws -> ToolProbeOutcome {
        let includeSearchTool = configuration.webSearchMode != .off
        let tools = ClaudeAgentTools.openAIToolDefinitions(includeWebSearch: includeSearchTool)
        var current = initialMessages
        var executedAnyTool = false

        for _ in 0..<2 {
            try Task.checkCancellation()
            var probe = URLRequest(url: url)
            probe.httpMethod = "POST"
            probe.timeoutInterval = 45
            applyHeaders(to: &probe, configuration: configuration)
            let body: [String: Any] = [
                "model": model,
                "temperature": configuration.temperature,
                "stream": false,
                "tools": tools,
                "messages": current
            ]
            probe.httpBody = try JSONSerialization.data(withJSONObject: body)
            guard let (data, response) = try? await URLSession.shared.data(for: probe),
                let http = response as? HTTPURLResponse,
                (200...299).contains(http.statusCode),
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let choice = (root["choices"] as? [[String: Any]])?.first,
                let message = choice["message"] as? [String: Any]
            else {
                return .updatedMessages(executedAnyTool ? current : initialMessages)
            }

            if let toolCalls = message["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                executedAnyTool = true
                current.append(message)
                for call in toolCalls {
                    guard let callID = call["id"] as? String,
                        let fn = call["function"] as? [String: Any],
                        let name = fn["name"] as? String
                    else { continue }
                    let rawArgs = (fn["arguments"] as? String) ?? "{}"
                    let argsDict =
                        (rawArgs.data(using: .utf8).flatMap {
                            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                        }) ?? [:]
                    let toolOutput = await executeToolCall(
                        name: name, args: argsDict, collectedSources: &collectedSources,
                        onStatus: onStatus, onSources: onSources)
                    current.append([
                        "role": "tool",
                        "tool_call_id": callID,
                        "content": toolOutput
                    ])
                }
                continue
            }

            if let direct = extractContent(from: root), !direct.isEmpty {
                return .directAnswer(direct)
            }
            return .updatedMessages(executedAnyTool ? current : initialMessages)
        }
        return .updatedMessages(current)
    }

    private static func executeToolCall(
        name: String,
        args: [String: Any],
        collectedSources: inout [ClaudeWebSearchResult],
        onStatus: @escaping @MainActor @Sendable (String) -> Void,
        onSources: @escaping @MainActor @Sendable ([ClaudeWebSearchResult]) -> Void
    ) async -> String {
        switch name {
        case "web_search":
            let query = (args["query"] as? String) ?? ""
            guard !query.isEmpty else { return "Missing query parameter." }
            await onStatus("Searching DuckDuckGo for “\(query)”…")
            if let results = try? await ClaudeDuckDuckGoSearch.search(query: query, maxResults: 5), !results.isEmpty {
                for r in results where !collectedSources.contains(where: { $0.url == r.url }) {
                    collectedSources.append(r)
                }
                await onSources(collectedSources)
                return ClaudeDuckDuckGoSearch.formatContextPrompt(query: query, results: results)
            }
            return "No results found on DuckDuckGo for '\(query)'."
        case "read_webpage":
            let urlStr = (args["url"] as? String) ?? ""
            await onStatus("Reading \(urlStr)…")
            if let page = try? await ClaudeDuckDuckGoSearch.fetchWebpageExcerpt(urlString: urlStr) {
                return "Title: \(page.title)\nURL: \(urlStr)\n\n\(page.content)"
            }
            return "Could not fetch or parse \(urlStr)."
        case "calculator":
            let expr = (args["expression"] as? String) ?? ""
            await onStatus("Calculating \(expr)…")
            switch ClaudeAgentTools.evaluateMath(expr) {
            case .success(let v): return "\(v)"
            case .failure(let e): return "Error: \(e.localizedDescription)"
            }
        case "current_datetime":
            return ClaudeAgentTools.currentDateTimeSummary()
        default:
            return "Unsupported tool: \(name)"
        }
    }

    private static func applyHeaders(to request: inout URLRequest, configuration: ClaudeBYOKConfiguration) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let key = configuration.trimmedAPIKey
        if !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        for header in configuration.customHeaders {
            let name = header.trimmedName
            let value = header.trimmedValue
            if !name.isEmpty, !value.isEmpty {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
    }

    private static func validateHTTP(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) else { return }
        throw OpenAICompatibleError.httpStatus(http.statusCode, extractErrorMessage(from: data))
    }

    private static func extractErrorMessage(from data: Data) -> String {
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = root["error"] as? [String: Any], let message = err["message"] as? String {
                return message
            }
            if let message = root["error"] as? String { return message }
            if let message = root["message"] as? String { return message }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return String(raw.prefix(240))
    }

    private static func extractContent(from root: [String: Any]) -> String? {
        guard let choices = root["choices"] as? [[String: Any]], let first = choices.first else { return nil }
        for key in ["delta", "message"] {
            if let container = first[key] as? [String: Any] {
                if let text = container["content"] as? String { return text }
                if let parts = container["content"] as? [[String: Any]] {
                    let joined = parts.compactMap { $0["text"] as? String }.joined()
                    if !joined.isEmpty { return joined }
                }
            }
        }
        return first["text"] as? String
    }
}
