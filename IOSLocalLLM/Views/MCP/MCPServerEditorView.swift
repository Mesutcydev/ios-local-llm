import MCPCore
import SwiftUI

struct MCPServerEditorView: View {
    let existing: MCPServerConfig?
    let onSave: () -> Void

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var name = ""
    @State private var urlString = ""
    @State private var transportMode: MCPTransportMode = .auto
    @State private var authMode: MCPAuthMode = .none
    @State private var allowInsecureLANHTTP = false
    @State private var tlsPin = ""
    @State private var approvalPolicy: MCPApprovalPolicy = .askEveryTime
    @State private var bearerToken = ""
    @State private var clearStoredBearer = false
    @State private var headerKey = ""
    @State private var headerValue = ""
    @State private var customHeaders: [String: String] = [:]
    @State private var oauthClientID = ""
    @State private var oauthScopes = ""
    @State private var rootsText = ""
    @State private var isTesting = false
    @State private var testStatus: String?
    @State private var testFailed = false
    @State private var oauthStatus: String?
    @State private var oauthFailed = false
    @State private var validationError: String?
    @State private var isAuthenticatingOAuth = false
    @State private var activeTestTask: Task<Void, Never>?
    @State private var activeOAuthTask: Task<Void, Never>?
    @State private var didLoad = false

    private var hasStoredBearer: Bool {
        _ = manager.credentialsRevision
        guard !clearStoredBearer else { return false }
        return existing.map { MCPCredentialStore.hasBearerToken(for: $0.id) } ?? false
    }

    private var hasStoredOAuth: Bool {
        _ = manager.credentialsRevision
        return existing.map { MCPCredentialStore.oauthTokens(for: $0.id) != nil } ?? false
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if let validationError {
                            Text(validationError)
                                .font(T.sans(12, .medium))
                                .foregroundColor(T.bad)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Space.m)
                                .background(T.bad.opacity(0.08), in: RoundedRectangle(cornerRadius: Radius.inner))
                                .padding(.horizontal, Space.m)
                                .padding(.top, Space.s)
                                .id("validationBanner")
                        }
                        identitySection
                        transportAndSecuritySection
                        authSection
                        approvalAndRootsSection
                        testSection
                    }
                    .frame(maxWidth: AppLayout.readingWidth)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, Space.l)
                }
                .onChange(of: validationError) { _, newValue in
                    if newValue != nil {
                        withAnimation { proxy.scrollTo("validationBanner", anchor: .top) }
                    }
                }
            }
            .background(LiquidPinkBackdrop())
            .navigationTitle(loc.t(existing == nil ? "Add MCP Server" : "Edit MCP Server"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(loc.t("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(loc.t("Save")) { saveServer() }
                }
            }
            .onAppear { loadIfNeeded() }
            .onDisappear {
                activeTestTask?.cancel()
                activeTestTask = nil
                activeOAuthTask?.cancel()
                activeOAuthTask = nil
            }
        }
    }

    private var identitySection: some View {
        KSection(title: "server") {
            VStack(alignment: .leading, spacing: Space.s) {
                TextField(loc.t("Server name"), text: $name)
                    .font(T.sans(14))
                    .padding(Space.s)
                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                TextField("https://mcp.example.com/mcp", text: $urlString)
                    .font(T.mono(12))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .padding(Space.s)
                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                Text(loc.t("Streamable HTTP is preferred. Auto mode falls back to legacy HTTP+SSE when needed."))
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.m)
        }
    }

    private var transportAndSecuritySection: some View {
        KSection(title: "transport & security") {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack {
                    Text(loc.t("Transport"))
                        .font(T.sans(13, .medium))
                        .foregroundColor(T.ink)
                    Spacer()
                    Picker(loc.t("Transport"), selection: $transportMode) {
                        Text(loc.t("Auto")).tag(MCPTransportMode.auto)
                        Text(loc.t("Streamable HTTP")).tag(MCPTransportMode.streamableHTTP)
                        Text(loc.t("Legacy SSE")).tag(MCPTransportMode.legacySSE)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }

                Divider().overlay(T.rule)

                Toggle(loc.t("Allow plain HTTP on local network"), isOn: $allowInsecureLANHTTP)
                    .font(T.sans(13))
                    .tint(T.accent)
                if allowInsecureLANHTTP {
                    Text(loc.t("Traffic on your local network will be unencrypted. Only enable this on networks you trust."))
                        .font(T.sans(11, .medium))
                        .foregroundColor(T.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(loc.t("Off by default. Applies only to loopback, .local, and private LAN addresses. Public HTTP and cloud metadata addresses stay blocked."))
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().overlay(T.rule)

                Text(loc.t("Optional TLS certificate SHA-256 pin"))
                    .font(T.sans(12, .medium))
                    .foregroundColor(T.ink2)
                TextField("sha256:...", text: $tlsPin)
                    .font(T.mono(11))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(Space.s)
                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                Text(loc.t("Format: sha256: followed by 64 lowercase hex characters of the server's leaf DER certificate."))
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.m)
        }
    }

    private var authSection: some View {
        KSection(title: "authentication") {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack {
                    Text(loc.t("Authentication"))
                        .font(T.sans(13, .medium))
                        .foregroundColor(T.ink)
                    Spacer()
                    Picker(loc.t("Authentication"), selection: $authMode) {
                        Text(loc.t("None")).tag(MCPAuthMode.none)
                        Text(loc.t("Bearer")).tag(MCPAuthMode.bearer)
                        Text(loc.t("Headers")).tag(MCPAuthMode.customHeaders)
                        Text(loc.t("OAuth 2.1")).tag(MCPAuthMode.oauth2)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }

                switch authMode {
                case .none:
                    Text(loc.t("No authentication header is sent."))
                        .font(T.sans(11))
                        .foregroundColor(T.ink3)
                case .bearer:
                    if hasStoredBearer {
                        HStack {
                            Text(loc.t("Bearer token stored in Keychain."))
                                .font(T.sans(11))
                                .foregroundColor(T.good)
                            Spacer()
                            Button(loc.t("Remove stored token"), role: .destructive) {
                                clearStoredBearer = true
                                bearerToken = ""
                            }
                            .font(T.sans(11))
                        }
                    }
                    SecureField(loc.t(hasStoredBearer ? "Replace bearer token" : "Paste bearer token"), text: $bearerToken)
                        .font(T.mono(12))
                        .padding(Space.s)
                        .frame(minHeight: Size.control)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                case .customHeaders:
                    ForEach(customHeaders.keys.sorted(), id: \.self) { key in
                        HStack {
                            Text(verbatim: key)
                                .font(T.mono(11, .medium))
                                .foregroundColor(T.ink)
                            Spacer()
                            Button(loc.t("Remove"), role: .destructive) {
                                customHeaders[key] = nil
                            }
                            .font(T.sans(11))
                            .accessibilityLabel(
                                loc.t("Remove header {{0}}").replacingOccurrences(of: "{{0}}", with: key)
                            )
                        }
                        .frame(minHeight: Size.control)
                    }
                    VStack(spacing: Space.xs) {
                        TextField(loc.t("Header name"), text: $headerKey)
                            .font(T.mono(11))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .padding(Space.s)
                            .frame(minHeight: Size.control)
                            .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                            .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                        HStack(spacing: Space.xs) {
                            SecureField(loc.t("Value"), text: $headerValue)
                                .font(T.mono(11))
                                .padding(Space.s)
                                .frame(minHeight: Size.control)
                                .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                                .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                            Button(loc.t("Add")) {
                                _ = commitPendingHeader()
                            }
                            .font(T.sans(12, .semibold))
                            .glassButton()
                            .disabled(headerKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                      headerValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                case .oauth2:
                    TextField(loc.t("Client ID (optional with dynamic registration)"), text: $oauthClientID)
                        .font(T.mono(11))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(Space.s)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                    TextField(loc.t("Scopes (space-separated, optional)"), text: $oauthScopes)
                        .font(T.mono(11))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(Space.s)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                    if let existing {
                        HStack(spacing: Space.s) {
                            Button {
                                runOAuthSignIn(serverID: existing.id)
                            } label: {
                                Text(loc.t(isAuthenticatingOAuth ? "Signing in…" : (hasStoredOAuth ? "Re-authenticate" : "Sign in with OAuth")))
                                    .font(T.sans(12, .semibold))
                            }
                            .glassButton(prominent: true)
                            .disabled(isAuthenticatingOAuth)
                            if hasStoredOAuth {
                                Button(loc.t("Sign out"), role: .destructive) {
                                    manager.signOutOAuth(serverID: existing.id)
                                    oauthStatus = nil
                                    oauthFailed = false
                                }
                                .font(T.sans(12))
                            }
                        }
                        if let oauthStatus {
                            Text(oauthStatus)
                                .font(T.sans(11))
                                .foregroundColor(oauthFailed ? T.bad : T.good)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(loc.t("Save this server first, then tap Sign in with OAuth."))
                            .font(T.sans(11))
                            .foregroundColor(T.ink3)
                    }
                }
            }
            .padding(Space.m)
        }
    }

    private var approvalAndRootsSection: some View {
        KSection(title: "permissions & roots") {
            VStack(alignment: .leading, spacing: Space.s) {
                Picker(loc.t("Tool approval"), selection: $approvalPolicy) {
                    Text(loc.t("Ask every time")).tag(MCPApprovalPolicy.askEveryTime)
                    Text(loc.t("Allow read-only")).tag(MCPApprovalPolicy.allowReadOnly)
                }
                .pickerStyle(.segmented)
                Text(loc.t("Write, destructive, untrusted, or tainted-context calls always ask for approval first."))
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)

                Divider().overlay(T.rule)

                Text(loc.t("Optional logical roots (one URI per line)"))
                    .font(T.sans(12, .medium))
                    .foregroundColor(T.ink2)
                TextEditor(text: $rootsText)
                    .font(T.mono(11))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: Space.xxl)
                    .padding(Space.xs)
                    .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                    .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
            }
            .padding(Space.m)
        }
    }

    private var testSection: some View {
        KSection(title: "diagnostics") {
            VStack(alignment: .leading, spacing: Space.s) {
                Button {
                    runConnectionTest()
                } label: {
                    Label(loc.t(isTesting ? "Testing…" : "Test connection"), systemImage: "network")
                        .font(T.sans(13, .semibold))
                        .frame(maxWidth: .infinity)
                }
                .glassButton()
                .disabled(isTesting)

                if let testStatus {
                    Text(testStatus)
                        .font(T.mono(11))
                        .foregroundColor(testFailed ? T.bad : T.good)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Space.m)
        }
    }

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        guard let existing else { return }
        name = existing.name
        urlString = existing.urlString
        transportMode = existing.transportMode
        authMode = existing.authMode
        allowInsecureLANHTTP = existing.allowInsecureLANHTTP
        tlsPin = existing.tlsPinSHA256
        approvalPolicy = existing.approvalPolicy
        customHeaders = MCPCredentialStore.customHeaders(for: existing.id)
        oauthClientID = existing.oauthClientID
        oauthScopes = existing.oauthScopes
        rootsText = existing.roots.map(\.uri).joined(separator: "\n")
    }

    @discardableResult
    private func commitPendingHeader() -> Bool {
        let k = headerKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.isEmpty && v.isEmpty { return true }
        guard !k.isEmpty, !v.isEmpty else {
            validationError = loc.t("Enter both a header name and value.")
            return false
        }
        guard MCPHeaderValidation.isValidHeaderName(k) else {
            validationError = loc.t("Invalid or reserved HTTP header name.")
            return false
        }
        guard MCPHeaderValidation.isValidHeaderValue(v) else {
            validationError = loc.t("Header value contains invalid control characters.")
            return false
        }
        // Deduplicate case-insensitively before inserting.
        for existingKey in customHeaders.keys where existingKey.caseInsensitiveCompare(k) == .orderedSame {
            customHeaders[existingKey] = nil
        }
        customHeaders[k] = v
        headerKey = ""
        headerValue = ""
        validationError = nil
        return true
    }

    private func buildConfig() -> MCPServerConfig? {
        if authMode == .customHeaders, !commitPendingHeader() {
            return nil
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationError = loc.t("Enter a server name.")
            return nil
        }
        guard let parsed = URL(string: trimmedURL), parsed.scheme != nil, parsed.host != nil else {
            validationError = loc.t("Enter a valid server URL.")
            return nil
        }
        let urlVerdict = MCPURLPolicy.validateSync(parsed, allowInsecureLANHTTP: allowInsecureLANHTTP)
        guard urlVerdict.isAllowed else {
            validationError = urlVerdict.reason
            return nil
        }
        let pin = tlsPin.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pin.isEmpty && !MCPURLPolicy.isValidTLSPin(pin) {
            validationError = loc.t("TLS pin must be 'sha256:' followed by 64 hex characters.")
            return nil
        }
        let rootLines = rootsText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var roots: [MCPRoot] = []
        for line in rootLines {
            guard let uri = URL(string: line), let scheme = uri.scheme, !scheme.isEmpty else {
                validationError = loc.t("Each root must be a valid URI (for example file:///workspace).")
                return nil
            }
            roots.append(MCPRoot(uri: line))
        }

        validationError = nil
        return MCPServerConfig(
            id: existing?.id ?? UUID(),
            name: trimmedName,
            slug: existing?.slug ?? MCPNamespace.slugify(trimmedName, maxLength: 18),
            urlString: trimmedURL,
            transportMode: transportMode,
            authMode: authMode,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            tlsPinSHA256: pin,
            approvalPolicy: approvalPolicy,
            enabled: existing?.enabled ?? true,
            disabledToolNames: existing?.disabledToolNames ?? [],
            pinnedToolHashes: existing?.pinnedToolHashes ?? [:],
            customHeaderNames: authMode == .customHeaders ? Array(customHeaders.keys.sorted()) : [],
            oauthClientID: oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines),
            oauthScopes: oauthScopes.trimmingCharacters(in: .whitespacesAndNewlines),
            oauthTokenEndpoint: existing?.oauthTokenEndpoint ?? "",
            oauthResourceURI: existing?.oauthResourceURI ?? "",
            roots: roots,
            maxToolOutputChars: existing?.maxToolOutputChars ?? 12_000
        )
    }

    private func saveServer() {
        guard let config = buildConfig() else { return }
        let bearerToSave: String? = (authMode == .bearer && !bearerToken.isEmpty) ? bearerToken : nil
        let headersToSave: [String: String]? = (authMode == .customHeaders) ? customHeaders : nil
        if existing != nil {
            manager.updateServer(
                config,
                bearerToken: bearerToSave,
                clearBearerToken: clearStoredBearer && bearerToSave == nil,
                customHeaders: headersToSave
            )
        } else {
            manager.addServer(config, bearerToken: bearerToSave, customHeaders: headersToSave)
        }
        onSave()
        dismiss()
    }

    private func runConnectionTest() {
        guard let config = buildConfig() else { return }
        activeTestTask?.cancel()
        isTesting = true
        testStatus = nil
        testFailed = false
        let bearerPreview = bearerToken.isEmpty ? nil : bearerToken
        let headersPreview = authMode == .customHeaders ? customHeaders : nil
        activeTestTask = Task {
            defer {
                isTesting = false
                activeTestTask = nil
            }
            do {
                let result = try await manager.testConnection(
                    config: config,
                    previousConfig: existing,
                    bearerToken: bearerPreview,
                    customHeaders: headersPreview
                )
                guard !Task.isCancelled else { return }
                testStatus = loc.t("Connected to {{0}} ({{1}} · {{2}}): {{3}} tools, {{4}} resources, {{5}} prompts.")
                    .replacingOccurrences(of: "{{0}}", with: result.serverName)
                    .replacingOccurrences(of: "{{1}}", with: result.protocolVersion)
                    .replacingOccurrences(of: "{{2}}", with: result.transportUsed.rawValue)
                    .replacingOccurrences(of: "{{3}}", with: "\(result.toolCount)")
                    .replacingOccurrences(of: "{{4}}", with: "\(result.resourceCount)")
                    .replacingOccurrences(of: "{{5}}", with: "\(result.promptCount)")
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                testFailed = true
                testStatus = error.localizedDescription
            }
        }
    }

    private func runOAuthSignIn(serverID: UUID) {
        guard let updated = buildConfig() else { return }
        manager.updateServer(updated)
        activeOAuthTask?.cancel()
        isAuthenticatingOAuth = true
        oauthStatus = nil
        oauthFailed = false
        activeOAuthTask = Task {
            defer {
                isAuthenticatingOAuth = false
                activeOAuthTask = nil
            }
            do {
                try await manager.authenticateOAuth(serverID: serverID)
                guard !Task.isCancelled else { return }
                oauthStatus = loc.t("Signed in via OAuth 2.1.")
            } catch is CancellationError {
                guard !Task.isCancelled else { return }
                oauthStatus = loc.t("Sign-in cancelled.")
                oauthFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                oauthFailed = true
                oauthStatus = error.localizedDescription
            }
        }
    }
}
