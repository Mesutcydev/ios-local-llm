import SwiftUI

// MARK: - SystemStatusView
// Visible diagnostics panel showing memory, Metal, Neural Engine, and per-model
// performance history. Reached from Settings → System Status.

struct SystemStatusView: View {

    @ObservedObject private var status = SystemStatusService.shared
    @ObservedObject private var usage  = ModelUsageTracker.shared
    @ObservedObject private var assistant = CodingAssistantService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.koduTheme) private var T
    @State private var showResetUsageConfirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    // Page header
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KCaption(text: "DIAGNOSTICS")
                        KPageTitle(title: "status", size: 28)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.m)
                    .padding(.top, Space.xxs)
                    .padding(.bottom, Space.xxs)

                    memorySection
                    computeSection
                    storageSection
                    modelsSection
                    usageHistorySection
                }
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .foregroundColor(T.ink)
                }
            }
            .refreshable {
                status.refresh()
                HapticManager.impact(.light)
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            .onAppear  { status.startObserving() }
            .onDisappear { status.stopObserving() }
            .confirmationDialog(
                "Clear usage history?",
                isPresented: $showResetUsageConfirm,
                titleVisibility: .visible
            ) {
                Button("Clear Usage History", role: .destructive) {
                    usage.resetAll()
                    HapticManager.impact(.medium)
                    ToastCenter.shared.info("Usage history cleared")
                }
            } message: {
                Text("Per-model speed and run history on this device will be permanently removed.")
            }
        }
    }

    // MARK: - Memory

    private var memorySection: some View {
        KSection(title: "memory") {
            VStack(spacing: 0) {
                // Memory pressure bar
                memoryBar
                    .padding(Space.m)
                Rectangle().fill(T.rule).frame(height: 1)
                spec(rows: [
                    ("total ram",     status.snapshot.totalRAM.formattedBytes),
                    ("used by app",   status.snapshot.usedByApp.formattedBytes),
                    ("model headroom", status.snapshot.availableForML.formattedBytes),
                    ("kernel reports", status.snapshot.freeRightNow.formattedBytes),
                ])
            }
        }
    }

    @ViewBuilder
    private var memoryBar: some View {
        let used = Double(status.snapshot.usedByApp)
        let total = Double(max(status.snapshot.totalRAM, 1))
        let pct = min(1.0, used / total)
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack {
                KCaption(text: "app footprint")
                Spacer()
                Text(String(format: "%.1f%%", pct * 100))
                    .font(T.mono(11, .semibold))
                    .foregroundColor(barColor(pct))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(T.surface2).frame(height: 6)
                    Rectangle().fill(barColor(pct))
                        .frame(width: geo.size.width * pct, height: 6)
                }
            }
            .frame(height: 6)
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
    }

    private func barColor(_ pct: Double) -> Color {
        if pct >= 0.75 { return T.bad }
        if pct >= 0.5  { return T.warn }
        return T.good
    }

    // MARK: - Compute

    private var computeSection: some View {
        let activeFramework = [
            assistant.activeModel.runtime.label,
            "Metal",
            status.snapshot.supportsNeuralEngine ? "ANE" : nil
        ].compactMap { $0 }.joined(separator: " · ")
        return KSection(title: "compute") {
            spec(rows: [
                ("device",   status.snapshot.device),
                ("os",       status.snapshot.os),
                ("metal",    status.snapshot.metalDeviceName),
                ("ray-tracing",
                 status.snapshot.metalSupportsRayTracing ? "yes" : "no"),
                ("neural engine",
                 status.snapshot.supportsNeuralEngine ? "available" : "n/a"),
                ("framework", activeFramework),
            ])
        }
    }

    // MARK: - Storage

    private var storageSection: some View {
        KSection(title: "storage") {
            spec(rows: [
                ("models on disk", status.snapshot.modelStorageUsed.formattedBytes),
                ("free space",     status.snapshot.diskFree.formattedBytes),
            ])
        }
    }

    // MARK: - Models loaded right now

    private var modelsSection: some View {
        let activeTPS: Double? = assistant.tokenRate > 0
            ? assistant.tokenRate
            : (usage.lastTPS(for: assistant.activeSelectionID) ?? status.snapshot.lastQwen3TPS)
        return KSection(title: "models_active") {
            VStack(spacing: 0) {
                statusRow(label: assistant.activeDisplayName,
                          ready: assistant.state == .ready,
                          extra: activeTPS.map {
                              String(format: "%.1f t/s", $0)
                          })
                Rectangle().fill(T.rule).frame(height: 1)
                statusRow(label: "fastvlm",
                          ready: status.snapshot.fastVLMReady,
                          extra: status.snapshot.lastFastVLMTPS.map {
                              String(format: "%.1f t/s", $0)
                          })
                Rectangle().fill(T.rule).frame(height: 1)
                statusRow(label: "voice engine",
                          ready: status.snapshot.voiceEngineReady,
                          extra: nil)
            }
        }
    }

    @ViewBuilder
    private func statusRow(label: String, ready: Bool, extra: String?) -> some View {
        HStack(spacing: Space.s) {
            Text(ready ? "●" : "○")
                .font(T.mono(11))
                .foregroundColor(ready ? T.good : T.ink3)
                .accessibilityHidden(true)
            KMono(text: label, size: 12, color: T.ink)
            Spacer()
            if let extra {
                KMono(text: extra, size: 11, color: T.ink2)
            }
            KMono(text: ready ? "ready" : "idle",
                   size: 10, color: ready ? T.good : T.ink3)
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Usage history

    @ViewBuilder
    private var usageHistorySection: some View {
        let entries = usage.topRecentlyUsed
        if !entries.isEmpty {
            KSection(title: "usage_history") {
                VStack(spacing: 0) {
                    ForEach(entries, id: \.id) { entry in
                        if entry.id != entries.first?.id { Rectangle().fill(T.rule).frame(height: 1) }
                        VStack(alignment: .leading, spacing: Space.xxs) {
                            HStack {
                                KMono(text: entry.id, size: 12, weight: .semibold, color: T.ink)
                                Spacer()
                                KMono(text: entry.stat.lastUsedAt.relativeShort,
                                       size: 10, color: T.ink3)
                            }
                            HStack(spacing: Space.s) {
                                statChip("runs", "\(entry.stat.runCount)")
                                statChip("avg",
                                         String(format: "%.1f t/s", entry.stat.avgTPS))
                                statChip("tokens", "\(entry.stat.totalTokens)")
                                if entry.stat.avgLoadTimeMs > 0 {
                                    statChip("load",
                                             String(format: "%.1fs",
                                                    entry.stat.avgLoadTimeMs / 1000))
                                }
                            }
                        }
                        .padding(.horizontal, Space.m)
                        .padding(.vertical, Space.s)
                    }
                }
            }

            // Reset
            Button(role: .destructive) {
                showResetUsageConfirm = true
                HapticManager.impact(.light)
            } label: {
                Text("clear usage history")
                    .font(T.mono(11))
                    .foregroundColor(T.bad)
                    .padding(.vertical, Space.m)
                    .frame(maxWidth: .infinity, minHeight: Size.control)
                    .contentShape(Rectangle())
            }
            .padding(.horizontal, Space.m)
            .padding(.top, Space.s)
        }
    }

    @ViewBuilder
    private func statChip(_ label: String, _ value: String) -> some View {
        HStack(spacing: Space.xxs) {
            KCaption(text: label)
            KMono(text: value, size: 10, weight: .semibold, color: T.ink)
        }
    }

    // MARK: - Spec helper

    @ViewBuilder
    private func spec(rows: [(String, String)]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                if i > 0 { Rectangle().fill(T.rule).frame(height: 1) }
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: Space.hair) {
                        KMono(text: row.0, size: 11, color: T.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                        KMono(text: row.1, size: 11, color: T.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, Space.s)
                    .accessibilityElement(children: .combine)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                        KMono(text: row.0, size: 11, color: T.ink3)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: Space.s)
                        KMono(text: row.1, size: 11, color: T.ink)
                            .multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Space.s)
                    .padding(.vertical, Space.s)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
