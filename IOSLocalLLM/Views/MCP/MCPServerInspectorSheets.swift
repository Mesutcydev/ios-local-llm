import Foundation
import MCPCore
import SwiftUI
import UIKit

// MARK: - Argument Skeleton Builder

enum MCPToolArgumentTemplate {
    /// Produces a pretty-printed JSON object template seeded with required properties
    /// from an MCP tool's `inputSchema`, falling back to `"{}"` when none exist.
    static func skeleton(for inputSchema: MCPJSONValue) -> String {
        guard let properties = inputSchema["properties"]?.objectValue, !properties.isEmpty else {
            return "{}"
        }
        let required = inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let keys = required.filter { properties[$0] != nil }.sorted()
        guard !keys.isEmpty else {
            return "{}"
        }
        var object: [String: Any] = [:]
        for key in keys {
            guard let schema = properties[key] else { continue }
            object[key] = defaultValue(for: schema)
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        ), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private static func defaultValue(for schema: MCPJSONValue) -> Any {
        if let explicitDefault = schema["default"] {
            switch explicitDefault {
            case .string(let s): return s
            case .bool(let b): return b
            case .int(let i): return i
            case .double(let d): return d
            case .array: return []
            case .object: return [:]
            case .null: return ""
            }
        }
        if let firstEnum = schema["enum"]?.arrayValue?.first?.stringValue {
            return firstEnum
        }
        switch schema["type"]?.stringValue {
        case "boolean": return false
        case "integer": return 0
        case "number": return 0.0
        case "array": return []
        case "object": return [:]
        default: return ""
        }
    }
}

// MARK: - Tool Tester Sheet

struct MCPToolTesterSheet: View {
    let serverID: UUID
    let tool: MCPTool

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var argumentsJSON = "{}"
    @State private var didSeed = false
    @State private var outcome: MCPToolExecutionOutcome?
    @State private var validationError: String?
    @State private var isRunning = false
    @State private var runTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    KSection(title: tool.displayTitle, verbatim: true) {
                        VStack(alignment: .leading, spacing: Space.s) {
                            if let desc = tool.description, !desc.isEmpty {
                                Text(verbatim: desc)
                                    .font(T.sans(12))
                                    .foregroundColor(T.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: Space.xs) {
                                if tool.annotations?.readOnlyHint == true {
                                    inspectorBadge("Read-only hint", color: T.good)
                                }
                                if tool.annotations?.destructiveHint == true {
                                    inspectorBadge("Destructive hint", color: T.bad)
                                }
                                if tool.annotations?.openWorldHint == true {
                                    inspectorBadge("Open-world hint", color: T.warn)
                                }
                            }
                            DisclosureGroup(loc.t("Input schema")) {
                                ScrollView(.vertical) {
                                    Text(verbatim: tool.inputSchema.canonicalJSONString(prettyPrinted: true))
                                        .font(T.mono(10))
                                        .foregroundColor(T.ink2)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.top, Space.xs)
                                }
                                .frame(maxHeight: 180)
                            }
                            .font(T.sans(11, .medium))
                            .tint(T.accent)
                        }
                        .padding(Space.m)
                    }

                    KSection(title: "arguments (json)") {
                        VStack(alignment: .leading, spacing: Space.s) {
                            TextEditor(text: $argumentsJSON)
                                .font(T.mono(12))
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: 140)
                                .padding(Space.xs)
                                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                                .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                                .accessibilityIdentifier("mcp.tester.args")

                            if let validationError {
                                Text(verbatim: validationError)
                                    .font(T.sans(12))
                                    .foregroundColor(T.bad)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(Space.m)
                    }

                    if isRunning {
                        HStack(spacing: Space.s) {
                            ProgressView().controlSize(.small).tint(T.accent)
                            Text(loc.t("Running tool…"))
                                .font(T.sans(12))
                                .foregroundColor(T.ink2)
                        }
                        .padding(Space.m)
                    } else if let outcome {
                        KSection(title: outcome.isError ? "error (untrusted)" : "result (untrusted)") {
                            VStack(alignment: .leading, spacing: Space.s) {
                                if outcome.didRedact {
                                    Text(loc.t("Potential prompt-injection markers were neutralized."))
                                        .font(T.sans(11, .medium))
                                        .foregroundColor(T.warn)
                                }
                                Text(verbatim: outcome.text)
                                    .font(T.mono(11))
                                    .foregroundColor(outcome.isError ? T.bad : T.ink)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .accessibilityIdentifier("mcp.tester.result")
                                Button {
                                    UIPasteboard.general.string = outcome.text
                                    HapticManager.impact(.light)
                                    ToastCenter.shared.info(loc.t("Copied"))
                                } label: {
                                    Label(loc.t("Copy"), systemImage: "doc.on.doc")
                                        .font(T.sans(12, .semibold))
                                }
                                .glassButton()
                            }
                            .padding(Space.m)
                        }
                    }
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(loc.t("Test tool"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc.t("Close")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t(isRunning ? "Running…" : "Run")) { run() }
                        .disabled(isRunning)
                        .accessibilityIdentifier("mcp.tester.run")
                }
            }
            .onAppear {
                guard !didSeed else { return }
                didSeed = true
                argumentsJSON = MCPToolArgumentTemplate.skeleton(for: tool.inputSchema)
            }
            .onDisappear {
                runTask?.cancel()
                runTask = nil
            }
        }
    }

    private func inspectorBadge(_ key: String, color: Color) -> some View {
        Text(loc.t(key))
            .font(T.mono(10, .semibold))
            .foregroundColor(color)
            .padding(.horizontal, Space.xs)
            .padding(.vertical, Space.hair)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func run() {
        guard let data = argumentsJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            validationError = loc.t("Enter a valid JSON arguments object.")
            return
        }
        validationError = nil
        isRunning = true
        outcome = nil
        runTask?.cancel()
        runTask = Task {
            let result = await manager.testTool(serverID: serverID, toolName: tool.name, arguments: object)
            guard !Task.isCancelled else { return }
            outcome = result
            isRunning = false
            runTask = nil
        }
    }
}

// MARK: - Resource Reader Sheet

struct MCPResourceReaderSheet: View {
    let serverID: UUID
    let uri: String
    let title: String
    var onAttach: ((String, String) -> Void)? = nil

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var content: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    KSection(title: "uri") {
                        Text(verbatim: uri)
                            .font(T.mono(11))
                            .foregroundColor(T.ink2)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Space.m)
                    }

                    if let errorMessage {
                        KSection(title: "error") {
                            Text(verbatim: errorMessage)
                                .font(T.sans(12))
                                .foregroundColor(T.bad)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Space.m)
                        }
                    } else if let content {
                        KSection(title: "content (untrusted)") {
                            VStack(alignment: .leading, spacing: Space.s) {
                                Text(verbatim: content)
                                    .font(T.mono(11))
                                    .foregroundColor(T.ink)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    UIPasteboard.general.string = content
                                    HapticManager.impact(.light)
                                    ToastCenter.shared.info(loc.t("Copied"))
                                } label: {
                                    Label(loc.t("Copy"), systemImage: "doc.on.doc")
                                        .font(T.sans(12, .semibold))
                                }
                                .glassButton()
                            }
                            .padding(Space.m)
                        }
                    } else {
                        VStack(spacing: Space.s) {
                            ProgressView().tint(T.accent)
                            Text(loc.t("Reading resource…"))
                                .font(T.sans(12))
                                .foregroundColor(T.ink2)
                        }
                        .padding(Space.l)
                    }
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc.t("Close")) { dismiss() }
                }
                if let content, let onAttach {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(loc.t("Attach")) {
                            let serverName = manager.server(for: serverID)?.name ?? "MCP"
                            onAttach("\(serverName): \(title)", content)
                            dismiss()
                        }
                    }
                }
            }
            .task {
                do {
                    let result = try await manager.readResource(serverID: serverID, uri: uri)
                    let hasText = result.contents.contains { $0.text != nil }
                    if !hasText && !result.contents.isEmpty {
                        let mime = result.contents.first?.mimeType ?? "binary"
                        errorMessage = loc.t("Binary resource ({{0}}) cannot be attached as text.")
                            .replacingOccurrences(of: "{{0}}", with: mime)
                        return
                    }
                    content = MCPContentSanitizer.sanitize(result.renderedText, maxChars: FileAttachmentService.perFileByteCap).sanitized
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Resource Template Builder Sheet

struct MCPTemplateBuilderSheet: View {
    let serverID: UUID
    let template: MCPResourceTemplate
    var onAttach: ((String, String) -> Void)? = nil

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var values: [String: String] = [:]
    @State private var suggestions: [String: [String]] = [:]
    @State private var completionTask: Task<Void, Never>?
    @State private var resolvedContent: String?
    @State private var errorMessage: String?
    @State private var isReading = false

    private var expandedURI: String {
        template.expanding(values: values)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    KSection(title: template.displayTitle, verbatim: true) {
                        VStack(alignment: .leading, spacing: Space.s) {
                            Text(verbatim: expandedURI)
                                .font(T.mono(11))
                                .foregroundColor(T.accent)
                                .textSelection(.enabled)

                            ForEach(template.variableNames, id: \.self) { name in
                                VStack(alignment: .leading, spacing: Space.xxs) {
                                    Text(verbatim: name)
                                        .font(T.sans(12, .medium))
                                        .foregroundColor(T.ink2)
                                    TextField(name, text: Binding(
                                        get: { values[name] ?? "" },
                                        set: { newValue in
                                            values[name] = newValue
                                            scheduleCompletion(name: name, value: newValue)
                                        }
                                    ))
                                    .font(T.mono(12))
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .padding(Space.s)
                                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))

                                    if let vals = suggestions[name], !vals.isEmpty {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: Space.xs) {
                                                ForEach(vals.prefix(8), id: \.self) { suggestion in
                                                    Button(suggestion) { values[name] = suggestion }
                                                        .font(T.mono(11))
                                                        .glassButton()
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(Space.m)
                    }

                    if let errorMessage {
                        KSection(title: "error") {
                            Text(verbatim: errorMessage)
                                .font(T.sans(12))
                                .foregroundColor(T.bad)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Space.m)
                        }
                    }

                    if let resolvedContent {
                        KSection(title: "content (untrusted)") {
                            VStack(alignment: .leading, spacing: Space.s) {
                                Text(verbatim: resolvedContent)
                                    .font(T.mono(11))
                                    .foregroundColor(T.ink)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    UIPasteboard.general.string = resolvedContent
                                    HapticManager.impact(.light)
                                    ToastCenter.shared.info(loc.t("Copied"))
                                } label: {
                                    Label(loc.t("Copy"), systemImage: "doc.on.doc")
                                        .font(T.sans(12, .semibold))
                                }
                                .glassButton()
                            }
                            .padding(Space.m)
                        }
                    }
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(loc.t("Resource template"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc.t("Close")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let resolvedContent, let onAttach {
                        Button(loc.t("Attach")) {
                            let serverName = manager.server(for: serverID)?.name ?? "MCP"
                            onAttach("\(serverName): \(template.displayTitle)", resolvedContent)
                            dismiss()
                        }
                    } else {
                        Button(loc.t(isReading ? "Reading…" : "Read")) {
                            readExpanded()
                        }
                        .disabled(isReading)
                    }
                }
            }
            .onDisappear {
                completionTask?.cancel()
                completionTask = nil
            }
        }
    }

    private func scheduleCompletion(name: String, value: String) {
        completionTask?.cancel()
        let snapshot = values
        completionTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let vals = await manager.complete(
                serverID: serverID,
                ref: .resource(uri: template.uriTemplate),
                argument: MCPCompletionArgument(name: name, value: value),
                context: MCPCompletionContext(arguments: snapshot)
            )
            guard !Task.isCancelled else { return }
            suggestions[name] = vals
        }
    }

    private func readExpanded() {
        for name in template.variableNames where (values[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorMessage = loc.t("Fill in required field '{{0}}'.").replacingOccurrences(of: "{{0}}", with: name)
            return
        }
        errorMessage = nil
        isReading = true
        Task {
            defer { isReading = false }
            do {
                let result = try await manager.readResource(serverID: serverID, uri: expandedURI)
                resolvedContent = MCPContentSanitizer.sanitize(result.renderedText, maxChars: FileAttachmentService.perFileByteCap).sanitized
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Prompt Preview Sheet

struct MCPPromptPreviewSheet: View {
    let serverID: UUID
    let prompt: MCPPrompt
    var onInsert: ((String) -> Void)? = nil

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var values: [String: String] = [:]
    @State private var suggestions: [String: [String]] = [:]
    @State private var completionTask: Task<Void, Never>?
    @State private var renderedText: String?
    @State private var errorMessage: String?
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    KSection(title: prompt.displayTitle, verbatim: true) {
                        VStack(alignment: .leading, spacing: Space.s) {
                            if let desc = prompt.description, !desc.isEmpty {
                                Text(verbatim: desc)
                                    .font(T.sans(12))
                                    .foregroundColor(T.ink2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if (prompt.arguments ?? []).isEmpty {
                                Text(loc.t("This prompt takes no arguments."))
                                    .font(T.sans(12))
                                    .foregroundColor(T.ink3)
                            }
                            ForEach(prompt.arguments ?? []) { arg in
                                VStack(alignment: .leading, spacing: Space.xxs) {
                                    Text(verbatim: arg.required == true ? "\(arg.name) *" : arg.name)
                                        .font(T.sans(12, .medium))
                                        .foregroundColor(T.ink)
                                    TextField(arg.description ?? arg.name, text: Binding(
                                        get: { values[arg.name] ?? "" },
                                        set: { newValue in
                                            values[arg.name] = newValue
                                            scheduleCompletion(name: arg.name, value: newValue)
                                        }
                                    ))
                                    .font(T.sans(13))
                                    .padding(Space.s)
                                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))

                                    if let vals = suggestions[arg.name], !vals.isEmpty {
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: Space.xs) {
                                                ForEach(vals.prefix(8), id: \.self) { suggestion in
                                                    Button(suggestion) { values[arg.name] = suggestion }
                                                        .font(T.mono(11))
                                                        .glassButton()
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(Space.m)
                    }

                    if let errorMessage {
                        KSection(title: "error") {
                            Text(verbatim: errorMessage)
                                .font(T.sans(12))
                                .foregroundColor(T.bad)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Space.m)
                        }
                    }

                    if let renderedText {
                        KSection(title: "preview") {
                            VStack(alignment: .leading, spacing: Space.s) {
                                Text(verbatim: renderedText)
                                    .font(T.sans(12))
                                    .foregroundColor(T.ink)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    UIPasteboard.general.string = renderedText
                                    HapticManager.impact(.light)
                                    ToastCenter.shared.info(loc.t("Copied"))
                                } label: {
                                    Label(loc.t("Copy"), systemImage: "doc.on.doc")
                                        .font(T.sans(12, .semibold))
                                }
                                .glassButton()
                            }
                            .padding(Space.m)
                        }
                    }
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.bottom, Space.l)
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(prompt.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc.t("Close")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let renderedText, let onInsert {
                        Button(loc.t("Insert")) {
                            onInsert(renderedText)
                            dismiss()
                        }
                    } else {
                        Button(loc.t(isLoading ? "Loading…" : "Preview")) {
                            loadPreview()
                        }
                        .disabled(isLoading)
                    }
                }
            }
            .onDisappear {
                completionTask?.cancel()
                completionTask = nil
            }
        }
    }

    private func scheduleCompletion(name: String, value: String) {
        completionTask?.cancel()
        let snapshot = values
        completionTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let vals = await manager.complete(
                serverID: serverID,
                ref: .prompt(name: prompt.name),
                argument: MCPCompletionArgument(name: name, value: value),
                context: MCPCompletionContext(arguments: snapshot)
            )
            guard !Task.isCancelled else { return }
            suggestions[name] = vals
        }
    }

    private func loadPreview() {
        var args: [String: String] = [:]
        for arg in prompt.arguments ?? [] {
            let value = (values[arg.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty {
                if arg.required == true {
                    errorMessage = loc.t("Fill in required field '{{0}}'.").replacingOccurrences(of: "{{0}}", with: arg.name)
                    return
                }
            } else {
                args[arg.name] = value
            }
        }
        errorMessage = nil
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                renderedText = try await manager.getPrompt(serverID: serverID, name: prompt.name, arguments: args)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
