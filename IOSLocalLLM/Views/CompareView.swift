import SwiftUI

// MARK: - CompareView
// Side-by-side A/B comparison of two models against the same prompt. Sequential
// runs (not parallel — we only have one GPU and one model at a time loadable),
// but the results stay pinned so the user can scan both replies and pick a
// winner. Records TTFT + tokens/sec under each reply.
//
// Use case: "which model is best for code on my device?" — type one prompt,
// run it against any two installed models (presets OR downloaded OR custom),
// compare quality AND speed, then vote. Votes feed ModelArenaStore, which
// keeps a persisted per-device Elo leaderboard shown right below.
//
// Two testing aids on top of the raw A/B:
//   • Blind mode — hides model names and randomizes which pick lands in
//     panel A vs B, so the vote reflects output quality, not brand bias.
//     Names reveal the moment a winner is chosen.
//   • Quantization / runtime axis — the result card shows each model's
//     subtitle (e.g. "4-bit" vs "8-bit") and runtime badge, so pitting
//     Qwen3-4B 4-bit against its 8-bit sibling measures the quality↔
//     speed↔memory trade-off on the user's own hardware.

struct CompareView: View {

    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject private var assistant = CodingAssistantService.shared
    @ObservedObject private var center = ModelDownloadCenter.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var loc = LocalizationService.shared

    @State private var prompt: String = ""
    @State private var modelAID: String = AssistantModelCatalog.presets[0].id
    @State private var modelBID: String = AssistantModelCatalog.presets.count > 1
        ? AssistantModelCatalog.presets[1].id
        : AssistantModelCatalog.presets[0].id
    @State private var resultA: RunResult?
    @State private var resultB: RunResult?
    @State private var isRunning = false
    @State private var runLabel: String = ""
    @State private var compareTask: Task<Void, Never>?

    /// Hide model identity while judging. When on, panels read "Model A" /
    /// "Model B" and the two picks are randomly assigned to the slots.
    @State private var blindMode = false
    /// Flips true once a winner is chosen (or the user taps reveal), at
    /// which point blind labels turn back into real model names.
    @State private var revealed = false
    /// The outcome the user voted, kept so the chosen panel can be marked.
    @State private var votedOutcome: ModelArenaStore.Outcome?

    struct RunResult: Identifiable {
        let id = UUID()
        let modelID: String
        let modelName: String
        let subtitle: String      // quant/size line, e.g. "4-bit · 2.3 GB"
        let runtimeLabel: String  // "MLX" / "GGUF"
        let text: String
        let ttftMs: Double
        let tokensPerSec: Double
        let wallMs: Double
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    header
                    promptCard
                    pickerCard
                    optionsCard
                    runButton
                    resultsGrid
                    if resultA != nil && resultB != nil { votingCard }
                    ArenaLeaderboardCard(lane: .text)
                }
                .padding(.bottom, Space.l)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(loc.t("Done"), systemImage: "checkmark") { dismiss() }.foregroundColor(T.ink)
                }
            }
            .onAppear {
                seedEligibleModelsIfNeeded()
            }
            .onDisappear {
                compareTask?.cancel()
                compareTask = nil
                if isRunning {
                    assistant.stopGeneration()
                    isRunning = false
                }
            }
        }
    }

    private func seedEligibleModelsIfNeeded() {
        let eligible = eligibleModels
        guard !eligible.isEmpty else { return }
        if !eligible.contains(where: { $0.id == modelAID }) {
            modelAID = eligible[0].id
        }
        if !eligible.contains(where: { $0.id == modelBID }) || modelBID == modelAID {
            modelBID = eligible.first(where: { $0.id != modelAID })?.id ?? eligible[0].id
        }
    }

    // MARK: - Selectable models (presets + downloaded + custom imports)

    /// Every model the chat runtime can actually load — built-in presets
    /// plus anything pulled via HF Search / custom repo / Files import.
    /// Previously the picker only offered presets, so you couldn't A/B a
    /// model you'd downloaded yourself against a built-in.
    private var selectableModels: [AssistantModel] {
        var out = AssistantModelCatalog.presets
        var seen = Set(out.map(\.repoID))
        for m in center.models where m.category == .assistant && m.isReady && !m.isRequired {
            let descriptor = LocalModelRegistry.descriptor(for: m, forcedRole: .assistant)
            guard !seen.contains(descriptor.repoID) else { continue }
            seen.insert(descriptor.repoID)
            if let assistantModel = descriptor.assistantModel {
                out.append(assistantModel)
            }
        }
        return out
    }

    /// Models that fit the same live load budget as the assistant picker.
    /// Compare runs sequentially, so the binding limit is whether each model
    /// can load by itself on this device right now.
    private var eligibleModels: [AssistantModel] {
        selectableModels.filter { model in
            switch MemoryAdvisor.fit(forFootprint: MemoryAdvisor.estimatedFootprint(for: model.id), runtime: model.runtime) {
            case .fits:  return true
            case .tight: return settings.showEdgeModels
            case .over:  return false
            }
        }
    }

    private func model(forID id: String) -> AssistantModel? {
        selectableModels.first { $0.id == id }
    }

    // MARK: - Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            KCaption(text: "COMPARE")
            KPageTitle(title: "a/b models", size: 28)
            KMono(text: "one prompt · two models · pick a winner · build a leaderboard",
                  size: 11, color: T.ink3)
                .padding(.top, Space.hair)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xxs)
    }

    private var promptCard: some View {
        KSection(title: "prompt") {
            ZStack(alignment: .topLeading) {
                if prompt.isEmpty {
                    Text(loc.t("Enter a prompt to compare both models…"))
                        .font(T.mono(12))
                        .foregroundColor(T.ink3)
                        .padding(.horizontal, Space.s)
                        .padding(.vertical, Space.s)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextEditor(text: $prompt)
                    .font(T.mono(12))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 80, maxHeight: 180)
                    .padding(Space.xs)
                    .accessibilityLabel(loc.t("Comparison prompt"))
            }
            .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface2))
            .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
            .padding(Space.s)
        }
    }

    private var pickerCard: some View {
        KSection(title: "contestants") {
            VStack(spacing: Space.s) {
                modelPickerRow(label: "model a", binding: $modelAID)
                modelPickerRow(label: "model b", binding: $modelBID)
            }
            .padding(Space.s)
        }
    }

    @ViewBuilder
    private func modelPickerRow(label: String, binding: Binding<String>) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
            : AnyLayout(HStackLayout(alignment: .center, spacing: Space.s))
        layout {
            KMono(text: label, size: 11, color: T.ink3)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
            Menu {
                ForEach(eligibleModels, id: \.id) { m in
                    Button(m.displayName) { binding.wrappedValue = m.id }
                }
            } label: {
                HStack {
                    Text(displayName(for: binding.wrappedValue))
                        .font(T.mono(12, .semibold))
                        .foregroundColor(T.ink)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .truncationMode(.middle)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(.caption2))
                        .foregroundColor(T.ink3)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, Space.s).padding(.vertical, Space.s)
                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface2))
                .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
            }
        }
    }

    private func displayName(for id: String) -> String {
        model(forID: id)?.displayName ?? id
    }

    private var optionsCard: some View {
        KSection(title: "options") {
            Toggle(isOn: $blindMode) {
                VStack(alignment: .leading, spacing: Space.hair) {
                    Text("blind mode")
                        .font(T.mono(12, .semibold))
                        .foregroundColor(T.ink)
                    KMono(text: "hide names + randomize panels so you judge output, not brand",
                          size: 9, color: T.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(T.accent)
            .padding(Space.s)
        }
    }

    private var runButton: some View {
        VStack(spacing: Space.s) {
            Button {
                compareTask?.cancel()
                compareTask = Task { await runCompare() }
                HapticManager.impact(.medium)
            } label: {
                HStack(spacing: Space.xs) {
                    if isRunning {
                        ProgressView().tint(T.bg).scaleEffect(0.7)
                    } else {
                        Image(systemName: "play.fill").font(.system(.caption2))
                    }
                    Text(LocalizationService.shared.t(isRunning ? "Running {{0}}" : "run both")
                        .replacingOccurrences(of: "{{0}}", with: LocalizationService.shared.t(runLabel)))
                        .font(T.mono(12, .semibold))
                }
            }
            .glassButton(prominent: true)
            .disabled(!canRun)
            .opacity(canRun ? 1 : 0.5)
            if modelAID == modelBID {
                Text("pick two different models to compare").font(T.mono(10)).foregroundColor(T.warn)
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.top, Space.xxs)
    }

    private var canRun: Bool {
        !isRunning && !prompt.trimmingCharacters(in: .whitespaces).isEmpty && modelAID != modelBID
    }

    @ViewBuilder
    private var resultsGrid: some View {
        if resultA != nil || resultB != nil {
            KSection(title: "results") {
                VStack(spacing: 0) {
                    if let a = resultA { resultPanel(a, slot: "A") }
                    if resultA != nil && resultB != nil {
                        Rectangle().fill(T.rule).frame(height: 1)
                    }
                    if let b = resultB { resultPanel(b, slot: "B") }
                }
                .padding(Space.s)
            }
        }
    }

    @ViewBuilder
    private func resultPanel(_ r: RunResult, slot: String) -> some View {
        // While blind and unrevealed, show the neutral slot label; otherwise
        // the real model name + its quant/runtime metadata.
        let hideIdentity = blindMode && !revealed
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(hideIdentity ? "Model \(slot)" : r.modelName)
                    .font(T.mono(12, .semibold))
                    .foregroundColor(T.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !hideIdentity {
                    Text(r.runtimeLabel)
                        .font(T.mono(8, .semibold))
                        .foregroundColor(T.ink2)
                        .padding(.horizontal, Space.xs).padding(.vertical, Space.hair)
                        .background(Capsule().fill(T.ink2.opacity(0.10)))
                }
                if votedOutcome != nil, isWinnerSlot(slot) {
                    Text("WINNER")
                        .font(T.mono(8, .bold)).tracking(TextScale.capsTracking)
                        .foregroundColor(T.accent)
                        .padding(.horizontal, Space.xs).padding(.vertical, Space.hair)
                        .background(Capsule().fill(T.accent.opacity(0.14)))
                }
                Spacer()
                HStack(spacing: Space.s) {
                    KMono(text: String(format: "%.0f ms", r.ttftMs), size: 10, color: T.accent)
                    KMono(text: String(format: "%.1f t/s", r.tokensPerSec), size: 10, color: T.accent)
                }
            }
            if !hideIdentity, !r.subtitle.isEmpty {
                KMono(text: r.subtitle, size: 9, color: T.ink3)
            }
            Text(r.text)
                .font(T.sans(13))
                .foregroundColor(T.ink2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Space.s)
    }

    /// True when `slot` ("A"/"B") corresponds to the model the user voted for.
    private func isWinnerSlot(_ slot: String) -> Bool {
        switch votedOutcome {
        case .aWins: return slot == "A"
        case .bWins: return slot == "B"
        default:     return false   // ties / no vote → no crown
        }
    }

    // MARK: - Voting

    @ViewBuilder
    private var votingCard: some View {
        KSection(title: "verdict") {
            VStack(spacing: Space.s) {
                if let outcome = votedOutcome {
                    HStack(spacing: Space.xs) {
                        Image(systemName: "checkmark.seal.fill").foregroundColor(T.accent)
                        Text(verdictLabel(outcome))
                            .font(T.mono(11, .semibold))
                            .foregroundColor(T.ink)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    KMono(text: blindMode ? "which answer is better? names reveal after you choose"
                                          : "which model answered better?",
                          size: 10, color: T.ink3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: Space.s) {
                        voteButton(title: loc.t("A wins"), outcome: .aWins)
                        voteButton(title: loc.t("tie"), outcome: .tie)
                        voteButton(title: loc.t("B wins"), outcome: .bWins)
                    }
                }
            }
            .padding(Space.s)
        }
    }

    @ViewBuilder
    private func voteButton(title: String, outcome: ModelArenaStore.Outcome) -> some View {
        Button {
            castVote(outcome)
            HapticManager.impact(.medium)
        } label: {
            Text(title)
                .font(T.mono(11, .semibold))
                .foregroundColor(T.ink)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Space.s)
                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface2))
                .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func verdictLabel(_ outcome: ModelArenaStore.Outcome) -> String {
        guard let a = resultA, let b = resultB else { return LocalizationService.shared.t("recorded") }
        switch outcome {
        case .aWins: return LocalizationService.shared.t("\(a.modelName) wins — recorded to standings")
        case .bWins: return LocalizationService.shared.t("\(b.modelName) wins — recorded to standings")
        case .tie:   return LocalizationService.shared.t("tie — recorded to standings")
        }
    }

    private func castVote(_ outcome: ModelArenaStore.Outcome) {
        guard let a = resultA, let b = resultB else { return }
        ModelArenaStore.shared.record(
            lane: .text,
            a: (id: a.modelID, name: a.modelName),
            b: (id: b.modelID, name: b.modelName),
            outcome: outcome
        )
        votedOutcome = outcome
        revealed = true   // unmask names now that the vote is in
    }

    // MARK: - Run

    private func runCompare() async {
        guard let pickA = model(forID: modelAID),
              let pickB = model(forID: modelBID)
        else { return }
        isRunning = true
        defer { isRunning = false }
        resultA = nil
        resultB = nil
        votedOutcome = nil
        revealed = !blindMode   // non-blind reveals immediately

        // In blind mode, randomly map the two picks onto slots A/B so the
        // user can't infer identity from panel position.
        let (slotA, slotB) = blindMode && Bool.random()
            ? (pickB, pickA)
            : (pickA, pickB)

        // Remember chat model so we restore after.
        let original = assistant.activeModel

        guard !Task.isCancelled else { return }
        runLabel = "model a"
        await assistant.switchTo(slotA, persistAsDefault: false)
        guard !Task.isCancelled else { return }
        if case .ready = assistant.state {
            resultA = await runOne(model: slotA)
        } else {
            reportLoadFailure()
        }

        guard !Task.isCancelled else { return }
        runLabel = "model b"
        await assistant.switchTo(slotB, persistAsDefault: false)
        guard !Task.isCancelled else { return }
        if case .ready = assistant.state {
            resultB = await runOne(model: slotB)
        } else {
            reportLoadFailure()
        }

        // Restore — best effort, skipped if the sheet was dismissed mid-run
        // so Compare never mutates the active chat runtime behind the user.
        guard !Task.isCancelled else { return }
        await assistant.switchTo(original, persistAsDefault: false)
    }

    /// Doesn't name the model: in blind mode that would give the answer away.
    private func reportLoadFailure() {
        var reason: String?
        if case .failed(let message) = assistant.state { reason = message }
        ToastCenter.shared.error(
            LocalizationService.shared.t("One of the models couldn't be loaded."),
            detail: blindMode ? nil : reason
        )
    }

    private func runOne(model: AssistantModel) async -> RunResult? {
        guard !Task.isCancelled else { return nil }
        let start = Date()
        // Use a reference box so concurrent closures can mutate safely.
        final class Box: @unchecked Sendable {
            var ttft: Double = 0
            var rate: Double = 0
            var text: String = ""
            var error: String?
        }
        let b = Box()
        let messages: [ChatMessage] = [
            ChatMessage(role: .system, content: "You are concise. No filler."),
            ChatMessage(role: .user, content: prompt)
        ]
        let replyOwner = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                assistant.generate(
                    messages: messages,
                    owner: replyOwner,
                    onToken: { token in
                        if b.ttft == 0 { b.ttft = Date().timeIntervalSince(start) * 1000 }
                        b.text += token
                    },
                    onComplete: { r in
                        b.rate = r
                        cont.resume()
                    },
                    onError: { b.error = $0 }
                )
            }
        } onCancel: {
            Task { @MainActor in
                CodingAssistantService.shared.stopGeneration(owner: replyOwner)
            }
        }
        guard !Task.isCancelled else { return nil }
        if b.text.isEmpty, let error = b.error {
            ToastCenter.shared.error(error)
            return nil
        }
        let wall = Date().timeIntervalSince(start) * 1000
        return RunResult(
            modelID: model.id,
            modelName: model.displayName,
            subtitle: model.subtitle,
            runtimeLabel: model.runtime.label,
            text: b.text,
            ttftMs: b.ttft, tokensPerSec: b.rate, wallMs: wall
        )
    }
}
