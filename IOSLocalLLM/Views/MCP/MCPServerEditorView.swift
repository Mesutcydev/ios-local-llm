import MCPCore
import SwiftUI
import UIKit

struct MCPServerEditorView: View {
    let existing: MCPServerConfig?
    var startWithQRScanner: Bool = false
    var prefilledPayload: MCPPairingQRPayload? = nil
    var onSavedServer: ((UUID) -> Void)? = nil
    let onSave: () -> Void

    @ObservedObject private var manager = MCPManager.shared
    @ObservedObject private var loc = LocalizationService.shared
    @State private var ageAssurance = AgeAssuranceService.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.koduTheme) private var T

    @State private var discovery = MCPBonjourDiscovery()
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
    @State private var pairingInput = ""
    @State private var pairingStatus: String?
    @State private var pairingStatusIsWarning = false
    @State private var isTesting = false
    @State private var testStatus: String?
    @State private var testFailed = false
    @State private var oauthStatus: String?
    @State private var oauthFailed = false
    @State private var validationError: String?
    @State private var isAuthenticatingOAuth = false
    @State private var activeTestTask: Task<Void, Never>?
    @State private var activeOAuthTask: Task<Void, Never>?
    @State private var probeTask: Task<Void, Never>?
    @State private var didLoad = false
    @State private var didAutoOpenQR = false
    @State private var showingQRScanner = false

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
                        if existing == nil {
                            nearbyDiscoverySection
                        }
                        pairingSection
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
            .onAppear {
                loadIfNeeded()
                if existing == nil && ageAssurance.allowsExternalMCPServers {
                    discovery.start()
                }
            }
            .task {
                guard startWithQRScanner, !didAutoOpenQR, BridgeQRScannerView.isAvailable else { return }
                didAutoOpenQR = true
                await CodingAssistantService.shared.pauseBackgroundWorkForCamera(reason: "mcp-qr-auto")
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                showingQRScanner = true
            }
            .sheet(isPresented: $showingQRScanner) {
                MCPQRScannerSheet(isPresented: $showingQRScanner) { raw in
                    applyPairingInput(raw, flexible: false)
                }
            }
            .onDisappear {
                discovery.stop()
                probeTask?.cancel()
                probeTask = nil
                activeTestTask?.cancel()
                activeTestTask = nil
                activeOAuthTask?.cancel()
                activeOAuthTask = nil
            }
        }
    }

    // MARK: - Nearby Bonjour Discovery

    private var nearbyDiscoverySection: some View {
        KSection(title: "nearby on wi-fi") {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.s) {
                    if discovery.isSearching {
                        ProgressView()
                            .controlSize(.small)
                            .tint(T.accent)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: discoveryStatusLabel)
                        .font(T.sans(12))
                        .foregroundColor(T.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Space.xs)
                    Button(loc.t("Rescan")) {
                        discovery.start()
                    }
                    .font(T.sans(12, .semibold))
                    .glassButton()
                    .accessibilityIdentifier("mcp.discovery.rescan")
                }
                .padding(Space.m)

                ForEach(discovery.discoveredServers) { endpoint in
                    Rectangle().fill(T.rule).frame(height: 1)
                    Button {
                        applyDiscoveredEndpoint(endpoint)
                    } label: {
                        VStack(alignment: .leading, spacing: Space.hair) {
                            HStack(spacing: Space.xs) {
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(T.accent)
                                Text(verbatim: endpoint.name)
                                    .font(T.sans(14, .semibold))
                                    .foregroundColor(T.ink)
                                if let version = endpoint.version, !version.isEmpty {
                                    Text(verbatim: "v\(version)")
                                        .font(.caption2.monospaced())
                                        .foregroundColor(T.ink3)
                                        .padding(.horizontal, Space.xs)
                                        .padding(.vertical, Space.hair)
                                        .background(T.ink.opacity(0.08), in: Capsule())
                                }
                                Spacer()
                                Image(systemName: "chevron.forward")
                                    .font(.caption2)
                                    .foregroundColor(T.ink3)
                            }
                            Text(verbatim: endpoint.hostPortDisplay)
                                .font(T.mono(11))
                                .foregroundColor(T.ink3)
                            if !endpoint.packs.isEmpty {
                                Text(verbatim: endpoint.packs.joined(separator: " · "))
                                    .font(T.sans(11))
                                    .foregroundColor(T.ink2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.m)
                        .frame(minHeight: Size.control)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("mcp.discovery.server.\(endpoint.name)")
                }
            }
        }
    }

    private var discoveryStatusLabel: String {
        if !discovery.discoveredServers.isEmpty {
            return loc.t("{{0}} hub(s) found")
                .replacingOccurrences(of: "{{0}}", with: "\(discovery.discoveredServers.count)")
        }
        if let err = discovery.lastError {
            return err
        }
        return discovery.isSearching
            ? loc.t("Searching for local MCP hubs…")
            : loc.t("No nearby MCP hubs found.")
    }

    // MARK: - Pairing Link / QR

    private var pairingSection: some View {
        KSection(title: "pair via link or qr") {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    TextField(loc.t("vzrmcp://pair?… or QR JSON"), text: $pairingInput)
                        .font(T.mono(11))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(Space.s)
                        .frame(minHeight: Size.control)
                        .background(RoundedRectangle(cornerRadius: Radius.inner).fill(T.surface))
                        .overlay(RoundedRectangle(cornerRadius: Radius.inner).stroke(T.rule, lineWidth: 1))
                        .accessibilityIdentifier("mcp.editor.pairingInput")

                    Button(loc.t("Parse")) {
                        applyPairingInput(pairingInput, flexible: true)
                    }
                    .font(T.sans(12, .semibold))
                    .glassButton()
                    .disabled(pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("mcp.editor.pairingParse")
                }

                HStack(spacing: Space.s) {
                    if BridgeQRScannerView.isAvailable {
                        Button {
                            showingQRScanner = true
                        } label: {
                            Label(loc.t("Scan QR code"), systemImage: "qrcode.viewfinder")
                                .font(T.sans(12, .semibold))
                        }
                        .glassButton(prominent: true)
                        .accessibilityIdentifier("mcp.editor.scanQR")
                    }
                    Button {
                        if let raw = UIPasteboard.general.string {
                            applyPairingInput(raw, flexible: true)
                        } else {
                            validationError = loc.t("Clipboard is empty.")
                        }
                    } label: {
                        Label(loc.t("Paste"), systemImage: "doc.on.clipboard")
                            .font(T.sans(12, .semibold))
                    }
                    .glassButton()
                }

                if let pairingStatus {
                    Text(verbatim: pairingStatus)
                        .font(T.sans(11, .medium))
                        .foregroundColor(pairingStatusIsWarning ? T.warn : T.good)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(loc.t("Accepts vzrmcp://pair, mcp://pair, vzrmcp://connect, QR JSON, or a direct HTTP(S) URL. Selecting a hub only pre-fills this form."))
                    .font(T.sans(11))
                    .foregroundColor(T.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Space.m)
        }
    }

    // MARK: - Server Identity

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
                            .disabled(isAuthenticatingOAuth || !ageAssurance.allowsExternalMCPServers)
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
                .disabled(isTesting || !ageAssurance.allowsExternalMCPServers)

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

    // MARK: - Helpers

    @discardableResult
    private func applyPairingInput(_ raw: String, flexible: Bool) -> Bool {
        let parsed = flexible
            ? MCPPairingQRPayload.parseFlexible(raw)
            : MCPPairingQRPayload.parse(raw)
        guard let payload = parsed else {
            validationError = loc.t("Unrecognised pairing link or QR code. Scan the QR code shown in vzrmcp → Connect.")
            pairingStatus = nil
            return false
        }
        applyPayload(payload)
        pairingInput = ""
        HapticManager.impact(.light)
        return true
    }

    private func applyPayload(_ payload: MCPPairingQRPayload) {
        name = payload.name
        urlString = payload.urlString
        transportMode = payload.transportMode
        allowInsecureLANHTTP = payload.isPlainHTTP
        if payload.token.isEmpty {
            pairingStatus = loc.t("Loaded {{0}} without a token. Enter a Bearer token if your hub requires authentication.")
                .replacingOccurrences(of: "{{0}}", with: payload.name)
            pairingStatusIsWarning = true
        } else {
            authMode = .bearer
            bearerToken = payload.token
            clearStoredBearer = false
            pairingStatus = loc.t("Loaded pairing payload with Bearer token for {{0}}. Tap Save.")
                .replacingOccurrences(of: "{{0}}", with: payload.name)
            pairingStatusIsWarning = false
        }
        validationError = nil
    }

    private func applyDiscoveredEndpoint(_ endpoint: MCPDiscoveredEndpoint) {
        name = endpoint.name
        urlString = endpoint.url.absoluteString
        transportMode = .streamableHTTP
        allowInsecureLANHTTP = (endpoint.url.scheme?.lowercased() == "http")
        if endpoint.name.lowercased().contains("vzrmcp") && authMode == .none {
            authMode = .bearer
        }
        pairingStatus = loc.t("Selected {{0}}. Probing capabilities…")
            .replacingOccurrences(of: "{{0}}", with: endpoint.name)
        pairingStatusIsWarning = false
        validationError = nil
        HapticManager.impact(.light)

        probeTask?.cancel()
        let selectedURL = endpoint.url
        let selectedURLString = selectedURL.absoluteString
        let allowHTTP = allowInsecureLANHTTP
        let selectedName = endpoint.name
        probeTask = Task {
            guard let info = await MCPBonjourDiscovery.probeDiscoveryMetadata(
                endpointURL: selectedURL,
                allowInsecureLANHTTP: allowHTTP
            ) else {
                return
            }
            guard !Task.isCancelled, urlString == selectedURLString else { return }
            let hasEnteredToken = !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if info.authRequired && authMode == .none {
                authMode = .bearer
            } else if !info.authRequired && authMode == .bearer && !hasEnteredToken && !hasStoredBearer {
                authMode = .none
            }
            let packLabel = info.enabledPacks.isEmpty ? loc.t("none") : info.enabledPacks.joined(separator: ", ")
            if info.authRequired {
                pairingStatus = loc.t("Found {{0}} tools ({{1}}). Bearer token required — scan the pairing QR code or paste the token before saving.")
                    .replacingOccurrences(of: "{{0}}", with: "\(info.toolCount)")
                    .replacingOccurrences(of: "{{1}}", with: packLabel)
                pairingStatusIsWarning = true
            } else {
                pairingStatus = loc.t("Found {{0}} tools ({{1}}). No token required.")
                    .replacingOccurrences(of: "{{0}}", with: "\(info.toolCount)")
                    .replacingOccurrences(of: "{{1}}", with: packLabel)
                pairingStatusIsWarning = false
            }
            _ = selectedName
        }
    }

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        if let prefilledPayload {
            applyPayload(prefilledPayload)
            return
        }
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
            guard let uri = URL(string: line),
                  uri.scheme?.lowercased() == "file",
                  !uri.path.isEmpty else {
                validationError = loc.t("Each root must use a valid file:// URI (for example file:///workspace).")
                return nil
            }
            roots.append(MCPRoot(uri: line))
        }

        validationError = nil
        let latest = existing.flatMap { manager.server(for: $0.id) } ?? existing
        let enteredOAuthClientID = oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        return MCPServerConfig(
            id: latest?.id ?? UUID(),
            name: trimmedName,
            slug: latest?.slug ?? MCPNamespace.slugify(trimmedName, maxLength: 18),
            urlString: trimmedURL,
            transportMode: transportMode,
            authMode: authMode,
            allowInsecureLANHTTP: allowInsecureLANHTTP,
            tlsPinSHA256: pin,
            approvalPolicy: approvalPolicy,
            enabled: latest?.enabled ?? true,
            disabledToolNames: latest?.disabledToolNames ?? [],
            pinnedToolHashes: latest?.pinnedToolHashes ?? [:],
            hasCompletedInitialToolPin: latest?.hasCompletedInitialToolPin,
            customHeaderNames: authMode == .customHeaders ? Array(customHeaders.keys.sorted()) : [],
            oauthClientID: enteredOAuthClientID,
            oauthScopes: oauthScopes.trimmingCharacters(in: .whitespacesAndNewlines),
            oauthTokenEndpoint: latest?.oauthTokenEndpoint ?? "",
            oauthResourceURI: latest?.oauthResourceURI ?? "",
            roots: roots,
            maxToolOutputChars: latest?.maxToolOutputChars ?? 12_000,
            showsLivePreview: latest?.showsLivePreview ?? true
        )
    }

    private func saveServer() {
        if !pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard applyPairingInput(pairingInput, flexible: true) else { return }
        }
        let trimmedBearer = MCPCredentialStore.normalizedBearerToken(bearerToken)
        if authMode == .bearer && trimmedBearer.isEmpty && !hasStoredBearer {
            validationError = loc.t("Enter a Bearer token or scan a pairing QR code before saving.")
            return
        }
        guard var config = buildConfig() else { return }
        let bearerToSave: String? = (authMode == .bearer && !trimmedBearer.isEmpty) ? trimmedBearer : nil
        let headersToSave: [String: String]? = (authMode == .customHeaders) ? customHeaders : nil

        let saved: Bool
        if existing != nil {
            saved = manager.updateServer(
                config,
                bearerToken: bearerToSave,
                clearBearerToken: clearStoredBearer && bearerToSave == nil,
                customHeaders: headersToSave
            )
        } else {
            let canonicalTarget = MCPPairingQRPayload.canonicalEndpointKey(for: config.urlString)
            if let matchingExisting = manager.servers.first(where: {
                $0.urlString == config.urlString
                    || MCPPairingQRPayload.canonicalEndpointKey(for: $0.urlString) == canonicalTarget
            }) {
                config.id = matchingExisting.id
                config.disabledToolNames = matchingExisting.disabledToolNames
                config.pinnedToolHashes = matchingExisting.pinnedToolHashes
                config.hasCompletedInitialToolPin = matchingExisting.hasCompletedInitialToolPin
                if config.roots.isEmpty {
                    config.roots = matchingExisting.roots
                }
                saved = manager.updateServer(
                    config,
                    bearerToken: bearerToSave,
                    clearBearerToken: false,
                    customHeaders: headersToSave
                )
            } else {
                saved = manager.addServer(config, bearerToken: bearerToSave, customHeaders: headersToSave)
            }
        }
        guard saved else {
            validationError = MCPManager.PairingQRError.credentialSaveFailed.localizedDescription
            return
        }
        onSavedServer?(config.id)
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
