import MCPCore
#if os(iOS) && !targetEnvironment(macCatalyst)
import SafariServices
#endif
import SwiftUI

struct MCPElicitationSheet: View {
    let request: PendingMCPElicitation
    let onSubmit: (MCPElicitationAction, [String: MCPJSONValue]?) -> Void

    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.koduTheme) private var T
    @State private var stringValues: [String: String] = [:]
    @State private var boolValues: [String: Bool] = [:]
    @State private var multiValues: [String: Set<String>] = [:]
    @State private var touchedBoolKeys: Set<String> = []
    @State private var validationError: String?
    @State private var hasSubmitted = false
    @State private var isValidatingURL = false
    @State private var didSeedDefaults = false
    @State private var safariURL: URL?

    private static let unsetEnumTag = "__mcp_unset_enum__"

    private var schemaProperties: [(key: String, schema: [String: MCPJSONValue])] {
        guard let props = request.params.requestedSchema?["properties"]?.objectValue else {
            return []
        }
        return props.keys.sorted().compactMap { key in
            props[key]?.objectValue.map { (key, $0) }
        }
    }

    private var requiredKeys: Set<String> {
        let list = request.params.requestedSchema?["required"]?.arrayValue ?? []
        return Set(list.compactMap(\.stringValue))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.m) {
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        KCaption(text: "MCP INPUT REQUEST")
                        KPageTitle(title: request.serverName, size: 24, verbatim: true)
                        ScrollView(.vertical) {
                            Text(verbatim: request.params.message)
                                .font(T.sans(14))
                                .foregroundColor(T.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                    }
                    .padding(.horizontal, Space.m)

                    if request.params.effectiveMode == .url {
                        urlSection
                    } else {
                        formSection
                    }

                    if let validationError {
                        Text(validationError)
                            .font(T.sans(12))
                            .foregroundColor(T.bad)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, Space.m)
                    }

                    VStack(spacing: Space.s) {
                        Button {
                            submitAccept()
                        } label: {
                            Text(loc.t(request.params.effectiveMode == .url ? (isValidatingURL ? "Validating…" : "Open Link") : "Submit"))
                                .font(T.sans(14, .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .glassButton(prominent: true)
                        .controlSize(.large)
                        .disabled(hasSubmitted || isValidatingURL)

                        Button {
                            guard !hasSubmitted, !isValidatingURL else { return }
                            hasSubmitted = true
                            onSubmit(.decline, nil)
                        } label: {
                            Text(loc.t("Decline"))
                                .font(T.sans(14))
                                .frame(maxWidth: .infinity, minHeight: Size.control)
                                .foregroundColor(T.ink2)
                        }
                        .buttonStyle(.plain)
                        .disabled(hasSubmitted || isValidatingURL)

                        Button {
                            guard !hasSubmitted, !isValidatingURL else { return }
                            hasSubmitted = true
                            onSubmit(.cancel, nil)
                        } label: {
                            Text(loc.t("Cancel"))
                                .font(T.sans(13))
                                .frame(maxWidth: .infinity, minHeight: Size.control)
                                .foregroundColor(T.ink3)
                        }
                        .buttonStyle(.plain)
                        .disabled(hasSubmitted || isValidatingURL)
                    }
                    .padding(.horizontal, Space.m)
                }
                .frame(maxWidth: AppLayout.readingWidth)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Space.m)
            }
            .background(LiquidPinkBackdrop())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .onAppear { seedDefaultsIfNeeded() }
            .onChange(of: request.id) { _, _ in
                stringValues = [:]
                boolValues = [:]
                multiValues = [:]
                touchedBoolKeys = []
                validationError = nil
                hasSubmitted = false
                isValidatingURL = false
                didSeedDefaults = false
                safariURL = nil
                seedDefaultsIfNeeded()
            }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            .sheet(item: Binding<IdentifiableURL?>(
                get: { safariURL.map(IdentifiableURL.init(url:)) },
                set: { if $0 == nil { safariURL = nil } }
            ), onDismiss: {
                if !hasSubmitted {
                    hasSubmitted = true
                    onSubmit(.accept, nil)
                } else {
                    MCPManager.shared.resumeInteractiveTimeout(for: request.id)
                }
            }) { item in
                MCPSafariView(url: item.url)
                    .ignoresSafeArea()
            }
            #endif
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var urlSection: some View {
        let parsed = request.params.url.flatMap(URL.init(string:))
        return KSection(title: "external link") {
            VStack(alignment: .leading, spacing: Space.s) {
                if let host = parsed?.host, !host.isEmpty {
                    Text(verbatim: host)
                        .font(T.sans(14, .semibold))
                        .foregroundColor(T.ink)
                }
                Text(request.params.url ?? loc.t("Invalid URL"))
                    .font(T.mono(12))
                    .foregroundColor(T.ink2)
                    .textSelection(.enabled)
                if parsed?.scheme?.lowercased() == "http" {
                    Text(loc.t("This link uses unencrypted HTTP."))
                        .font(T.sans(12, .medium))
                        .foregroundColor(T.warn)
                }
                Text(loc.t("Verify you trust this destination before opening it in your browser."))
                    .font(T.sans(12))
                    .foregroundColor(T.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.m)
        }
    }

    private var formSection: some View {
        KSection(title: "requested fields") {
            VStack(alignment: .leading, spacing: Space.m) {
                if schemaProperties.isEmpty {
                    Text(loc.t("This request asks for confirmation with no additional fields."))
                        .font(T.sans(13))
                        .foregroundColor(T.ink2)
                }
                ForEach(schemaProperties, id: \.key) { field in
                    fieldControl(key: field.key, schema: field.schema)
                }
            }
            .padding(Space.m)
        }
    }

    @ViewBuilder
    private func fieldControl(key: String, schema: [String: MCPJSONValue]) -> some View {
        let title = schema["title"]?.stringValue ?? key
        let label = requiredKeys.contains(key) ? "\(title) *" : title
        let type = schema["type"]?.stringValue ?? "string"
        let desc = schema["description"]?.stringValue
        let isRequired = requiredKeys.contains(key)

        VStack(alignment: .leading, spacing: Space.xxs) {
            if type == "boolean" {
                Toggle(isOn: Binding(
                    get: { boolValues[key] ?? schema["default"]?.boolValue ?? false },
                    set: {
                        boolValues[key] = $0
                        touchedBoolKeys.insert(key)
                    }
                )) {
                    Text(verbatim: label)
                        .font(T.sans(13, .medium))
                        .foregroundColor(T.ink)
                }
                .tint(T.accent)
            } else if let enumValues = schema["enum"]?.arrayValue?.compactMap(\.stringValue), !enumValues.isEmpty {
                Text(verbatim: label)
                    .font(T.sans(12, .medium))
                    .foregroundColor(T.ink2)
                Picker(label, selection: Binding(
                    get: { stringValues[key] ?? (isRequired ? enumValues[0] : Self.unsetEnumTag) },
                    set: { stringValues[key] = $0 }
                )) {
                    if !isRequired {
                        Text(loc.t("None")).tag(Self.unsetEnumTag)
                    }
                    ForEach(enumValues, id: \.self) { option in
                        Text(verbatim: option).tag(option)
                    }
                }
                .pickerStyle(.menu)
            } else if type == "array",
                      let options = schema["items"]?["enum"]?.arrayValue?.compactMap(\.stringValue),
                      !options.isEmpty {
                Text(verbatim: label)
                    .font(T.sans(12, .medium))
                    .foregroundColor(T.ink2)
                ForEach(options, id: \.self) { option in
                    Toggle(isOn: Binding(
                        get: { multiValues[key]?.contains(option) == true },
                        set: { selected in
                            var set = multiValues[key] ?? []
                            if selected { set.insert(option) } else { set.remove(option) }
                            multiValues[key] = set
                        }
                    )) {
                        Text(verbatim: option)
                            .font(T.sans(13))
                            .foregroundColor(T.ink)
                    }
                    .tint(T.accent)
                }
            } else {
                let format = schema["format"]?.stringValue
                Text(verbatim: label)
                    .font(T.sans(12, .medium))
                    .foregroundColor(T.ink2)
                TextField(title, text: Binding(
                    get: { stringValues[key] ?? "" },
                    set: { stringValues[key] = $0 }
                ))
                .font(T.sans(13))
                .textInputAutocapitalization(format == "email" || format == "uri" ? .never : .sentences)
                .autocorrectionDisabled(format != nil)
                .keyboardType(type == "integer" ? .numbersAndPunctuation : (type == "number" ? .decimalPad : (format == "email" ? .emailAddress : (format == "uri" ? .URL : .default))))
                .padding(Space.s)
                .frame(minHeight: Size.control)
                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
            }
            if let desc, !desc.isEmpty {
                Text(verbatim: desc)
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
            }
        }
    }

    private func seedDefaultsIfNeeded() {
        guard !didSeedDefaults else { return }
        didSeedDefaults = true
        for field in schemaProperties {
            let key = field.key
            guard let def = field.schema["default"] else { continue }
            switch def {
            case .bool(let b):
                boolValues[key] = b
                touchedBoolKeys.insert(key)
            case .string(let s):
                stringValues[key] = s
            case .int(let i):
                stringValues[key] = String(i)
            case .double(let d):
                stringValues[key] = String(d)
            default:
                break
            }
        }
    }

    private func submitAccept() {
        guard !hasSubmitted, !isValidatingURL else { return }
        if request.params.effectiveMode == .url {
            guard let raw = request.params.url, let url = URL(string: raw) else {
                validationError = loc.t("Only http(s) links can be opened.")
                return
            }
            isValidatingURL = true
            validationError = nil
            let requestID = request.id
            let allowLAN = MCPManager.shared.server(for: request.serverID)?.allowInsecureLANHTTP ?? false
            Task {
                defer { isValidatingURL = false }
                let verdict = await MCPURLPolicy.validateBrowserURL(
                    url,
                    allowInsecureLANHTTP: allowLAN,
                    serverIsLocal: request.serverIsLocal
                )
                guard request.id == requestID, !hasSubmitted else { return }
                guard verdict.isAllowed else {
                    validationError = verdict.reason
                    return
                }
                #if os(iOS) && !targetEnvironment(macCatalyst)
                MCPManager.shared.pauseInteractiveTimeout(for: requestID)
                safariURL = url
                #else
                hasSubmitted = true
                openURL(url)
                onSubmit(.accept, nil)
                #endif
            }
            return
        }

        var result: [String: MCPJSONValue] = [:]
        for field in schemaProperties {
            let key = field.key
            let isRequired = requiredKeys.contains(key)
            let type = field.schema["type"]?.stringValue ?? "string"
            if type == "boolean" {
                if isRequired || touchedBoolKeys.contains(key) || field.schema["default"] != nil {
                    result[key] = .bool(boolValues[key] ?? field.schema["default"]?.boolValue ?? false)
                }
            } else if let enumValues = field.schema["enum"]?.arrayValue?.compactMap(\.stringValue), !enumValues.isEmpty {
                let chosen = stringValues[key] ?? (isRequired ? enumValues[0] : Self.unsetEnumTag)
                if chosen == Self.unsetEnumTag {
                    if isRequired {
                        validationError = loc.t("Fill in required field '{{0}}'.").replacingOccurrences(of: "{{0}}", with: key)
                        return
                    }
                    continue
                }
                result[key] = .string(chosen)
            } else if type == "array",
                      let options = field.schema["items"]?["enum"]?.arrayValue?.compactMap(\.stringValue),
                      !options.isEmpty {
                let selected = (multiValues[key] ?? []).sorted()
                if selected.isEmpty && isRequired {
                    validationError = loc.t("Fill in required field '{{0}}'.").replacingOccurrences(of: "{{0}}", with: key)
                    return
                }
                if !selected.isEmpty || isRequired {
                    result[key] = .array(selected.map { .string($0) })
                }
            } else {
                let raw = (stringValues[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty {
                    if isRequired {
                        validationError = loc.t("Fill in required field '{{0}}'.").replacingOccurrences(of: "{{0}}", with: key)
                        return
                    }
                    continue
                }
                if type == "integer" {
                    guard let value = Int64(raw) else {
                        validationError = loc.t("Field '{{0}}' must be an integer.").replacingOccurrences(of: "{{0}}", with: key)
                        return
                    }
                    if let min = field.schema["minimum"]?.doubleValue, Double(value) < min {
                        validationError = loc.t("Field '{{0}}' must be at least {{1}}.")
                            .replacingOccurrences(of: "{{0}}", with: key)
                            .replacingOccurrences(of: "{{1}}", with: "\(min)")
                        return
                    }
                    if let max = field.schema["maximum"]?.doubleValue, Double(value) > max {
                        validationError = loc.t("Field '{{0}}' must be at most {{1}}.")
                            .replacingOccurrences(of: "{{0}}", with: key)
                            .replacingOccurrences(of: "{{1}}", with: "\(max)")
                        return
                    }
                    result[key] = .int(value)
                } else if type == "number" {
                    guard let value = Double(raw), value.isFinite else {
                        validationError = loc.t("Field '{{0}}' must be a number.").replacingOccurrences(of: "{{0}}", with: key)
                        return
                    }
                    if let min = field.schema["minimum"]?.doubleValue, value < min {
                        validationError = loc.t("Field '{{0}}' must be at least {{1}}.")
                            .replacingOccurrences(of: "{{0}}", with: key)
                            .replacingOccurrences(of: "{{1}}", with: "\(min)")
                        return
                    }
                    if let max = field.schema["maximum"]?.doubleValue, value > max {
                        validationError = loc.t("Field '{{0}}' must be at most {{1}}.")
                            .replacingOccurrences(of: "{{0}}", with: key)
                            .replacingOccurrences(of: "{{1}}", with: "\(max)")
                        return
                    }
                    result[key] = .double(value)
                } else {
                    if let minLen = field.schema["minLength"]?.intValue, raw.count < Int(minLen) {
                        validationError = loc.t("Field '{{0}}' must be at least {{1}} characters.")
                            .replacingOccurrences(of: "{{0}}", with: key)
                            .replacingOccurrences(of: "{{1}}", with: "\(minLen)")
                        return
                    }
                    if let maxLen = field.schema["maxLength"]?.intValue, raw.count > Int(maxLen) {
                        validationError = loc.t("Field '{{0}}' must be at most {{1}} characters.")
                            .replacingOccurrences(of: "{{0}}", with: key)
                            .replacingOccurrences(of: "{{1}}", with: "\(maxLen)")
                        return
                    }
                    result[key] = .string(raw)
                }
            }
        }
        validationError = nil
        hasSubmitted = true
        onSubmit(.accept, result)
    }
}

private struct IdentifiableURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
private struct MCPSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
#endif
