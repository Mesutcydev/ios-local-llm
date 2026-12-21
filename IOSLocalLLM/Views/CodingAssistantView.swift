import MCPCore
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import WebKit
import Vision
import CoreImage
import os

private struct AssistantSharePayload: Identifiable {
    let id = UUID()
    let text: String
}

/// Keeps thermal observation inside the runtime sheet. Thermal and battery
/// changes no longer invalidate the entire 5K-line assistant screen while the
/// sheet is closed.
private struct AssistantRuntimeDetailsSheetHost: View {
    let model: AssistantModel
    let status: String
    let onSwitchModel: () -> Void

    @ObservedObject private var safety = DeviceSafetyMonitor.shared

    var body: some View {
        AssistantRuntimeDetailsSheet(
            model: model,
            status: status,
            thermalStatus: safety.statusLabel ?? "Nominal",
            onSwitchModel: onSwitchModel
        )
    }
}

/// Keeps `AppSettings` and per-model override observation scoped to the
/// composer so flipping the reasoning switch or editing settings does not
/// invalidate the full chat transcript view.
private struct AssistantComposerHost: View {
    @Binding var text: String
    @FocusState.Binding var isFocused: Bool
    let canSend: Bool
    let isGenerating: Bool
    let hasCustomSampling: Bool
    let modelName: String
    let modelVendor: ModelVendor
    let repoID: String
    let supportsThinkingSwitch: Bool
    let hasAttachments: Bool
    let onModel: () -> Void
    let onVoice: () -> Void
    let onAdd: () -> Void
    let onPhoto: () -> Void
    let onFile: () -> Void
    let onMCP: () -> Void
    let onSampling: () -> Void
    let onSend: () -> Void
    let onStop: () -> Void

    @ObservedObject private var appSettings = AppSettings.shared
    @ObservedObject private var modelSettingsStore = AssistantModelSettingsStore.shared

    private var thinkingEnabled: Bool {
        modelSettingsStore.effectiveSettings(
            for: repoID,
            supportsThinking: supportsThinkingSwitch,
            appSettings: appSettings
        ).thinkingEnabled
    }

    private func setThinkingEnabled(_ newValue: Bool) {
        if var override = modelSettingsStore.settings(for: repoID) {
            override.thinkingEnabled = newValue
            modelSettingsStore.save(
                override,
                for: repoID,
                supportsThinking: supportsThinkingSwitch
            )
        } else {
            appSettings.assistantThinking = newValue
        }
        CodingAssistantService.shared.rewarmGGUFSystemPrompt()
    }

    var body: some View {
        AssistantComposer(
            text: $text,
            isFocused: $isFocused,
            canSend: canSend,
            isGenerating: isGenerating,
            hasCustomSampling: hasCustomSampling,
            modelName: modelName,
            modelVendor: modelVendor,
            hasAttachments: hasAttachments,
            thinking: supportsThinkingSwitch ? thinkingEnabled : nil,
            onThinking: supportsThinkingSwitch ? setThinkingEnabled : nil,
            onModel: onModel,
            onVoice: onVoice,
            onAdd: onAdd,
            onPhoto: onPhoto,
            onFile: onFile,
            onMCP: onMCP,
            onSampling: onSampling,
            onSend: onSend,
            onStop: onStop
        )
    }
}

// MARK: - CodingAssistantView

struct CodingAssistantView: View {
    /// TabView keeps inactive tabs mounted. Thread the real selection through
    /// so a hidden Assistant cannot reload its model while Lens is taking
    /// ownership of the inference runtime.
    let isActive: Bool
    var onClose: () -> Void = {}

    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var mcpManager = MCPManager.shared
    @ObservedObject private var store = ConversationStore.shared
    @ObservedObject private var bridge = AppBridge.shared
    @ObservedObject private var personaStore = PersonaStore.shared
    @ObservedObject private var legal = LegalAcceptanceManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @ObservedObject private var imageGen = ImageGenerationService.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var immediateReanchorTask: Task<Void, Never>?
    @State private var reanchorTask: Task<Void, Never>?
    @State private var imageGenReloadTask: Task<Void, Never>?

    @State private var messages: [ChatMessage] = []
    @State private var inputText: String = ""
    // Per-send sampler overrides. nil → fall back to AppSettings defaults
    // inside CodingAssistantService.generate(). Cleared after each
    // successful send so the override is genuinely "for the next message
    // only" (matches how cloud assistants like Pi handle one-off tonal
    // knobs). showSamplerControls drives the inline disclosure.
    @State private var nextSendTemperature: Double?
    @State private var nextSendTopP: Double?
    @State private var nextSendTopK: Int?
    @State private var nextSendRepetitionPenalty: Double?
    @State private var nextSendSeed: UInt64?
    @State private var showSamplerControls = false
    @State private var nextSendJSONMode: Bool = false
    @State private var nextSendCollectLogprobs: Bool = false
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var scrollTracker = ConversationScrollTracker()
    @State private var showsJumpToLatest = false
    @State private var showClearConfirm = false
    @State private var showConversationPicker = false
    @State private var showPhotoPicker = false
    @State private var showModelPicker = false
    @State private var showRuntimeDetails = false
    @State private var showVoiceMode = false
    @State private var showImageGen = false
    @State private var showPersonaPicker = false
    @State private var showSnippetPicker = false
    @State private var showSettings = false
    @State private var showBenchmark = false
    @State private var showCompare = false
    @State private var showMacros = false
    @State private var showWebSettings = false
    @State private var showMCPSettings = false
    @State private var showMCPResourcePromptPicker = false
    @State private var mcpPickerInitialTab: MCPResourcePromptPickerView.PickerTab? = nil
    @State private var showQuickHelp = false
    @State private var showTightModelLoadConfirmation = false
    @State private var sharePayload: AssistantSharePayload?
    @State private var pendingWebPermission: WebPermissionRequest? = nil
    /// Consent gate for a web_search the *model* requested via a tool call
    /// while Web Access is "ask every time". Mirrors pendingWebPermission but
    /// resumes a tool follow-up instead of a fresh send.
    @State private var pendingToolWeb: ToolWebApproval? = nil
    /// Consent/UI bridge for a model-initiated `file_read` tool call.
    @State private var pendingToolFile: ToolFileRequest? = nil
    /// Approval gate for model-initiated calendar and reminder tool calls.
    @State private var pendingToolPersonal: ToolPersonalApproval? = nil
    @State private var pendingToolMCP: ToolMCPApproval? = nil
    @State private var mcpToolProgress: String? = nil
    @State private var activeMCPToolTask: Task<Void, Never>? = nil
    @State private var activeMCPToolRunID: UUID? = nil
    @State private var openMCPSettingsAfterPickerDismiss = false
    /// Presents the document picker only after the inline file-approval
    /// card is accepted. The generate loop itself does not change.
    @State private var showToolFilePicker = false
    /// Name of the in-flight tool (web_search, file_read, …). Overlay-only;
    /// never persisted into the transcript.
    @State private var runningToolName: String? = nil
    /// The call whose result is pending, kept until web/file approval
    /// finishes so the result turn can record it (`ChatMessage.toolCallJSON`).
    @State private var pendingToolCall: ToolCall? = nil
    /// Set by Stop. Late tool completions still persist their result card
    /// but must not start another generate.
    @State private var userAbortedToolTurn = false
    /// Assistant message ids that already tried the "final answer only"
    /// recovery pass after ending inside an open reasoning block.
    @State private var reasoningRecoveryMessageIDs: Set<UUID> = []
    @State private var autoContinuedMessageIDs: Set<UUID> = []
    /// Calls recognized before generation naturally stops. Detecting a
    /// complete JSON object lets us cancel decoding immediately instead of
    /// making the user wait while a small model rambles after its tool call.
    @State private var detectedStreamingToolCalls: [UUID: ToolCall] = [:]
    /// User-attached files for the next send. Cleared after send completes.
    @State private var pendingAttachments: [FileAttachmentService.Attachment] = []
    @State private var showFilePicker = false
    /// JPEG thumbnail (~480 px) of the most-recently-attached photo.
    /// Travels with the next user message as `imageThumbnailData` so the
    /// chat bubble renders the actual picture instead of pretending the
    /// user typed a code block of OCR'd text. Cleared after send.
    @State private var pendingImageThumbnail: Data? = nil
    /// Multiple image thumbnails for interleaved vision (Feature #11).
    /// When non-empty, all images are bundled into the ChatMessage.
    @State private var pendingImageThumbnails: [ChatMessage.ImageAttachment] = []
    /// Text-only chat models temporarily hand attached images to the selected
    /// visual model, then resume with the resulting on-device description.
    @State private var isPreparingImageContext = false
    @State private var visionDownloadPrompt: DownloadableModel?
    @State private var emptyVisualRecoveryMessageIDs: Set<UUID> = []
    /// Cited indices the LLM emitted in its last reply — used to filter the
    /// citations panel.
    @State private var lastUsedCitedIndices: Set<Int> = []
    @State private var lastWebCitations: [WebSourceCitation] = []
    @State private var currentConversationID: UUID? = nil
    /// Persistent summary of turns that have aged out of the model's live
    /// context. The full `messages` transcript remains untouched for the UI.
    @State private var conversationContextMemory: ConversationContextMemory? = nil

    /// Bridge-pill state. Drives the small capsule next to the model
    /// picker that tells the user whether `/mac …` is going to reach
    /// a paired Mac. Updated on tab appear + on tap (manual probe).
    /// No background polling — heartbeat is cheap but not free, and
    /// the user is in control of when to verify.
    @State private var bridgePillState: BridgePillState = .unknown

    enum BridgePillState {
        case unknown                      // first paint, before any probe
        case notPaired                    // no Mac with a bearer in pairing store
        case probing                      // heartbeat in flight
        case connected(latencyMs: Int)    // last probe was ok
        case unreachable(reason: String)  // last probe failed
    }

    /// Wraps the data needed to drive WebPermissionSheet so SwiftUI's
    /// `.sheet(item:)` can identify the request.
    struct WebPermissionRequest: Identifiable {
        let id = UUID()
        let reason: String
        let payload: QueryOrURL
        let originalText: String
    }

    /// Drives the consent sheet for a model-initiated `web_search` tool call.
    struct ToolWebApproval: Identifiable {
        let id = UUID()
        let query: String
        let payload: QueryOrURL
        /// Tool-chain recursion depth captured when consent was requested, so
        /// the consent detour doesn't reset the runaway-loop cap.
        let depth: Int
    }

    struct ToolFileRequest: Identifiable {
        let id = UUID()
        let prompt: String
        let depth: Int
    }

    struct ToolPersonalApproval: Identifiable {
        let id = UUID()
        let name: String
        let action: PersonalDataTool.Action
        let depth: Int
    }

    struct ToolMCPApproval: Identifiable {
        let id = UUID()
        let call: ToolCall
        let info: RegisteredMCPTool
        let argumentsSummary: String
        let isTainted: Bool
        let depth: Int
    }
    /// Filter text for in-conversation search. Non-empty value swaps the
    /// scrollview into a filtered view that only shows matching messages.
    @State private var conversationFilter: String = ""
    @State private var showConversationSearch = false
    @FocusState private var inputFocused: Bool
    @Environment(\.koduTheme) private var T
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    // MARK: - Two-route flow
    //
    //   .landing — hero "Meet [Model]" + suggestion cards + a collapsed
    //              "Ask anything…" pill that acts as a button. Always
    //              the home of the Assistant tab.
    //   .chat    — conversation thread + real composer. Opened by
    //              tapping the collapsed pill or any chip. Back chevron
    //              returns to .landing without losing history.
    //
    // On tab-open we always reset to .landing so the user gets a clean
    // welcome screen each time (matches the reference design). The
    // active conversation lives in CodingAssistantService.messages and
    // is one tap away.
    enum Route: Equatable { case landing, chat }
    @State private var route: Route = .chat

    /// The floating tab bar overlays the assistant page instead of living in
    /// the layout flow, so we need two separate numbers:
    ///   • reserved height for scroll content so rows don't disappear behind it
    ///   • a much smaller visual gap so the pinned composer hugs the bar
    /// Using one large value for both is what created the visible "dead band"
    /// under the landing pill and chat composer.
    private let floatingTabBarReservedHeight: CGFloat = 28
    private let floatingTabBarVisualGap: CGFloat = 16
    /// A dedicated target after every message and its trailing actions.
    ///
    /// Scrolling to the final message's ID is subtly wrong when that message is
    /// taller than the viewport: SwiftUI may reveal the message view without
    /// placing its actual bottom above the composer. The tail anchor always
    /// represents the true end of the conversation.
    private let conversationBottomAnchorID = "conversation-bottom-anchor"

    var body: some View {
        // Backdrop is owned by ContentView (LiquidPinkBackdrop for the assistant
        // tab, Color.black for the camera tab). Painting a full-bleed T.bg here
        // used to leak as a cream-colored vertical strip on the lens tab when
        // SwiftUI kept this subtree resident across a tab switch.
        NavigationStack {
            VStack(spacing: 0) {
                // Chat-route only — the landing shows the model
                // identity in its hero block so duplicating the
                // status bar above the welcome screen would clutter.
                if route == .chat {
                    // An iPhone in landscape has about 90 pt between the
                    // navigation bar and the keyboard: the composer needs it.
                    // With no model downloaded the empty state already offers
                    // "Choose a model"; a second "Not loaded · Choose" strip
                    // above it repeats the same action. Editing hides that
                    // empty state, so restore the runtime status while typing.
                    if !(verticalSizeClass == .compact && inputFocused),
                       !(needsModelDownload && messages.isEmpty && !inputFocused) {
                        modelStatusBar
                    }

                    if !(verticalSizeClass == .compact && inputFocused),
                       !mcpManager.servers.isEmpty {
                        MCPChatStatusBar {
                            inputFocused = false
                            mcpPickerInitialTab = .servers
                            showMCPResourcePromptPicker = true
                        }
                    }

                    if showConversationSearch {
                        conversationSearchBar
                    }
                }
                if route == .landing {
                    landingContent
                } else {
                    ScrollView {
                            // Eager VStack (not LazyVStack): a single tall
                            // streaming bubble next to short user prompts
                            // causes LazyVStack's off-screen height estimator
                            // to oscillate contentSize.height by thousands of
                            // points mid-stream. Completed bubbles are gated
                            // by `.equatable()` so prior turns skip redraws.
                            VStack(alignment: .leading, spacing: 0) {
                                if filteredMessages.isEmpty && !inputFocused {
                                    ChatThreadEmptyState(
                                        isFiltering: showConversationSearch
                                            && !conversationFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                        modelName: assistant.activeDisplayName,
                                        modelStatus: modelStatusDescriptor.title,
                                        isPreparing: isModelPreparing,
                                        needsModelDownload: needsModelDownload,
                                        loadFailure: modelLoadFailure,
                                        failureCanRetry: !hasPermanentModelCapacityFailure,
                                        onRetry: {
                                            Task { await ensureModelReady() }
                                        },
                                        onSwitchModel: {
                                            showModelPicker = true
                                        },
                                        onTryAnyway: hasPermanentModelCapacityFailure
                                            ? { showTightModelLoadConfirmation = true }
                                            : nil,
                                        onSuggestion: { suggestion in
                                            inputText = suggestion
                                            inputFocused = true
                                        }
                                    )
                                    .padding(.horizontal, Space.m)
                                    .padding(.top, Space.l)
                                }
                                let lastAssistantID = messages.last(where: { $0.role == .assistant })?.id
                                ForEach(filteredMessages) { msg in
                                    VStack(spacing: 0) {
                                        MessageBubble(
                                            message: msg,
                                            onAnalyzeImage: { imgData in
                                                analyzeImageWithVLM(imageData: imgData)
                                            },
                                            onSendFromUser: { text in
                                                HapticManager.messageSent()
                                                sendOffline(text: text)
                                            }
                                        )
                                            .equatable()
                                            .contextMenu {
                                                Button {
                                                    // Cards copy as Markdown so
                                                    // the transcript stays lossless.
                                                    UIPasteboard.general.string = msg.role == .assistant
                                                        ? AnswerComponents.markdown(msg.content)
                                                        : msg.content
                                                    HapticManager.impact(.light)
                                                    ToastCenter.shared.info(loc.t("Copied"))
                                                } label: {
                                                    Label(loc.t("Copy text"), systemImage: "doc.on.doc")
                                                }
                                                if msg.role == .user {
                                                    Button {
                                                        inputText = msg.content
                                                        inputFocused = true
                                                    } label: {
                                                        Label(loc.t("Edit & resend"),
                                                              systemImage: "pencil.line")
                                                    }
                                                }
                                                if msg.role == .assistant && !msg.isStreaming && !msg.content.isEmpty {
                                                    // Guideline 1.2: a way to report objectionable AI output.
                                                    // Sends nothing; it opens Support.
                                                    Button {
                                                        if let url = URL(string: LegalDocuments.supportURL) {
                                                            UIApplication.shared.open(url)
                                                        }
                                                    } label: {
                                                        Label(loc.t("Report"), systemImage: "flag")
                                                    }
                                                }
                                                if msg.role == .assistant && !msg.isStreaming,
                                                   lastAssistantID == msg.id {
                                                    Button {
                                                        regenerateLastResponse()
                                                        HapticManager.impact(.medium)
                                                    } label: {
                                                        Label(loc.t("Regenerate"), systemImage: "arrow.clockwise")
                                                    }
                                                }
                                            }
                                        // Inline action bar for completed assistant messages
                                        if msg.role == .assistant && !msg.isStreaming && !msg.content.isEmpty {
                                            VStack(alignment: .leading, spacing: Space.xs) {
                                                HStack(spacing: Space.xs) {
                                                    Button {
                                                        UIPasteboard.general.string = AnswerComponents.markdown(msg.content)
                                                        HapticManager.impact(.light)
                                                        ToastCenter.shared.info("Copied")
                                                    } label: {
                                                        Image(systemName: "doc.on.doc")
                                                            .font(.system(.caption))
                                                            .foregroundColor(T.ink3)
                                                            .frame(minWidth: Size.control, minHeight: Size.control)
                                                            .contentShape(Rectangle())
                                                    }
                                                    .buttonStyle(.plain)
                                                    .accessibilityLabel(loc.t("Copy text"))
                                                if lastAssistantID == msg.id {
                                                        Button {
                                                            regenerateLastResponse()
                                                            HapticManager.impact(.medium)
                                                        } label: {
                                                            Image(systemName: "arrow.clockwise")
                                                                .font(.system(.caption))
                                                                .foregroundColor(T.ink3)
                                                                .frame(minWidth: Size.control, minHeight: Size.control)
                                                                .contentShape(Rectangle())
                                                    }
                                                    .buttonStyle(.plain)
                                                    .accessibilityLabel(loc.t("Regenerate"))
                                                    .disabled(assistant.state != .ready)
                                                }
                                                Button {
                                                    sharePayload = AssistantSharePayload(text: AnswerComponents.markdown(msg.content))
                                                    HapticManager.impact(.light)
                                                } label: {
                                                    Image(systemName: "square.and.arrow.up")
                                                        .font(.system(.caption))
                                                        .foregroundColor(T.ink3)
                                                        .frame(minWidth: Size.control, minHeight: Size.control)
                                                        .contentShape(Rectangle())
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel("Share response")
                                                Spacer()
                                                }
                                                if lastAssistantID == msg.id,
                                                   assistant.state == .ready {
                                                    AssistantQuickActions(
                                                        disabled: assistant.state != .ready,
                                                        onAction: { sendQuickAction($0) }
                                                    )
                                                }
                                            }
                                            .padding(.horizontal, Space.m)
                                            .padding(.bottom, Space.s)
                                        }
                                    }
                                    .id(msg.id)
                                }
                                activityCards
                                // The composer row reserves its measured
                                // height. This small tail is only visual
                                // breathing room below the final message.
                                Color.clear
                                    .frame(height: 12)
                                    .id(conversationBottomAnchorID)
                            }
                            .padding(.vertical, Space.s)
                            .frame(maxWidth: AppLayout.readingWidth)
                            .frame(maxWidth: .infinity)
                        }
                        .scrollPosition($scrollPosition)
                        .clipped()
                        .accessibilityIdentifier("assistant.conversation.scroll")
                        .scrollDismissesKeyboard(.interactively)
                        // Tap empty space in the chat area to dismiss the keyboard
                        .simultaneousGesture(
                            TapGesture().onEnded { inputFocused = false }
                        )
                        .onChange(of: pendingToolWeb?.id) { _, id in
                            if id != nil { beginFollowingConversationTurn() }
                        }
                        .onChange(of: pendingToolFile?.id) { _, id in
                            if id != nil { beginFollowingConversationTurn() }
                        }
                        .onChange(of: pendingToolPersonal?.id) { _, id in
                            if id != nil { beginFollowingConversationTurn() }
                        }
                        .onChange(of: pendingToolMCP?.id) { _, id in
                            if id != nil { beginFollowingConversationTurn() }
                        }
                        .onChange(of: runningToolName) { _, name in
                            if name != nil, scrollTracker.state.isFollowing {
                                scrollTracker.state.lastRequestedTargetOffsetY = nil
                                if let metrics = scrollTracker.state.lastMetrics {
                                    let action = scrollTracker.state.scrollGeometryChanged(
                                        to: metrics,
                                        hasMessages: !messages.isEmpty
                                    )
                                    scheduleConversationScroll(action)
                                }
                            }
                        }
                        .onScrollPhaseChange { oldPhase, newPhase, context in
                            let metrics = ConversationScrollMetrics.evaluate(
                                contentOffsetY: context.geometry.contentOffset.y,
                                containerHeight: context.geometry.containerSize.height,
                                contentHeight: context.geometry.contentSize.height,
                                topInset: context.geometry.contentInsets.top,
                                bottomInset: context.geometry.contentInsets.bottom
                            )
                            let action = scrollTracker.state.scrollPhaseChanged(
                                from: ConversationScrollPhase(oldPhase),
                                to: ConversationScrollPhase(newPhase),
                                metrics: metrics,
                                hasMessages: !messages.isEmpty
                            )
                            if scrollTracker.state.phase.isUserDriven {
                                scrollTracker.cancelPendingFlush()
                            }
                            scheduleConversationScroll(action)
                        }
                        .onScrollGeometryChange(for: ConversationScrollMetrics.self) { geometry in
                            ConversationScrollMetrics.evaluate(
                                contentOffsetY: geometry.contentOffset.y,
                                containerHeight: geometry.containerSize.height,
                                contentHeight: geometry.contentSize.height,
                                topInset: geometry.contentInsets.top,
                                bottomInset: geometry.contentInsets.bottom
                            )
                        } action: { _, metrics in
                            let action = scrollTracker.state.scrollGeometryChanged(
                                to: metrics,
                                hasMessages: !messages.isEmpty
                            )
                            scheduleConversationScroll(action)
                        }
                        .onChange(of: inputFocused) { _, focused in
                            // When focusing, re-engage follow so the latest message
                            // slides cleanly above the keyboard and composer.
                            if focused, !messages.isEmpty {
                                beginFollowingConversationTurn()
                            }
                        }
                    .overlay(alignment: .bottomTrailing) {
                        ZStack {
                            if showsJumpToLatest, !messages.isEmpty {
                                Button {
                                    let action = scrollTracker.state.jumpToLatest(hasMessages: !messages.isEmpty)
                                    syncJumpToLatestVisibility()
                                    applyConversationScrollAction(
                                        action,
                                        metrics: scrollTracker.state.lastMetrics,
                                        largeJump: true
                                    )
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(.subheadline, weight: .semibold))
                                        .frame(width: Size.control, height: Size.control)
                                        .background(.thinMaterial, in: Circle())
                                        .overlay(Circle().stroke(T.rule, lineWidth: 0.5))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Jump to latest message")
                                .padding(Space.m)
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                            }
                        }
                        .animation(reduceMotion ? nil : AppAnimation.quick, value: showsJumpToLatest)
                    }
                }
                // The composer is a measured sibling of the conversation.
                // Keyboard avoidance shrinks the scroll viewport; no welcome
                // content or message can draw behind the editor's row.
                // Real composer only on the chat route — the landing has
                // its own fake "Ask anything…" pill that acts as a
                // button. Showing a real input bar on the landing would
                // pop the keyboard and defeat the welcome-screen feel.
                if route == .chat {
                    VStack(spacing: 0) {
                        if !isGenerating {
                            inputBar
                                // Same edge as bubbles, cards and the status row.
                                .padding(.horizontal, Space.screenMargin)
                                .avoidingDisplayDivision()
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("assistant.composer")
                                // Once the keyboard is visible the floating tab bar is
                                // gone, so its full visual gap should disappear too.
                                .padding(
                                    .bottom,
                                    inputFocused ? Space.s : floatingTabBarVisualGap
                                )
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    // Scope the show/hide animation strictly to the composer so
                    // `isGenerating` transitions never animate the ScrollView or
                    // LazyVStack layout geometry while a reply swaps blocks.
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isGenerating)
                } else {
                    // Landing route — pinned "Ask anything…" pill.
                    // Previously placed inside the scroll content with a
                    // trailing Spacer pushing it up, which left a big
                    // empty band below it before the floating tab bar.
                    // The same bottom row keeps it above the tab bar
                    // regardless of scroll position.
                    askAnythingPill
                        .padding(.horizontal, Space.m)
                        .avoidingDisplayDivision()
                        .padding(.bottom, floatingTabBarVisualGap)
                }
            }
            // When the column cannot fit above the keyboard, keep the composer
            // visible and let the top slide under the navigation bar instead.
            .frame(maxHeight: .infinity, alignment: .bottom)
            .background(LiquidPinkBackdrop())
            .onChange(of: isGenerating) { wasGenerating, generating in
                if wasGenerating, !generating, scrollTracker.state.isFollowing {
                    reanchorAfterReplyLayout(immediate: false)
                }
            }
            // A finished reply swaps its streamed text for the final markdown
            // (a dramatically shorter height for wrapped HTML/code blocks) and
            // gains its action bar. Snap immediately on the swap so the scroll
            // offset never sits stranded over empty white space, then settle
            // once the composer row finishes returning.
            .onChange(of: messages.last?.isStreaming) { wasStreaming, streaming in
                if wasStreaming == true, streaming == false, scrollTracker.state.isFollowing {
                    reanchorAfterReplyLayout(immediate: true)
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Back chevron — chat route only. Returns to the
                // landing without clearing the conversation.
                if route == .chat {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            inputFocused = false
                            KeyboardDismiss.now()
                            onClose()
                            HapticManager.impact(.light)
                        } label: {
                            Label("Back", systemImage: "chevron.backward")
                                .font(.system(.callout, weight: .semibold))
                                .foregroundColor(T.ink)
                        }
                        .accessibilityLabel("Back")
                    }
                }
                ToolbarItem(placement: .principal) {
                    assistantPickerPill
                }
                .adaptingToolbarAxis()
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // Stop button — only while generating.
                    if isGenerating {
                        Button {
                            stopGeneration()
                        } label: {
                            Label("Stop generation", systemImage: "stop.circle.fill")
                                .foregroundColor(.red)
                                .symbolEffect(
                                    .variableColor.iterative.dimInactiveLayers,
                                    options: .repeating,
                                    isActive: !reduceMotion
                                )
                        }
                        .keyboardShortcut(.escape, modifiers: [])
                        // Scale+fade transition for entry/exit rather than
                        // the default snap. Catches the eye when the model
                        // starts generating and reads as deliberate when
                        // the button disappears post-completion.
                        .transition(
                            .scale(scale: 0.6).combined(with: .opacity)
                        )
                    } else if !store.conversations.isEmpty {
                        // History — promoted out of the overflow menu to a
                        // visible, one-tap entry (the #1 thing users couldn't
                        // find). Hidden while generating (Stop takes this slot)
                        // and for brand-new users with no saved chats.
                        Button {
                            showConversationPicker = true
                            HapticManager.impact(.light)
                        } label: {
                            Label(loc.t("Past conversations"), systemImage: "clock.arrow.circlepath")
                                .foregroundColor(T.accent)
                        }
                        .accessibilityLabel(loc.t("Past conversations"))
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .primaryToolbarAction()
                if #available(iOS 27.0, *) {
                    ToolbarOverflowMenu {
                        secondaryToolbarActions
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            secondaryToolbarActions
                        } label: {
                            Label(loc.t("More options"), systemImage: "ellipsis.circle")
                        }
                    }
                }
            }
            .confirmationDialog("Clear conversation?", isPresented: $showClearConfirm) {
                Button("Clear", role: .destructive) { clearConversation() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                // Cancel in-flight or pending MCP tool work so background disconnect
                // errors never trigger local LLM generation while entering background.
                if activeMCPToolTask != nil || pendingToolMCP != nil {
                    userAbortedToolTurn = true
                    activeMCPToolTask?.cancel()
                    activeMCPToolTask = nil
                    activeMCPToolRunID = nil
                    mcpToolProgress = nil
                    pendingToolMCP = nil
                    runningToolName = nil
                }
                // A reply in flight is only in memory; write it before the
                // app can be suspended or killed.
                guard messages.last?.isStreaming == true else { return }
                checkpointConversation()
                store.flush()
            }
            .onChange(of: assistant.activeSelectionID) { _, _ in
                if activeMCPToolTask != nil || pendingToolMCP != nil {
                    userAbortedToolTurn = true
                    activeMCPToolTask?.cancel()
                    activeMCPToolTask = nil
                    activeMCPToolRunID = nil
                    mcpToolProgress = nil
                    pendingToolMCP = nil
                    runningToolName = nil
                }
            }
            .onChange(of: mcpManager.servers) { _, updated in
                if let pending = pendingToolMCP,
                   updated.first(where: { $0.id == pending.info.serverID && $0.enabled }) == nil {
                    pendingToolMCP = nil
                }
            }
            .onChange(of: mcpManager.connectionStates) { _, states in
                if let pending = pendingToolMCP,
                   states[pending.info.serverID]?.isConnected != true {
                    pendingToolMCP = nil
                }
            }
            .onDisappear {
                activeMCPToolTask?.cancel()
                activeMCPToolTask = nil
                activeMCPToolRunID = nil
                mcpToolProgress = nil
                pendingToolMCP = nil
            }
            .alert(
                loc.t("vision model"),
                isPresented: Binding(
                    get: { visionDownloadPrompt != nil },
                    set: { if !$0 { visionDownloadPrompt = nil } }
                ),
                presenting: visionDownloadPrompt
            ) { model in
                Button(loc.t("Download")) {
                    model.start()
                    ToastCenter.shared.info(
                        model.displayName,
                        detail: loc.t("Download this model in the Model Center to enable it.")
                    )
                }
                Button(loc.t("Cancel"), role: .cancel) {}
            } message: { model in
                Text(model.displayName + " · " + model.sizeLabel + "\n"
                    + loc.t("Download this model in the Model Center to enable it."))
            }
            .sheet(isPresented: $showConversationPicker) {
                ConversationPickerView(store: store) { conv in
                    loadConversation(conv)
                    showConversationPicker = false
                }
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoPickerView { picked in
                    handlePickedPhoto(picked)
                }
            }
            .sheet(isPresented: $showModelPicker) {
                AssistantModelPickerView(downloadedOnly: true)
            }
            .sheet(isPresented: $showRuntimeDetails) {
                AssistantRuntimeDetailsSheetHost(
                    model: assistant.activeModel,
                    status: modelStatusDescriptor.title,
                    onSwitchModel: { showModelPicker = true }
                )
            }
            .sheet(isPresented: $showSamplerControls) {
                SamplingSettingsSheet(
                    temperature: $nextSendTemperature,
                    topP: $nextSendTopP,
                    topK: $nextSendTopK,
                    repetitionPenalty: $nextSendRepetitionPenalty,
                    defaults: assistant.effectiveGenerationSettings
                )
            }
            .sheet(item: $sharePayload) { payload in
                ShareSheet(items: [payload.text])
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(assistant: CodingAssistantService.shared)
            }
            .sheet(isPresented: $showBenchmark) {
                BenchmarkView()
            }
            .sheet(isPresented: $showCompare) {
                CompareView()
            }
            .sheet(isPresented: $showMacros) {
                MacroChainView()
            }
            .sheet(isPresented: $showWebSettings) {
                WebSettingsView()
            }
            .sheet(isPresented: $showMCPSettings) {
                MCPSettingsView()
                    .preferredColorScheme(AppSettings.shared.resolvedColorScheme)
            }
            .sheet(isPresented: $showMCPResourcePromptPicker, onDismiss: {
                if openMCPSettingsAfterPickerDismiss {
                    openMCPSettingsAfterPickerDismiss = false
                    showMCPSettings = true
                }
            }) {
                MCPResourcePromptPickerView(
                    initialTab: mcpPickerInitialTab,
                    onAttachResource: { name, text in
                        let safeName = ToolPromptBuilder.sanitizePromptLabel(name)
                        let escapedBody = text.replacingOccurrences(of: "```", with: "'''")
                        let (capped, truncated) = FileAttachmentService.capToBytes(
                            escapedBody,
                            cap: FileAttachmentService.perFileByteCap
                        )
                        let payload = "[MCP RESOURCE (untrusted external data): \(safeName)]\n\(capped)"
                        let pseudoURL = URL(string: "mcp://resource") ?? FileManager.default.temporaryDirectory
                        let attachment = FileAttachmentService.Attachment(
                            id: UUID(),
                            url: pseudoURL,
                            displayName: safeName,
                            byteSize: capped.utf8.count,
                            extractedText: payload,
                            kind: .text,
                            warning: truncated ? loc.t("Truncated to 64 KB") : nil
                        )
                        let totalBytes = pendingAttachments.reduce(0) { $0 + $1.byteSize }
                        guard pendingAttachments.count < FileAttachmentService.maxAttachmentsPerSend,
                              totalBytes + attachment.byteSize <= FileAttachmentService.totalByteCap else {
                            ToastCenter.shared.error(
                                loc.t("Attachment limit reached"),
                                detail: loc.t("Remove an attachment before adding another MCP resource.")
                            )
                            return
                        }
                        pendingAttachments.append(attachment)
                        HapticManager.impact(.medium)
                    },
                    onInsertPrompt: { promptText in
                        if inputText.isEmpty {
                            inputText = promptText
                        } else {
                            inputText += (inputText.hasSuffix("\n") ? "" : "\n") + promptText
                        }
                        inputFocused = true
                    },
                    onOpenSettings: {
                        openMCPSettingsAfterPickerDismiss = true
                    }
                )
                .preferredColorScheme(AppSettings.shared.resolvedColorScheme)
            }
            .sheet(isPresented: $showQuickHelp) {
                QuickHelpSheet(screen: .assistant)
            }
            .sheet(isPresented: $showTightModelLoadConfirmation) {
                TightModelLoadConfirmationSheet(
                    modelName: assistant.activeModel.displayName
                ) {
                    Task {
                        await assistant.load(reselectFromSettings: false, allowTightMemoryFit: true)
                    }
                }
            }
            .sheet(isPresented: $showFilePicker) {
                FileAttachmentPicker(
                    existing: pendingAttachments,
                    onPick: { added, errors in
                        pendingAttachments.append(contentsOf: added)
                        if !added.isEmpty { HapticManager.impact(.medium) }
                        for err in errors {
                            ToastCenter.shared.error("Couldn't attach", detail: err)
                        }
                        showFilePicker = false
                    },
                    onCancel: { showFilePicker = false }
                )
            }
            .sheet(item: $pendingWebPermission) { req in
                WebPermissionSheet(
                    reason: req.reason,
                    payload: req.payload,
                    onAllowOnce: {
                        Task { await runWithWebTool(payload: req.payload,
                                                     originalText: req.originalText) }
                    },
                    onAlwaysAllow: {
                        WebToolService.shared.settings.mode = .alwaysAllow
                        Task { await runWithWebTool(payload: req.payload,
                                                     originalText: req.originalText) }
                    },
                    onCancel: {
                        // User declined — fall back to offline.
                        sendOffline(text: req.originalText)
                    }
                )
            }
            .sheet(isPresented: $showToolFilePicker) {
                FileAttachmentPicker(
                    existing: [],
                    onPick: { added, errors in
                        for err in errors {
                            ToastCenter.shared.error("Couldn't read file", detail: err)
                        }
                        let result: String
                        if added.isEmpty {
                            result = errors.isEmpty
                                ? "The user did not choose a readable file."
                                : "File read failed:\n" + errors.joined(separator: "\n")
                        } else {
                            result = FileAttachmentService.renderForPrompt(added)
                        }
                        let depth = pendingToolFile?.depth ?? 0
                        pendingToolFile = nil
                        showToolFilePicker = false
                        feedToolResultAndFollowUp(name: "file_read", result: result, depth: depth)
                    },
                    onCancel: {
                        showToolFilePicker = false
                    }
                )
                .ignoresSafeArea()
            }
            .fullScreenCover(isPresented: $showVoiceMode) {
                VoiceConversationView()
            }
            .sheet(isPresented: $showImageGen, onDismiss: {
                // Diffusion unloaded the assistant; reload once any generation ends,
                // ONLY if the Assistant tab is still active (never load on top of Lens).
                imageGenReloadTask?.cancel()
                imageGenReloadTask = Task { @MainActor in
                    while !Task.isCancelled && imageGen.isRunning {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                    }
                    guard !Task.isCancelled, isActive else { return }
                    await ensureModelReady()
                }
            }) {
                ImageGenerationView()
            }
            .sheet(isPresented: $showPersonaPicker) {
                PersonaPickerView()
            }
            .sheet(isPresented: $showSnippetPicker) {
                SnippetPickerView { text in
                    if inputText.isEmpty {
                        inputText = text
                    } else {
                        inputText += (inputText.hasSuffix("\n") ? "" : "\n") + text
                    }
                    inputFocused = true
                }
            }
            .onDisappear {
                scrollTracker.cancelPendingFlush()
                immediateReanchorTask?.cancel()
                immediateReanchorTask = nil
                reanchorTask?.cancel()
                reanchorTask = nil
                imageGenReloadTask?.cancel()
                imageGenReloadTask = nil
            }
        }
        // Auto-prepare the model when the assistant tab appears.
        //
        // The "Jetsam at 6 GB" concern that drove an earlier lazy-load
        // pattern is now addressed by the cross-tab unload in
        // ContentView.onChange(of: selectedTab) — switching to the lens
        // drops the LLM, so only one model is ever resident.
        //
        // The "Downloading on every launch" complaint was a labelling bug
        // that's already fixed: when the weights are cached, modelConfig
        // routes through `ModelConfiguration(directory:)` which bypasses
        // HubApi entirely (no progress callback), and the load progress
        // pill reads "Preparing X" instead of "Downloading X%".
        //
        // The 250 ms sleep is just to let SwiftUI complete its initial
        // layout pass before MLX starts uploading weights to Metal — a
        // small concession that keeps the assistant tab feeling instant
        // on appear.
        .task(id: isActive) {
            guard isActive else { return }
            // Simulator UI verification must not initialize MLX/Metal. The
            // simulated GPU aborts before SwiftUI can present the chat, which
            // makes ordinary simulator navigation and deterministic layout
            // checks impossible. Physical-device builds still prepare the
            // model normally.
#if targetEnvironment(simulator)
            return
#else
#if DEBUG
            guard !ProcessInfo.processInfo.arguments.contains("-assistantUITestMode") else {
                return
            }
#endif
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, isActive else { return }
            await ensureModelReady()
#endif
        }
        .onChange(of: legal.needsAcceptance) { _, needsAcceptance in
            if !needsAcceptance, isActive {
                Task { await ensureModelReady() }
            }
        }
        // Consume bridge code from camera capture
        .onAppear {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-assistantUITestMode"),
               messages.isEmpty {
                messages = [
                    ChatMessage(
                        role: .assistant,
                        content: """
                        I reviewed the attached file and organized the important details into a clean summary.

                        The document contains several practical steps, a list of services to review, and guidance for keeping records. It also explains which actions need confirmation and which parts can be completed directly on the device.

                        Here are the next steps:

                        1. Review the collected information.
                        2. Choose the service you want to handle first.
                        3. Keep the confirmation message for your records.

                        I can also turn this into a shorter checklist or explain any section in more detail.
                        """,
                        generationTokensPerSecond: 11.2,
                        generationDuration: 31
                    )
                ]
                route = .chat
            }
#endif
            consumeBridge()
            consumeSharedText()
            consumeNewChat()
            consumeOpenConversation()
        }
        .onChange(of: bridge.pendingNewChat) { _, _ in consumeNewChat() }
        .onChange(of: bridge.pendingOpenConversationID) { _, _ in consumeOpenConversation() }
        .onChange(of: bridge.pendingCode) { _, _ in consumeBridge() }
        // Text/URL handoff from the share extension. AppBridge sets
        // `pendingSharedText` and flips `requestedTab` to assistant; we
        // pull the payload here, prefill the composer, and switch the
        // assistant into the chat route so the user lands directly on
        // the message they're about to send.
        .onChange(of: bridge.pendingSharedText) { _, _ in consumeSharedText() }
        .onChange(of: isActive) { _, active in
            if !active {
                inputFocused = false
                KeyboardDismiss.now()
            }
        }
    }

    // Shared by native system overflow and the pre-iOS 27 menu.
    @ViewBuilder
    private var secondaryToolbarActions: some View {
        Button {
            clearConversation()
            if route != .chat { openChat() }
            HapticManager.impact(.medium)
        } label: {
            Label(loc.t("New conversation"), systemImage: "square.and.pencil")
        }
        if !store.conversations.isEmpty {
            Button {
                showConversationPicker = true
                HapticManager.impact(.light)
            } label: {
                Label(loc.t("Past conversations"), systemImage: "clock.arrow.circlepath")
            }
        }
        Divider()
        Button {
            showVoiceMode = true
            HapticManager.impact(.light)
        } label: {
            Label(loc.t("Voice conversation"), systemImage: "waveform")
        }
        Button {
            showImageGen = true
            HapticManager.impact(.light)
        } label: {
            Label(loc.t("Image generation"), systemImage: "wand.and.stars")
        }
        // (Past conversations now lives as a dedicated toolbar
        // button — see the topBarTrailing History button above.)
        // Mac bridge probe — moved off the top bar where it
        // was elbowing the model picker. The label inlines
        // the current state so the menu still surfaces it
        // at a glance.
        Button {
            HapticManager.impact(.light)
            probeBridge()
        } label: {
            Label("\(loc.t("Mac bridge")): \(bridgePillLabel)",
                  systemImage: bridgePillMenuIcon)
        }
        Button {
            showPersonaPicker = true
            HapticManager.impact(.light)
        } label: {
            Label("\(loc.t("Persona")): \(PersonaStore.shared.active.name)",
                  systemImage: PersonaStore.shared.active.icon)
        }
        Button {
            showSettings = true
            HapticManager.impact(.light)
        } label: {
            Label(loc.t("Settings"), systemImage: "gearshape")
        }
        Button {
            showQuickHelp = true
            HapticManager.impact(.light)
        } label: {
            Label(loc.t("Assistant guide"), systemImage: "questionmark.circle")
        }
        Button {
            diagnoseAppErrors()
            HapticManager.impact(.light)
        } label: {
            Label(loc.t("Diagnose app errors"), systemImage: "stethoscope")
        }
        Divider()
        if route == .chat {
            Button {
                showConversationSearch.toggle()
                if !showConversationSearch { conversationFilter = "" }
                HapticManager.impact(.light)
            } label: {
                Label(loc.t(showConversationSearch ? "Hide search" : "Search messages"),
                      systemImage: showConversationSearch
                        ? "magnifyingglass.circle.fill"
                        : "magnifyingglass")
            }
            if messages.contains(where: {
                ($0.role == .user || $0.role == .assistant)
                    && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) {
                Button {
                    shareCurrentConversation()
                } label: {
                    Label(loc.t("Share conversation"),
                          systemImage: "square.and.arrow.up")
                }
            }
        }
        // Web Tool settings
        Button {
            showWebSettings = true
            HapticManager.impact(.light)
        } label: {
            Label(
                loc.t(WebToolService.shared.settings.mode == .off
                    ? "Web Tool (off)" : "Web Tool settings"),
                systemImage: WebToolService.shared.settings.mode == .off
                    ? "globe.slash" : "globe"
            )
        }
        Button {
            showMCPSettings = true
            HapticManager.impact(.light)
        } label: {
            Label(
                mcpManager.connectedServerCount > 0
                    ? loc.t("MCP Servers ({{0}})").replacingOccurrences(of: "{{0}}", with: "\(mcpManager.connectedServerCount)")
                    : loc.t("MCP Servers"),
                systemImage: "server.rack"
            )
        }
        Divider()
        // Power-user / diagnostic actions grouped under one
        // "Advanced" submenu so the top-level menu stays short
        // and uncluttered (these are rarely-used vs. the chat
        // essentials above).
        Menu {
            Button {
                showBenchmark = true
                HapticManager.impact(.light)
            } label: {
                Label(loc.t("Benchmark model"), systemImage: "speedometer")
            }
            // A/B compare — heavier workflow, max-tier only.
            if !DeviceTierAdvisor.shouldHideHeavyFeatures {
                Button {
                    showCompare = true
                    HapticManager.impact(.light)
                } label: {
                    Label(loc.t("Compare models"), systemImage: "rectangle.split.2x1")
                }
            }
            Button {
                showMacros = true
                HapticManager.impact(.light)
            } label: {
                Label(loc.t("Run macro"), systemImage: "arrow.triangle.branch")
            }
        } label: {
            Label(loc.t("Advanced"), systemImage: "slider.horizontal.3")
        }
        // Clear conversation — destructive, at the bottom
        if !messages.isEmpty {
            Divider()
            Button(role: .destructive) {
                showClearConfirm = true
            } label: {
                Label(loc.t("Clear conversation"), systemImage: "trash")
            }
        }
    }

    // MARK: - In-conversation search

    /// Filters `messages` by `conversationFilter`. When search is off or
    /// the query is empty, returns everything.
    private var filteredMessages: [ChatMessage] {
        let q = conversationFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard showConversationSearch, !q.isEmpty else { return messages }
        return messages.filter { $0.content.lowercased().contains(q) }
    }

    private var conversationSearchBar: some View {
        HStack(spacing: Space.s) {
            Image(systemName: "magnifyingglass")
                .font(.system(.caption))
                .foregroundColor(T.ink3)
            TextField("filter messages…", text: $conversationFilter)
                .font(T.mono(12))
                .foregroundColor(T.ink)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !conversationFilter.isEmpty {
                Button {
                    conversationFilter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(.footnote))
                        .foregroundColor(T.ink3)
                        .frame(minWidth: Size.control, minHeight: Size.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
            Text("\(filteredMessages.count)/\(messages.count)")
                .font(T.mono(10))
                .foregroundColor(T.ink3)
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.s)
        .kClearGlass(in: Rectangle(), fallbackFill: T.surface)
        .overlay(Rectangle().fill(T.rule).frame(height: 1), alignment: .bottom)
    }

    // MARK: - Bridge consumption

    private func consumeBridge() {
        guard let pending = bridge.consume() else { return }
        inputText = pending.prefillPrompt
        inputFocused = true
        HapticManager.impact(.medium)
    }

    /// Drains a pending share-extension text/URL payload into the
    /// composer. For URLs we wrap in a brief framing line so the offline
    /// model has clear instructions ("summarise this link") rather than
    /// receiving a bare URL with no context — local LLMs without web
    /// access otherwise tend to either hallucinate page content or
    /// refuse outright. The user can still edit the framing before
    /// hitting send.
    private func consumeSharedText() {
        guard let payload = bridge.pendingSharedText else { return }
        bridge.pendingSharedText = nil

        let prefill: String
        switch payload.kind {
        case .text:
            prefill = payload.body
        case .url:
            prefill = "Help me with this link (I can't fetch it for you — just react to the URL itself):\n\n\(payload.body)"
        }

        // Make sure we're on the chat route so the composer is mounted —
        // dropping text into landing-route state would silently lose it.
        if route != .chat { route = .chat }
        inputText = prefill

        // "Ask OnDevice LLM" App Intent path: fire the prompt automatically so a
        // Siri/Shortcuts request actually produces an answer. Defer one run
        // loop so the @State write above is committed before sendMessage()
        // reads `inputText`, and give ensureModelReady() a beat to kick in.
        if payload.autoSend {
            inputFocused = false
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                await ensureModelReady()
                sendMessage()
            }
        } else {
            inputFocused = true
        }
        HapticManager.impact(.medium)
    }

    /// Drains a pending "New Chat" request set by the App Intent.
    private func consumeNewChat() {
        guard bridge.pendingNewChat else { return }
        bridge.pendingNewChat = false
        if route != .chat { route = .chat }
        clearConversation()
        inputText = ""
        inputFocused = true
        HapticManager.impact(.light)
    }

    /// Drains a pending "open this conversation" request from a Spotlight tap.
    private func consumeOpenConversation() {
        guard let id = bridge.pendingOpenConversationID else { return }
        bridge.pendingOpenConversationID = nil
        guard let conv = store.conversations.first(where: { $0.id == id }) else { return }
        if route != .chat { route = .chat }
        loadConversation(conv)
        HapticManager.impact(.light)
    }

    // MARK: - Conversation management

    private func clearConversation() {
        // A reply still streaming belongs to the chat being left: stop it so
        // it is saved as stopped and the model is free for the next chat.
        if isGenerating || activeMCPToolTask != nil || messages.contains(where: { $0.isStreaming }) { stopGeneration() }
        if let id = currentConversationID {
            store.saveConversation(
                id: id,
                messages: messages,
                contextMemory: conversationContextMemory,
                assistantModelID: assistant.activeSelectionID
            )
        }
        messages = []
        currentConversationID = nil
        conversationContextMemory = nil
        scrollTracker.state.reset(snapImmediatelyOnNextLayout: false)
        syncJumpToLatestVisibility()
        restoreDefaultModelForNewConversation()
    }

    private func loadConversation(_ conv: StoredConversation) {
        if isGenerating || activeMCPToolTask != nil || messages.contains(where: { $0.isStreaming }) { stopGeneration() }
        if !messages.isEmpty, let id = currentConversationID {
            store.saveConversation(
                id: id,
                messages: messages,
                contextMemory: conversationContextMemory,
                assistantModelID: assistant.activeSelectionID
            )
        }
        messages = conv.messages.map { $0.chatMessage }
        currentConversationID = conv.id
        conversationContextMemory = conv.contextMemory
        scrollTracker.state.reset(snapImmediatelyOnNextLayout: !messages.isEmpty)
        syncJumpToLatestVisibility()
        if conv.assistantModelID == ApplePrivateCloud.modelID,
           ApplePrivateCloud.isSupportedOnCurrentOS {
            guard assistant.activeSelectionID != ApplePrivateCloud.modelID else {
                return
            }
            Task {
                await assistant.selectApplePrivateCloud(persistAsDefault: false)
            }
            return
        }
        let storedModel = conv.assistantModelID.flatMap {
            AssistantModelCatalog.selection(forStoredID: $0)
        }
        let targetModel = storedModel ?? AssistantModelCatalog.currentSelection()
        guard targetModel.id != assistant.activeSelectionID else { return }
        Task {
            await assistant.switchTo(targetModel, persistAsDefault: false)
        }
    }

    /// A new thread always starts from the explicit default. Switching a
    /// model inside another conversation must not leak into future chats.
    private func restoreDefaultModelForNewConversation() {
        if AppSettings.shared.assistantModelID == ApplePrivateCloud.modelID,
           ApplePrivateCloud.isSupportedOnCurrentOS {
            guard assistant.activeSelectionID != ApplePrivateCloud.modelID else {
                return
            }
            Task {
                await assistant.selectApplePrivateCloud(persistAsDefault: false)
            }
            return
        }
        let defaultModel = AssistantModelCatalog.currentSelection()
        guard defaultModel.id != assistant.activeSelectionID else { return }
        Task {
            await assistant.switchTo(defaultModel, persistAsDefault: false)
        }
    }

    /// Saves the turn before its reply finishes, so a kill mid-reply (how a
    /// large model usually ends a session) keeps the prompt. The empty reply
    /// placeholder is left out; a partial reply is stored as stopped. No
    /// auto-title here: that runs after the first complete reply.
    private func checkpointConversation() {
        let turn = messages.filter { !($0.isStreaming && $0.content.isEmpty) }
        guard turn.contains(where: { $0.role != .system }) else { return }
        let id = currentConversationID ?? UUID()
        currentConversationID = id
        store.saveConversation(
            id: id,
            messages: turn,
            contextMemory: conversationContextMemory,
            assistantModelID: assistant.activeSelectionID
        )
    }

    private func persistCurrentConversation() {
        guard !messages.filter({ $0.role != .system }).isEmpty else { return }
        let id = currentConversationID ?? UUID()
        let isFirstAssistantTurn =
            currentConversationID == nil ||
            messages.filter { $0.role == .assistant && !$0.content.isEmpty }.count == 1
        currentConversationID = id
        store.saveConversation(
            id: id,
            messages: messages,
            contextMemory: conversationContextMemory,
            assistantModelID: assistant.activeSelectionID
        )

        // Auto-title once after the first complete assistant reply. Runs as
        // a small follow-up generate() with maxTokens=16 — costs ~200ms but
        // makes the conversation picker actually scannable instead of being
        // a list of dates.
        if isFirstAssistantTurn,
           let firstUser = messages.first(where: { $0.role == .user })?.content,
           !firstUser.isEmpty {
            Task { await ConversationTitler.titleIfNeeded(
                conversationID: id,
                firstUserMessage: firstUser
            ) }
        }
    }

    // MARK: - Model status bar

    /// Quiet collapsed runtime status. Technical metrics live in the details
    /// sheet so the conversation keeps visual priority.
    private var modelStatusBar: some View {
        Button {
            if assistant.activeExecutionLocation == .applePrivateCloud {
                showModelPicker = true
                Task { await assistant.refreshApplePrivateCloudStatus() }
                HapticManager.impact(.light)
            } else if hasPermanentModelCapacityFailure || needsModelDownload {
                showModelPicker = true
                HapticManager.impact(.light)
            } else if canLoadSelectedModel {
                Task { await assistant.load(reselectFromSettings: false, allowDownload: false) }
                HapticManager.impact(.medium)
            } else {
                showRuntimeDetails = true
                HapticManager.impact(.light)
            }
        } label: {
            HStack(spacing: Space.s) {
                if isModelPreparing {
                    ProgressView()
                        .controlSize(.small)
                        .tint(statusColor)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: modelStatusDescriptor.title == "Ready"
                          ? "checkmark.circle.fill"
                          : modelStatusDescriptor.symbol)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(statusColor)
                        .accessibilityHidden(true)
                }
                Text(loc.t(
                    modelStatusDescriptor.title == "Ready"
                        ? (assistant.activeExecutionLocation == .applePrivateCloud
                            ? "Ready via Apple Private Cloud"
                            : "Ready on device")
                        : modelStatusDescriptor.title
                ))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(T.ink2)
                if modelStatusDescriptor.title != "Ready" {
                    Text(assistant.activeDisplayName)
                        .font(.caption)
                        .foregroundStyle(T.ink3)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: Space.s)
                if canLoadSelectedModel {
                    Label(
                        hasPermanentModelCapacityFailure || needsModelDownload ? "Choose" : "Load",
                        systemImage: hasPermanentModelCapacityFailure || needsModelDownload
                            ? "square.stack.3d.up.fill"
                            : "arrow.down.circle.fill"
                    )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(T.accent)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.xs)
                        .background(
                            Capsule()
                                .fill(T.accent.opacity(T.isDark ? 0.18 : 0.10))
                        )
                } else {
                    Image(systemName: "info.circle")
                        .foregroundStyle(T.ink3)
                }
            }
            .padding(.horizontal, Space.m)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(loc.t("Runtime status: \(loc.t(modelStatusDescriptor.title))"))
        .accessibilityHint(loc.t(
            canLoadSelectedModel
                ? (hasPermanentModelCapacityFailure || needsModelDownload
                    ? "Shows compatible on-device models"
                    : "Loads the selected on-device model")
                : "Shows on-device model and performance details"
        ))
        .accessibilityValue(loc.t(isModelPreparing ? "In progress" : modelStatusDescriptor.title))
    }

    private var canLoadSelectedModel: Bool {
        guard assistant.activeExecutionLocation != .applePrivateCloud else {
            return false
        }
        // Image generation unloaded the assistant to fit its weights and
        // reloads it when done; a Load tap here would fight the diffusion run.
        guard !imageGen.isRunning else { return false }
        return switch assistant.state {
        case .unloaded, .failed: true
        default: false
        }
    }

    private var needsModelDownload: Bool {
        canLoadSelectedModel && !assistant.selectedModelIsInstalled
    }

    private var isModelPreparing: Bool {
        if assistant.activeExecutionLocation == .applePrivateCloud {
            return assistant.applePrivateCloudGenerationState == .generating
        }
        return switch assistant.state {
        case .loading: true
        default: false
        }
    }

    private var modelLoadFailure: String? {
        if assistant.activeExecutionLocation == .applePrivateCloud,
           case .failed(let error) = assistant.applePrivateCloudGenerationState {
            return error.localizedDescription
        }
        guard case .failed(let message) = assistant.state else { return nil }
        return message
    }

    private var hasPermanentModelCapacityFailure: Bool {
        guard let modelLoadFailure else { return false }
        return MemoryAdvisor.isHardCapacityFailure(modelLoadFailure)
    }

    // Legacy status implementation retained temporarily for source-level
    // compatibility with its helper views; it is no longer rendered.
    @ViewBuilder
    private var legacyModelStatusBar: some View {
        let safety = DeviceSafetyMonitor.shared
        let descriptor = modelStatusDescriptor
        HStack(spacing: Space.s) {
            // Tappable model name → Models tab (the unified hub owns
            // assistant-model selection now).
            Button {
                AppBridge.shared.requestTab(.models)
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.s) {
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(descriptor.color.opacity(T.isDark ? 0.24 : 0.14))
                        .frame(width: Size.tile, height: Size.tile)
                        .overlay {
                            Image(systemName: descriptor.symbol)
                                .font(.system(.caption, weight: .semibold))
                                .foregroundColor(descriptor.color)
                        }
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(assistant.activeDisplayName)
                            .font(T.sans(12, .semibold))
                            .foregroundColor(T.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.85)
                        HStack(spacing: Space.xs) {
                            Text(loc.t(descriptor.title))
                                .font(T.mono(9.5, .semibold))
                                .foregroundColor(descriptor.color)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            if let badge = descriptor.badge {
                                Text(loc.t(badge))
                                    .font(T.mono(8.5, .semibold))
                                    .foregroundColor(descriptor.color)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, Space.xs)
                                    .padding(.vertical, Space.hair)
                                    .background(
                                        Capsule()
                                            .fill(descriptor.color.opacity(T.isDark ? 0.22 : 0.12))
                                    )
                                    .overlay(
                                        Capsule()
                                            .stroke(descriptor.color.opacity(0.25), lineWidth: 0.5)
                                    )
                            }
                        }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(T.ink3)
                }
                .padding(.horizontal, Space.s)
                .padding(.vertical, Space.xs)
                // Fill only the space the row offers. Intrinsic fixed sizing
                // let long imported filenames extend beyond the screen and
                // push Retry/status controls off the trailing edge.
                .frame(maxWidth: .infinity, alignment: .leading)
                .kGlassCapsule(tint: descriptor.color.opacity(T.isDark ? 0.10 : 0.05),
                               fallbackFill: T.surface)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            .accessibilityLabel("Change model")

            Spacer(minLength: 2)
            // Web Tool badge — appears when the Web Tool is active or paused.
            WebStatusBadge()
            // Memory chip — shows how many facts are in scope for the active
            // persona. Tap to navigate to the memory editor (Settings sheet).
            memoryChip
            // Network activity dot — red glow when ANY URLSession request is
            // in flight (model download, HF search). Reinforces local-first
            // promise: when the dot is dark, nothing is leaving the device.
            networkActivityDot
            // Thermal / low-power pill — only visible when the device is
            // noticeably warm or in low-power mode. Helps the user understand
            // why responses are shorter or paused.
            if let label = safety.statusLabel {
                let color: Color = {
                    switch safety.statusColor {
                    case "red":    return T.bad
                    case "orange": return T.warn
                    default:       return T.ink2
                    }
                }()
                HStack(spacing: Space.xxs) {
                    Image(systemName: "thermometer.medium")
                        .font(.system(.caption2))
                    Text(loc.t(label)).font(T.mono(10, .semibold))
                }
                .foregroundColor(color)
                .padding(.horizontal, Space.xs).padding(.vertical, Space.xxs)
                .kGlass(cornerRadius: 4,
                        tint: color.opacity(0.4),
                        fallbackFill: color.opacity(0.12),
                        fallbackStroke: color.opacity(0.4))
            }
            if case .generating = assistant.state {
                KMono(text: String(format: "%.1f t/s", assistant.tokenRate),
                       size: 11, weight: .semibold, color: T.ink)
            }
            // Token-cap chip — thermal advisor or the compact GGUF profile
            // (128) is holding the reply below the user's setting.
            let configuredMaxTokens = assistant.effectiveGenerationSettings.maxTokens
            let effectiveMax = assistant.effectiveOutputTokenCap
            if effectiveMax < configuredMaxTokens {
                HStack(spacing: Space.hair) {
                    Image(systemName: "arrow.down")
                        .font(.system(.caption2, weight: .semibold))
                    Text("\(effectiveMax) tok")
                        .font(T.mono(10, .semibold))
                }
                .foregroundColor(T.warn)
                .padding(.horizontal, Space.xs).padding(.vertical, Space.hair)
                .background(T.warn.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(T.warn.opacity(0.3), lineWidth: 0.5))
                .accessibilityLabel("Reply length capped at \(effectiveMax) tokens")
            }
            if assistant.lastGenerationHitTokenLimit, assistant.state != .generating {
                Button {
                    continueTruncatedReply()
                } label: {
                    HStack(spacing: Space.hair) {
                        Image(systemName: "text.append")
                            .font(.system(.caption2, weight: .semibold))
                        Text("cut off")
                            .font(T.mono(10, .semibold))
                    }
                    .foregroundColor(T.warn)
                    .padding(.horizontal, Space.xs).padding(.vertical, Space.hair)
                    .background(T.warn.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(T.warn.opacity(0.3), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reply reached the token limit. Continue from here.")
            }
            if case .loading = assistant.state {
                ProgressView().progressViewStyle(.circular).scaleEffect(0.6).tint(T.accent)
            }
            if case .failed = assistant.state {
                Button {
                    Task { await assistant.load(reselectFromSettings: false) }
                } label: {
                    HStack(spacing: Space.xxs) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(.caption2))
                        Text("retry")
                            .font(T.mono(10, .semibold))
                    }
                    .foregroundColor(T.warn)
                    .padding(.horizontal, Space.xs).padding(.vertical, Space.xxs)
                    .kGlass(cornerRadius: 4,
                            tint: T.warn.opacity(0.3),
                            fallbackFill: T.warn.opacity(0.12),
                            fallbackStroke: T.warn.opacity(0.3))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .kClearGlass(in: Rectangle(), fallbackFill: T.bg)
        .overlay(alignment: .bottom) {
            Rectangle().fill(T.rule).frame(height: 0.5)
        }
    }

    // Memory chip — reflects how many facts are in scope for the active persona.
    @ViewBuilder
    private var memoryChip: some View {
        let active = PersonaStore.shared.active
        let count = MemoryStore.shared.countInScope(forPersonaID: active.id)
        if count > 0 {
            Button {
                showSettings = true
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.xxs) {
                    Image(systemName: "brain.head.profile")
                        .font(.system(.caption2))
                    Text("\(count)")
                        .font(T.mono(10, .semibold))
                }
                .foregroundColor(T.accent)
                .padding(.horizontal, Space.xs).padding(.vertical, Space.xxs)
                .kGlass(cornerRadius: 4,
                        tint: T.accent.opacity(0.3),
                        fallbackFill: T.accentSoft,
                        fallbackStroke: .clear)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(count) memory facts active")
        }
    }

    // Network activity dot — green when idle, red glow when ≥1 request is in flight.
    @ViewBuilder
    private var networkActivityDot: some View {
        let mon = NetworkActivityMonitor.shared
        Circle()
            .fill(mon.isActive ? T.bad : T.good.opacity(0.65))
            .frame(width: 6, height: 6)
            .shadow(color: mon.isActive ? T.bad.opacity(0.7) : .clear, radius: 3)
            .accessibilityLabel(mon.isActive ? "Network active" : "No network activity")
            .help(mon.topLabel ?? (mon.isActive ? "Network in use" : "Local-only"))
    }

    private var statusGlyph: String {
        if assistant.activeExecutionLocation == .applePrivateCloud {
            return assistant.applePrivateCloudGenerationState == .generating ? "◐" : "●"
        }
        switch assistant.state {
        case .ready:      return "●"
        case .generating: return "◐"
        case .loading:    return "◐"
        case .failed:     return "✕"
        case .unloaded:   return "○"
        }
    }
    private var statusColor: Color {
        if assistant.activeExecutionLocation == .applePrivateCloud {
            if assistant.applePrivateCloudGenerationState == .generating {
                return T.accent
            }
            switch assistant.applePrivateCloudStatus {
            case .ready: return T.good
            case .approachingLimit: return T.warn
            case .limitReached: return T.bad
            default: return T.ink3
            }
        }
        switch assistant.state {
        case .ready:      return T.good
        case .generating: return T.accent
        case .loading:    return T.warn
        case .failed:     return T.bad
        case .unloaded:   return T.ink3
        }
    }

    private var modelStatusDescriptor: (symbol: String, title: String, badge: String?, color: Color) {
        if assistant.activeExecutionLocation == .applePrivateCloud {
            if assistant.applePrivateCloudGenerationState == .generating {
                return ("sparkles", "Generating", "cloud", T.accent)
            }
            switch assistant.applePrivateCloudStatus {
            case .ready:
                return ("checkmark.circle.fill", "Ready", "cloud", T.good)
            case .approachingLimit:
                return ("exclamationmark.circle.fill", "Nearing daily limit", "cloud", T.warn)
            case .limitReached:
                return ("hourglass.circle.fill", "Daily limit reached", nil, T.bad)
            case .offline:
                return ("wifi.slash", "Offline", nil, T.bad)
            case .unsupportedOS:
                return ("info.circle.fill", "Requires iOS 27", nil, T.ink3)
            case .unsupportedDevice:
                return ("info.circle.fill", "Device not eligible", nil, T.ink3)
            case .appleIntelligenceUnavailable:
                return ("info.circle.fill", "Apple Intelligence unavailable", nil, T.ink3)
            case .temporarilyUnavailable, .entitlementUnavailable, .unknown:
                return ("exclamationmark.circle.fill", "Cloud unavailable", nil, T.ink3)
            }
        }
        switch assistant.state {
        case .ready:
            return ("checkmark.circle.fill", "Ready", nil, T.good)
        case .generating:
            let rate = assistant.tokenRate > 0 ? String(format: "%.1f t/s", assistant.tokenRate) : nil
            return ("sparkles", "Generating", rate, T.accent)
        case .loading(let raw):
            let stripped = raw
                .replacingOccurrences(of: assistant.activeModel.displayName, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let percent = Self.percentage(in: stripped).map { "\(Int($0 * 100))%" }
            let isDownloading = stripped.lowercased().hasPrefix("downloading")
            let title = titleCaseStatus(
                stripped.replacingOccurrences(
                    of: #"\s+\d+%$"#,
                    with: "",
                    options: .regularExpression
                )
            )
            return (
                isDownloading ? "arrow.down.circle.fill" : "bolt.circle.fill",
                title.isEmpty ? (isDownloading ? "Downloading" : "Preparing") : title,
                percent,
                isDownloading ? T.warn : T.accent
            )
        case .failed:
            return ("exclamationmark.triangle.fill", "Load failed", nil, T.bad)
        case .unloaded:
            return ("circle.dashed", "Not loaded", nil, T.ink3)
        }
    }

    private func titleCaseStatus(_ text: String) -> String {
        let trimmed = text
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "" }
        return first.uppercased() + trimmed.dropFirst()
    }

    private var activeModelVendor: ModelVendor {
        if assistant.activeExecutionLocation == .applePrivateCloud {
            return .apple
        }
        return ModelVendor.infer(
            from: assistant.activeModel.repoID,
            displayName: assistant.activeDisplayName
        )
    }

    private var assistantPickerPill: some View {
        Button {
            showModelPicker = true
            HapticManager.impact(.light)
        } label: {
            ViewThatFits(in: .horizontal) {
                ModelPickerGlassPill(
                    vendor: activeModelVendor,
                    title: assistant.activeDisplayName
                )
                .fixedSize(horizontal: true, vertical: false)

                ModelPickerGlassPill(
                    vendor: activeModelVendor,
                    title: assistant.activeDisplayName
                )
                .frame(minWidth: 120, idealWidth: 160, maxWidth: 230)

                ModelBrandIcon(vendor: activeModelVendor, size: Size.glyph)
                    .frame(width: Size.control, height: Size.control)
                    .modifier(ModelPickerGlassCapsuleModifier())
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Assistant, \(assistant.activeDisplayName)")
        .accessibilityHint("Shows available assistant models")
        .accessibilityIdentifier("assistant.header.modelPicker")
    }

    // MARK: - Bridge status pill
    //
    // Compact secondary pill that sits to the right of the model
    // picker. Communicates one thing: will `/mac …` reach the Mac?
    // Tap = probe. No background polling — the user knows when they
    // care about bridge state (typically right before they type
    // `/mac`), and a heartbeat per appearance is wasted battery on
    // the 99% of sessions that never use the bridge.
    //
    // States map to colors:
    //   .unknown      — neutral, "mac?"
    //   .notPaired    — gray, "no mac" (tap routes to Mac tab via the
    //                   bottom bar — the chat view doesn't own that
    //                   navigation, so we just toast the instruction)
    //   .probing      — accent, "checking…", spinner
    //   .connected    — green, "mac ✓ NNms"
    //   .unreachable  — red,   "mac ✗"

    @ViewBuilder
    private var bridgeStatusPill: some View {
        Button {
            HapticManager.impact(.light)
            probeBridge()
        } label: {
            HStack(spacing: Space.xs) {
                bridgePillIcon
                Text(bridgePillLabel)
                    .font(T.mono(9.5, .semibold))
                    .foregroundColor(bridgePillColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, Space.s)
            .padding(.vertical, Space.xs)
            .background(
                Capsule().fill(bridgePillColor.opacity(T.isDark ? 0.18 : 0.10))
            )
            .overlay(
                Capsule().stroke(bridgePillColor.opacity(0.35), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Mac bridge: \(bridgePillLabel). Tap to test connection.")
        .onAppear { refreshBridgeStateFromStore() }
    }

    @ViewBuilder
    private var bridgePillIcon: some View {
        switch bridgePillState {
        case .probing:
            ProgressView()
                .scaleEffect(0.5)
                .frame(width: 10, height: 10)
        case .connected:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(.caption2, weight: .semibold))
                .foregroundColor(bridgePillColor)
        case .unreachable:
            Image(systemName: "xmark.circle.fill")
                .font(.system(.caption2, weight: .semibold))
                .foregroundColor(bridgePillColor)
        case .notPaired, .unknown:
            Circle()
                .fill(bridgePillColor)
                .frame(width: 6, height: 6)
        }
    }

    /// SF Symbol name for the bridge state when shown inside the overflow
    /// menu (where SwiftUI's `Label(_:systemImage:)` only accepts a
    /// string). Mirrors the colors/icons of `bridgePillIcon` but without
    /// the embedded ProgressView for the .probing case — Menu items
    /// don't render arbitrary views inside their leading icon slot.
    private var bridgePillMenuIcon: String {
        switch bridgePillState {
        case .unknown, .notPaired:  return "desktopcomputer"
        case .probing:              return "arrow.triangle.2.circlepath"
        case .connected:            return "checkmark.circle.fill"
        case .unreachable:          return "xmark.circle.fill"
        }
    }

    private var bridgePillLabel: String {
        switch bridgePillState {
        case .unknown:                 return LocalizationService.shared.t("mac?")
        case .notPaired:               return LocalizationService.shared.t("no mac")
        case .probing:                 return LocalizationService.shared.t("checking…")
        case .connected(let ms):       return LocalizationService.shared.t("mac ✓ \(ms)ms")
        case .unreachable:             return LocalizationService.shared.t("mac ✗")
        }
    }

    private var bridgePillColor: Color {
        switch bridgePillState {
        case .unknown:        return T.ink3
        case .notPaired:      return T.ink3
        case .probing:        return T.accent
        case .connected:      return .green
        case .unreachable:    return .red
        }
    }

    /// Cheap synchronous refresh: just check the pairing store. If
    /// there's no paired Mac with a bearer, the pill renders gray
    /// "no mac" without firing a network probe. Real reachability
    /// requires a tap (or a `/mac …` send).
    private func refreshBridgeStateFromStore() {
        let hasPaired = BridgePairingStore.shared.firstAgentClient() != nil
        switch bridgePillState {
        // Don't clobber a fresh probe result — only refresh when we
        // haven't probed yet OR the previous result is stale.
        case .unknown:
            bridgePillState = hasPaired ? .unknown : .notPaired
        case .notPaired:
            if hasPaired { bridgePillState = .unknown }
        case .connected, .unreachable, .probing:
            if !hasPaired { bridgePillState = .notPaired }
        }
    }

    /// Tap handler. Pairing absent → toast a hint instead of probing
    /// the wire (nothing to hit). Pairing present → heartbeat with a
    /// generous timeout and show the round-trip ms on success.
    private func probeBridge() {
        guard BridgePairingStore.shared.firstAgentClient() != nil else {
            bridgePillState = .notPaired
            ToastCenter.shared.info("No paired Mac. Open the Mac tab to pair.")
            return
        }
        bridgePillState = .probing
        Task { @MainActor in
            let start = Date()
            do {
                _ = try await BridgeAgentClient.shared.heartbeat()
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                bridgePillState = .connected(latencyMs: ms)
            } catch {
                bridgePillState = .unreachable(reason: error.localizedDescription)
                ToastCenter.shared.error(
                    "Mac unreachable",
                    detail: error.localizedDescription
                )
            }
        }
    }

    private var statusLabel: String {
        let name = assistant.activeDisplayName.lowercased()
        if assistant.activeExecutionLocation == .applePrivateCloud {
            if assistant.applePrivateCloudGenerationState == .generating {
                return LocalizationService.shared.t("\(name) · generating…")
            }
            switch assistant.applePrivateCloudStatus {
            case .ready: return LocalizationService.shared.t("\(name) · ready")
            case .approachingLimit: return LocalizationService.shared.t("\(name) · nearing daily limit")
            case .limitReached: return LocalizationService.shared.t("\(name) · daily limit reached")
            case .offline: return LocalizationService.shared.t("\(name) · offline")
            default: return LocalizationService.shared.t("\(name) · unavailable")
            }
        }
        switch assistant.state {
        case .ready:             return LocalizationService.shared.t("\(name) · ready")
        case .generating:        return LocalizationService.shared.t("\(name) · generating…")
        case .loading(let msg):  return msg.lowercased()
        case .failed:            return LocalizationService.shared.t("\(name) · load failed — tap to switch")
        case .unloaded:          return LocalizationService.shared.t("\(name) · not loaded")
        }
    }

    // MARK: - Model load banner (shown in empty state)

    @ViewBuilder
    private var modelLoadBanner: some View {
        switch assistant.state {
        case .loading(let msg):
            let progress = Self.percentage(in: msg)
            let isDownload = msg.lowercased().contains("download")
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    Image(systemName: isDownload
                          ? "arrow.down.circle.fill"
                          : "bolt.fill")
                        .font(.system(.body, weight: .medium))
                        .foregroundColor(T.accent)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text("\(loc.t(isDownload ? "Downloading" : "Preparing")) \(assistant.activeModel.displayName)")
                            .font(T.sans(14, .semibold))
                            .foregroundColor(T.ink)
                        Text(isDownload
                             ? loc.t("One-time download — subsequent launches are instant.")
                             : loc.t("Decoding cached weights into memory."))
                            .font(T.sans(11))
                            .foregroundColor(T.ink2)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if let progress {
                        Text("\(Int(progress * 100))%")
                            .font(T.mono(11, .semibold))
                            .foregroundColor(T.accent)
                            .contentTransition(.numericText())
                            .animation(.easeOut(duration: 0.15), value: progress)
                    }
                }
                if let progress {
                    ProgressView(value: progress)
                        .tint(T.accent)
                        .progressViewStyle(.linear)
                } else {
                    Capsule()
                        .fill(T.accent.opacity(0.18))
                        .frame(height: 4)
                        .shimmer(isActive: true, duration: 1.2)
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.m)
            .kGlass(cornerRadius: Radius.control, fallbackFill: T.surface)
            .shimmer(isActive: progress == nil, duration: 1.6)
            .padding(.horizontal, Space.m)

        case .failed(let err):
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(.footnote))
                        .foregroundColor(T.bad)
                    Text(loc.t("Model failed to load"))
                        .font(T.sans(13, .semibold))
                        .foregroundColor(T.ink)
                    Spacer()
                }
                Text(err)
                    .font(T.mono(11))
                    .foregroundColor(T.ink2)
                    .lineLimit(2)
                HStack(spacing: Space.s) {
                    Button {
                        Task { await ensureModelReady() }
                        HapticManager.impact(.light)
                    } label: {
                        Text("Retry")
                            .font(T.sans(12, .semibold))
                            .foregroundColor(T.ink)
                            .padding(.horizontal, Space.s)
                            .padding(.vertical, Space.xs)
                            .background(
                                RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                                    .fill(T.surface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                                            .stroke(T.glassBorder, lineWidth: 0.5)
                                    )
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        AppBridge.shared.requestTab(.models)
                        HapticManager.impact(.light)
                    } label: {
                        Text("Switch model")
                            .font(T.sans(12, .semibold))
                    }
                    .glassButton(prominent: true)
                }
            }
            .padding(Space.m)
            .kGlass(cornerRadius: Radius.card, tint: T.bad.opacity(T.isDark ? 0.08 : 0.04))
            .padding(.horizontal, Space.m)

        case .unloaded:
            if !legal.needsAcceptance {
                HStack(spacing: Space.s) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(.body))
                        .foregroundColor(T.ink3)
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(loc.t("No model loaded"))
                            .font(T.sans(13, .semibold))
                            .foregroundColor(T.ink)
                        Text("\(assistant.activeModel.displayName) · \(loc.t("tap to load or choose another"))")
                            .font(T.mono(11))
                            .foregroundColor(T.ink2)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        Task { await ensureModelReady() }
                        HapticManager.impact(.medium)
                    } label: {
                        Text("Load")
                            .font(T.sans(12, .semibold))
                    }
                    .glassButton(prominent: true)
                    Button {
                        showModelPicker = true
                        HapticManager.impact(.light)
                    } label: {
                        Text("Choose")
                            .font(T.sans(12, .semibold))
                            .foregroundColor(T.accent)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .kGlass(cornerRadius: Radius.control, fallbackFill: T.surface)
                .padding(.horizontal, Space.m)
            }

        default:
            EmptyView()
        }
    }

    // MARK: - Landing (new)
    //
    // Welcome page shown when the user opens the Assistant tab. Hero
    // pattern "Meet [Model Name]" + a model-state pill + horizontal
    // suggestion chips + a collapsed "Ask anything…" pill that acts
    // as the entry-point button to the chat thread. The chat thread
    // lives behind `route == .chat`.
    //
    // We deliberately do NOT show the model status bar / context bar
    // here — those are chat-page chrome. The landing's hero block
    // carries the model identity instead, in a friendlier voice
    // ("Meet Qwen 2.5 Coder" reads as a welcome; a status pill reads
    // as a system message).

    private var landingContent: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: Space.l) {
                    Spacer().frame(height: 24)
                    landingHero
                    landingStatusPill
                    InlineGuidanceBanner(screen: .assistant) {
                        showQuickHelp = true
                    }
                    .padding(.horizontal, Space.m)
                    landingSuggestionsRow
                    landingImageGenCard
                    // Clearance so the last card rests above the pinned pill,
                    // while the scroll view itself bleeds under it (see
                    // .ignoresSafeArea below) — the cards refract through the
                    // pill's clear glass as they scroll, the tab-bar effect.
                    Color.clear.frame(height: floatingTabBarReservedHeight + 64)
                }
                .frame(minHeight: geo.size.height, alignment: .top)
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
            }
            // Let the cards scroll *behind* the "Ask anything…" pill so its
            // clear glass has live content to refract. Container inset only —
            // keyboard avoidance is untouched.
            .ignoresSafeArea(.container, edges: .bottom)
        }
        // The "Ask anything…" pill lives in the bottom composer row
        // below the body (route-gated) so it's pinned to the bottom
        // instead of pushed up by trailing scroll spacers.
    }

    private var landingHero: some View {
        VStack(spacing: Space.s) {
            KCaption(
                text: assistant.activeExecutionLocation == .applePrivateCloud
                    ? "APPLE PRIVATE CLOUD"
                    : "ON-DEVICE ASSISTANT"
            )

            Text(assistant.activeDisplayName)
                .font(T.display(30, .semibold))
                .foregroundColor(T.ink)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.78)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.l)

            Text(
                assistant.activeExecutionLocation == .applePrivateCloud
                    ? "Advanced reasoning through Apple Private Cloud Compute. A network connection is required."
                    : "Ask questions, write, and explore ideas with a model running on your device."
            )
                .font(T.sans(13.5))
                .foregroundColor(T.ink2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Space.l)
                .padding(.top, Space.xxs)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Model-state pill below the hero. Pulses on the leading dot
    /// while loading or generating so the page feels alive; carries
    /// the loading percentage when available; collapses to a quiet
    /// "Ready" / "Failed" / "Tap to start" otherwise.
    private var landingStatusPill: some View {
        Group {
            if assistant.activeExecutionLocation == .applePrivateCloud {
                ApplePrivateCloudLandingStatusPill(
                    status: assistant.applePrivateCloudStatus,
                    generationState: assistant.applePrivateCloudGenerationState,
                    onRefresh: { Task { await assistant.refreshApplePrivateCloudStatus() } }
                )
            } else {
                LandingStatusPillView(
                    state: assistant.state,
                    modelName: assistant.activeDisplayName,
                    theme: T,
                    onRepair: { Task { await ensureModelReady() } }
                )
            }
        }
    }

    /// Curated suggestion chips — each is a tap-to-open shortcut that
    /// pre-fills the composer with a templated prompt and switches to
    /// the chat route. Generic (Explain / Identify / Write / Review /
    /// Translate) so they apply to any persona.
    private var landingSuggestionsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.s) {
                landingChip(
                    title: "Explain",
                    subtitle: "a complex topic simply",
                    systemImage: "lightbulb.fill",
                    prompt: "Explain in simple terms: "
                )
                landingChip(
                    title: "Identify",
                    subtitle: "what this code does",
                    systemImage: "eye.viewfinder",
                    prompt: "Identify what this code does, line by line:\n\n```\n\n```"
                )
                landingChip(
                    title: "Write",
                    subtitle: "professionally",
                    systemImage: "pencil.line",
                    prompt: "Write a professional version of: "
                )
                landingChip(
                    title: "Review",
                    subtitle: "for bugs",
                    systemImage: "shield.checkered",
                    prompt: "Review this code for bugs and edge cases:\n\n```\n\n```"
                )
                landingChip(
                    title: "Translate",
                    subtitle: "to any language",
                    systemImage: "character.bubble",
                    prompt: "Translate the following:\n\n"
                )
            }
            .padding(.leading, Space.m)
            // Trailing inset is short on purpose so the next chip "peeks"
            // past the screen edge, signalling more content to scroll into.
            .padding(.trailing, Space.xl)
        }
        // Soft right-edge fade reinforces the scroll affordance — without
        // it the cut-off third chip looks like a layout bug.
        .overlay(alignment: .trailing) {
            LinearGradient(
                colors: [T.bg.opacity(0), T.bg],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 36)
            .allowsHitTesting(false)
        }
    }

    /// Prominent, full-width entry to on-device image generation. Sits on the
    /// landing screen (the launch tab) so the feature is reachable in one tap
    /// instead of being buried under Models → Images.
    private var landingImageGenCard: some View {
        Button {
            showImageGen = true
            HapticManager.impact(.medium)
        } label: {
            HStack(spacing: Space.s) {
                Image(systemName: "wand.and.stars")
                    .font(.system(.body, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: Size.control, height: Size.control)
                    .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).fill(T.roseHi))
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(loc.t("Generate an image"))
                        .font(T.sans(15, .semibold))
                        .foregroundColor(T.ink)
                    Text(loc.t("Create images privately with on-device models"))
                        .font(T.mono(10))
                        .foregroundColor(T.ink3)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.system(.caption, weight: .semibold))
                    .foregroundColor(T.ink3)
            }
            .padding(Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .kGlass(
                cornerRadius: Radius.card,
                fallbackFill: T.surface,
                fallbackStroke: T.rule
            )
            .padding(.horizontal, Space.m)
        }
        .buttonStyle(KTactileButtonStyle())
    }

    private func landingChip(title: String, subtitle: String, systemImage: String, prompt: String) -> some View {
        Button {
            openChat(prefill: prompt)
            HapticManager.impact(.light)
        } label: {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    Image(systemName: systemImage)
                        .font(.system(.subheadline, weight: .semibold))
                        .foregroundColor(T.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(Circle().fill(T.accentSoft))
                    
                    Text(loc.t(title))
                        .font(T.sans(14, .semibold))
                        .foregroundColor(T.ink)
                }
                
                Text(loc.t(subtitle))
                    .font(T.mono(10.5))
                    .foregroundColor(T.ink3)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(height: 32, alignment: .topLeading)
            }
            .frame(width: 158, alignment: .leading)
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.m)
            .kGlass(
                cornerRadius: Radius.control,
                fallbackFill: T.surface,
                fallbackStroke: T.rule
            )
        }
        .buttonStyle(KTactileButtonStyle())
    }

    /// The "Ask anything…" pill at the bottom of the landing. The body
    /// (plus + text) opens the chat composer; the trailing waveform is a
    /// SEPARATE tap target that opens hands-free voice mode.
    ///
    /// Previously the whole pill was a single Button and the waveform was
    /// decorative — so tapping the obvious "voice" affordance silently opened
    /// the text composer instead. Splitting the interaction gives the icon its
    /// own hit region while keeping the visuals identical.
    private var askAnythingPill: some View {
        HStack(spacing: Space.s) {
            // Body — opens the chat composer. `.contentShape(Rectangle())`
            // makes the whole zone (including the trailing Spacer) tappable.
            Button {
                openChat()
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "plus")
                        .font(.system(.title3, weight: .medium))
                        .foregroundColor(T.ink3)
                        .frame(width: Size.control, height: Size.control)
                    Text(loc.t("Ask anything…"))
                        .font(.body)
                        .foregroundColor(T.ink3)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Trailing waveform — opens voice mode (same destination as the
            // chat toolbar's "Voice conversation").
            Button {
                showVoiceMode = true
                HapticManager.impact(.light)
            } label: {
                Image(systemName: "waveform")
                    .font(.title3.weight(.semibold))
                    .frame(width: Size.tile, height: Size.tile)
            }
            .glassButton(prominent: true)
            .buttonBorderShape(.circle)
            .accessibilityLabel(loc.t("Voice conversation"))
        }
        .padding(.horizontal, Space.s)
        .padding(.vertical, Space.s)
        .kGlass(
            cornerRadius: Radius.panel,
            fallbackFill: T.surface,
            fallbackStroke: T.rule
        )
    }

    // MARK: - Route transitions

    /// Open the chat route. Optionally pre-fill the composer (used by
    /// suggestion chips) and focus the field after the transition
    /// settles so the keyboard appears at the right moment.
    private func openChat(prefill: String? = nil) {
        if let prefill {
            inputText = prefill
        }
        scrollTracker.state.reset(snapImmediatelyOnNextLayout: !messages.isEmpty)
        syncJumpToLatestVisibility()
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            route = .chat
        }
        // Focus after the transition so SwiftUI doesn't fight the
        // keyboard appearing mid-animation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            inputFocused = true
        }
    }

    /// Return to the landing route without clearing the conversation.
    /// Use the back chevron on the chat-route toolbar.
    private func returnToLanding() {
        inputFocused = false
        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            route = .landing
        }
    }

    // MARK: - Empty state (legacy — kept for the chat route fallback)

    private var emptyStateView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.m) {
                if assistant.activeExecutionLocation != .applePrivateCloud {
                    modelLoadBanner
                }

                    VStack(alignment: .leading, spacing: Space.xs) {
                        KCaption(text: "local-first ai assistant")
                    Text("Run open language models on your phone.")
                    .font(T.display(30, .semibold))
                    .foregroundColor(T.ink)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    Text(
                        assistant.activeExecutionLocation == .applePrivateCloud
                            ? "Advanced reasoning through Apple Private Cloud Compute. A network connection is required."
                            : "\(assistant.activeModel.displayName) runs entirely on-device via \(assistant.activeModel.runtime.label). No servers. No keys. No telemetry."
                    )
                        .font(T.sans(14))
                        .foregroundColor(T.ink2)
                        .padding(.top, Space.s)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Space.m)

                // Capability matrix
                VStack(spacing: 0) {
                    ForEach(Array(capabilityRows.enumerated()), id: \.offset) { i, row in
                        if i > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                        HStack {
                            KMono(text: row.0, size: 11, color: T.ink3)
                                .frame(width: 110, alignment: .leading)
                            KMono(text: row.1, size: 11, color: T.ink)
                            Spacer()
                        }
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.s)
                    }
                }
                // Liquid Glass spec table — translucent material catches the
                // backdrop bloom for the warm-rose ambience.
                .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
                .padding(.horizontal, Space.m)

                // Suggestion chips
                VStack(alignment: .leading, spacing: Space.xs) {
                    KCaption(text: "try")
                        .padding(.horizontal, Space.m)
                    VStack(spacing: Space.xs) {
                        ForEach(suggestions, id: \.self) { suggestion in
                            Button {
                                inputText = suggestion
                                inputFocused = true
                                HapticManager.impact(.light)
                            } label: {
                                HStack(spacing: Space.s) {
                                    Text("›")
                                        .font(T.mono(13, .semibold))
                                        .foregroundColor(T.accent)
                                    Text(suggestion)
                                        .font(T.sans(13))
                                        .foregroundColor(T.ink)
                                        .multilineTextAlignment(.leading)
                                    Spacer()
                                    Image(systemName: "arrow.up.left")
                                        .font(.system(.caption2))
                                        .foregroundColor(T.ink3)
                                }
                                .padding(.horizontal, Space.m)
                                .padding(.vertical, Space.s)
                                // Liquid Glass row — translucent material with
                                // a hairline highlight; rose-soft hover via
                                // accentSofter would go here once we model
                                // press-state.
                                .kGlass(cornerRadius: Radius.control, fallbackFill: T.surface)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Space.m)
                }

                Spacer(minLength: floatingTabBarReservedHeight + 16)
            }
            .padding(.vertical, Space.s)
        }
    }

    /// Computed so the "model" row reflects whatever the user actually has
    /// loaded (Qwen2.5-Coder, Llama 3.2, DeepSeek, etc.) instead of being
    /// pinned to a single name.
    private var capabilityRows: [(String, String)] {
        [
            ("runtime",   "MLX · Metal · ANE"),
            ("model",     assistant.activeDisplayName),
            ("streaming", "token-by-token"),
            ("storage",   "sandboxed · on-device"),
        ]
    }

    private var suggestions: [String] {
        switch personaStore.active.id {
        case "default":
            return [
                loc.t("Review this Swift code for bugs and memory leaks"),
                loc.t("Write a rate limiter in Python with Redis"),
                loc.t("Explain the difference between async/await and callbacks"),
                loc.t("Refactor this function to be more testable"),
                loc.t("What security issues does this SQL query have?"),
            ]
        case "code-reviewer":
            return [
                "Review this function for edge cases and bugs",
                "Find code smells in this class",
                "Check this diff for regressions",
            ]
        case "sql-expert":
            return [
                "Optimize this SQL query",
                "Design a schema for a user-auth system",
                "Explain this JOIN and suggest improvements",
            ]
        case "security":
            return [
                "Audit this authentication code",
                "Check this input validation for injection flaws",
                "Review this API endpoint for security issues",
            ]
        case "tutor":
            return [
                "Explain recursion with a simple example",
                "What's the difference between a stack and a queue?",
                "Help me understand async/await",
            ]
        case "refactor":
            return [
                "Refactor this function to reduce complexity",
                "Extract reusable components from this file",
                "Apply the single responsibility principle here",
            ]
        case "explain":
            return [
                "Walk me through what this function does",
                "Explain this algorithm step by step",
                "What does this design pattern accomplish?",
            ]
        default:
            return [
                "What can you help me with?",
                "Tell me about \(personaStore.active.name)",
            ]
        }
    }

    // MARK: - Input bar

    /// Attachment previews and adaptive editing actions in the bottom row.
    private var inputBar: some View {
        VStack(spacing: 0) {
            // Attached-photo chips — sits ABOVE the file chips so the
            // composer reads top-to-bottom as "image, files, text" the
            // same way a chat message renders. Tap × to drop individual
            // photos before sending. Supports multiple images (Feature #11).
            if !pendingImageThumbnails.isEmpty || pendingImageThumbnail != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.s) {
                        ForEach(Array(pendingImageThumbnails.enumerated()), id: \.offset) { idx, att in
                            if let ui = UIImage(data: att.data) {
                                ZStack(alignment: .topTrailing) {
                                    Image(uiImage: ui)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: Size.feature, height: Size.feature)
                                        .clipShape(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                                                .stroke(T.rule, lineWidth: 0.5)
                                        )
                                    Button {
                                        pendingImageThumbnails.remove(at: idx)
                                        if pendingImageThumbnails.isEmpty {
                                            pendingImageThumbnail = nil
                                        }
                                        HapticManager.impact(.light)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(.subheadline))
                                            .foregroundColor(T.ink)
                                            .background(Circle().fill(T.bg))
                                    }
                                    .buttonStyle(.plain)
                                    .offset(x: 5, y: -5)
                                }
                            }
                        }
                        // Single-image backward compat chip
                        if let pendingImg = pendingImageThumbnail,
                           pendingImageThumbnails.isEmpty,
                           let ui = UIImage(data: pendingImg) {
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: ui)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: Size.feature, height: Size.feature)
                                    .clipShape(RoundedRectangle(cornerRadius: Radius.inner, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                                            .stroke(T.rule, lineWidth: 0.5)
                                    )
                                Button {
                                    pendingImageThumbnail = nil
                                    HapticManager.impact(.light)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(.callout))
                                        .foregroundColor(T.ink)
                                        .background(Circle().fill(T.bg))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 6, y: -6)
                            }
                        }
                        if !pendingImageThumbnails.isEmpty || pendingImageThumbnail != nil {
                            KMono(text: "\(pendingImageThumbnails.count + (pendingImageThumbnail != nil && pendingImageThumbnails.isEmpty ? 1 : 0)) image\(pendingImageThumbnails.count > 1 ? "s" : "") attached",
                                  size: 10, color: T.ink3)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.horizontal, Space.m)
                }
                .padding(.top, Space.s)
            }
            // Attached-file chips — horizontal scroll above the field.
            if !pendingAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.xs) {
                        ForEach(pendingAttachments) { att in
                            FileAttachmentChip(attachment: att) {
                                pendingAttachments.removeAll { $0.id == att.id }
                            }
                        }
                    }
                    .padding(.horizontal, Space.s)
                    .padding(.top, Space.s)
                }
            }
            AssistantComposerHost(
                text: $inputText,
                isFocused: $inputFocused,
                canSend: canSendMessage,
                isGenerating: isGenerating,
                hasCustomSampling: samplerOverrideActive,
                modelName: assistant.activeDisplayName,
                modelVendor: activeModelVendor,
                repoID: assistant.activeModel.repoID,
                supportsThinkingSwitch: assistant.activeThinkingSwitch,
                hasAttachments: !pendingAttachments.isEmpty || !pendingImageThumbnails.isEmpty || pendingImageThumbnail != nil,
                onModel: { inputFocused = false; showModelPicker = true },
                onVoice: { inputFocused = false; showVoiceMode = true },
                onAdd: { showSnippetPicker = true },
                onPhoto: { showPhotoPicker = true },
                onFile: { showFilePicker = true },
                onMCP: { inputFocused = false; mcpPickerInitialTab = nil; showMCPResourcePromptPicker = true },
                onSampling: { showSamplerControls = true },
                onSend: sendMessage,
                onStop: stopGeneration
            )
        }
        .background(
            T.isDark ? Color(white: T.isOLED ? 0.10 : 0.16) : Color.white,
            in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
                .strokeBorder(T.ink.opacity(inputFocused ? 0.24 : 0.12), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
        .shadow(color: Color.black.opacity(T.isDark ? 0 : 0.04), radius: 12, y: 4)
        .contentShape(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
        .zIndex(20)
    }

    private func shareCurrentConversation() {
        let title = currentConversationID.flatMap { id in
            store.conversations.first(where: { $0.id == id })?.title
        } ?? ""
        let transcript = ConversationShareFormatter.markdown(
            title: title,
            messages: messages
        )
        sharePayload = AssistantSharePayload(text: transcript)
        HapticManager.impact(.light)
    }

    @ViewBuilder
    private var activityCards: some View {
        if let last = messages.last(where: { $0.role == .assistant }),
           last.isStreaming,
           pendingToolWeb == nil,
           pendingToolFile == nil,
           pendingToolPersonal == nil,
           pendingToolMCP == nil,
           runningToolName == nil,
           let name = detectedStreamingToolCalls[last.id]?.name {
            AssistantLiveStatusRow(
                title: AssistantActivity.statusTitle(.preparingTool(name)),
                symbol: AssistantActivity.symbol(forTool: name)
            )
        }
        if let req = pendingToolWeb {
            AssistantApprovalCard(
                toolName: "web_search",
                reason: "The assistant wants to search the web to answer your question. Chat history and attachments stay on this device.",
                detail: webApprovalDetail(req.payload),
                onAllowOnce: {
                    pendingToolWeb = nil
                    Task { await runToolWebAndFollowUp(query: req.query, payload: req.payload, depth: req.depth) }
                },
                onAlwaysAllow: {
                    WebToolService.shared.settings.mode = .alwaysAllow
                    pendingToolWeb = nil
                    Task { await runToolWebAndFollowUp(query: req.query, payload: req.payload, depth: req.depth) }
                },
                onDecline: {
                    pendingToolWeb = nil
                    declineToolWebAndFollowUp(depth: req.depth)
                }
            )
        }
        if let req = pendingToolFile {
            AssistantFileApprovalCard(
                prompt: req.prompt,
                onChoose: { showToolFilePicker = true },
                onDecline: {
                    let depth = req.depth
                    pendingToolFile = nil
                    feedToolResultAndFollowUp(
                        name: "file_read",
                        result: "The user cancelled file selection.",
                        depth: depth
                    )
                }
            )
        }
        if let req = pendingToolPersonal {
            let text = PersonalDataTool.summary(req.action)
            AssistantApprovalCard(
                toolName: req.name,
                reason: text.reason,
                detail: text.detail,
                onAllowOnce: {
                    pendingToolPersonal = nil
                    Task { await runPersonalToolAndFollowUp(req) }
                },
                onAlwaysAllow: nil,   // always asks: calendar text is untrusted input
                onDecline: {
                    pendingToolPersonal = nil
                    feedToolResultAndFollowUp(
                        name: req.name,
                        result: "The user declined this request. Do not retry it.",
                        depth: req.depth
                    )
                }
            )
        }
        if let req = pendingToolMCP {
            let serverCfg = mcpManager.server(for: req.info.serverID)
            let canAllowReadOnly = !req.isTainted
                && !req.info.rugPulled
                && req.info.annotations?.readOnlyHint == true
                && req.info.annotations?.destructiveHint != true
                && req.info.annotations?.openWorldHint == false
            let allowReadOnly: (() -> Void)? = canAllowReadOnly
                ? {
                    mcpManager.acceptPrivacyDisclosure()
                    mcpManager.setApprovalPolicy(serverID: req.info.serverID, policy: .allowReadOnly)
                    pendingToolMCP = nil
                    runMCPToolAndFollowUp(call: req.call, info: req.info, depth: req.depth)
                }
                : nil
            let reasonText: String = {
                if req.isTainted {
                    return loc.t("This conversation includes private local context. Confirm before calling {{0}} on {{1}} ({{2}}).")
                        .replacingOccurrences(of: "{{0}}", with: req.info.originalName)
                        .replacingOccurrences(of: "{{1}}", with: req.info.serverName)
                        .replacingOccurrences(of: "{{2}}", with: req.info.serverHost)
                }
                return loc.t("Send these arguments to external MCP server {{0}} ({{1}}) to run {{2}}?")
                    .replacingOccurrences(of: "{{0}}", with: req.info.serverName)
                    .replacingOccurrences(of: "{{1}}", with: req.info.serverHost)
                    .replacingOccurrences(of: "{{2}}", with: req.info.originalName)
            }()
            let warnings: [String] = {
                var items: [String] = []
                if req.info.annotations?.destructiveHint == true {
                    items.append(loc.t("Destructive hint: this tool may modify or delete external data."))
                }
                if req.info.annotations?.openWorldHint != false {
                    items.append(loc.t("Open-world tool: may interact with external services."))
                }
                if serverCfg?.allowInsecureLANHTTP == true,
                   serverCfg?.endpointURL?.scheme?.lowercased() == "http" {
                    items.append(loc.t("Unencrypted LAN HTTP connection."))
                }
                return items
            }()
            AssistantApprovalCard(
                toolName: req.call.name,
                reason: reasonText,
                detail: req.argumentsSummary,
                warningBanner: warnings.isEmpty ? nil : warnings.joined(separator: " "),
                alwaysAllowLabel: canAllowReadOnly
                    ? loc.t("Allow read-only on {{0}}").replacingOccurrences(of: "{{0}}", with: req.info.serverName)
                    : nil,
                onAllowOnce: {
                    mcpManager.acceptPrivacyDisclosure()
                    pendingToolMCP = nil
                    runMCPToolAndFollowUp(call: req.call, info: req.info, depth: req.depth)
                },
                onAlwaysAllow: allowReadOnly,
                onDecline: {
                    pendingToolMCP = nil
                    feedToolResultAndFollowUp(
                        name: req.call.name,
                        result: "The user declined calling MCP tool '\(req.info.originalName)'. Do not retry it.",
                        depth: req.depth
                    )
                }
            )
        }
        if let name = runningToolName, pendingToolWeb == nil, pendingToolFile == nil, pendingToolPersonal == nil, pendingToolMCP == nil {
            AssistantRunningToolCard(name: name, progressText: mcpToolProgress)
        }
        if let status = imageActivityStatus {
            AssistantImageGenerationCard(status: status)
        }
        if !lastUsedCitedIndices.isEmpty {
            AssistantCitationCard(
                citations: lastWebCitations,
                citedIndices: lastUsedCitedIndices
            )
        }
    }

    private var imageActivityStatus: AssistantActivity.ImageStatus? {
        switch imageGen.state {
        case .downloading(let p): return .downloading(p)
        case .loading: return .loading
        case .generating(let p): return .generating(p)
        case .checking: return .checking
        case .failed(let msg): return .failed(msg)
        case .idle, .ready: return nil
        }
    }

    private func webApprovalDetail(_ payload: QueryOrURL) -> String {
        switch payload {
        case .query(let q): return "Query: \(q)"
        case .url(let u): return "URL: \(u.absoluteString)"
        }
    }

    private func syncJumpToLatestVisibility() {
        let next = scrollTracker.state.showsJumpToLatest && !messages.isEmpty
        if showsJumpToLatest != next {
            showsJumpToLatest = next
        }
    }

    private func scheduleConversationScroll(
        _ action: ConversationScrollAction,
        largeJump: Bool = false
    ) {
        let nextShowsJump = scrollTracker.state.showsJumpToLatest && !messages.isEmpty
        guard action != .none || showsJumpToLatest != nextShowsJump else { return }
        scrollTracker.enqueue(action, largeJump: largeJump) { queuedAction, latestMetrics, isLargeJump in
            syncJumpToLatestVisibility()
            applyConversationScrollAction(
                queuedAction,
                metrics: latestMetrics,
                largeJump: isLargeJump
            )
        }
    }

    private func beginFollowingConversationTurn() {
        let action = scrollTracker.state.beginFollowingTurn(hasMessages: !messages.isEmpty)
        scheduleConversationScroll(action, largeJump: true)
    }

    private func applyConversationScrollAction(
        _ action: ConversationScrollAction,
        metrics: ConversationScrollMetrics?,
        largeJump: Bool = false
    ) {
        guard !messages.isEmpty else { return }
        switch action {
        case .none:
            return
        case .snapToBottom:
            snapToConversationBottomImmediately(metrics: metrics)
        case .followBottom(_, let animated):
            let performScroll = {
                if let metrics {
                    scrollPosition.scrollTo(y: metrics.bottomScrollPositionY)
                } else {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
            if !animated || reduceMotion {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    performScroll()
                }
            } else {
                let curve: Animation = largeJump ? AppAnimation.state : .smooth(duration: 0.2)
                withAnimation(curve) {
                    performScroll()
                }
            }
        }
    }

    /// Snaps the transcript to the bottom without animation so a large
    /// streaming-to-CodeBlock height collapse never leaves the viewport
    /// stranded over an empty background.
    private func snapToConversationBottomImmediately(metrics: ConversationScrollMetrics? = nil) {
        guard !messages.isEmpty else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let metrics = metrics ?? scrollTracker.state.lastMetrics {
                scrollPosition.scrollTo(y: metrics.bottomScrollPositionY)
            } else {
                scrollPosition.scrollTo(edge: .bottom)
            }
        }
    }

    /// Re-anchors immediately when a reply swaps from streaming text to final
    /// markdown, then settles once the composer row finishes laying out so the
    /// footer and quick actions sit cleanly above the composer.
    /// Deliberately not gated on `isGenerating`: a hidden title generation
    /// (or a tool follow-up) may already be running, and following the
    /// conversation is still right then.
    private func reanchorAfterReplyLayout(immediate: Bool = false) {
        if immediate {
            immediateReanchorTask?.cancel()
            immediateReanchorTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, !messages.isEmpty,
                      scrollTracker.state.isFollowing,
                      !scrollTracker.state.phase.isUserDriven else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
        }
        reanchorTask?.cancel()
        reanchorTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, !messages.isEmpty,
                  scrollTracker.state.isFollowing,
                  !scrollTracker.state.phase.isUserDriven else { return }
            let metrics = scrollTracker.state.lastMetrics
            if let metrics, metrics.distanceFromBottom > ConversationAutoFollowState.followEpsilon {
                scrollTracker.state.lastRequestedTargetOffsetY = metrics.maxOffsetY
                applyConversationScrollAction(
                    .followBottom(targetOffsetY: metrics.maxOffsetY, animated: true),
                    metrics: metrics
                )
            }
        }
    }

    private var isGenerating: Bool {
        if isPreparingImageContext { return true }
        if pendingToolWeb != nil || pendingToolFile != nil || pendingToolPersonal != nil || pendingToolMCP != nil || runningToolName != nil {
            return true
        }
        return assistant.isGeneratingSelectedTarget
    }

    private var canSendMessage: Bool {
        guard assistant.canGenerateSelectedTarget else { return false }
        let hasText = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasFile = !pendingAttachments.isEmpty
        let hasSupportedImage = !pendingImageThumbnails.isEmpty || pendingImageThumbnail != nil
        return hasText || hasFile || hasSupportedImage
    }

    private func stopGeneration() {
        userAbortedToolTurn = true
        activeMCPToolTask?.cancel()
        activeMCPToolTask = nil
        mcpToolProgress = nil
        pendingToolWeb = nil
        pendingToolFile = nil
        pendingToolPersonal = nil
        pendingToolMCP = nil
        showToolFilePicker = false
        runningToolName = nil
        if let idx = messages.lastIndex(where: { $0.isStreaming }) {
            messages[idx].wasInterrupted = true
            messages[idx].isStreaming = false
        }
        assistant.stopGeneration()
        HapticManager.impact(.medium)
    }

    private func assistantStreamingMessage() -> ChatMessage {
        ChatMessage(
            role: .assistant,
            content: "",
            isStreaming: true,
            generationModelID: assistant.activeSelectionID,
            generationExecutionLocation: assistant.activeExecutionLocation
        )
    }

    @MainActor
    private func recordGenerationMetrics(messageID: UUID, tokensPerSecond: Double) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }) else { return }
        if tokensPerSecond > 0 {
            messages[idx].generationTokensPerSecond = tokensPerSecond
        }
        messages[idx].generationDuration = max(
            0,
            Date().timeIntervalSince(messages[idx].timestamp)
        )
        if assistant.lastGenerationHitTokenLimit {
            messages[idx].hitTokenLimit = true
        }
    }

    /// Pastes clipboard text into the composer (called from KeyboardToolbar).
    private func pasteFromClipboard() {
        if let text = UIPasteboard.general.string, !text.isEmpty {
            inputText = text
            inputFocused = true
            HapticManager.impact(.light)
        }
    }

    @available(*, deprecated, message: "Moved to KeyboardToolbar")
    private var sendButton: some View {
        let canSend = (!inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (assistant.isVisionChatCapable
                && (!pendingImageThumbnails.isEmpty || pendingImageThumbnail != nil)))
            && assistant.state == .ready

        return Button { sendMessage() } label: {
            Image(systemName: "arrow.up")
                .font(.system(.subheadline, weight: .bold))
        }
        .glassButton(prominent: true)
        .buttonBorderShape(.circle)
        .disabled(!canSend)
        .animation(.easeInOut(duration: 0.15), value: canSend)
    }

    // MARK: - Web Tool send path

    /// Runs the Web Tool, then sends the augmented user message through the
    /// existing offline path. On any Web Tool failure, falls back to a plain
    /// offline send so the user always gets an answer.
    private func runWithWebTool(payload: QueryOrURL, originalText: String) async {
        let result = await WebToolService.shared.runWebTool(
            for: payload, originalMessage: originalText
        )
        switch result {
        case .success(let pkg):
            lastWebCitations = pkg.citations
            // Append a one-time system addition + the user message wrapped
            // with the WEB CONTEXT block. The local LLM uses [n] markers we
            // post-process below.
            if messages.isEmpty {
                let persona = PersonaStore.shared.active
                var prompt = persona.systemPrompt
                prompt += "\n\n" + CodingAssistantService.groundingPrompt
                prompt += "\n\n" + CodingAssistantService.responseFormattingPrompt
                let memory = MemoryStore.shared.contextBlock(forPersonaID: persona.id)
                if !memory.isEmpty { prompt += "\n\n" + memory }
                if AppSettings.shared.toolsEnabled {
                    prompt += ToolPromptBuilder.systemPromptAddendum(
                        includeMCP: true,
                        inputBudgetTokens: assistant.currentInputBudget
                    )
                }
                prompt += WebToolPromptBuilder.systemAddition()
                messages.append(ChatMessage(role: .system, content: prompt))
            } else {
                // Add a transient system-style note to existing convo so the
                // model knows web context follows.
                messages.append(ChatMessage(
                    role: .system,
                    content: WebToolPromptBuilder.systemAddition()
                ))
            }
            let attachedBlock = FileAttachmentService.renderForPrompt(pendingAttachments)
            let hadAttachments = !pendingAttachments.isEmpty
            pendingAttachments.removeAll()
            let webPayload = WebToolPromptBuilder.userMessageWithContext(
                originalMessage: originalText, pkg: pkg
            )
            let userPayload = hadAttachments ? (attachedBlock + "\n\n" + webPayload) : webPayload
            sendAfterPromptBuild(text: userPayload, displayText: originalText,
                                  validCitations: Set(pkg.citations.map(\.index)))
        case .failure(.cancelled):
            return
        case .failure(let err):
            ToastCenter.shared.error(
                "Web Tool failed",
                detail: err.localizedDescription + " — answering offline."
            )
            sendOffline(text: originalText)
        }
    }

    /// Same as `sendOffline` but lets us substitute the display vs the prompt
    /// text (we don't want the giant WEB CONTEXT block visible in the chat
    /// bubble — only the model sees it).
    private func sendAfterPromptBuild(text promptText: String,
                                       displayText: String,
                                       validCitations: Set<Int>) {
        let pendingImage = pendingImageThumbnail
        let pendingImages = pendingImageThumbnails
        let imageAttachments: [ChatMessage.ImageAttachment] = {
            var imgs = pendingImages
            if imgs.isEmpty, let pi = pendingImage {
                imgs.insert(ChatMessage.ImageAttachment(data: pi, caption: nil), at: 0)
            }
            return imgs
        }()
        pendingImageThumbnail = nil
        pendingImageThumbnails = []
        messages.append(ChatMessage(
            role: .user,
            content: displayText,
            modelContent: promptText,
            imageThumbnailData: pendingImage,
            imageThumbnails: imageAttachments
        ))
        let assistantMsg = assistantStreamingMessage()
        messages.append(assistantMsg)
        let msgID = assistantMsg.id
        beginFollowingConversationTurn()
        checkpointConversation()

        // The visible turn keeps `displayText`; its persisted model-facing
        // content keeps the web excerpts available to later follow-ups.
        let llmMessages = messages.filter { $0.id != msgID }
        streamAssistantReply(
            messages: llmMessages,
            msgID: msgID,
            validCitations: validCitations,
            samplerConfig: buildSamplerConfig(),
            jsonMode: nextSendJSONMode,
            collectLogprobs: nextSendCollectLogprobs
        )
    }

    /// Runs diagnostics through the dedicated safe-analysis route instead of
    /// the selected chat model. This prevents a heavyweight selection such as
    /// Bonsai 27B from being loaded merely to inspect a small diagnostics log.
    private func diagnoseAppErrors() {
        if route != .chat { route = .chat }
        inputFocused = false
        let instructions = "You are analyzing diagnostics from OnDevice LLM, an on-device iOS AI app that runs local models (MLX / Core ML). Identify the most likely root cause(s), ranked, and give concrete prioritized fixes or user actions. Be concise and specific. If nothing looks wrong, say the device looks healthy. Do not invent log lines that are not present."
        let displayText = loc.t("Diagnose my app's recent errors and suggest fixes.")
        messages.append(ChatMessage(role: .user, content: displayText))
        let reply = ChatMessage(role: .assistant, content: "", isStreaming: true)
        messages.append(reply)
        let messageID = reply.id
        beginFollowingConversationTurn()

        SafeOnDeviceAnalysisCoordinator.shared.analyze(
            prompt: Diagnostics.shared.analysisContext(),
            instructions: instructions,
            maxTokens: 700,
            onToken: { token in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == messageID }) {
                        self.messages[idx].content += token
                    }
                }
            },
            onComplete: { routeError in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == messageID }) {
                        if self.messages[idx].content.isEmpty, let routeError {
                            self.messages[idx].content = "Analysis unavailable: \(routeError)"
                        }
                        self.messages[idx].isStreaming = false
                        self.recordGenerationMetrics(
                            messageID: messageID,
                            tokensPerSecond: 0
                        )
                    }
                    self.persistCurrentConversation()
                    HapticManager.analysisComplete()
                }
            }
        )
    }

    /// Build a SamplerConfig from the current per-send override state.
    private func buildSamplerConfig() -> SamplerConfig {
        SamplerConfig(
            temperature: nextSendTemperature,
            topP: nextSendTopP,
            topK: nextSendTopK,
            minP: nil,
            repetitionPenalty: nextSendRepetitionPenalty,
            frequencyPenalty: nil,
            presencePenalty: nil,
            seed: nextSendSeed
        )
    }

    /// Builds the bounded context sent to the runtime. Old completed turns are
    /// replaced with persistent memory while `messages` remains the complete
    /// user-visible transcript.
    @MainActor
    private func preparedRuntimeContext(_ source: [ChatMessage]) -> [ChatMessage] {
        // Refresh the runtime tool catalog non-destructively so existing/reopened
        // chats pick up newly connected MCP servers and drop disconnected or
        // rug-pulled schemas without baking ephemeral tool listings into stored history.
        let refreshedSource: [ChatMessage] = source.enumerated().map { idx, msg in
            guard idx == 0, msg.role == .system else { return msg }
            var copy = msg
            if AppSettings.shared.toolsEnabled {
                let stripped = ToolPromptBuilder.strippingToolAddendum(from: copy.content)
                copy.content = stripped + ToolPromptBuilder.systemPromptAddendum(
                    includeMCP: true,
                    inputBudgetTokens: assistant.currentInputBudget
                )
            } else {
                copy.content = ToolPromptBuilder.strippingToolAddendum(from: copy.content)
            }
            return copy
        }
        let previous = conversationContextMemory
        let prepared = ConversationContextCompactor.prepare(
            messages: refreshedSource,
            existingMemory: previous,
            maxTokens: assistant.currentInputBudget
        )
        conversationContextMemory = prepared.memory
        if prepared.memory != previous, let id = currentConversationID {
            store.setContextMemory(prepared.memory, for: id)
        }
        return prepared.messages
    }

    @MainActor
    private func stopAfterCompleteToolCallIfNeeded(messageID: UUID) {
        guard AppSettings.shared.toolsEnabled,
              detectedStreamingToolCalls[messageID] == nil,
              let body = messages.first(where: { $0.id == messageID })?.content,
              let call = ToolRunner.extractCall(
                  from: body,
                  reasoningPrefilled: assistant.promptOpensReasoning()
              ) else { return }
        detectedStreamingToolCalls[messageID] = call
        assistant.stopGeneration()
    }

    /// Common streaming path that drops fake citations after the model finishes.
    private func streamAssistantReply(messages llmMessages: [ChatMessage],
                                       msgID: UUID,
                                       validCitations: Set<Int>,
                                       samplerConfig: SamplerConfig? = nil,
                                       jsonMode: Bool = false,
                                       collectLogprobs: Bool = false) {
        // Snapshot the per-send sampler overrides BEFORE we dispatch the
        // generation. We immediately clear the @State so the next message
        // starts from defaults; the snapshot is what gets used by this
        // specific call. If we kept reading from @State inside the
        // closure, a fast double-send could leak the override into the
        // wrong reply.
        let tempOverride = nextSendTemperature
        let topPOverride = nextSendTopP
        let sc = samplerConfig
        let jm = jsonMode
        let cl = collectLogprobs
        nextSendTemperature = nil
        nextSendTopP = nil
        nextSendTopK = nil
        nextSendRepetitionPenalty = nil
        nextSendSeed = nil
        nextSendJSONMode = false
        nextSendCollectLogprobs = false
        let runtimeMessages = preparedRuntimeContext(llmMessages)
        assistant.generate(
            messages: runtimeMessages,
            temperatureOverride: tempOverride,
            topPOverride: topPOverride,
            samplerConfig: sc,
            jsonMode: jm,
            collectLogprobs: cl,
            onToken: { token in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == msgID }) {
                        self.messages[idx].content += token
                    }
                }
            },
            onComplete: { rate in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == msgID }) {
                        let raw = self.messages[idx].content
                        self.messages[idx].isStreaming = false
                        self.recordGenerationMetrics(
                            messageID: msgID,
                            tokensPerSecond: rate
                        )
                        if self.recoverUnfinishedReasoningIfNeeded(
                            messageID: msgID,
                            contextMessages: runtimeMessages,
                            validCitations: validCitations
                        ) {
                            return
                        }
                        if self.assistant.lastGenerationHitTokenLimit {
                            // The model exhausted its reply budget mid-answer
                            // (no EOS). Say so — a silently truncated bubble
                            // reads as a complete answer otherwise.
                            ToastCenter.shared.info(
                                "Reply reached the token limit",
                                detail: "The answer may be incomplete — send \"continue\" or raise Response length in assistant settings."
                            )
                        }
                        if !validCitations.isEmpty {
                            let final = WebToolPromptBuilder.finalizedAnswer(raw, validIndices: validCitations)
                            self.lastUsedCitedIndices = final.shownIndices
                            self.messages[idx].content = final.answer
                        }
                    }
                    self.persistCurrentConversation()
                    HapticManager.analysisComplete()
                }
            }
        )
    }

    /// Thinking models sometimes exhaust their output budget before they
    /// close `<think>` and start the final answer. Close the block for
    /// rendering, then run one short no-thinking continuation that appends
    /// only the final answer to the same bubble.
    @MainActor
    private func recoverUnfinishedReasoningIfNeeded(
        messageID: UUID,
        contextMessages: [ChatMessage],
        validCitations: Set<Int> = []
    ) -> Bool {
        guard !reasoningRecoveryMessageIDs.contains(messageID),
              let idx = messages.firstIndex(where: { $0.id == messageID }) else {
            return false
        }
        let raw = messages[idx].content
        guard ReasoningCompletionGuard.needsFinalAnswerRecovery(raw) else {
            return autoContinueTruncatedReplyIfNeeded(messageID: messageID)
        }

        reasoningRecoveryMessageIDs.insert(messageID)
        messages[idx].content = ReasoningCompletionGuard.closeForDisplay(raw) + "\n\n"
        messages[idx].isStreaming = true
        ToastCenter.shared.info(
            "Finishing answer",
            detail: "The model used its reply budget while reasoning."
        )

        var recoveryContext = contextMessages
        recoveryContext.append(ChatMessage(role: .assistant, content: raw))
        recoveryContext.append(ChatMessage(role: .user, content: ReasoningCompletionGuard.recoveryPrompt))

        assistant.generate(
            messages: recoveryContext,
            maxTokensOverride: 768,
            temperatureOverride: 0.2,
            topPOverride: 0.9,
            forceNoThinking: true,
            onToken: { token in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == messageID }) {
                        self.messages[idx].content += token
                    }
                }
            },
            onComplete: { rate in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == messageID }) {
                        let raw = self.messages[idx].content
                        if !validCitations.isEmpty {
                            let final = WebToolPromptBuilder.finalizedAnswer(raw, validIndices: validCitations)
                            self.lastUsedCitedIndices = final.shownIndices
                            self.messages[idx].content = final.answer
                        }
                        self.messages[idx].isStreaming = false
                        self.recordGenerationMetrics(
                            messageID: messageID,
                            tokensPerSecond: rate
                        )
                        if self.assistant.lastGenerationHitTokenLimit {
                            ToastCenter.shared.info(
                                "Reply reached the token limit",
                                detail: "The answer may be incomplete — send \"continue\" or raise Response length in assistant settings."
                            )
                        }
                    }
                    self.persistCurrentConversation()
                    HapticManager.analysisComplete()
                }
            }
        )
        return true
    }

    // MARK: - Send

    /// Wires up the result of PhotoPickerView: stash a thumbnail for the
    /// next user message (so the bubble shows the actual photo). When the
    /// loaded assistant runtime is vision-capable it receives pixels directly.
    /// Text-only assistants use the selected visual model as a sequential
    /// on-device bridge when Send is tapped, so image-only turns work without
    /// exposing a noisy OCR dump in the composer.
    private func handlePickedPhoto(_ picked: PickedPhoto) {
        DispatchQueue.main.async {
            ToolBridge.shared.lastImage = picked.image
            if let jpeg = Self.makeThumbnailJPEG(picked.image) {
                // Multi-image: add to thumbnails array instead of replacing.
                // First image also populates pendingImageThumbnail for backward compat.
                if self.pendingImageThumbnail == nil {
                    self.pendingImageThumbnail = jpeg
                }
                self.pendingImageThumbnails.append(
                    ChatMessage.ImageAttachment(
                        data: jpeg,
                        caption: picked.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                )
            }
            self.inputFocused = true
            HapticManager.impact(.light)
        }
    }

    /// Down-samples a UIImage to a ~480-pt-long-edge JPEG so the
    /// thumbnail kept on every chat message stays well under 100 KB.
    /// Returns nil only if the image is degenerate (zero size); the
    /// caller skips the attachment in that case.
    private static func makeThumbnailJPEG(_ image: UIImage) -> Data? {
        let maxEdge: CGFloat = 480
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1.0, maxEdge / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.75)
    }

    /// Card slash commands: `/diagram /flowchart /mindmap /graph /chart
    /// /table /timeline /checklist /compare /steps` force a card reply for
    /// the request that follows. A deterministic trigger beats keyword-level
    /// instruction gating for small on-device models that still waver.
    /// Deliberately excludes every other slash command (/mac …).
    static func cardSlashCommand(in text: String) -> (command: String, kind: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let token = trimmed.dropFirst().prefix(while: { !$0.isWhitespace && $0 != "/" }).lowercased()
        let kind: String
        switch token {
        case "diagram", "flowchart", "mindmap": kind = "diagram"
        case "graph", "chart", "bar", "line":   kind = "chart"
        case "table":      kind = "table"
        case "timeline":   kind = "timeline"
        case "checklist":  kind = "checklist"
        case "compare":    kind = "compare"
        case "steps":      kind = "steps"
        default: return nil
        }
        return (String(token), kind)
    }

    struct MCPSlashMatch: Equatable {
        let command: String
        let serverName: String
        let serverSlug: String
        let tool: RegisteredMCPTool?
        let prompt: String
    }

    /// Parses `/<slug>:<tool> …`, `/<alias> …`, or `/<slug> …` for currently
    /// connected MCP tools. Returns `nil` for built-in card/Mac slash commands
    /// and unknown tokens. All invocations still go through the normal MCP
    /// approval and safety gates.
    static func mcpSlashCommand(
        in text: String,
        tools: [RegisteredMCPTool] = ToolRegistry.shared.activeMCPTools,
        serverSlugsByID: [UUID: String] = [:]
    ) -> MCPSlashMatch? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !tools.isEmpty else { return nil }
        let afterSlash = trimmed.dropFirst()
        let token = String(afterSlash.prefix(while: { !$0.isWhitespace }))
        guard !token.isEmpty else { return nil }
        let lowered = token.lowercased()
        let rest = String(afterSlash.dropFirst(token.count)).trimmingCharacters(in: .whitespacesAndNewlines)

        // Never hijack built-in card commands or /mac.
        let builtIns: Set<String> = [
            "diagram", "flowchart", "mindmap", "graph", "chart", "bar", "line",
            "table", "timeline", "checklist", "compare", "steps", "mac"
        ]
        if builtIns.contains(lowered) { return nil }

        let active = tools.filter { !$0.rugPulled }
        func slug(for tool: RegisteredMCPTool) -> String {
            serverSlugsByID[tool.serverID] ?? MCPNamespace.slugify(tool.serverName, maxLength: 18)
        }

        // 1. Exact tool match: /<slug>:<originalName> or /<alias>
        for tool in active {
            let s = slug(for: tool)
            let qualified = "\(s):\(tool.originalName)".lowercased()
            if lowered == qualified || lowered == tool.alias.lowercased() {
                return MCPSlashMatch(
                    command: "/\(token)",
                    serverName: tool.serverName,
                    serverSlug: s,
                    tool: tool,
                    prompt: rest
                )
            }
        }

        // 2. Server match: /<slug>
        if let first = active.first(where: { slug(for: $0).lowercased() == lowered }) {
            let s = slug(for: first)
            return MCPSlashMatch(
                command: "/\(token)",
                serverName: first.serverName,
                serverSlug: s,
                tool: nil,
                prompt: rest
            )
        }

        return nil
    }

    private func sendMessage() {
        userAbortedToolTurn = false
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Image-only sends work for both native multimodal models and text
        // models bridged through the selected on-device visual model.
        let imageOnlySend = trimmed.isEmpty
            && (!pendingImageThumbnails.isEmpty || pendingImageThumbnail != nil)
        let fileOnlySend = trimmed.isEmpty && !pendingAttachments.isEmpty
        guard !trimmed.isEmpty || imageOnlySend || fileOnlySend else { return }
        let text: String
        if imageOnlySend {
            text = "What's in this image? Describe it in detail."
        } else if fileOnlySend {
            text = "Review the attached file."
        } else {
            text = trimmed
        }
        inputText = ""
        inputFocused = false
        KeyboardDismiss.now()
        HapticManager.messageSent()

        let hasPendingImages = !pendingImageThumbnails.isEmpty || pendingImageThumbnail != nil
        if hasPendingImages {
            let route = VisionRoutingPolicy.chatImageRoute(
                isVisionChatCapable: assistant.isVisionChatCapable,
                isLocalDownloaded: assistant.activeExecutionLocation == .localDownloaded,
                isResident: assistant.isSelectedLocalModelResident,
                activeModelSupportsVision: assistant.activeModelSupportsVision
            )
            switch route {
            case .nativeActiveModel:
                break
            case .loadActiveModelFirst:
                isPreparingImageContext = true
                Task { await loadVisionAssistantOrGround(displayText: text) }
                return
            case .externalGrounding:
                isPreparingImageContext = true
                ToastCenter.shared.info(
                    "Analyzing image on device",
                    detail: "The visual model will hand its description to \(assistant.activeDisplayName)."
                )
                Task { await sendWithVisualGrounding(displayText: text) }
                return
            }
        }

        // Web Tool decision happens BEFORE we start generation. If the user's
        // settings (off / askEveryTime / alwaysAllow) route to web sources,
        // we either prompt for permission or kick off the fetch immediately.
        let decision = WebToolService.shared.decide(for: text)
        switch decision {
        case .requiresPermission(let reason, let payload):
            pendingWebPermission = .init(reason: reason, payload: payload,
                                          originalText: text)
            return   // user will hit a button in WebPermissionSheet
        case .webRecommended(_, let query):
            Task { await runWithWebTool(payload: .query(query), originalText: text) }
            return
        case .directURL(let url):
            Task { await runWithWebTool(payload: .url(url), originalText: text) }
            return
        case .noWebNeeded, .blocked:
            break   // fall through to offline path
        }

        let slugMap = Dictionary(uniqueKeysWithValues: mcpManager.servers.map { ($0.id, $0.slug) })
        let mcpCommand = Self.mcpSlashCommand(in: text, serverSlugsByID: slugMap)
        sendOffline(text: text, cardCommand: Self.cardSlashCommand(in: text), mcpCommand: mcpCommand)
    }

    /// Pure offline send (no web context). `cardCommand` is set when the
    /// user invoked a card slash command — it rides as a hard directive on
    /// the model-visible turn, while the displayed text stays untouched.
    private func sendOffline(text: String, visualContext: String? = nil,
                             cardCommand: (command: String, kind: String)? = nil,
                             mcpCommand: MCPSlashMatch? = nil) {
        userAbortedToolTurn = false
        let attachments = pendingAttachments
        let attachmentBlock = FileAttachmentService.renderForPrompt(attachments)
        // On-device RAG: pull the most relevant excerpts from the Knowledge
        // Base for THIS query (cosine over locally-embedded chunks, nothing
        // leaves the device). nil when the KB is disabled/empty or nothing is
        // relevant — in which case behaviour is unchanged.
        let kb = KnowledgeBaseService.shared.contextBlock(for: text)

        if messages.isEmpty {
            // System prompt = persona + memory facts (scoped to persona) + tool instructions
            let persona = PersonaStore.shared.active
            var prompt = persona.systemPrompt
            prompt += "\n\n" + CodingAssistantService.groundingPrompt
            prompt += "\n\n" + CodingAssistantService.responseFormattingPrompt
            let memory = MemoryStore.shared.contextBlock(forPersonaID: persona.id)
            if !memory.isEmpty { prompt += "\n\n" + memory }
            if AppSettings.shared.toolsEnabled {
                prompt += ToolPromptBuilder.systemPromptAddendum(
                    includeMCP: true,
                    inputBudgetTokens: assistant.currentInputBudget
                )
            }
            if !attachments.isEmpty {
                prompt += FileAttachmentService.systemPromptAddendum
            }
            if kb != nil {
                prompt += "\n\nYou have a Knowledge Base of the user's own files. When excerpts are provided in a turn, ground your answer in them and cite the [source]."
            }
            messages.append(ChatMessage(role: .system, content: prompt))
        } else if !attachments.isEmpty {
            // Append a system note before the user turn so the model picks
            // up on the attachment convention even mid-conversation.
            messages.append(ChatMessage(
                role: .system,
                content: FileAttachmentService.systemPromptAddendum
            ))
        }
        // Display message: bare user text. The LLM sees the same chat history
        // but with the attachment block prepended to JUST the latest turn —
        // we build that snapshot below and pass it through `streamAssistantReply`.
        let pendingImage = pendingImageThumbnail
        let pendingImages = pendingImageThumbnails
        let imageAttachments: [ChatMessage.ImageAttachment] = {
            var imgs = pendingImages
            if imgs.isEmpty, let pi = pendingImage {
                imgs.insert(ChatMessage.ImageAttachment(data: pi, caption: nil), at: 0)
            }
            return imgs
        }()
        pendingImageThumbnail = nil
        pendingImageThumbnails = []
        messages.append(ChatMessage(
            role: .user,
            content: text,
            imageThumbnailData: pendingImage,
            imageThumbnails: imageAttachments
        ))

        let assistantMsg = assistantStreamingMessage()
        messages.append(assistantMsg)
        let msgID = assistantMsg.id
        beginFollowingConversationTurn()

        // Keep grounding on the user turn itself. `content` remains the small
        // bubble text while `modelContent` survives follow-ups and persistence.
        if let lastUserIdx = messages.lastIndex(where: { $0.role == .user }) {
            var prefix = ""
            if let cardCommand {
                // A worked example rides ON the turn: small models copy a
                // pattern placed next to their generation point far more
                // reliably than they follow rules summarized in the system
                // prompt (observed on Nemotron 2B, which wrote 1-node
                // diagrams from rules alone).
                let example: String
                switch cardCommand.kind {
                case "diagram":
                    example = "{\"type\":\"diagram\",\"kind\":\"flow\",\"title\":\"…\",\"nodes\":[{\"id\":\"a\",\"label\":\"First step\"},{\"id\":\"b\",\"label\":\"Second step\"},{\"id\":\"c\",\"label\":\"Decision\",\"shape\":\"decision\"},{\"id\":\"d\",\"label\":\"Done\",\"shape\":\"terminal\"}],\"edges\":[[\"a\",\"b\"],[\"b\",\"c\"],[\"c\",\"d\",\"yes\"]]}"
                case "chart":
                    example = "{\"type\":\"chart\",\"kind\":\"bar\",\"title\":\"…\",\"unit\":\"units\",\"points\":[[\"Step 1\",4],[\"Step 2\",7],[\"Step 3\",5],[\"Step 4\",9]]}"
                case "table":
                    example = "{\"type\":\"table\",\"title\":\"…\",\"columns\":[\"Name\",\"Detail\"],\"rows\":[[\"First\",\"…\"],[\"Second\",\"…\"],[\"Third\",\"…\"]]}"
                case "checklist":
                    example = "{\"type\":\"checklist\",\"title\":\"…\",\"items\":[\"First\",\"Second\",\"Third\"]}"
                case "compare":
                    example = "{\"type\":\"compare\",\"title\":\"…\",\"left\":{\"label\":\"Option A\",\"points\":[\"…\",\"…\"]},\"right\":{\"label\":\"Option B\",\"points\":[\"…\",\"…\"]}}"
                case "timeline":
                    example = "{\"type\":\"timeline\",\"title\":\"…\",\"items\":[[\"When\",\"What\"],[\"When\",\"What\"]]}"
                case "steps":
                    example = "{\"type\":\"steps\",\"title\":\"…\",\"items\":[\"First\",\"Second\",\"Third\"]}"
                default:
                    example = ""
                }
                let exampleLine = example.isEmpty
                    ? ""
                    : " Fill it in for this exact request, with 4-5 items (a diagram: 4-5 nodes connected by edges). The shape, to copy:\n\n```cards\n\(example)\n```\n\n"
                prefix += """
                [CARDS DIRECTIVE] /\(cardCommand.command): the user explicitly requested a \(cardCommand.kind) card. Answer ONLY with a fenced code block tagged cards containing that component's JSON.\(exampleLine)At most one short sentence before the block. Never say you cannot draw and never describe the structure in words instead of writing the block.

                """
            }
            if let mcpCommand {
                if let tool = mcpCommand.tool {
                    let safeParams = ToolPromptBuilder.sanitizeParametersJSON(tool.parametersJSON)
                    prefix += """
                    [MCP SLASH COMMAND] \(mcpCommand.command): the user explicitly asked to invoke the MCP tool `\(tool.alias)` (\(tool.originalName) on \(tool.serverName)). Parameters schema: \(safeParams). Emit the tool call now with appropriate arguments; the app will ask the user for approval when required.

                    """
                } else {
                    prefix += """
                    [MCP SLASH COMMAND] \(mcpCommand.command): the user explicitly asked to use the connected MCP server "\(mcpCommand.serverName)" (tools prefixed `mcp_\(mcpCommand.serverSlug)_`). Choose and emit the best matching tool call now; the app will ask the user for approval when required.

                    """
                }
            } else if AppSettings.shared.toolsEnabled {
                prefix += ToolPromptBuilder.turnSchemaHints(
                    for: ToolRegistry.shared.activeMCPTools,
                    query: text,
                    inputBudgetTokens: assistant.currentInputBudget
                )
            }
            if let kb { prefix += kb.block + "\n\n" }
            if !attachmentBlock.isEmpty { prefix += attachmentBlock + "\n" }
            if let visualContext, !visualContext.isEmpty {
                prefix += """
                [ON-DEVICE IMAGE ANALYSIS]
                \(visualContext)
                [END IMAGE ANALYSIS]

                """
            }
            if !prefix.isEmpty {
                messages[lastUserIdx].modelContent = "\(prefix)\(text)"
            }
        }
        checkpointConversation()
        let llmMessages = messages.filter { $0.id != msgID }
        // Files are one-shot — clear after handing them to the model.
        if !attachments.isEmpty { pendingAttachments.removeAll() }

        // Coalesce token mutations onto the main actor explicitly. Using
        // Task { @MainActor } (not DispatchQueue.main.async) lets the runtime
        // batch updates with the SwiftUI render loop — fewer redraws, less
        // chance of mutating a stale view struct.
        let tempOverride = nextSendTemperature
        let topPOverride = nextSendTopP
        let samplerCfg = buildSamplerConfig()
        let useJSON = nextSendJSONMode
        let useLogprobs = nextSendCollectLogprobs
        nextSendTemperature = nil
        nextSendTopP = nil
        nextSendTopK = nil
        nextSendRepetitionPenalty = nil
        nextSendSeed = nil
        nextSendJSONMode = false
        nextSendCollectLogprobs = false
        let runtimeMessages = preparedRuntimeContext(llmMessages)

        // Wrap the generate kickoff in a small inline helper so the
        // `/mac` async-augment path can call it with a rewritten
        // message list without duplicating the closure bodies.
        let startGenerate: @MainActor ([ChatMessage]) -> Void = { finalMessages in
            // Bind the optional logprob hook to a typed local first — a
            // `closure : nil` ternary can't be type-inferred inline inside a
            // multi-closure call. Logprobs aren't available from this MLX
            // build, so the handler is a no-op kept for a future backend.
            let logprobHandler: (@Sendable (TokenLogprob) -> Void)?
            if useLogprobs {
                logprobHandler = { _ in }
            } else {
                logprobHandler = nil
            }
            self.assistant.generate(
                messages: finalMessages,
                temperatureOverride: tempOverride,
                topPOverride: topPOverride,
                samplerConfig: samplerCfg,
                jsonMode: useJSON,
                collectLogprobs: useLogprobs,
                onToken: { token in
                    Task { @MainActor in
                        if let idx = self.messages.firstIndex(where: { $0.id == msgID }) {
                            self.messages[idx].content += token
                            self.stopAfterCompleteToolCallIfNeeded(messageID: msgID)
                        }
                    }
                },
                onLogprobToken: logprobHandler,
                onComplete: { rate in
                    Task { @MainActor in
                        if let idx = self.messages.firstIndex(where: { $0.id == msgID }) {
                            if visualContext != nil,
                               self.messages[idx].content
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                               self.recoverEmptyVisualReplyIfNeeded(
                                messageID: msgID,
                                contextMessages: finalMessages
                               ) {
                                return
                            }
                            self.messages[idx].isStreaming = false
                            self.messages[idx].isJSONMode = useJSON
                            self.recordGenerationMetrics(
                                messageID: msgID,
                                tokensPerSecond: rate
                            )
                        }
                        let streamedCall = self.detectedStreamingToolCalls.removeValue(
                            forKey: msgID
                        )
                        let toolCall = AppSettings.shared.toolsEnabled
                            ? streamedCall ?? self.messages
                                .first(where: { $0.id == msgID })
                                .flatMap({ ToolRunner.extractCall(
                                from: $0.content,
                                reasoningPrefilled: self.assistant.promptOpensReasoning()
                            ) })
                            : nil
                        if let call = toolCall {
                            // Tool protocol JSON is transport, not an answer.
                            // Remove it from the visible transcript and replace
                            // it with the eventual natural-language synthesis.
                            self.messages.removeAll { $0.id == msgID }
                            self.persistCurrentConversation()
                            await self.executeToolCallAndFollowUp(call)
                            return
                        }
                        if self.recoverUnfinishedReasoningIfNeeded(
                            messageID: msgID,
                            contextMessages: finalMessages
                        ) {
                            return
                        }
                        self.persistCurrentConversation()
                        HapticManager.analysisComplete()
                    }
                }
            )
        }

        // `/mac` prefix → fetch Mac desktop context async, prepend
        // to the LLM-bound user turn, then generate. The non-`/mac`
        // path stays bit-for-bit identical to before — no async hop,
        // no extra latency. Mac context fetch failure quietly falls
        // through to the un-augmented prompt (just with the `/mac`
        // token stripped) so chat keeps working when the Mac is off.
        if BridgeAgentMode.shared.isMacCommand(text) {
            Task { @MainActor in
                let augmented = await BridgeAgentMode.shared.augmented(
                    messages: runtimeMessages,
                    userText: text
                )
                startGenerate(augmented)
            }
        } else {
            startGenerate(runtimeMessages)
        }
    }

    /// Runs a tool call, appends the result as a user message, and asks
    /// the assistant for a follow-up synthesis. Keeps the loop bounded to
    /// one tool call per send to avoid runaway chains.
    /// Hard cap on chained tool calls within one user turn — stops a model
    /// that loops on tools from running forever.
    private static let maxToolDepth = 5

    private func executeToolCallAndFollowUp(_ call: ToolCall, depth: Int = 0) async {
        guard AssistantActivity.shouldFollowUpAfterTool(aborted: userAbortedToolTurn) else { return }
        pendingToolCall = call
        // "Write a website" needs no search, however the model reads it. Skip
        // before the consent sheet; the reply then runs without tools.
        if call.name == "web_search",
           let request = AssistantActivity.latestUserRequest(messages),
           AssistantActivity.isOfflineAuthoringRequest(request) {
            lastWebCitations = []
            feedToolResultAndFollowUp(name: "web_search",
                                      result: AssistantActivity.skippedToolResult,
                                      depth: depth)
            return
        }
        // Likewise "an HTML page with a pastel background" gets drawn instead
        // of written. Skip the image unless the user asked for a picture.
        if call.name == "generate_image",
           let request = AssistantActivity.latestUserRequest(messages),
           AssistantActivity.isCodeRequestWithoutImage(request) {
            feedToolResultAndFollowUp(name: "generate_image",
                                      result: AssistantActivity.skippedToolResult,
                                      depth: depth)
            return
        }
        // Web access is consent-gated. When the model asks to search and the
        // user's mode is "ask every time", ToolRunner.runWebSearch would just
        // hard-fail (it can't pop UI from inside the runner). Intercept here
        // and route through the same permission sheet the pre-send path uses,
        // so the model CAN use the web — with the user's explicit OK. Always-
        // allow runs through the same web service here so citations are kept;
        // off returns a clear error without touching the network.
        if call.name == "web_search",
           let q = (call.args["query"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
           !q.isEmpty {
            let payload = webPayload(from: q)
            switch WebToolService.shared.settings.effectiveAccessMode {
            case .askEveryTime:
                pendingToolWeb = ToolWebApproval(query: q, payload: payload, depth: depth)
                return   // resumed by the sheet's buttons
            case .alwaysAllow:
                // Private local context (calendar, knowledge base, local files,
                // images, or /mac context) must not be exfiltrated via an
                // automatic outbound search after indirect prompt injection;
                // require explicit per-request approval when tainted.
                let hasPrivateContext = AssistantActivity.hasTaintedOrPrivateContext(
                    messages,
                    hasPendingAttachments: !pendingAttachments.isEmpty
                )
                if hasPrivateContext {
                    pendingToolWeb = ToolWebApproval(query: q, payload: payload, depth: depth)
                    return
                }
                await runToolWebAndFollowUp(query: q, payload: payload, depth: depth)
                return
            case .off:
                lastWebCitations = []
                feedToolResultAndFollowUp(
                    name: "web_search",
                    result: "Error: Web access is turned off in Settings -> Models & AI.",
                    depth: depth
                )
                return
            }
        }
        if let mcpInfo = ToolRegistry.shared.mcpInfo(forAlias: call.name) {
            let isTainted = AssistantActivity.hasTaintedOrPrivateContext(
                messages,
                hasPendingAttachments: !pendingAttachments.isEmpty
            )
            let serverConfig = mcpManager.server(for: mcpInfo.serverID)
            let autoAllowed = mcpManager.settings.hasAcceptedPrivacyDisclosure
                && serverConfig?.approvalPolicy == .allowReadOnly
                && !mcpInfo.rugPulled
                && mcpInfo.annotations?.readOnlyHint == true
                && mcpInfo.annotations?.destructiveHint != true
                && mcpInfo.annotations?.openWorldHint == false
                && !isTainted
            if autoAllowed {
                runMCPToolAndFollowUp(call: call, info: mcpInfo, depth: depth)
                return
            }
            let argsSummary = Self.formatMCPArgumentsSummary(call.args)
            pendingToolMCP = ToolMCPApproval(
                call: call,
                info: mcpInfo,
                argumentsSummary: argsSummary,
                isTainted: isTainted,
                depth: depth
            )
            return
        }
        if PersonalDataTool.names.contains(call.name) {
            do {
                pendingToolPersonal = ToolPersonalApproval(name: call.name, action: try PersonalDataTool.parse(call), depth: depth)
            } catch let invalid as PersonalDataTool.Invalid {
                feedToolResultAndFollowUp(name: call.name, result: invalid.message, depth: depth)
            } catch {}
            return   // resumed by the approval card
        }
        if call.name == "file_read" {
            // "Create an index.html" has nothing to read: answer with the code.
            if let request = AssistantActivity.latestUserRequest(messages),
               AssistantActivity.isAuthoringRequestWithoutFile(request) {
                feedToolResultAndFollowUp(name: "file_read",
                                          result: AssistantActivity.skippedToolResult,
                                          depth: depth)
                return
            }
            let prompt = ((call.args["prompt"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines))
            pendingToolFile = ToolFileRequest(
                prompt: (prompt?.isEmpty == false) ? prompt! : "Pick a file to share with the assistant.",
                depth: depth
            )
            return
        }

        runningToolName = call.name
        let result = await ToolRunner.run(call)
        runningToolName = nil
        if call.name == "describe_image",
           assistant.activeExecutionLocation == .localDownloaded,
           !assistant.isSelectedLocalModelResident {
            await assistant.load(reselectFromSettings: false)
        }
        guard result != ToolRunner.cancelledWebResult else { return }
        if call.name == "web_search" {
            lastWebCitations = []
        }
        // generate_image is fire-and-forget — the diffusion result lands on
        // ImageGenerationService asynchronously. Start a waiter that drops the
        // finished image into the chat inline.
        if call.name == "generate_image", result.hasPrefix("Started generating") {
            appendGeneratedImageWhenReady(prompt: (call.args["prompt"] as? String) ?? "")
            // Diffusion unloads the assistant at once, so a synthesis turn would
            // be cancelled and leave the request unanswered — the model then
            // re-calls generate_image on the next prompt. The image message
            // answers the turn instead.
            feedToolResultAndFollowUp(name: call.name, result: result, depth: depth, followUp: false)
            return
        }
        feedToolResultAndFollowUp(name: call.name, result: result, depth: depth)
    }

    private func runPersonalToolAndFollowUp(_ req: ToolPersonalApproval) async {
        runningToolName = req.name
        let result = await PersonalDataTool.run(req.action)
        runningToolName = nil
        feedToolResultAndFollowUp(name: req.name, result: result, depth: req.depth)
    }

    private static func formatMCPArgumentsSummary(_ args: [String: Any]) -> String {
        guard !args.isEmpty,
              JSONSerialization.isValidJSONObject(args),
              let data = try? JSONSerialization.data(withJSONObject: args, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        let raw = String(decoding: data, as: UTF8.self)
        let limit = 1_500
        guard raw.count > limit else { return raw }
        return String(raw.prefix(limit)) + "\n… (+\(raw.count - limit) chars)"
    }

    private func runMCPToolAndFollowUp(call: ToolCall, info: RegisteredMCPTool, depth: Int) {
        activeMCPToolTask?.cancel()
        let runID = UUID()
        let conversationID = currentConversationID
        activeMCPToolRunID = runID
        runningToolName = call.name
        mcpToolProgress = nil
        activeMCPToolTask = Task { @MainActor in
            let outcome = await mcpManager.callTool(
                serverID: info.serverID,
                originalToolName: info.originalName,
                expectedPinnedHash: info.pinnedHash.isEmpty ? nil : info.pinnedHash,
                arguments: call.args
            ) { progress in
                guard self.activeMCPToolRunID == runID else { return }
                self.mcpToolProgress = progress
            }
            guard self.activeMCPToolRunID == runID else { return }
            self.activeMCPToolTask = nil
            self.activeMCPToolRunID = nil
            self.mcpToolProgress = nil
            self.runningToolName = nil
            guard !Task.isCancelled,
                  self.currentConversationID == conversationID,
                  UIApplication.shared.applicationState != .background,
                  AssistantActivity.shouldFollowUpAfterTool(aborted: self.userAbortedToolTurn) else {
                return
            }
            self.feedToolResultAndFollowUp(name: call.name, result: outcome.text, depth: depth)
        }
    }

    /// Polls `ImageGenerationService` (bounded) for the image produced by a
    /// `generate_image` tool call and appends it to the conversation as an
    /// assistant image message, so the result is visible inline rather than
    /// only in the Image tab. A failure or cancel appends a short notice, then
    /// the assistant model is reloaded. The image lands in the conversation that asked for it, however long the
    /// image model takes to load. A 3-minute cap used to drop it: SDXL Turbo
    /// can take longer.
    private func appendGeneratedImageWhenReady(prompt: String) {
        let service = ImageGenerationService.shared
        guard let conversationID = currentConversationID else { return }
        let baseline = service.image   // any image already present, for identity diff
        Task { @MainActor in
            // Generation ends in a result, a failure or a cancellation.
            while service.isRunning {
                try? await Task.sleep(nanoseconds: 400_000_000)   // 0.4s
            }
            // This message is the assistant's answer to the tool turn, so the
            // model sees the request as done (see executeToolCallAndFollowUp).
            let message: ChatMessage
            if let img = service.image, img !== baseline,
               let data = Self.makeThumbnailJPEG(img) {
                message = ChatMessage(role: .assistant, content: "",
                                      modelContent: "I generated the image for: \"\(prompt)\".",
                                      imageThumbnailData: data)
            } else {
                message = ChatMessage(role: .assistant, content: self.loc.t("Image generation didn't finish."))
            }
            if conversationID == self.currentConversationID {
                self.messages.append(message)
                self.persistCurrentConversation()
            } else {
                self.store.update(id: conversationID, messages: self.store.messages(for: conversationID) + [message])
            }
            // Diffusion unloaded the assistant to fit its weights. Reload the
            // conversation's model (success, failure or cancel) so chat resumes.
            await self.ensureModelReady()
        }
    }

    /// Runs a consented web_search (bypassing the runner's mode gate, since
    /// the user just approved it in the sheet) and continues the follow-up.
    private func runToolWebAndFollowUp(query: String, payload: QueryOrURL, depth: Int) async {
        guard AssistantActivity.shouldFollowUpAfterTool(aborted: userAbortedToolTurn) else {
            runningToolName = nil
            return
        }
        runningToolName = "web_search"
        let result = await WebToolService.shared.runWebTool(
            for: payload, originalMessage: query
        )
        runningToolName = nil
        let block: String
        switch result {
        case .success(let pkg):
            lastWebCitations = pkg.citations
            block = pkg.renderedBlock.isEmpty
                ? "Web search returned no usable content."
                : pkg.renderedBlock
        case .failure(.cancelled):
            return
        case .failure(let err):
            lastWebCitations = []
            block = "Web search failed: \(err.localizedDescription)"
        }
        // Carry the captured depth so a model looping via the consent path
        // still hits the maxToolDepth cap instead of restarting the counter.
        feedToolResultAndFollowUp(name: "web_search", result: block, depth: depth)
    }

    /// User declined the web_search consent — feed an offline-only result so
    /// the model still produces an answer instead of stalling on the tool block.
    private func declineToolWebAndFollowUp(depth: Int) {
        lastWebCitations = []
        feedToolResultAndFollowUp(
            name: "web_search",
            result: "The user declined web access for this request. Answer using your existing knowledge and note any uncertainty.",
            depth: depth
        )
    }

    /// A cross-model image handoff gets one bounded retry when the text model
    /// immediately emits EOS. This is intentionally limited to visually
    /// grounded turns and to one retry per message so a broken model can never
    /// enter a generation loop or leave a permanent empty bubble.
    @MainActor
    private func recoverEmptyVisualReplyIfNeeded(
        messageID: UUID,
        contextMessages: [ChatMessage]
    ) -> Bool {
        guard !emptyVisualRecoveryMessageIDs.contains(messageID),
              let idx = messages.firstIndex(where: { $0.id == messageID })
        else { return false }

        emptyVisualRecoveryMessageIDs.insert(messageID)
        messages[idx].isStreaming = true
        Diagnostics.shared.notice(
            "empty visual handoff response · retrying without thinking",
            category: "assistant"
        )

        var recoveryContext = contextMessages
        recoveryContext.append(ChatMessage(
            role: .user,
            content: """
            Answer the latest image question now using the on-device image analysis already provided. Give a direct, useful answer. Do not return an empty response.
            """
        ))

        assistant.generate(
            messages: recoveryContext,
            maxTokensOverride: 768,
            temperatureOverride: 0.2,
            topPOverride: 0.9,
            forceNoThinking: true,
            onToken: { token in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == messageID }) {
                        self.messages[idx].content += token
                    }
                }
            },
            onComplete: { rate in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == messageID }) {
                        if self.messages[idx].content
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.messages[idx].content = """
                            I analyzed the image, but this text model did not produce an answer. Please tap Regenerate or try a different assistant model.
                            """
                        }
                        self.messages[idx].isStreaming = false
                        self.recordGenerationMetrics(
                            messageID: messageID,
                            tokensPerSecond: rate
                        )
                    }
                    self.persistCurrentConversation()
                    HapticManager.analysisComplete()
                }
            }
        )
        return true
    }

    /// Appends a `tool_result` block as a user turn and asks the model for the
    /// natural-language follow-up. Shared by every tool path.
    private func feedToolResultAndFollowUp(name: String, result: String, depth: Int = 0, followUp: Bool = true) {
        runningToolName = nil
        let resultBlock = ToolRunner.resultBlock(name: name, result: result)
        var resultMessage = ChatMessage(role: .user, content: resultBlock)
        if let call = pendingToolCall, call.name == name {
            resultMessage.toolCallJSON = call.json
        }
        pendingToolCall = nil
        messages.append(resultMessage)
        guard followUp,
              UIApplication.shared.applicationState != .background,
              AssistantActivity.shouldFollowUpAfterTool(aborted: userAbortedToolTurn) else {
            persistCurrentConversation()
            return
        }

        let followUpMsg = assistantStreamingMessage()
        messages.append(followUpMsg)
        let followID = followUpMsg.id
        let validCitations: Set<Int> = name == "web_search"
            ? Set(lastWebCitations.map(\.index))
            : []
        // After a declined tool the rest of the turn answers without tools.
        let declined = AssistantActivity.userDeclinedToolThisTurn(messages)
        let followUpContext = preparedRuntimeContext(toolFollowUpContext(
            name: name,
            result: result,
            resultMessageID: resultMessage.id,
            followID: followID
        )).map { message -> ChatMessage in
            guard declined, message.role == .system else { return message }
            var withoutTools = message
            withoutTools.content = ToolRunner.removingSystemPromptAddendum(from: message.content)
            return withoutTools
        }

        assistant.generate(
            messages: followUpContext,
            onToken: { token in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == followID }) {
                        self.messages[idx].content += token
                        self.stopAfterCompleteToolCallIfNeeded(messageID: followID)
                    }
                }
            },
            onComplete: { rate in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == followID }) {
                        self.messages[idx].isStreaming = false
                        self.recordGenerationMetrics(
                            messageID: followID,
                            tokensPerSecond: rate
                        )
                    }
                    let streamedCall = self.detectedStreamingToolCalls.removeValue(
                        forKey: followID
                    )
                    let nextCall = AppSettings.shared.toolsEnabled && !declined && depth + 1 < Self.maxToolDepth
                        ? streamedCall ?? self.messages
                            .first(where: { $0.id == followID })
                            .flatMap({ ToolRunner.extractCall(
                                from: $0.content,
                                reasoningPrefilled: self.assistant.promptOpensReasoning()
                            ) })
                        : nil
                    if let next = nextCall {
                        self.messages.removeAll { $0.id == followID }
                        self.persistCurrentConversation()
                        await self.executeToolCallAndFollowUp(next, depth: depth + 1)
                        return
                    }
                    if self.recoverUnfinishedReasoningIfNeeded(
                        messageID: followID,
                        contextMessages: followUpContext,
                        validCitations: validCitations
                    ) {
                        return
                    }
                    if let idx = self.messages.firstIndex(where: { $0.id == followID }),
                       !validCitations.isEmpty {
                        let final = WebToolPromptBuilder.finalizedAnswer(
                            self.messages[idx].content, validIndices: validCitations
                        )
                        self.lastUsedCitedIndices = final.shownIndices
                        self.messages[idx].content = final.answer
                    }
                    // Multi-step agent loop: if the model asked for ANOTHER
                    // tool in its follow-up, run it too — up to maxToolDepth —
                    // so it can chain (e.g. knowledge_base → web_search →
                    // answer) instead of being limited to a single tool call.
                    self.persistCurrentConversation()
                }
            }
        )
    }

    /// Keeps the persisted/UI message compact while giving the model the tool
    /// result in a form it can actually read. This matters most for web_search:
    /// JSON is the right storage format, but escaped newlines make fetched page
    /// text much harder for small local models to use.
    private func toolFollowUpContext(
        name: String,
        result: String,
        resultMessageID: UUID,
        followID: UUID
    ) -> [ChatMessage] {
        var context = messages.filter { $0.id != followID }
        if let idx = context.firstIndex(where: { $0.id == resultMessageID }) {
            context[idx].content = ToolRunner.resultForModelContext(name: name, result: result)
        }
        guard name == "web_search" else { return context }

        let hasWebNotice = context.contains { msg in
            msg.role == .system
                && msg.content.contains("WEB TOOL")
                && msg.content.contains("WEB CONTEXT")
        }
        if !hasWebNotice {
            context.append(ChatMessage(role: .system,
                                       content: WebToolPromptBuilder.systemAddition()))
        }
        return context
    }

    /// Treat a bare http(s) URL as a direct fetch; otherwise a search query.
    private func webPayload(from q: String) -> QueryOrURL {
        if let url = URL(string: q),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https",
           url.host != nil {
            return .url(url)
        }
        return .query(q)
    }

    // MARK: - Sampler override status (computed for the toggle pill)

    /// True when either the temperature or top-p override is set. Used
    /// to color the disclosure pill (accent vs muted) so the user can
    /// tell at a glance that the next send will deviate from defaults.
    private var samplerOverrideActive: Bool {
        nextSendTemperature != nil || nextSendTopP != nil
    }

    /// Short label inside the disclosure pill. Either "sampling" (no
    /// override) or "T 0.42 · P 0.85" so the active override values are
    /// visible without expanding the row.
    private var samplerStatusLabel: String {
        guard samplerOverrideActive else { return LocalizationService.shared.t("sampling") }
        var parts: [String] = []
        if let t = nextSendTemperature {
            parts.append(String(format: "T %.2f", t))
        }
        if let p = nextSendTopP {
            parts.append(String(format: "P %.2f", p))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Quick actions

    /// Inject a follow-up prompt that reframes the previous reply. The
    /// chip taps land here; we map the case to a concrete prompt and
    /// dispatch through the existing offline path so all the regular
    /// state machinery (streaming message append, web tool decision,
    /// stop-button toolbar, etc.) keeps working unchanged.
    private func sendQuickAction(_ kind: QuickActionKind) {
        if kind == .continueReply,
           AssistantActivity.continuationMessageIndex(in: messages) != nil {
            continueTruncatedReply()
            return
        }
        let prompt: String = {
            switch kind {
            case .continueReply:
                return "Please continue from where you left off."
            case .shorter:
                return "Rewrite that more concisely. Keep the key points but cut anything redundant."
            case .moreFormal:
                return "Rewrite that in a more formal, professional tone."
            case .explain:
                return "Explain that in simpler terms, as if I were unfamiliar with the topic."
            }
        }()
        HapticManager.impact(.light)
        sendOffline(text: prompt)
    }

    /// A reply that stopped at its token limit mid-answer continues once on
    /// its own, so answers aren't cut at the cap. After that the Continue
    /// button stays available. A user Stop marks the turn interrupted, which
    /// `continuationMessageIndex` refuses.
    @MainActor
    private func autoContinueTruncatedReplyIfNeeded(messageID: UUID) -> Bool {
        guard !autoContinuedMessageIDs.contains(messageID),
              assistant.state == .ready,
              let idx = AssistantActivity.continuationMessageIndex(in: messages),
              messages[idx].id == messageID else { return false }
        autoContinuedMessageIDs.insert(messageID)
        continueTruncatedReply()
        return true
    }

    /// Resume the last truncated assistant turn in the same bubble.
    /// Standard GGUFs keep the native KV when possible; otherwise this
    /// re-prefills an open assistant turn (still no fake "continue" user message).
    private func continueTruncatedReply() {
        guard assistant.state == .ready,
              let idx = AssistantActivity.continuationMessageIndex(in: messages)
        else { return }
        userAbortedToolTurn = false
        activeMCPToolTask?.cancel()
        activeMCPToolTask = nil
        mcpToolProgress = nil
        pendingToolWeb = nil
        pendingToolFile = nil
        pendingToolPersonal = nil
        pendingToolMCP = nil
        showToolFilePicker = false
        runningToolName = nil
        messages[idx].isStreaming = true
        messages[idx].hitTokenLimit = false
        messages[idx].wasInterrupted = false
        let msgID = messages[idx].id
        beginFollowingConversationTurn()
        let context = preparedRuntimeContext(messages)
        HapticManager.impact(.light)
        assistant.generate(
            messages: context,
            resumeTruncatedReply: true,
            onToken: { token in
                Task { @MainActor in
                    if let i = self.messages.firstIndex(where: { $0.id == msgID }) {
                        self.messages[i].content += token
                        self.stopAfterCompleteToolCallIfNeeded(messageID: msgID)
                    }
                }
            },
            onComplete: { rate in
                Task { @MainActor in
                    if let i = self.messages.firstIndex(where: { $0.id == msgID }) {
                        self.messages[i].isStreaming = false
                        self.recordGenerationMetrics(
                            messageID: msgID,
                            tokensPerSecond: rate
                        )
                    }
                    let streamedCall = self.detectedStreamingToolCalls.removeValue(forKey: msgID)
                    let toolCall = AppSettings.shared.toolsEnabled
                        ? streamedCall ?? self.messages
                            .first(where: { $0.id == msgID })
                            .flatMap({ ToolRunner.extractCall(
                                from: $0.content,
                                reasoningPrefilled: self.assistant.promptOpensReasoning()
                            ) })
                        : nil
                    if let call = toolCall {
                        self.messages.removeAll { $0.id == msgID }
                        self.persistCurrentConversation()
                        await self.executeToolCallAndFollowUp(call)
                        return
                    }
                    if self.recoverUnfinishedReasoningIfNeeded(
                        messageID: msgID,
                        contextMessages: context
                    ) {
                        return
                    }
                    self.persistCurrentConversation()
                    HapticManager.analysisComplete()
                }
            }
        )
    }

    // MARK: - Regenerate

    private func regenerateLastResponse() {
        userAbortedToolTurn = false
        activeMCPToolTask?.cancel()
        activeMCPToolTask = nil
        mcpToolProgress = nil
        pendingToolWeb = nil
        pendingToolFile = nil
        pendingToolPersonal = nil
        pendingToolMCP = nil
        showToolFilePicker = false
        runningToolName = nil
        assistant.stopGeneration()
        // Remove all trailing assistant messages to replay from the last user turn.
        while let last = messages.last, last.role == .assistant {
            messages.removeLast()
        }
        guard messages.last?.role == .user else { return }

        let assistantMsg = assistantStreamingMessage()
        messages.append(assistantMsg)
        let msgID = assistantMsg.id
        beginFollowingConversationTurn()
        let regenerateContext = preparedRuntimeContext(
            messages.filter { $0.id != msgID }
        )

        assistant.generate(
            messages: regenerateContext,
            onToken: { token in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == msgID }) {
                        self.messages[idx].content += token
                        self.stopAfterCompleteToolCallIfNeeded(messageID: msgID)
                    }
                }
            },
            onComplete: { rate in
                Task { @MainActor in
                    if let idx = self.messages.firstIndex(where: { $0.id == msgID }) {
                        self.messages[idx].isStreaming = false
                        self.recordGenerationMetrics(
                            messageID: msgID,
                            tokensPerSecond: rate
                        )
                    }
                    let streamedCall = self.detectedStreamingToolCalls.removeValue(forKey: msgID)
                    let toolCall = AppSettings.shared.toolsEnabled
                        ? streamedCall ?? self.messages
                            .first(where: { $0.id == msgID })
                            .flatMap({ ToolRunner.extractCall(
                                from: $0.content,
                                reasoningPrefilled: self.assistant.promptOpensReasoning()
                            ) })
                        : nil
                    if let call = toolCall {
                        self.messages.removeAll { $0.id == msgID }
                        self.persistCurrentConversation()
                        await self.executeToolCallAndFollowUp(call)
                        return
                    }
                    if self.recoverUnfinishedReasoningIfNeeded(
                        messageID: msgID,
                        contextMessages: regenerateContext
                    ) {
                        return
                    }
                    self.persistCurrentConversation()
                    HapticManager.analysisComplete()
                }
            }
        )
    }

    // MARK: - Chat image grounding

    /// Loads an unloaded local vision-capable assistant before deciding whether
    /// external visual grounding is needed. If the model loads with a live
    /// vision runtime, the turn is sent natively without touching SmolVLM2.
    @MainActor
    private func loadVisionAssistantOrGround(displayText: String) async {
        await assistant.load(reselectFromSettings: false)
        if assistant.isVisionChatCapable, assistant.canGenerateSelectedTarget {
            isPreparingImageContext = false
            sendOffline(text: displayText, cardCommand: Self.cardSlashCommand(in: displayText))
            return
        }
        ToastCenter.shared.info(
            "Analyzing image on device",
            detail: "The visual model will hand its description to \(assistant.activeDisplayName)."
        )
        await sendWithVisualGrounding(displayText: displayText)
    }

    /// Gives text-only assistant models (or vision models loaded in bounded
    /// text-only mode due to device memory limits) real image understanding
    /// without keeping two large runtimes resident at once. The local assistant
    /// is drained first so memory admission sees the real headroom for the
    /// visual model, then reloaded after grounding completes.
    @MainActor
    private func sendWithVisualGrounding(displayText: String) async {
        var attachments = pendingImageThumbnails
        if attachments.isEmpty, let data = pendingImageThumbnail {
            attachments = [ChatMessage.ImageAttachment(data: data, caption: nil)]
        }

        // If the active local model itself supports vision yet still reached
        // external grounding, its vision envelope didn't fit on this device —
        // exclude it so grounding doesn't waste time retrying the same repo.
        let excludedRepoID = assistant.activeExecutionLocation == .localDownloaded
            && assistant.activeModelSupportsVision
            ? assistant.activeModel.repoID
            : nil

        // Drain the local chat runtime up front so `availableMemoryForModel`
        // reflects the true headroom available to the grounding VLM instead of
        // rejecting capable 2B–4B VLMs and falling through to SmolVLM2.
        if assistant.activeExecutionLocation == .localDownloaded,
           assistant.isSelectedLocalModelResident {
            await assistant.unloadAndWaitForCleanup()
        }

        let visualPrompt = """
        Analyze this image for another assistant answering the user's request:
        "\(displayText)"
        Describe the important visual details and transcribe all relevant visible text. Be factual and concise.
        """
        var grounded: [String] = []

        for (index, attachment) in attachments.enumerated() {
            guard let image = UIImage(data: attachment.data) else { continue }
            let rawDescription = await describeForChatGrounding(
                image: image,
                prompt: visualPrompt,
                excludedRepoID: excludedRepoID
            )
            let description = ImageGroundingSanitizer.clean(rawDescription)
            if !description.isEmpty {
                grounded.append("Image \(index + 1):\n\(description)")
            } else if let ocr = attachment.caption,
                      !ocr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                grounded.append("Image \(index + 1) visible text:\n\(ocr)")
            }
        }

        // A local assistant load drains whichever visual backend was selected.
        // PCC has no resident weights, so it only refreshes availability.
        // Preserve the conversation's active model: reloading with
        // reselectFromSettings would revert a per-chat LFM3 pick to the
        // saved default (often Qwen2.5-Coder) after image grounding.
        await assistant.load(reselectFromSettings: false)
        guard assistant.canGenerateSelectedTarget else {
            isPreparingImageContext = false
            inputText = displayText
            ToastCenter.shared.error(
                "Couldn't resume the selected assistant",
                detail: "The image remains attached. Check model availability and try again."
            )
            return
        }

        guard !grounded.isEmpty else {
            isPreparingImageContext = false
            inputText = displayText
            let hasReadyVisionModel = !LlamaCppVLMService.discoveredGGUFVLMDirectories().isEmpty
                || ModelDownloadCenter.shared.models.contains { model in
                    model.supportsCategory(.vlm)
                        && !model.isRequired
                        && VisualModelInstallStatus.runStatus(for: model).isReady
                }
            if !hasReadyVisionModel,
               let candidate = ModelDownloadCenter.shared.models.first(where: {
                   $0.sourceRepoID == "LiquidAI/LFM3-VL-2B-GGUF"
                       && VisualModelInstallStatus.runStatus(for: $0) != .ready
               }) {
                visionDownloadPrompt = candidate
                return
            }
            ToastCenter.shared.error(
                "Image analysis unavailable",
                detail: loc.t("Download this model in the Model Center to enable it.")
            )
            return
        }

        isPreparingImageContext = false
        sendOffline(text: displayText, visualContext: grounded.joined(separator: "\n\n"))
    }

    @MainActor
    private func describeForChatGrounding(
        image: UIImage,
        prompt: String,
        excludedRepoID: String? = nil
    ) async -> String {
        let availableBytes = UInt64(max(0, MemoryAdvisor.availableMemoryForModel))
        let ordered = VisionRoutingPolicy.orderedGroundingCandidates(
            candidates: VisionRoutingPolicy.installedCandidates(includeFastVLMDefault: true),
            availableBytes: availableBytes,
            excludedRepoID: excludedRepoID
        )

        for candidate in ordered {
            guard !Task.isCancelled else { return "" }
            let output: String
            if candidate.isFastVLMDefault {
                output = await describeWithVisualSelection(
                    image: image,
                    prompt: prompt,
                    storedSelection: LocalModelRegistry.defaultVisionSelectionID
                )
            } else if candidate.runtime == .llamaCpp {
                output = await describeWithGGUF(
                    repoID: candidate.repoID,
                    image: image,
                    prompt: prompt
                )
            } else {
                output = await describeWithMLX(
                    repoID: candidate.repoID,
                    image: image,
                    prompt: prompt
                )
            }
            guard !Task.isCancelled else { return "" }
            if !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Diagnostics.shared.breadcrumb(
                    "chat image grounded with \(candidate.repoID) (\(candidate.runtime.label))",
                    category: "assistant"
                )
                return output
            }
        }

        return ""
    }

    /// Runs an MLX vision model by canonical repo ID and returns its output.
    @MainActor
    private func describeWithMLX(
        repoID: String,
        image: UIImage,
        prompt: String
    ) async -> String {
        let service = MLXVisionService.shared
        let isReady: Bool
        if case .ready = service.state { isReady = true } else { isReady = false }
        if service.activeRepoID != repoID || !isReady {
            await service.switchTo(repoID: repoID)
        }
        guard service.activeRepoID == repoID, case .ready = service.state else { return "" }
        let accumulator = OSAllocatedUnfairLock(initialState: "")
        return await withCheckedContinuation { continuation in
            service.describe(
                image: image,
                prompt: prompt,
                maxTokens: 320,
                onToken: { token in
                    accumulator.withLock { text in
                        if text.count < 1_800 { text += token }
                    }
                },
                onComplete: { _ in
                    continuation.resume(returning: accumulator.withLock { $0 })
                }
            )
        }
    }

    /// Runs an explicitly discovered GGUF vision pair without relying on the
    /// product catalog/runtime descriptor.
    @MainActor
    private func describeWithGGUF(
        repoID: String,
        image: UIImage,
        prompt: String
    ) async -> String {
        let service = LlamaCppVLMService.shared
        let isReady: Bool
        if case .ready = service.state { isReady = true } else { isReady = false }
        if service.activeRepoID != repoID || !isReady {
            await service.switchTo(repoID: repoID)
        }
        guard service.activeRepoID == repoID, case .ready = service.state else { return "" }
        let accumulator = OSAllocatedUnfairLock(initialState: "")
        return await withCheckedContinuation { continuation in
            service.describe(
                image: image,
                prompt: prompt,
                maxTokens: 320,
                onToken: { token in
                    accumulator.withLock { text in
                        if text.count < 1_800 { text += token }
                    }
                },
                onComplete: { _ in
                    continuation.resume(returning: accumulator.withLock { $0 })
                }
            )
        }
    }

    /// Runs the currently selected visual backend. Returns an empty string
    /// when the backend is unavailable so the caller can try a fallback.
    @MainActor
    private func describeWithVisualSelection(
        image: UIImage,
        prompt: String,
        storedSelection: String
    ) async -> String {
        let selectionID = LocalModelRegistry.storedVisionSelectionID(storedSelection)

        if LocalModelRegistry.isDefaultVisionSelection(selectionID) {
            guard AppSettings.shared.fastVLMEnabled,
                  let pixelBuffer = image.toCVPixelBuffer()
            else { return "" }

            let fastVLM = FastVLMService.shared
            if !fastVLM.componentStatus.canGenerate {
                await fastVLM.load()
            }
            guard fastVLM.componentStatus.canGenerate else { return "" }

            let settings = FastVLMGenerationSettings(
                maxTokens: 320,
                temperature: 0.1,
                topP: 0.9,
                repetitionPenalty: 1.0,
                stopOnEOS: true
            )
            var output = ""
            do {
                for try await chunk in fastVLM.analyze(
                    pixelBuffer: pixelBuffer,
                    task: .answerQuestion(prompt),
                    settings: settings
                ) {
                    output += chunk
                    if output.count >= 1_800 { break }
                }
            } catch {
                Diagnostics.shared.error(
                    "Chat image grounding failed: \(error.localizedDescription)",
                    category: "assistant"
                )
            }
            return output
        }

        let descriptor = LocalModelRegistry.visualDescriptor(
            forStoredSelectionID: storedSelection,
            catalog: ModelDownloadCenter.shared.models
        )
        let runtime = LocalModelRegistry.visionRuntime(
            forStoredSelectionID: storedSelection,
            catalog: ModelDownloadCenter.shared.models
        )
        let repoID = descriptor.repoID
        let accumulator = OSAllocatedUnfairLock(initialState: "")

        if runtime == .llamaCpp {
            let service = LlamaCppVLMService.shared
            if service.activeRepoID != repoID {
                await service.switchTo(repoID: repoID)
            }
            guard case .ready = service.state else { return "" }
            return await withCheckedContinuation { continuation in
                service.describe(
                    image: image,
                    prompt: prompt,
                    maxTokens: 320,
                    onToken: { token in
                        accumulator.withLock { text in
                            if text.count < 1_800 { text += token }
                        }
                    },
                    onComplete: { _ in
                        continuation.resume(returning: accumulator.withLock { $0 })
                    }
                )
            }
        }

        let service = MLXVisionService.shared
        if service.activeRepoID != repoID {
            await service.switchTo(repoID: repoID)
        }
        guard case .ready = service.state else { return "" }
        return await withCheckedContinuation { continuation in
            service.describe(
                image: image,
                prompt: prompt,
                maxTokens: 320,
                onToken: { token in
                    accumulator.withLock { text in
                        if text.count < 1_800 { text += token }
                    }
                },
                onComplete: { _ in
                    continuation.resume(returning: accumulator.withLock { $0 })
                }
            )
        }
    }

    // MARK: - Local VLM description

    private func analyzeImageWithVLM(imageData: Data) {
        guard let uiImage = UIImage(data: imageData) else { return }

        let route = VisionRoutingPolicy.chatImageRoute(
            isVisionChatCapable: assistant.isVisionChatCapable,
            isLocalDownloaded: assistant.activeExecutionLocation == .localDownloaded,
            isResident: assistant.isSelectedLocalModelResident,
            activeModelSupportsVision: assistant.activeModelSupportsVision
        )

        // Add user turn
        let userMsg = ChatMessage(
            role: .user,
            content: "Please describe the attached image.",
            imageThumbnailData: imageData,
            imageThumbnails: [ChatMessage.ImageAttachment(data: imageData, caption: nil)]
        )
        messages.append(userMsg)

        let assistantMsg = assistantStreamingMessage()
        messages.append(assistantMsg)
        let assistantMsgID = assistantMsg.id
        beginFollowingConversationTurn()

        Task { @MainActor in
            if route == .loadActiveModelFirst {
                await assistant.load(reselectFromSettings: false)
            }
            if assistant.isVisionChatCapable, assistant.canGenerateSelectedTarget {
                let context = preparedRuntimeContext(messages.filter { $0.id != assistantMsgID })
                assistant.generate(
                    messages: context,
                    onToken: { token in
                        Task { @MainActor in
                            if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                                self.messages[idx].content += token
                            }
                        }
                    },
                    onComplete: { rate in
                        Task { @MainActor in
                            if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                                self.messages[idx].isStreaming = false
                                self.recordGenerationMetrics(
                                    messageID: assistantMsgID,
                                    tokensPerSecond: rate
                                )
                                self.persistCurrentConversation()
                                HapticManager.analysisComplete()
                            }
                        }
                    },
                    onError: { errMsg in
                        Task { @MainActor in
                            if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                                if self.messages[idx].content.isEmpty {
                                    self.messages[idx].content = errMsg
                                }
                                self.messages[idx].isStreaming = false
                            }
                        }
                    }
                )
                return
            }

            // Active assistant cannot consume images directly — drain it first
            // so `VisionRoutingPolicy` sees real headroom and picks the best
            // fitting non-SmolVLM VLM before falling back to bundled SmolVLM2.
            let excludedRepoID = assistant.activeExecutionLocation == .localDownloaded
                && assistant.activeModelSupportsVision
                ? assistant.activeModel.repoID
                : nil
            if assistant.activeExecutionLocation == .localDownloaded,
               assistant.isSelectedLocalModelResident {
                await assistant.unloadAndWaitForCleanup()
            }

            let availableBytes = UInt64(max(0, MemoryAdvisor.availableMemoryForModel))
            let candidates = VisionRoutingPolicy.orderedGroundingCandidates(
                candidates: VisionRoutingPolicy.installedCandidates(includeFastVLMDefault: false),
                availableBytes: availableBytes,
                excludedRepoID: excludedRepoID
            )
            guard !candidates.isEmpty else {
                if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                    self.messages[idx].content = "No compatible vision model is installed. Download a vision model in Models first."
                    self.messages[idx].isStreaming = false
                }
                ToastCenter.shared.error("No VLM model selected", detail: "Please select a visual model first.")
                return
            }

            for candidate in candidates {
                let shortName = candidate.repoID.components(separatedBy: "/").last ?? candidate.repoID
                if candidate.runtime == .llamaCpp {
                    let llama = LlamaCppVLMService.shared
                    let isReady: Bool
                    if case .ready = llama.state { isReady = true } else { isReady = false }
                    if llama.activeRepoID != candidate.repoID || !isReady {
                        ToastCenter.shared.info("Loading VLM...", detail: "Preparing \(shortName)")
                        await llama.switchTo(repoID: candidate.repoID)
                    }
                    guard llama.activeRepoID == candidate.repoID, case .ready = llama.state else {
                        continue
                    }
                    llama.describe(
                        image: uiImage,
                        prompt: "Describe what's in this image. Be concise.",
                        maxTokens: 256,
                        onToken: { token in
                            Task { @MainActor in
                                if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                                    self.messages[idx].content += token
                                }
                            }
                        },
                        onComplete: { rate in
                            Task { @MainActor in
                                if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                                    self.messages[idx].isStreaming = false
                                    self.recordGenerationMetrics(
                                        messageID: assistantMsgID,
                                        tokensPerSecond: rate
                                    )
                                    self.persistCurrentConversation()
                                    HapticManager.analysisComplete()
                                }
                            }
                        }
                    )
                    return
                } else {
                    let vision = MLXVisionService.shared
                    let isReady: Bool
                    if case .ready = vision.state { isReady = true } else { isReady = false }
                    if vision.activeRepoID != candidate.repoID || !isReady {
                        ToastCenter.shared.info("Loading VLM...", detail: "Preparing \(shortName)")
                        await vision.switchTo(repoID: candidate.repoID)
                    }
                    guard vision.activeRepoID == candidate.repoID, case .ready = vision.state else {
                        continue
                    }
                    vision.describe(
                        image: uiImage,
                        prompt: "Describe what's in this image. Be concise.",
                        maxTokens: 256,
                        onToken: { token in
                            Task { @MainActor in
                                if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                                    self.messages[idx].content += token
                                }
                            }
                        },
                        onComplete: { rate in
                            Task { @MainActor in
                                if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                                    self.messages[idx].isStreaming = false
                                    self.recordGenerationMetrics(
                                        messageID: assistantMsgID,
                                        tokensPerSecond: rate
                                    )
                                    self.persistCurrentConversation()
                                    HapticManager.analysisComplete()
                                }
                            }
                        }
                    )
                    return
                }
            }

            if let idx = self.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                self.messages[idx].content = "Failed to load a compatible vision model."
                self.messages[idx].isStreaming = false
            }
        }
    }

    // MARK: - Context window bar

    @ViewBuilder
    private var contextWindowBar: some View {
        if assistant.estimatedInputTokens > 0 {
            let used = Double(assistant.estimatedInputTokens)
            let total = Double(max(1, assistant.selectedContextWindowTokens))
            let fraction = min(used / total, 1.0)
            GeometryReader { geo in
                Rectangle()
                    .fill(fraction > 0.85 ? T.warn : T.accent.opacity(0.55))
                    .frame(width: geo.size.width * fraction, height: 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .animation(.easeInOut(duration: 0.3), value: fraction)
            }
            .frame(height: 2)
        }
    }

    // MARK: - Loading-banner helpers

    /// Parses a 0–1 progress fraction out of a CodingAssistantService
    /// status message like "Downloading 47%" or "Preparing 8%". Returns
    /// nil when there's no percentage in the string (the opening
    /// "Preparing X…" tick), so the banner can show an indeterminate bar
    /// rather than a misleading 0%.
    private static func percentage(in message: String) -> Double? {
        guard let percentIdx = message.firstIndex(of: "%") else { return nil }
        let prefix = message[..<percentIdx]
        // Walk backward collecting digits.
        var digits = ""
        for ch in prefix.reversed() {
            if ch.isWholeNumber { digits.append(ch) } else if !digits.isEmpty { break }
        }
        digits = String(digits.reversed())
        guard let n = Int(digits), (0...100).contains(n) else { return nil }
        return Double(n) / 100.0
    }

    // MARK: - Model loading

    private func ensureModelReady() async {
        // Don't load the model until the user has accepted the legal terms.
        // Loading a 2+ GB model before the gate is cleared causes an OOM kill
        // from iOS Jetsam while the legal acceptance screen is still visible.
        guard isActive, !legal.needsAcceptance else { return }
        if assistant.activeExecutionLocation == .applePrivateCloud {
            await assistant.refreshApplePrivateCloudStatus()
            return
        }
        switch assistant.state {
        case .unloaded, .failed:
            // Preparing an installed model is local. Missing weights need an
            // explicit choice/download in the model picker before we load.
            guard assistant.selectedModelIsInstalled else { return }
            await assistant.load(reselectFromSettings: false, allowDownload: false)
        default: break
        }
    }
}

private struct ApplePrivateCloudLandingStatusPill: View {
    let status: ApplePCCStatus
    let generationState: ApplePCCGenerationState
    let onRefresh: () -> Void

    @Environment(\.koduTheme) private var T

    var body: some View {
        Button(action: onRefresh) {
            HStack(spacing: Space.s) {
                if generationState == .generating {
                    ProgressView()
                        .controlSize(.small)
                        .tint(T.accent)
                } else {
                    Image(systemName: symbol)
                        .font(.system(.caption, weight: .semibold))
                        .foregroundStyle(color)
                }
                Text(label)
                    .font(T.sans(12, .semibold))
                    .foregroundStyle(T.ink2)
                Text("cloud")
                    .font(T.mono(9, .semibold))
                    .foregroundStyle(T.ink3)
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .kGlass(cornerRadius: Radius.card, fallbackFill: T.surface)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Refreshes Apple Private Cloud availability")
    }

    private var label: String {
        if generationState == .generating { return LocalizationService.shared.t("Generating") }
        if case .failed = generationState { return LocalizationService.shared.t("Request failed") }
        switch status {
        case .ready: return LocalizationService.shared.t("Available")
        case .approachingLimit: return LocalizationService.shared.t("Nearing daily limit")
        case .limitReached: return LocalizationService.shared.t("Daily limit reached")
        case .offline: return LocalizationService.shared.t("Offline")
        default: return LocalizationService.shared.t("Unavailable")
        }
    }

    private var symbol: String {
        switch status {
        case .ready: return "checkmark.circle.fill"
        case .approachingLimit: return "exclamationmark.circle.fill"
        case .limitReached: return "hourglass.circle.fill"
        case .offline: return "wifi.slash"
        default: return "info.circle.fill"
        }
    }

    private var color: Color {
        switch status {
        case .ready: return T.good
        case .approachingLimit: return T.warn
        case .limitReached: return T.bad
        default: return T.ink3
        }
    }
}

// MARK: - ConversationPickerView

private struct ChatThreadEmptyState: View {
    let isFiltering: Bool
    let modelName: String
    let modelStatus: String
    let isPreparing: Bool
    let needsModelDownload: Bool
    let loadFailure: String?
    let failureCanRetry: Bool
    let onRetry: () -> Void
    let onSwitchModel: () -> Void
    let onTryAnyway: (() -> Void)?
    let onSuggestion: (String) -> Void

    @Environment(\.koduTheme) private var T

    private let suggestions = [
        "Explain this code step by step",
        "Review a file for bugs",
        "Help me plan an implementation",
    ]

    var body: some View {
        VStack(spacing: Space.m) {
            Image(systemName: emptyStateSymbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(loadFailure == nil ? T.accent : T.bad)
                .frame(width: Size.feature, height: Size.feature)
                .kClearGlass(in: Circle(),
                             tint: loadFailure == nil ? T.accentSoft : T.bad.opacity(0.12),
                             fallbackFill: T.surface2, fallbackStroke: T.rule2)
                .shadow(color: T.accent.opacity(0.10), radius: 10, y: 4)

            VStack(spacing: Space.s) {
                Text(emptyStateTitle)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(T.ink)
                    .multilineTextAlignment(.center)
                Text(emptyStateSubtitle)
                    .font(.callout)
                    .foregroundStyle(T.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !isFiltering, let loadFailure {
                VStack(spacing: Space.s) {
                    Text(loadFailure)
                        .font(.callout)
                        .foregroundStyle(T.ink2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Space.s) {
                            recoveryButtons
                        }
                        VStack(spacing: Space.s) {
                            recoveryButtons
                        }
                    }
                }
                .frame(maxWidth: 440)
                .padding(Space.m)
                .kGlass(
                    cornerRadius: Radius.card,
                    tint: T.bad.opacity(T.isDark ? 0.10 : 0.05),
                    fallbackFill: T.surface2,
                    fallbackStroke: T.bad.opacity(0.25)
                )
            } else if !isFiltering, needsModelDownload || modelStatus == "Not loaded" {
                Button(action: needsModelDownload ? onSwitchModel : onRetry) {
                    Label(
                        needsModelDownload ? "Choose a model" : "Load model",
                        systemImage: needsModelDownload ? "square.stack.3d.up" : "play.fill"
                    )
                    .font(.body.weight(.semibold))
                }
                .glassButton(prominent: true)
                .controlSize(.large)
                .accessibilityIdentifier("assistant.model.setup")
            } else if !isFiltering {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: Space.s)],
                          spacing: Space.s) {
                    suggestionButtons
                }
                .frame(maxWidth: 440)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.l)
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityElement(children: .contain)
    }

    private var emptyStateSymbol: String {
        if isFiltering { return "magnifyingglass" }
        if loadFailure != nil { return "exclamationmark.triangle.fill" }
        return "sparkles"
    }

    private var emptyStateTitle: String {
        if isFiltering { return LocalizationService.shared.t("No matching messages") }
        if loadFailure != nil { return LocalizationService.shared.t("Choose a model that fits") }
        if needsModelDownload { return LocalizationService.shared.t("Choose a model to get started") }
        if modelStatus == "Not loaded" { return LocalizationService.shared.t("Load your model to start") }
        return LocalizationService.shared.t("What can I help you build?")
    }

    private var emptyStateSubtitle: String {
        if isFiltering {
            return LocalizationService.shared.t("Try another word or close search to return to the conversation.")
        }
        if loadFailure != nil {
            return failureCanRetry
                ? "The selected on-device model could not start."
                : "\(modelName) exceeds this device's app memory limit."
        }
        if modelStatus == "Ready" {
            return LocalizationService.shared.t("Private, on-device assistance with \(modelName).")
        }
        if modelStatus.lowercased().contains("fail") || modelStatus.lowercased().contains("unavailable") {
            return LocalizationService.shared.t("The on-device model needs attention before you can start.")
        }
        if isPreparing { return LocalizationService.shared.t("Your on-device model is getting ready.") }
        if needsModelDownload {
            return LocalizationService.shared.t("Choose and download a model before starting a local chat.")
        }
        if modelStatus == "Not loaded" {
            return LocalizationService.shared.t("\(modelName) is installed. Load it to start an on-device conversation.")
        }
        return LocalizationService.shared.t("Check the model status or choose another model to continue.")
    }

    @ViewBuilder
    private var recoveryButtons: some View {
        if failureCanRetry {
            recoveryButton(
                title: "Retry",
                symbol: "arrow.clockwise",
                foreground: T.ink,
                background: T.surface,
                action: onRetry
            )
        }
        recoveryButton(
            title: "Choose model",
            symbol: "square.stack.3d.up.fill",
            foreground: .white,
            background: T.accent,
            action: onSwitchModel
        )
        if let onTryAnyway {
            recoveryButton(
                title: "Try anyway",
                symbol: "flask.fill",
                foreground: T.bad,
                background: T.bad.opacity(0.12),
                action: onTryAnyway
            )
        }
    }

    private func recoveryButton(
        title: String,
        symbol: String,
        foreground: Color,
        background: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            HapticManager.impact(.light)
        } label: {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(foreground)
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.s)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                        .fill(background)
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var suggestionButtons: some View {
        ForEach(suggestions, id: \.self) { suggestion in
            Button {
                onSuggestion(suggestion)
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: symbol(for: suggestion))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(T.accent)
                        .frame(width: 22)
                    Text(shortLabel(for: suggestion))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(T.ink)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Space.s)
                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                .kClearGlass(in: RoundedRectangle(cornerRadius: Radius.control),
                             interactive: true, fallbackFill: T.surface,
                             fallbackStroke: T.rule2)
            }
            .buttonStyle(AssistantSuggestionButtonStyle())
            .accessibilityHint("Inserts this prompt so you can edit it")
        }
    }

    private func shortLabel(for suggestion: String) -> String {
        if suggestion.hasPrefix("Explain") { return LocalizationService.shared.t("Explain code") }
        if suggestion.hasPrefix("Review") { return LocalizationService.shared.t("Review a file") }
        return LocalizationService.shared.t("Plan a feature")
    }

    private func symbol(for suggestion: String) -> String {
        if suggestion.hasPrefix("Explain") { return "chevron.left.forwardslash.chevron.right" }
        if suggestion.hasPrefix("Review") { return "doc.text.magnifyingglass" }
        return "list.bullet.clipboard"
    }
}

private struct TightModelLoadConfirmationSheet: View {
    let modelName: String
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @State private var hasAcknowledgedRisk = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) {
                    Label("Try a smaller memory margin", systemImage: "memorychip")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(T.bad)

                    Text("This one-time attempt gives \(modelName) a smaller memory margin. The app will still refuse the load if the model exceeds available memory, the device is too hot, or memory recovery is in progress.")
                        .font(.body)
                        .foregroundStyle(T.ink)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: Space.m) {
                        riskRow(
                            symbol: "xmark.app.fill",
                            text: "Memory estimates vary with context length and other active apps. Choose a smaller model if loading is refused."
                        )
                        riskRow(
                            symbol: "doc.badge.clock",
                            text: "Save your work before loading a model with less spare memory."
                        )
                        riskRow(
                            symbol: "thermometer.high",
                            text: "Cancellation, memory-pressure cleanup and thermal protection remain active."
                        )
                    }

                    Toggle(isOn: $hasAcknowledgedRisk) {
                        Text("Use the smaller memory margin for this attempt.")
                            .font(.body.weight(.medium))
                            .foregroundStyle(T.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .tint(T.bad)

                    Button {
                        onConfirm()
                        dismiss()
                    } label: {
                        Label("Try with safety checks", systemImage: "checkmark.shield")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Space.m)
                            .background(
                                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                    .fill(hasAcknowledgedRisk ? T.bad : T.ink3)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!hasAcknowledgedRisk)
                }
                .padding(Space.l)
            }
            .background(T.bg)
            .navigationTitle("Memory margin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func riskRow(symbol: String, text: String) -> some View {
        Label {
            Text(text)
                .font(.callout)
                .foregroundStyle(T.ink2)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(T.bad)
                .frame(width: 24)
        }
    }
}

private struct AssistantSuggestionButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(reduceMotion ? nil : AppAnimation.quick, value: configuration.isPressed)
    }
}

struct ConversationPickerView: View {
    @ObservedObject var store: ConversationStore
    let onSelect: (StoredConversation) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var searchText: String = ""
    @State private var shareItems: [Any] = []
    @State private var showShare = false
    @State private var pendingDeleteConversation: StoredConversation?

    private var filtered: [StoredConversation] {
        store.conversations.filter { $0.matches(searchText) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.conversations.isEmpty {
                    emptyState
                } else if filtered.isEmpty {
                    VStack(spacing: Space.s) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(.title))
                            .foregroundColor(T.ink3)
                        KMono(text: "no matches", size: 12, color: T.ink2)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(filtered) { conv in
                            row(for: conv)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        pendingDeleteConversation = conv
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                                .swipeActions(edge: .leading) {
                                    Button {
                                        exportMarkdown(conv)
                                    } label: {
                                        Label("Export", systemImage: "square.and.arrow.up")
                                    }
                                    .tint(T.accent)
                                }
                                .contextMenu {
                                    Button {
                                        exportMarkdown(conv)
                                    } label: {
                                        Label("Export as Markdown", systemImage: "doc.text")
                                    }
                                    Button {
                                        exportJSON(conv)
                                    } label: {
                                        Label("Export as JSON", systemImage: "curlybraces")
                                    }
                                    Button {
                                        UIPasteboard.general.string = conv.markdownExport
                                        ToastCenter.shared.info("Copied as Markdown")
                                    } label: {
                                        Label("Copy text", systemImage: "doc.on.doc")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        pendingDeleteConversation = conv
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .searchable(text: $searchText,
                        placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "search conversations…")
            .background(LiquidPinkBackdrop())
            .navigationTitle("history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .foregroundColor(T.ink)
                }
            }
            .scrollContentBackground(.hidden)
            .confirmationDialog(
                "Delete \(pendingDeleteConversation?.title ?? "conversation")?",
                isPresented: Binding(
                    get: { pendingDeleteConversation != nil },
                    set: { if !$0 { pendingDeleteConversation = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let conv = pendingDeleteConversation,
                       let idx = store.conversations.firstIndex(where: { $0.id == conv.id }) {
                        store.deleteConversations(at: IndexSet(integer: idx))
                    }
                    pendingDeleteConversation = nil
                }
            } message: {
                Text("This chat is removed from this device. This can't be undone.")
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(items: shareItems)
            }
        }
    }

    // MARK: - Row

    @ViewBuilder
    private func row(for conv: StoredConversation) -> some View {
        Button {
            onSelect(conv)
        } label: {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(conv.title)
                    .font(T.sans(14, .medium))
                    .foregroundColor(T.ink)
                HStack(spacing: Space.s) {
                    KMono(text: conv.updatedAt.relativeShort, size: 10, color: T.ink3)
                    KMono(text: "·", size: 10, color: T.ink4)
                    KMono(text: "\(conv.messages.filter { $0.role != "system" }.count) msgs",
                           size: 10, color: T.ink3)
                }
            }
            .padding(.vertical, Space.xxs)
        }
        .listRowBackground(T.surface)
    }

    private var emptyState: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: Space.xl))
                .foregroundColor(T.ink3)
            VStack(spacing: Space.xxs) {
                Text("no saved conversations yet")
                    .font(T.mono(13, .semibold))
                    .foregroundColor(T.ink2)
                Text("Conversations save automatically — and we'll auto-title them after the first reply.")
                    .font(T.sans(12))
                    .foregroundColor(T.ink3)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Space.l)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                dismiss()
                HapticManager.impact(.light)
            } label: {
                HStack(spacing: Space.xs) {
                    Image(systemName: "plus")
                        .font(.system(.caption2))
                    Text("start a new chat")
                        .font(T.mono(11, .semibold))
                }
            }
            .glassButton(prominent: true)
            .padding(.top, Space.xxs)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Export

    private func exportMarkdown(_ conv: StoredConversation) {
        let md = conv.markdownExport
        let safeTitle = conv.title.replacingOccurrences(
            of: "/", with: "-").prefix(80)
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeTitle).md")
        do {
            try md.write(to: tmpURL, atomically: true, encoding: .utf8)
            shareItems = [tmpURL]
            showShare = true
        } catch {
            ToastCenter.shared.error("Export failed", detail: error.localizedDescription)
        }
    }

    private func exportJSON(_ conv: StoredConversation) {
        guard let data = conv.jsonExport else {
            ToastCenter.shared.error("Export failed",
                                     detail: "Couldn't encode this conversation.")
            return
        }
        let safeTitle = conv.title.replacingOccurrences(
            of: "/", with: "-").prefix(80)
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeTitle).json")
        do {
            try data.write(to: tmpURL)
            shareItems = [tmpURL]
            showShare = true
        } catch {
            ToastCenter.shared.error("Export failed", detail: error.localizedDescription)
        }
    }
}

// MARK: - MessageBubble

struct MessageBubble: View, Equatable {
    let message: ChatMessage
    var onAnalyzeImage: ((Data) -> Void)? = nil
    /// A tapped card choice / option action / sent form arrives as the
    /// user's next message — this is the send channel from cards.
    var onSendFromUser: ((String) -> Void)? = nil
    @Environment(\.koduTheme) private var T

    /// Skip re-render unless content, role, or streaming state changed.
    /// Stops every bubble in the LazyVStack from redrawing when an unrelated
    /// bubble's content updates.
    static func == (lhs: MessageBubble, rhs: MessageBubble) -> Bool {
        lhs.message.id == rhs.message.id &&
        lhs.message.content == rhs.message.content &&
        lhs.message.isStreaming == rhs.message.isStreaming &&
        lhs.message.wasInterrupted == rhs.message.wasInterrupted &&
        lhs.message.imageThumbnailData == rhs.message.imageThumbnailData &&
        lhs.message.imageThumbnails == rhs.message.imageThumbnails &&
        lhs.message.generationTokensPerSecond == rhs.message.generationTokensPerSecond &&
        lhs.message.generationDuration == rhs.message.generationDuration &&
        lhs.message.hitTokenLimit == rhs.message.hitTokenLimit
    }

    var body: some View {
        if message.role == .system {
            EmptyView()
        } else if message.role == .user {
            if let tr = toolResultPayload {
                // A tool call the app skipped isn't worth a card.
                if tr.result != AssistantActivity.skippedToolResult {
                    toolResultChip(tr)
                }
            } else {
                userBubble
            }
        } else {
            assistantBubble
        }
    }

    /// A tool result is injected as a `user` turn whose body is a
    /// ```` ```tool_result … ```` ```` block — parse it so we can render a
    /// compact chip instead of a raw JSON pink bubble.
    private var toolResultPayload: (name: String, result: String)? {
        guard let parsed = AssistantActivity.parseToolResult(message.content) else { return nil }
        return (parsed.name, parsed.result)
    }

    private func toolResultChip(_ tr: (name: String, result: String)) -> some View {
        AssistantToolResultCard(name: tr.name, result: tr.result)
            .frame(maxWidth: 520, alignment: .leading)
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.xs)
    }

    // User turn — right-aligned neutral bubble.
    private var userBubble: some View {
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: 48)
            VStack(alignment: .leading, spacing: Space.s) {
                if message.imageThumbnails.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Space.s) {
                            ForEach(Array(message.imageThumbnails.enumerated()), id: \.offset) { _, att in
                                imageCard(data: att.data, isCarousel: true)
                            }
                        }
                    }
                } else if let imgData = message.imageThumbnailData {
                    imageCard(data: imgData, isCarousel: false)
                }
                if !message.content.isEmpty {
                    Text(message.content)
                        .font(T.conversationBody)
                        .foregroundColor(T.ink)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .kClearGlass(
                in: UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14,
                                           bottomTrailingRadius: 5, topTrailingRadius: 14,
                                           style: .continuous),
                fallbackFill: T.surface2
            )
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
    }

    // Assistant turn — left-aligned white bubble + on-device meta footer.
    private var assistantBubble: some View {
        HStack(alignment: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: Space.xs) {
                VStack(alignment: .leading, spacing: Space.s) {
                    // An image from a generate_image call.
                    if let imgData = message.imageThumbnailData {
                        imageCard(data: imgData, isCarousel: false)
                    }
                    // .equatable() wires AssistantMarkdownView's `==` into
                    // SwiftUI diffing so parseBlocks only re-runs when this
                    // bubble's own content / streaming state changes.
                    AssistantMarkdownView(
                        content: message.content,
                        isStreaming: message.isStreaming,
                        onSendFromUser: onSendFromUser,
                        messageID: message.id.uuidString,
                        isJSONMode: message.isJSONMode
                    )
                    .equatable()
                    // Also while the model writes a tool call, whose markup
                    // the streaming view hides.
                    if message.isStreaming,
                       AssistantActivity.hidingToolCallMarkup(message.content)
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        HStack(spacing: Space.s) {
                            StreamingDots(color: T.ink3)
                            Capsule()
                                .fill(T.surface2)
                                .frame(height: 6)
                                .frame(maxWidth: 120)
                                .shimmer(isActive: true, duration: 1.2)
                        }
                        .padding(.leading, Space.hair)
                    }
                }
                .padding(.horizontal, Space.m)
                .padding(.vertical, Space.m)
                .kClearGlass(
                    in: UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 5,
                                               bottomTrailingRadius: 14, topTrailingRadius: 14,
                                               style: .continuous),
                    fallbackFill: T.surface
                )

                // On-device meta footer (replaces the old speaker divider).
                VStack(alignment: .leading, spacing: Space.xxs) {
                    HStack(spacing: Space.xs) {
                        if message.isStreaming {
                            Circle()
                                .fill(T.accent)
                                .frame(width: 6, height: 6)
                                .opacity(0.85)
                        } else {
                            Image(systemName: assistantMetaIcon)
                                .font(.system(.caption2, weight: .semibold))
                        }
                        Text(assistantMeta)
                            .font(T.sans(11.5, .medium))
                            .lineLimit(2)
                    }
                    .foregroundColor(T.ink3)

                    if message.generationTokensPerSecond != nil
                        || message.generationDuration != nil
                        || message.hitTokenLimit == true {
                        HStack(spacing: Space.s) {
                            if let rate = message.generationTokensPerSecond, rate > 0 {
                                generationMetric(
                                    icon: "speedometer",
                                    text: String(format: "%.1f tok/s", rate)
                                )
                            }
                            if let duration = message.generationDuration {
                                generationMetric(
                                    icon: "clock",
                                    text: formattedDuration(duration)
                                )
                            }
                            if message.hitTokenLimit == true {
                                generationMetric(
                                    icon: "text.append",
                                    text: "cut off at limit"
                                )
                            }
                        }
                    }
                }
                .padding(.leading, Space.xxs)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 12)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.xs)
    }

    private var assistantMeta: String {
        let time = message.timestamp.formatted(date: .omitted, time: .shortened)
        if message.generationExecutionLocation == .applePrivateCloud {
            if message.isStreaming { return "Apple Private Cloud · generating…" }
            if message.wasInterrupted { return "Apple Private Cloud · stopped · \(time)" }
            return "Apple Private Cloud · \(time)"
        }
        let model: String = {
            guard let id = message.generationModelID else {
                return CodingAssistantService.shared.activeModel.displayName
            }
            return AssistantModelCatalog.selection(forStoredID: id)?.displayName
                ?? id.components(separatedBy: "/").last
                ?? id
        }()
        if message.isStreaming {
            if AssistantActivity.isOpenReasoning(message.content) {
                return "On-device · \(model) · thinking…"
            }
            return "On-device · \(model) · generating…"
        }
        if message.wasInterrupted { return "On-device · \(model) · stopped · \(time)" }
        return "On-device · \(model) · \(time)"
    }

    private var assistantMetaIcon: String {
        message.generationExecutionLocation == .applePrivateCloud
            ? "icloud.fill"
            : "lock.fill"
    }

    private func generationMetric(icon: String, text: String) -> some View {
        HStack(spacing: Space.xxs) {
            Image(systemName: icon)
                .font(.system(.caption2, weight: .semibold))
            Text(text)
                .font(T.sans(10.5, .medium))
        }
        .foregroundStyle(T.ink3)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func formattedDuration(_ duration: TimeInterval) -> String {
        if duration < 10 {
            return String(format: "%.1fs", duration)
        }
        if duration < 60 {
            return "\(Int(duration.rounded()))s"
        }
        let totalSeconds = Int(duration.rounded())
        return "\(totalSeconds / 60)m \(totalSeconds % 60)s"
    }

    @ViewBuilder
    private func imageCard(data: Data, isCarousel: Bool) -> some View {
        if let ui = UIImage(data: data) {
            ZStack(alignment: .bottomTrailing) {
                if isCarousel {
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 140, height: 140)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .stroke(T.glassBorder, lineWidth: 0.5)
                        )
                } else {
                    // Sized to the image so the Analyze pill sits on it, not
                    // in the empty space of a full-width frame.
                    Image(uiImage: ui)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .stroke(T.glassBorder, lineWidth: 0.5)
                        )
                }

                // "Analyze with VLM" button overlay
                Button {
                    onAnalyzeImage?(data)
                    HapticManager.impact(.medium)
                } label: {
                    HStack(spacing: Space.xxs) {
                        Image(systemName: "eye.fill")
                            .font(.system(.caption2, weight: .bold))
                        Text("Analyze")
                            .font(T.mono(9, .bold))
                    }
                    .foregroundColor(T.ink)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, Space.xxs)
                    // Material, not the theme's translucent surface: the pill
                    // sits on a photo and has to stay legible.
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: Radius.inner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.inner, style: .continuous)
                            .stroke(T.glassBorder, lineWidth: 0.5)
                    )
                }
                .buttonStyle(KTactileButtonStyle())
                .padding(Space.s)
            }
            .frame(maxWidth: isCarousel ? nil : .infinity, alignment: .leading)
        }
    }
}

private struct AssistantToolResultCard: View {
    let name: String
    let result: String

    @State private var isExpanded = false
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: isExpanded ? Space.s : 0) {
            Button {
                // Keep the surrounding LazyVStack's scroll anchor stable.
                // Animating a large web-result height change could move the
                // card and the following answer completely out of view.
                isExpanded.toggle()
                HapticManager.selection()
            } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(T.accent)
                        .frame(width: Size.tile, height: Size.tile)
                        .background(T.accent.opacity(0.10), in: Circle())
                    VStack(alignment: .leading, spacing: Space.hair) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(T.ink)
                        Text(AssistantActivity.toolResultSummary(name: name, result: result))
                            .font(.caption)
                            .foregroundStyle(T.ink3)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(T.ink3)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: isExpanded)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Collapses tool details" : "Shows tool details")

            if isExpanded {
                Divider().overlay(T.rule)
                // Tool payloads—especially web-search context—can be many
                // screens tall. Bound them inside the card so expanding does
                // not displace the card and the assistant reply off-screen.
                ScrollView(.vertical) {
                    Text(result)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(T.ink2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(Space.s)
        .glassSurface(.card, cornerRadius: Radius.card)
        .overlay {
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .stroke(T.rule.opacity(0.7), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(T.isDark ? 0.14 : 0.05), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        AssistantActivity.displayName(forTool: name)
    }

    private var symbol: String {
        AssistantActivity.symbol(forTool: name)
    }
}

// MARK: - SamplerControlsRow
//
// Inline disclosure on the composer that exposes temperature + top-p
// for the NEXT send only. Bindings are optionals — `nil` means "fall
// back to AppSettings default in CodingAssistantService.generate()" so
// power users can opt INTO sampling overrides without permanently
// mutating their saved defaults. Two affordances per slider:
//   • "set"   — flip nil → current default so the slider starts in a
//               sensible spot the user can drag from
//   • "reset" — flip back to nil and let defaults win again
// Without these, an "override" slider that always carries a value
// would silently change behaviour the moment the row was first opened.

struct SamplerControlsRow: View {
    @Binding var temperature: Double?
    @Binding var topP: Double?
    @Environment(\.koduTheme) private var T

    private let tempDefault: Double = 0.7
    private let topPDefault: Double = 0.95

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            sliderRow(
                label: "temp",
                value: $temperature,
                fallback: tempDefault,
                range: 0.0...1.5,
                step: 0.05,
                format: "%.2f"
            )
            sliderRow(
                label: "top-p",
                value: $topP,
                fallback: topPDefault,
                range: 0.5...1.0,
                step: 0.01,
                format: "%.2f"
            )
        }
        .padding(Space.s)
        .background(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(T.surface2.opacity(0.85))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .stroke(T.rule.opacity(0.6), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func sliderRow(
        label: String,
        value: Binding<Double?>,
        fallback: Double,
        range: ClosedRange<Double>,
        step: Double,
        format: String
    ) -> some View {
        HStack(spacing: Space.s) {
            KMono(text: label, size: 10, weight: .semibold, color: T.ink2)
                .frame(width: 36, alignment: .leading)
            if let v = value.wrappedValue {
                // Custom binding maps the optional storage to a non-
                // optional Double for the Slider, while keeping nil
                // semantics outside the row. Avoiding `Binding($value)`
                // gymnastics: the `set:` here writes the user's drag
                // back into the optional directly.
                Slider(
                    value: Binding(
                        get: { v },
                        set: { value.wrappedValue = $0 }
                    ),
                    in: range,
                    step: step
                )
                .tint(T.accent)
                Text(String(format: format, v))
                    .font(T.mono(10, .semibold))
                    .foregroundColor(T.ink)
                    .frame(width: 36, alignment: .trailing)
                    .contentTransition(.numericText())
                    .animation(.linear(duration: 0.1), value: v)
                Button {
                    value.wrappedValue = nil
                    HapticManager.selection()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(T.ink3)
                        .frame(width: Size.control, height: Size.control)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset \(label) to default")
            } else {
                Button {
                    value.wrappedValue = fallback
                    HapticManager.selection()
                } label: {
                    HStack(spacing: Space.xxs) {
                        Image(systemName: "plus.circle")
                            .font(.system(.caption2, weight: .semibold))
                        Text("override (default \(String(format: format, fallback)))")
                            .font(T.mono(10))
                    }
                    .foregroundColor(T.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - QuickAction
//
// Chip-style follow-up actions surfaced under the last assistant reply:
// "Continue / Shorter / More formal / Explain". Each chip sends a
// re-framing prompt through the normal offline path, so streaming,
// stop-button, and web-tool routing all behave the same as a Send tap.

enum QuickActionKind: String, CaseIterable, Identifiable {
    case continueReply, shorter, moreFormal, explain
    var id: String { rawValue }

    var label: String {
        switch self {
        case .continueReply: return LocalizationService.shared.t("Continue")
        case .shorter:       return LocalizationService.shared.t("Shorter")
        case .moreFormal:    return LocalizationService.shared.t("More formal")
        case .explain:       return LocalizationService.shared.t("Explain")
        }
    }

    var systemImage: String {
        switch self {
        case .continueReply: return "arrow.right.to.line"
        case .shorter:       return "text.redaction"
        case .moreFormal:    return "graduationcap"
        case .explain:       return "lightbulb"
        }
    }
}

struct AssistantQuickActions: View {
    let disabled: Bool
    let onAction: (QuickActionKind) -> Void
    @Environment(\.koduTheme) private var T

    var body: some View {
        // Horizontal scroller so the row stays single-line on narrow
        // devices without truncating chip labels. Native iOS pattern
        // (mirrors the model picker bar across cloud-AI competitors).
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Space.xs) {
                ForEach(QuickActionKind.allCases) { kind in
                    Button {
                        onAction(kind)
                    } label: {
                        HStack(spacing: Space.xxs) {
                            Image(systemName: kind.systemImage)
                                .font(.system(.caption2, weight: .semibold))
                            Text(kind.label)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(T.ink2)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.xs)
                        .kClearGlass(in: Capsule(), interactive: true,
                                     fallbackFill: T.surface2, fallbackStroke: T.rule)
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .opacity(disabled ? 0.45 : 1.0)
                }
            }
            .padding(.trailing, Space.s)
        }
        // Don't let the inner ScrollView eat the parent's gesture
        // (chat ScrollView scroll/tap dismiss). showsIndicators false
        // already, but disabling vertical bounce keeps it contained.
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }
}

// MARK: - FocusBreatheHalo
//
// Soft rose glow that breathes behind the chat input while focused. The
// stroked border above it stays crisp at full opacity; this layer is
// the ambient "active" signal. When `active` is false, the halo opacity
// is zero and the animation isn't running — no perf cost while idle.

private struct FocusBreatheHalo: View {
    let active: Bool
    @Environment(\.koduTheme) private var T
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = false

    private var shouldBreathe: Bool { active && !reduceMotion }

    var body: some View {
        RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
            .strokeBorder(T.accent.opacity(active ? (shouldBreathe && phase ? 0.22 : 0.14) : 0),
                          lineWidth: 4)
            .blur(radius: 6)
            .animation(
                shouldBreathe ? .easeInOut(duration: 1.6).repeatForever(autoreverses: true) : .default,
                value: phase
            )
            .onAppear { if shouldBreathe { phase = true } }
            .onChange(of: shouldBreathe) { _, breathing in
                phase = breathing
            }
            .allowsHitTesting(false)
    }
}

private struct StreamingDots: View {
    let color: Color
    var dotSize: CGFloat = 5
    var spacing: CGFloat = 4

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animating = false

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(color.opacity(0.85))
                    .frame(width: dotSize, height: dotSize)
                    .scaleEffect(reduceMotion ? 0.85 : (animating ? 1.0 : 0.55))
                    .opacity(reduceMotion ? 0.85 : (animating ? 1.0 : 0.4))
                    .animation(
                        reduceMotion ? nil : .easeInOut(duration: 0.45)
                            .repeatForever(autoreverses: true)
                            .delay(Double(i) * 0.15),
                        value: animating
                    )
            }
        }
        .onAppear { if !reduceMotion { animating = true } }
    }
}

// MARK: - AssistantMarkdownView

struct AssistantMarkdownView: View, Equatable {
    let content: String
    let isStreaming: Bool
    /// Delivers a tapped choice, an option's action, or a sent form as the
    /// user's next message, word for word. nil in surfaces without a send
    /// channel — interactive cards then render read-only.
    var onSendFromUser: ((String) -> Void)? = nil
    /// Backing message id, for checklist tick persistence (nil = ephemeral).
    var messageID: String? = nil
    /// True when the reply was produced in JSON Mode — its ```json block is
    /// the payload, not a card. Card-tagged fences render either way; a
    /// ```json fence renders as a card only when this is false, because
    /// models habitually tag card JSON as json even outside JSON Mode.
    var isJSONMode: Bool = false
    @Environment(\.koduTheme) private var T

    /// SwiftUI uses this to skip re-rendering when content + streaming state
    /// haven't changed. Without it, every parent re-render re-parses the
    /// markdown.
    static func == (lhs: AssistantMarkdownView, rhs: AssistantMarkdownView) -> Bool {
        lhs.content == rhs.content && lhs.isStreaming == rhs.isStreaming
            && lhs.messageID == rhs.messageID && lhs.isJSONMode == rhs.isJSONMode
    }

    var body: some View {
        renderedBody
            // The chat column animates `isGenerating`, which flips with
            // `isStreaming`; that cross-faded the raw stream over the parsed
            // blocks. Swap them instantly instead.
            .transaction(value: isStreaming) { $0.animation = nil }
    }

    @ViewBuilder private var renderedBody: some View {
        // During streaming the body changes on every token — parseBlocks runs
        // 30-50× per second which tanks scroll perf. Render as a lightweight
        // streaming view; re-parse fully only once generation finishes.
        if isStreaming {
            streamingBody
        } else {
            VStack(alignment: .leading, spacing: Space.s) {
                ForEach(
                    Array(parseBlocks(AssistantOutputSanitizer.clean(
                        // Bare component JSON (models that skip the fence)
                        // gets wrapped so the .code branch renders cards.
                        AnswerComponents.fencingBareComponents(content)
                    )).enumerated()),
                    id: \.offset
                ) { index, block in
                    switch block {
                    case .text(let t):
                        markdownText(t)
                    case .code(let lang, let code):
                        // A complete ```cards fence holding readable components
                        // renders as native cards; anything else (including an
                        // unparsable cards block) stays a plain code fence. A
                        // ```json fence counts as a card too unless this reply
                        // came from JSON Mode, where json IS the payload.
                        let isCardFence = lang.lowercased() == AnswerComponent.tag
                            || (lang.lowercased() == "json" && !isJSONMode)
                        let components = isCardFence ? AnswerComponent.parse(code) : []
                        if !components.isEmpty {
                            AnswerComponentCardsView(
                                components: components,
                                onSendFromUser: onSendFromUser,
                                checklistStorageKey: messageID.map { ($0, index) }
                            )
                        } else if lang.lowercased() == "diff" {
                            DiffView(diffText: code)
                        } else {
                            CodeBlock(language: lang, code: code)
                        }
                    case .thinking(let t, let isOpen):
                        ThinkingBlock(content: t, isOpen: isOpen)
                    case .math(let latex):
                        MathBlock(latex: latex)
                    }
                }
            }
        }
    }

    // .thinking(content, isOpen) — isOpen = true while </think> not yet seen
    // MARK: - Streaming body
    // Cheap per-token render: detect think-block state with simple string
    // checks instead of running the full parseBlocks algorithm.

    @ViewBuilder private var streamingBody: some View {
        // Selection is DISABLED throughout streaming. Enabling it forces
        // CoreText to retain selection-anchor state across every token,
        // which pushes Futhark's line-segment allocator (the one that
        // SIGABRTs at `createNewLineseg`) over its capacity on long
        // streaming replies. The non-streaming branch above re-enables
        // selection once generation finishes.
        let expectsImplicitThinking = CodingAssistantService.shared.thinkingEnabled()
        let c = normalizedThink(AssistantActivity.hidingToolCallMarkup(content))
        if expectsImplicitThinking
            && !c.contains("<think>")
            && !c.contains("</think>") {
            // Qwen thinking templates prefill the opening tag, so the token
            // stream contains raw reasoning until the model emits </think>.
            // Show a bounded live tail: users can follow the reasoning again,
            // while the fixed character ceiling avoids the unbounded
            // CoreText/Futhark layout churn that motivated the old placeholder.
            ThinkingBlock(content: liveReasoningTail(c), isOpen: true)
        } else if c.hasPrefix("<think>") {
            if let closeRange = c.range(of: "</think>") {
                // Reasoning phase complete — show collapsed think block +
                // whatever the model has generated after it so far.
                let thinkContent = String(c[c.index(c.startIndex, offsetBy: 7)..<closeRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let afterThink = String(c[closeRange.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                VStack(alignment: .leading, spacing: Space.s) {
                    ThinkingBlock(content: thinkContent, isOpen: false)
                    if !afterThink.isEmpty {
                        Text(afterThink)
                            .font(T.conversationBody)
                            .foregroundColor(T.ink)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.disabled)
                    }
                }
            } else {
                // Still inside <think> — stream a bounded live reasoning tail.
                let reasoning = String(c.dropFirst(7))
                ThinkingBlock(content: liveReasoningTail(reasoning), isOpen: true)
            }
        } else if !c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // No think block — plain streaming text. Before the first visible
            // token the bubble's dots show instead of a lone caret.
            HStack(alignment: .lastTextBaseline, spacing: Space.hair) {
                Text(c)
                    .font(T.conversationBody)
                    .foregroundColor(T.ink)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.disabled)
                StreamingCaret()
            }
        }
    }

    /// Qwen3 "thinking" models emit only the closing </think> (the chat
    /// template pre-fills the opening <think>). Synthesize the opening tag so
    /// the parser collapses the reasoning instead of leaking a stray </think>.
    private func normalizedThink(_ s: String) -> String {
        if !s.contains("<think>"), s.contains("</think>") { return "<think>" + s }
        return s
    }

    private func liveReasoningTail(_ source: String) -> String {
        let limit = 1_200
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        return "…\n" + String(trimmed.suffix(limit))
    }

    /// Completed replies can afford Foundation's Markdown parse. Streaming
    /// stays plain text above to avoid reparsing the whole answer per token.
    /// `Text` ignores block structure, so headings, paragraphs and list items
    /// are laid out one block at a time here.
    @ViewBuilder
    private func markdownText(_ source: String) -> some View {
        let blocks = AssistantMarkdownBlocks.parse(
            AssistantOutputSanitizer.preservingLineBreaksForMarkdown(source)
        )
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                markdownBlock(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func markdownBlock(_ block: AssistantMarkdownBlock) -> some View {
        switch block.kind {
        case .header(let level):
            Text(block.text)
                .font(T.display(level <= 1 ? 22 : (level == 2 ? 20 : 18), .semibold))
                .foregroundColor(T.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.top, Space.xs)
        case .paragraph:
            markdownBody(Text(block.text))
                .padding(.vertical, Space.hair)
        case .listItem(let ordered, let ordinal, let depth):
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(ordered ? "\(ordinal)." : "•")
                    .font(T.conversationBody)
                    .foregroundColor(T.ink2)
                markdownBody(Text(block.text))
            }
            .padding(.leading, CGFloat(max(depth - 1, 0)) * 16)
        case .quote:
            markdownBody(Text(block.text))
                .foregroundColor(T.ink2)
                .padding(.leading, Space.s)
                .overlay(Rectangle().fill(T.rule2).frame(width: 3), alignment: .leading)
        case .code:
            Text(String(block.text.characters)
                    .replacingOccurrences(of: "  \n", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines))
                .font(T.mono(13))
                .foregroundColor(T.ink)
                .padding(Space.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                .textSelection(.enabled)
        }
    }

    /// Conversation body style: same Dynamic Type size as the composer and
    /// user messages.
    private func markdownBody(_ text: Text) -> some View {
        text
            .font(T.conversationBody)
            .foregroundColor(T.ink)
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func parseBlocks(_ text: String) -> [AssistantMarkdownBlockParser.Block] {
        AssistantMarkdownBlockParser.parse(text)
    }
}

/// Evaluates chat scroll geometry to detect bottom-tracking, overflow,
/// distance from bottom, and stranded-past-bottom states (when a tall
/// streaming message collapses into a shorter rendered CodeBlock and leaves
/// the viewport over an empty canvas).
struct ConversationScrollMetrics: Equatable, Sendable {
    let contentOffsetY: CGFloat
    let containerHeight: CGFloat
    let contentHeight: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat
    let maxOffsetY: CGFloat
    let distanceFromBottom: CGFloat
    let hasOverflow: Bool
    let isNearBottom: Bool
    let isStrandedPastBottom: Bool

    static let nearBottomThreshold: CGFloat = 96
    static let strandedTolerance: CGFloat = 64

    static func evaluate(
        contentOffsetY: CGFloat,
        containerHeight: CGFloat,
        contentHeight: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0
    ) -> ConversationScrollMetrics {
        guard containerHeight > 0 else {
            return ConversationScrollMetrics(
                contentOffsetY: contentOffsetY,
                containerHeight: containerHeight,
                contentHeight: contentHeight,
                topInset: topInset,
                bottomInset: bottomInset,
                maxOffsetY: -topInset,
                distanceFromBottom: 0,
                hasOverflow: false,
                isNearBottom: true,
                isStrandedPastBottom: false
            )
        }
        // In SwiftUI `ScrollGeometry`, `containerSize.height` is already the
        // inset-adjusted viewport height (`bounds.height - topInset - bottomInset`),
        // while `contentOffset.y` starts at `-topInset` at the top of the content.
        // Therefore the visible bottom in content coordinates is
        // `contentOffsetY + topInset + containerHeight`, and the exact bottom
        // scroll offset is `max(-topInset, contentHeight - containerHeight - topInset)`.
        let maxOffsetY = max(-topInset, contentHeight - containerHeight - topInset)
        let distanceFromBottom = max(0, maxOffsetY - contentOffsetY)
        let hasOverflow = maxOffsetY > -topInset + 1
        let visibleBottom = contentOffsetY + topInset + containerHeight
        let nearBottom = visibleBottom >= contentHeight - nearBottomThreshold
        let stranded = contentHeight > 0 && contentOffsetY > maxOffsetY + strandedTolerance
        return ConversationScrollMetrics(
            contentOffsetY: contentOffsetY,
            containerHeight: containerHeight,
            contentHeight: contentHeight,
            topInset: topInset,
            bottomInset: bottomInset,
            maxOffsetY: maxOffsetY,
            distanceFromBottom: distanceFromBottom,
            hasOverflow: hasOverflow,
            isNearBottom: nearBottom,
            isStrandedPastBottom: stranded
        )
    }

    /// Scroll target in SwiftUI `ScrollPosition.scrollTo(y:)` coordinates
    /// (content-origin relative, where 0 is the top of content under `topInset`).
    var bottomScrollPositionY: CGFloat {
        max(0, contentHeight - containerHeight)
    }
}

/// Platform-independent scroll phase mirror so auto-follow state transitions
/// can be driven and unit-tested deterministically.
enum ConversationScrollPhase: Equatable, Sendable {
    case idle
    case tracking
    case interacting
    case decelerating
    case animating

    init(_ phase: ScrollPhase) {
        switch phase {
        case .idle: self = .idle
        case .tracking: self = .tracking
        case .interacting: self = .interacting
        case .decelerating: self = .decelerating
        case .animating: self = .animating
        }
    }

    var isUserTouching: Bool {
        self == .tracking || self == .interacting
    }

    var isUserDriven: Bool {
        self == .tracking || self == .interacting || self == .decelerating
    }
}

/// Scroll command produced by `ConversationAutoFollowState`.
enum ConversationScrollAction: Equatable, Sendable {
    case none
    case followBottom(targetOffsetY: CGFloat, animated: Bool)
    case snapToBottom(targetOffsetY: CGFloat)
}

/// Pure, deterministic state machine for live streaming transcript auto-follow.
///
/// Key invariants:
/// 1. Content growth (new messages, streamed lines, code blocks, composer/keyboard
///    layout changes) NEVER disables `isFollowing`. Only user-initiated upward
///    scrolling disables it.
/// 2. Programmatic scroll commands NEVER fire while the user is touching,
///    dragging, or decelerating the scroll view.
/// 3. Mid-animation `contentOffsetY` ticks do not re-trigger `followBottom`
///    unless `maxOffsetY` itself advances (preventing animation feedback loops).
/// 4. Scrolling back down to the bottom, tapping Jump to Latest, or starting
///    a new turn cleanly re-engages `isFollowing`.
struct ConversationAutoFollowState: Equatable, Sendable {
    var isFollowing: Bool = true
    var phase: ConversationScrollPhase = .idle
    var userDraggedUpInCurrentGesture: Bool = false
    var userDraggedDownInCurrentGesture: Bool = false
    var isNearBottom: Bool = true
    var lastMetrics: ConversationScrollMetrics? = nil
    var lastRequestedTargetOffsetY: CGFloat? = nil
    var idleCatchupsForCurrentTarget: Int = 0
    /// When true, the next layout pass with content should snap immediately
    /// without animation (used when loading a saved conversation).
    var pendingImmediateSnap: Bool = false

    static let followEpsilon: CGFloat = 1.5
    static let targetChangeEpsilon: CGFloat = 1.0
    static let upwardDragDistanceThreshold: CGFloat = 12
    static let upwardDragDeltaThreshold: CGFloat = 2
    static let strictReengageThreshold: CGFloat = 16
    static let downwardReengageThreshold: CGFloat = 48
    static let maxIdleCatchupsPerTarget: Int = 2

    /// Whether the floating Jump-to-Latest button should be shown.
    /// Hidden while actively following so fast streaming never makes it flicker.
    var showsJumpToLatest: Bool {
        !isFollowing && !isNearBottom && (lastMetrics?.hasOverflow ?? false)
    }

    /// Re-engages auto-follow for a user-initiated action (sending a prompt,
    /// regenerating, quick action, focusing the composer, or tool approval).
    mutating func beginFollowingTurn(hasMessages: Bool) -> ConversationScrollAction {
        isFollowing = true
        userDraggedUpInCurrentGesture = false
        userDraggedDownInCurrentGesture = false
        pendingImmediateSnap = false
        lastRequestedTargetOffsetY = nil
        idleCatchupsForCurrentTarget = 0
        guard hasMessages, !phase.isUserDriven, let metrics = lastMetrics else {
            return .none
        }
        if metrics.distanceFromBottom > Self.followEpsilon {
            lastRequestedTargetOffsetY = metrics.maxOffsetY
            return .followBottom(targetOffsetY: metrics.maxOffsetY, animated: true)
        }
        return .none
    }

    /// Re-engages auto-follow when the user taps the Jump-to-Latest button.
    mutating func jumpToLatest(hasMessages: Bool) -> ConversationScrollAction {
        isFollowing = true
        isNearBottom = true
        userDraggedUpInCurrentGesture = false
        userDraggedDownInCurrentGesture = false
        pendingImmediateSnap = false
        idleCatchupsForCurrentTarget = 0
        guard hasMessages else { return .none }
        let target = lastMetrics?.maxOffsetY ?? 0
        lastRequestedTargetOffsetY = target
        return .followBottom(targetOffsetY: target, animated: true)
    }

    /// Resets state for a cleared or freshly loaded conversation.
    mutating func reset(snapImmediatelyOnNextLayout: Bool) {
        isFollowing = true
        userDraggedUpInCurrentGesture = false
        userDraggedDownInCurrentGesture = false
        isNearBottom = true
        lastRequestedTargetOffsetY = nil
        idleCatchupsForCurrentTarget = 0
        pendingImmediateSnap = snapImmediatelyOnNextLayout
    }

    /// Handles a SwiftUI `ScrollPhase` transition.
    mutating func scrollPhaseChanged(
        from oldPhase: ConversationScrollPhase,
        to newPhase: ConversationScrollPhase,
        metrics: ConversationScrollMetrics?,
        hasMessages: Bool
    ) -> ConversationScrollAction {
        phase = newPhase
        if let metrics {
            lastMetrics = metrics
            isNearBottom = metrics.isNearBottom
        }

        switch newPhase {
        case .tracking:
            // Finger touched down — pause programmatic scrolls immediately
            // without prematurely discarding `isFollowing` for a simple tap.
            if !oldPhase.isUserTouching {
                userDraggedUpInCurrentGesture = false
                userDraggedDownInCurrentGesture = false
            }
            return .none

        case .interacting:
            if !oldPhase.isUserTouching {
                userDraggedUpInCurrentGesture = false
                userDraggedDownInCurrentGesture = false
            }
            if let metrics, !metrics.isNearBottom {
                isFollowing = false
            }
            return .none

        case .decelerating:
            if userDraggedUpInCurrentGesture {
                isFollowing = false
            } else if let metrics, !metrics.isNearBottom, !userDraggedDownInCurrentGesture {
                isFollowing = false
            }
            return .none

        case .animating:
            return .none

        case .idle:
            let draggedUp = userDraggedUpInCurrentGesture
            let draggedDown = userDraggedDownInCurrentGesture
            userDraggedUpInCurrentGesture = false
            userDraggedDownInCurrentGesture = false

            guard let metrics else { return .none }

            if oldPhase == .interacting || oldPhase == .decelerating {
                // User finished dragging or coasting: re-engage only if they
                // returned to the bottom; otherwise respect their reading spot.
                if metrics.distanceFromBottom <= Self.strictReengageThreshold {
                    isFollowing = true
                } else if !draggedUp,
                          (draggedDown || oldPhase == .decelerating),
                          metrics.distanceFromBottom <= Self.downwardReengageThreshold {
                    isFollowing = true
                } else {
                    isFollowing = false
                }
            }

            if metrics.isStrandedPastBottom, hasMessages {
                lastRequestedTargetOffsetY = metrics.maxOffsetY
                idleCatchupsForCurrentTarget = 0
                return .snapToBottom(targetOffsetY: metrics.maxOffsetY)
            }

            // Catch up if content grew while the user rested a finger
            // (.tracking -> .idle), or if a scroll animation settled short of
            // the latest bottom target (e.g., LazyVStack refined height).
            if isFollowing, hasMessages, metrics.distanceFromBottom > Self.followEpsilon {
                let targetChanged = lastRequestedTargetOffsetY.map {
                    abs(metrics.maxOffsetY - $0) > Self.targetChangeEpsilon
                } ?? true
                if targetChanged {
                    lastRequestedTargetOffsetY = metrics.maxOffsetY
                    idleCatchupsForCurrentTarget = 0
                    return .followBottom(targetOffsetY: metrics.maxOffsetY, animated: true)
                } else if metrics.distanceFromBottom > 4,
                          idleCatchupsForCurrentTarget < Self.maxIdleCatchupsPerTarget {
                    idleCatchupsForCurrentTarget += 1
                    return .followBottom(targetOffsetY: metrics.maxOffsetY, animated: true)
                }
            }
            return .none
        }
    }

    /// Handles a post-layout `ScrollGeometry` update.
    mutating func scrollGeometryChanged(
        to metrics: ConversationScrollMetrics,
        hasMessages: Bool
    ) -> ConversationScrollAction {
        let previous = lastMetrics
        lastMetrics = metrics
        isNearBottom = metrics.isNearBottom

        // Never fight user gestures. Detect upward/downward intent directly
        // from offset movement while the user is dragging or coasting.
        if phase.isUserDriven {
            if let previous {
                let wasOverscrolledPastBottom = previous.contentOffsetY > previous.maxOffsetY + 2
                let offsetDelta = metrics.contentOffsetY - previous.contentOffsetY
                if phase == .interacting {
                    if offsetDelta < -Self.upwardDragDeltaThreshold,
                       !wasOverscrolledPastBottom,
                       metrics.distanceFromBottom > Self.upwardDragDistanceThreshold {
                        userDraggedUpInCurrentGesture = true
                        userDraggedDownInCurrentGesture = false
                        isFollowing = false
                    } else if offsetDelta > Self.upwardDragDeltaThreshold {
                        userDraggedDownInCurrentGesture = true
                        if metrics.distanceFromBottom <= Self.strictReengageThreshold {
                            userDraggedUpInCurrentGesture = false
                        }
                    }
                }
            }
            if !metrics.isNearBottom && !userDraggedDownInCurrentGesture {
                isFollowing = false
            }
            return .none
        }

        // Guard against a stranded scroll offset when a tall streamed reply
        // collapses into a shorter rendered CodeBlock or collapsed ThinkBlock.
        if metrics.isStrandedPastBottom, hasMessages {
            pendingImmediateSnap = false
            lastRequestedTargetOffsetY = metrics.maxOffsetY
            idleCatchupsForCurrentTarget = 0
            return .snapToBottom(targetOffsetY: metrics.maxOffsetY)
        }

        guard isFollowing, hasMessages else { return .none }

        if pendingImmediateSnap {
            pendingImmediateSnap = false
            lastRequestedTargetOffsetY = metrics.maxOffsetY
            idleCatchupsForCurrentTarget = 0
            if metrics.distanceFromBottom > Self.followEpsilon {
                return .snapToBottom(targetOffsetY: metrics.maxOffsetY)
            }
            return .none
        }

        guard metrics.distanceFromBottom > Self.followEpsilon else {
            lastRequestedTargetOffsetY = metrics.maxOffsetY
            idleCatchupsForCurrentTarget = 0
            return .none
        }

        let targetChanged = lastRequestedTargetOffsetY.map {
            abs(metrics.maxOffsetY - $0) > Self.targetChangeEpsilon
        } ?? true

        if targetChanged {
            lastRequestedTargetOffsetY = metrics.maxOffsetY
            idleCatchupsForCurrentTarget = 0
            return .followBottom(targetOffsetY: metrics.maxOffsetY, animated: true)
        }

        return .none
    }
}

/// Reference-type holder so high-frequency scroll geometry updates mutate
/// tracking state without invalidating `CodingAssistantView.body` on every frame,
/// and coalesce `ScrollPosition` writes outside `onScrollGeometryChange`.
@MainActor
final class ConversationScrollTracker {
    var state = ConversationAutoFollowState()
    private var scheduledFlush: Task<Void, Never>?
    private var pendingAction: ConversationScrollAction = .none
    private var pendingLargeJump = false

    func cancelPendingFlush() {
        scheduledFlush?.cancel()
        scheduledFlush = nil
        pendingAction = .none
        pendingLargeJump = false
    }

    /// Coalesces scroll mutations to run right after the current SwiftUI layout
    /// pass, preventing same-frame `OnScrollGeometryChange` re-entrancy warnings
    /// and ensuring every follow step targets the newest post-layout metrics.
    func enqueue(
        _ action: ConversationScrollAction,
        largeJump: Bool = false,
        perform: @escaping @MainActor (ConversationScrollAction, ConversationScrollMetrics?, Bool) -> Void
    ) {
        if action != .none {
            switch (pendingAction, action) {
            case (_, .snapToBottom):
                pendingAction = action
                pendingLargeJump = false
            case (.snapToBottom, _):
                break
            default:
                pendingAction = action
                pendingLargeJump = pendingLargeJump || largeJump
            }
        }
        guard scheduledFlush == nil else { return }
        scheduledFlush = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.scheduledFlush = nil
            let actionToRun = self.pendingAction
            let isLargeJump = self.pendingLargeJump
            self.pendingAction = .none
            self.pendingLargeJump = false
            guard !self.state.phase.isUserDriven else {
                perform(.none, self.state.lastMetrics, false)
                return
            }
            perform(actionToRun, self.state.lastMetrics, isLargeJump)
        }
    }
}

/// Attaches smooth, interruptible streaming auto-follow to a `ScrollView`
/// that normally begins at the top and follows incoming streamed output.
struct StreamingAutoFollowModifier<Trigger: Equatable>: ViewModifier {
    let isActive: Bool
    let followTrigger: Trigger

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollPosition = ScrollPosition()
    @State private var tracker = ConversationScrollTracker()

    func body(content: Content) -> some View {
        content
            .scrollPosition($scrollPosition)
            .onAppear {
                tracker.state.isFollowing = isActive
            }
            .onDisappear {
                tracker.cancelPendingFlush()
            }
            .onChange(of: followTrigger) { _, _ in
                guard isActive else { return }
                let action = tracker.state.beginFollowingTurn(hasMessages: true)
                schedule(action, largeJump: true)
            }
            .onScrollPhaseChange { oldPhase, newPhase, context in
                let metrics = ConversationScrollMetrics.evaluate(
                    contentOffsetY: context.geometry.contentOffset.y,
                    containerHeight: context.geometry.containerSize.height,
                    contentHeight: context.geometry.contentSize.height,
                    topInset: context.geometry.contentInsets.top,
                    bottomInset: context.geometry.contentInsets.bottom
                )
                let action = tracker.state.scrollPhaseChanged(
                    from: ConversationScrollPhase(oldPhase),
                    to: ConversationScrollPhase(newPhase),
                    metrics: metrics,
                    hasMessages: isActive
                )
                if tracker.state.phase.isUserDriven {
                    tracker.cancelPendingFlush()
                }
                schedule(action, largeJump: false)
            }
            .onScrollGeometryChange(for: ConversationScrollMetrics.self) { geometry in
                ConversationScrollMetrics.evaluate(
                    contentOffsetY: geometry.contentOffset.y,
                    containerHeight: geometry.containerSize.height,
                    contentHeight: geometry.contentSize.height,
                    topInset: geometry.contentInsets.top,
                    bottomInset: geometry.contentInsets.bottom
                )
            } action: { _, metrics in
                let action = tracker.state.scrollGeometryChanged(
                    to: metrics,
                    hasMessages: isActive
                )
                schedule(action, largeJump: false)
            }
    }

    private func schedule(_ action: ConversationScrollAction, largeJump: Bool) {
        guard action != .none else { return }
        tracker.enqueue(action, largeJump: largeJump) { queuedAction, latestMetrics, isLargeJump in
            apply(queuedAction, metrics: latestMetrics, largeJump: isLargeJump)
        }
    }

    private func apply(
        _ action: ConversationScrollAction,
        metrics: ConversationScrollMetrics?,
        largeJump: Bool
    ) {
        switch action {
        case .none:
            return
        case .snapToBottom:
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                if let metrics {
                    scrollPosition.scrollTo(y: metrics.bottomScrollPositionY)
                } else {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
        case .followBottom(_, let animated):
            let performScroll = {
                if let metrics {
                    scrollPosition.scrollTo(y: metrics.bottomScrollPositionY)
                } else {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
            if !animated || reduceMotion {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { performScroll() }
            } else {
                withAnimation(largeJump ? AppAnimation.state : .smooth(duration: 0.2)) {
                    performScroll()
                }
            }
        }
    }
}

extension View {
    func streamingAutoFollow<Trigger: Equatable>(
        isActive: Bool,
        followTrigger: Trigger
    ) -> some View {
        modifier(StreamingAutoFollowModifier(isActive: isActive, followTrigger: followTrigger))
    }
}

/// Splits a completed assistant reply into ordered prose, fenced code,
/// `<think>` reasoning, and `$$` display-math blocks by always taking whichever
/// delimiter appears earliest in the remaining text.
///
/// Checking delimiters in source order (rather than fixed priority) prevents a
/// `$$` or `<think>` substring inside a fenced HTML/JS block from splitting the
/// fence and dumping raw source code into the Markdown prose parser.
enum AssistantMarkdownBlockParser {
    enum Block: Equatable, Sendable {
        case text(String)
        case code(String, String)
        case thinking(String, Bool)
        case math(String)
    }

    private enum DelimiterKind {
        case think, math, fence
    }

    static func parse(_ text: String) -> [Block] {
        var blocks: [Block] = []
        let normalized = (!text.contains("<think>") && text.contains("</think>"))
            ? "<think>" + text
            : text
        var remaining = normalized[...]

        while !remaining.isEmpty {
            let candidates: [(DelimiterKind, Range<Substring.Index>)] = [
                remaining.range(of: "<think>").map { (.think, $0) },
                remaining.range(of: "$$").map { (.math, $0) },
                remaining.range(of: "```").map { (.fence, $0) },
            ].compactMap { $0 }

            guard let (kind, range) = candidates.min(by: { $0.1.lowerBound < $1.1.lowerBound }) else {
                blocks.append(.text(String(remaining)))
                break
            }

            switch kind {
            case .think:
                let before = String(remaining[..<range.lowerBound])
                if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(.text(before))
                }
                remaining = remaining[range.upperBound...]
                if let thinkEnd = remaining.range(of: "</think>") {
                    let tc = String(remaining[..<thinkEnd.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    blocks.append(.thinking(tc, false))
                    remaining = remaining[thinkEnd.upperBound...]
                    if remaining.hasPrefix("\n") { remaining = remaining.dropFirst() }
                } else {
                    // Still open — model is mid-reasoning.
                    blocks.append(.thinking(
                        String(remaining).trimmingCharacters(in: .whitespacesAndNewlines),
                        true
                    ))
                    remaining = ""
                }

            case .math:
                // Display math: $$ ... $$. Inline math ($x$) is left as text
                // because $ collides with shell prompts and JS template strings.
                let before = String(remaining[..<range.lowerBound])
                let afterOpen = remaining[range.upperBound...]
                if let mathEnd = afterOpen.range(of: "$$") {
                    if !before.isEmpty { blocks.append(.text(before)) }
                    let latex = String(afterOpen[..<mathEnd.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    blocks.append(.math(latex))
                    remaining = afterOpen[mathEnd.upperBound...]
                    if remaining.hasPrefix("\n") { remaining = remaining.dropFirst() }
                } else {
                    // Unterminated $$ — keep as literal prose and continue
                    // scanning so any fenced code block after it still parses.
                    blocks.append(.text(before + "$$"))
                    remaining = afterOpen
                }

            case .fence:
                let before = String(remaining[..<range.lowerBound])
                if !before.isEmpty { blocks.append(.text(before)) }
                remaining = remaining[range.upperBound...]

                let langEnd = remaining.firstIndex(of: "\n") ?? remaining.endIndex
                let lang = String(remaining[..<langEnd]).trimmingCharacters(in: .whitespaces)
                if langEnd < remaining.endIndex {
                    remaining = remaining[remaining.index(after: langEnd)...]
                } else {
                    remaining = ""
                }

                if let fenceEnd = remaining.range(of: "```") {
                    let code = String(remaining[..<fenceEnd.lowerBound])
                    blocks.append(.code(lang, code))
                    remaining = remaining[fenceEnd.upperBound...]
                    if remaining.hasPrefix("\n") { remaining = remaining.dropFirst() }
                } else {
                    blocks.append(.code(lang, String(remaining)))
                    remaining = ""
                }
            }
        }
        return blocks
    }
}

// MARK: - CodeBlock

/// File naming and HTML detection for the code box's save / preview actions.
enum CodeBlockFile {
    private static let extensions = [
        "javascript": "js", "typescript": "ts", "python": "py", "bash": "sh",
        "shell": "sh", "zsh": "sh", "markdown": "md", "kotlin": "kt", "ruby": "rb",
        "rust": "rs", "csharp": "cs", "c#": "cs", "c++": "cpp", "objective-c": "m",
        "objc": "m", "yaml": "yml", "htm": "html", "text": "txt", "plaintext": "txt"
    ]

    private static func tag(_ language: String) -> String {
        language.split(separator: " ").first.map { $0.lowercased() } ?? ""
    }

    /// Models often drop the fence tag on a full page, so an untagged block
    /// that opens like an HTML document counts too.
    static func isHTML(language: String, code: String) -> Bool {
        let tag = tag(language)
        if tag == "html" || tag == "htm" { return true }
        guard tag.isEmpty else { return false }
        let head = code.prefix(200).lowercased()
        return head.contains("<!doctype html") || head.contains("<html")
    }

    /// Tags such as `swift`, `json` or `css` already are the extension.
    /// Anything else that isn't a plain short word saves as text, which also
    /// keeps model-written tags from steering the file name.
    static func filename(language: String, code: String) -> String {
        if isHTML(language: language, code: code) { return "code.html" }
        let tag = tag(language)
        let ext = extensions[tag]
            ?? (tag.range(of: "^[a-z0-9]{1,8}$", options: .regularExpression) != nil ? tag : "txt")
        return "code.\(ext)"
    }
}

/// Export-only document: the code exactly as shown in the box.
private struct CodeFileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { text = "" }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct CodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false
    @State private var saved = false
    @State private var showPreview = false
    @State private var showExporter = false
    @Environment(\.koduTheme) private var T

    private var filename: String { CodeBlockFile.filename(language: language, code: code) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header: lang label + preview (HTML only) / save / copy
            HStack(spacing: Space.hair) {
                Text((language.isEmpty ? "code" : language).lowercased())
                    .font(T.mono(9, .regular))
                    .foregroundColor(T.ink2)
                Spacer()
                if CodeBlockFile.isHTML(language: language, code: code) {
                    headerButton(label: "preview", icon: "play.fill", tint: T.accent) {
                        showPreview = true
                    }
                    .accessibilityIdentifier("code.preview")
                }
                headerButton(label: saved ? "saved" : "save",
                             icon: saved ? "checkmark" : "square.and.arrow.down",
                             tint: saved ? T.good : T.ink2) {
                    showExporter = true
                }
                .accessibilityIdentifier("code.save")
                headerButton(label: copied ? "copied" : "copy",
                             icon: copied ? "checkmark" : "doc.on.doc",
                             tint: copied ? T.good : T.ink2) {
                    UIPasteboard.general.string = code
                    flash($copied)
                    // One-time AI-generated-code reminder — shown only on the
                    // first copy ever. Subsequent copies are silent.
                    LegalAcceptanceManager.shared.markCodeCopiedAndWarnIfNeeded()
                }
                .accessibilityIdentifier("code.copy")
            }
            .padding(.leading, Space.s)
            .padding(.trailing, Space.xxs)
            .background(T.surface2)
            .overlay(alignment: .bottom) {
                Rectangle().fill(T.rule).frame(height: 1)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(T.mono(11))
                    .foregroundColor(T.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(Space.s)
                    .textSelection(.enabled)
            }
        }
        .background(T.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radius.inner))
        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
        .sheet(isPresented: $showPreview) {
            HTMLPreviewSheet(html: code)
        }
        .fileExporter(
            isPresented: $showExporter,
            document: CodeFileDocument(text: code),
            contentType: UTType(filenameExtension: (filename as NSString).pathExtension) ?? .plainText,
            defaultFilename: filename
        ) { result in
            switch result {
            case .success: flash($saved)
            case .failure: ToastCenter.shared.error("Your content could not be saved.")
            }
        }
    }

    /// The buttons carry the header's vertical padding so the tap target is
    /// taller than the 9 pt label.
    private func headerButton(label: LocalizedStringKey, icon: String, tint: Color,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Space.xxs) {
                Image(systemName: icon)
                    .font(.system(.caption2))
                Text(label)
                    .font(T.mono(9))
            }
            .foregroundColor(tint)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func flash(_ flag: Binding<Bool>) {
        withAnimation { flag.wrappedValue = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { flag.wrappedValue = false }
        }
    }
}

// MARK: - HTML preview
//
// Runs a model-written page in a throwaway web view. Local inference must
// never turn into silent network traffic, so the page gets no network at
// all: a Content-Security-Policy placed ahead of the model's markup blocks
// every remote load (scripts, styles, images, fonts, fetch, WebSocket) and
// the navigation delegate refuses to leave the page.

struct HTMLPreviewSheet: View {
    let html: String
    @State private var reload = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HTMLPreviewWebView(html: html)
                    .id(reload)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .stroke(T.rule, lineWidth: 1)
                    )
                    .padding(.horizontal, Space.s)
                    .padding(.top, Space.s)
                    .accessibilityIdentifier("code.preview.web")
                Label("sandboxed preview · network blocked", systemImage: "lock.fill")
                    .font(T.mono(10))
                    .foregroundColor(T.ink3)
                    .padding(.vertical, Space.s)
            }
            .background(T.bg)
            .navigationTitle("Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("refresh", systemImage: "arrow.clockwise") { reload += 1 }
                }
            }
        }
    }
}

private struct HTMLPreviewWebView: UIViewRepresentable {
    let html: String

    /// A real (never-resolving) origin instead of `about:blank`, so pages
    /// that use localStorage work; the store itself is in-memory only.
    static let origin = URL(string: "https://preview.invalid/")!
    static let policy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; "
        + "style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; "
        + "font-src data:; form-action 'none'; base-uri 'none'"

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // ponytail: CSP has no WebRTC directive in WebKit, so drop the API
        // instead. Covers the page's own scripts; use a WKContentRuleList +
        // custom scheme if previews ever host untrusted third-party pages.
        config.userContentController.addUserScript(WKUserScript(
            source: "delete window.RTCPeerConnection; delete window.webkitRTCPeerConnection;",
            injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        // The parser keeps these in <head> and folds the model's own
        // <!doctype>/<html>/<head> into the same document.
        let head = "<!doctype html><meta http-equiv=\"Content-Security-Policy\" content=\"\(Self.policy)\">"
            + "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        view.loadHTMLString(head + html, baseURL: Self.origin)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private var started = false

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let allowed = navigationAction.navigationType != .reload
                && allows(navigationAction.request.url)
            decisionHandler(allowed ? .allow : .cancel)
        }

        /// The first load of the page, then only its own #anchors. A reload
        /// or link would hit the network, so those are refused.
        private func allows(_ url: URL?) -> Bool {
            guard var parts = url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            else { return false }
            let isAnchor = parts.fragment != nil
            parts.fragment = nil
            guard parts.url == HTMLPreviewWebView.origin else { return false }
            if isAnchor { return true }
            defer { started = true }
            return !started
        }
    }
}

// MARK: - Bucketed throttle helper

// MARK: - MathBlock
//
// Display-math block extracted from `$$...$$` in assistant markdown.
// Renders the LaTeX SOURCE in a math-coded surface (accent eyebrow + serif
// italic font + light accent border) so the expression is visually
// distinct from prose and trivially copy-pasteable into a LaTeX renderer
// or Mathematica.
//
// **This is not a real LaTeX renderer yet.** The math-coded source is
// the interim treatment until a single shared WKWebView + KaTeX bridge
// can be wired through — see comment in `parseBlocks` above for why
// per-block WKWebView is the wrong shape inside a LazyVStack. Until
// then the user gets: a clear "this is math" affordance, a tap-to-copy
// shortcut, and the original LaTeX source preserved so external tools
// can render it.

struct MathBlock: View {
    let latex: String
    @State private var copied = false
    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                Image(systemName: "function")
                    .font(.system(.caption2, weight: .semibold))
                    .foregroundColor(T.accent)
                Text("MATH · LATEX")
                    .scaledFont(size: 9, weight: .semibold, design: .monospaced)
                    .tracking(TextScale.capsTracking)
                    .foregroundColor(T.accent)
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = latex
                    HapticManager.impact(.light)
                    withAnimation { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        withAnimation { copied = false }
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundColor(copied ? T.good : T.ink3)
                        .symbolEffect(.bounce, value: copied)
                }
                .buttonStyle(.plain)
            }
            Text(latex)
                .font(.system(.subheadline, design: .serif, weight: .regular).italic())
                .foregroundColor(T.ink)
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, Space.xxs)
        }
        .padding(Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(T.accent.opacity(T.isDark ? 0.06 : 0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .stroke(T.accent.opacity(0.25), lineWidth: 0.6)
        )
    }
}

// MARK: - ThinkingBlock
// Collapsible reasoning section for Qwen3 <think>…</think> output.
// isOpen = true  → model is still reasoning (animated indicator, no expand/collapse)
// isOpen = false → reasoning complete (collapsed by default, tap to expand)

struct ThinkingBlock: View {
    let content: String
    let isOpen: Bool

    @State private var expanded = false
    @Environment(\.koduTheme) private var T

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header row
            Button {
                guard !isOpen else { return }
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack(spacing: Space.xs) {
                    if isOpen {
                        // Pulsing dot while the model is still reasoning
                        Circle()
                            .fill(T.accent)
                            .frame(width: 5, height: 5)
                            .opacity(0.9)
                    } else {
                        Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                            .font(.system(.caption2, weight: .semibold))
                            .foregroundColor(T.ink3)
                    }
                    Text(isOpen ? "reasoning…" : "reasoning")
                        .font(T.mono(10, .semibold))
                        .foregroundColor(isOpen ? T.accent : T.ink3)
                    if !isOpen {
                        Text("· \(wordCount) words")
                            .font(T.mono(9))
                            .foregroundColor(T.ink3)
                    }
                    Spacer()
                    if !isOpen {
                        Text(expanded ? "hide" : "show")
                            .font(T.mono(9))
                            .foregroundColor(T.ink3)
                    }
                }
                .padding(.horizontal, Space.s)
                .padding(.vertical, Space.xs)
            }
            .buttonStyle(.plain)
            .disabled(isOpen)

            if (expanded && !isOpen) || (isOpen && !content.isEmpty) {
                Rectangle().fill(T.rule).frame(height: 1)
                if isOpen {
                    reasoningText
                        .textSelection(.disabled)
                } else {
                    reasoningText
                        .textSelection(.enabled)
                }
            }
        }
        .background(T.surface2.opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .stroke(T.glassBorder, lineWidth: 0.5)
        )
    }

    private var reasoningText: some View {
        Text(content)
            .font(T.mono(11))
            .foregroundColor(T.ink3)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Space.s)
            .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var wordCount: Int { content.split(separator: " ").count }
}

// MARK: - Bucketed throttle helper

extension Int {
    /// Returns the integer rounded down to the nearest multiple of `step`.
    /// Used to throttle SwiftUI redraws on rapidly-changing values like the
    /// streaming chat token count — only buckets-of-24 changes fire `onChange`.
    func bucketed(by step: Int) -> Int { (self / step) * step }
}

// MARK: - LandingStatusPillView
//
// Polished model-state indicator shown under the "Meet [Model]" hero
// on the Assistant landing. Reads `CodingAssistantService.State` and
// renders:
//
//   • Pulsing concentric dot — leading glyph that "pings" outward
//     when loading or generating. Stays static (no ring) when ready
//     so the landing feels calm once the model is warm.
//   • Label — "Tap to start" / "Preparing 47%" / "Ready" / "Failed".
//     We strip the model display name from `.loading` messages
//     because the hero already shows it.
//   • Thin progress arc — appears as a subtle bar under the pill
//     when a numeric percentage is in the loading message. Gives
//     the eye something to track while weights are decoding.
//
// Lives as a dedicated View so the @State for the pulse animation
// is scoped here, not on the parent CodingAssistantView (which
// already has plenty of state of its own).

private struct LandingStatusPillView: View {
    let state: CodingAssistantService.ServiceState
    let modelName: String
    let theme: KoduTheme
    /// Invoked by the Repair/Retry button shown only in the `.failed` state.
    var onRepair: (() -> Void)? = nil

    @State private var pulseOn = false

    var body: some View {
        let (label, badge, color, percent) = unpack()
        let isActive = isActiveState

        VStack(spacing: Space.xs) {
            HStack(spacing: Space.s) {
                pulseDot(color: color, active: isActive)
                Text(label)
                    .font(theme.mono(10.5, .semibold))
                    .foregroundColor(color)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let badge {
                    Text(badge)
                        .font(theme.mono(8.5, .semibold))
                        .foregroundColor(color)
                        .padding(.horizontal, Space.xs)
                        .padding(.vertical, Space.hair)
                        .background(
                            Capsule()
                                .fill(color.opacity(theme.isDark ? 0.22 : 0.12))
                        )
                        .overlay(
                            Capsule()
                                .stroke(color.opacity(0.25), lineWidth: 0.5)
                        )
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.xs)
            .kGlassCapsule(tint: color.opacity(theme.isDark ? 0.20 : 0.12))

            // Thin progress arc — only visible when we have a numeric
            // percent. 1.5pt tall, slightly inset, accent-colored.
            if let percent {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(color.opacity(0.15))
                        .frame(height: 2)
                    GeometryReader { geo in
                        Capsule()
                            .fill(color)
                            .frame(width: max(8, geo.size.width * CGFloat(percent / 100)),
                                   height: 2)
                            .animation(.easeOut(duration: 0.4), value: percent)
                    }
                    .frame(height: 2)
                }
                .frame(width: 140)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Failed loads strand the user on the landing with no action — give
            // them a one-tap recovery. The reload self-heals an incomplete
            // install: a tokenizer-less staged dir is now rejected, so load()
            // falls back to the repo-id config and HubApi re-fetches the
            // missing files (e.g. tokenizer.json).
            if case .failed = state, let onRepair {
                Button {
                    HapticManager.impact(.light)
                    onRepair()
                } label: {
                    HStack(spacing: Space.xs) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(.caption2, weight: .semibold))
                        Text("Repair & retry")
                            .font(theme.mono(10.5, .semibold))
                    }
                }
                .glassButton(prominent: true)
                .padding(.top, Space.hair)
            }
        }
        .animation(.easeOut(duration: 0.25), value: label)
        .onAppear { startPulse(active: isActive) }
        .onChange(of: isActive) { _, nowActive in
            startPulse(active: nowActive)
        }
    }

    // MARK: - Pulse dot

    @ViewBuilder
    private func pulseDot(color: Color, active: Bool) -> some View {
        ZStack {
            // Outer "ping" ring — only animates while active.
            if active {
                Circle()
                    .stroke(color, lineWidth: 1.2)
                    .frame(width: 9, height: 9)
                    .scaleEffect(pulseOn ? 2.4 : 1.0)
                    .opacity(pulseOn ? 0 : 0.65)
            }
            // Solid core.
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
        }
        .frame(width: Size.glyph, height: Size.glyph)
    }

    private func startPulse(active: Bool) {
        guard active else {
            pulseOn = false
            return
        }
        // Reset then drive a 1.4s outward "ping" on repeat.
        pulseOn = false
        withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) {
            pulseOn = true
        }
    }

    // MARK: - State → label/color/percent

    /// True when the model is actively doing something — used to gate
    /// the pulse animation. Generating + loading both pulse; ready /
    /// failed / unloaded stay still.
    private var isActiveState: Bool {
        switch state {
        case .loading, .generating: return true
        default:                    return false
        }
    }

    /// Maps the assistant state to display values:
    ///   • label — short, human-readable, with the model name stripped
    ///     out of loading messages so we don't dup it under the hero.
    ///   • color — semantic; matches Kodu palette.
    ///   • percent — 0..100 numeric percent when extractable from a
    ///     `Preparing 47%` / `Downloading 12%` style message. nil when
    ///     not present, which hides the progress arc.
    private func unpack() -> (String, String?, Color, Double?) {
        switch state {
        case .unloaded:
            return ("Tap to start", nil, theme.ink3, nil)

        case .loading(let raw):
            // Strip "[Model Name]" so the pill stays compact.
            let stripped = raw
                .replacingOccurrences(of: " \(modelName)", with: "")
                .replacingOccurrences(of: modelName, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let percent = parsePercent(from: stripped)
            let title = compactTitle(from: stripped)
            // Use rose accent for "Preparing" (cache warmup), warn
            // amber for "Downloading" (network).
            let isDownloading = stripped.lowercased().hasPrefix("downloading")
            let color = isDownloading ? theme.warn : theme.accent
            let badge = percent.map { "\(Int($0))%" }
            return (title.isEmpty ? (isDownloading ? "Downloading" : "Preparing") : title,
                    badge, color, percent)

        case .ready:
            return ("Ready", nil, theme.good, nil)

        case .generating:
            return ("Generating", nil, theme.accent, nil)

        case .failed:
            return ("Failed to load", nil, theme.bad, nil)
        }
    }

    /// Extracts a numeric percent from "Preparing 47%" / "Downloading 12%".
    /// Returns nil when the message has no `<digits>%` pattern (e.g.
    /// the opening "Preparing X…" tick before HubApi reports a rate).
    private func parsePercent(from msg: String) -> Double? {
        guard let pctIdx = msg.firstIndex(of: "%") else { return nil }
        let pre = msg[..<pctIdx]
        // Walk backwards to find the digits.
        var digits = ""
        for c in pre.reversed() {
            if c.isNumber {
                digits = String(c) + digits
            } else if !digits.isEmpty {
                break
            }
        }
        return Double(digits)
    }

    private func compactTitle(from msg: String) -> String {
        let trimmed = msg
            .replacingOccurrences(of: #"\s+\d+%$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "" }
        return first.uppercased() + trimmed.dropFirst()
    }
}
