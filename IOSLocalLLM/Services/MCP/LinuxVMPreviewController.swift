import ImageIO
import MCPCore
import Observation
import UIKit
import UniformTypeIdentifiers

/// One tool call as the preview shows it.
struct LinuxVMStep: Equatable, Identifiable {
    enum Kind: Equatable {
        case run, readFile, writeFile, listFiles
        case openPage, readPage, click, type, scroll, page
        case start, stop, check, task
    }

    let id: UUID
    let tool: String
    let kind: Kind
    /// The command, path, address or button. Empty when there is nothing safe to show.
    let detail: String
    let startedAt: Date

    init?(id: UUID, tool: String, args: [String: Any], startedAt: Date = Date()) {
        func text(_ keys: String...) -> String {
            for key in keys {
                guard let value = args[key] as? String else { continue }
                let line = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty { return String(line.prefix(300)) }
            }
            return ""
        }
        switch tool {
        case "vm_exec": kind = .run; detail = text("command")
        case "vm_read_file": kind = .readFile; detail = text("path")
        case "vm_write_file": kind = .writeFile; detail = text("path")
        case "vm_list_files": kind = .listFiles; detail = text("path")
        case "browser_open": kind = .openPage; detail = text("url")
        case "browser_read": kind = .readPage; detail = ""
        case "browser_click": kind = .click; detail = text("text", "selector")
        // The typed value can be a password, so the preview never names it.
        case "browser_type": kind = .type; detail = ""
        case "browser_scroll": kind = .scroll; detail = ""
        case "browser_eval", "browser_back", "browser_reload": kind = .page; detail = ""
        case "vm_start": kind = .start; detail = ""
        case "vm_stop": kind = .stop; detail = ""
        case "vm_status": kind = .check; detail = ""
        case "vm_task":
            kind = .task
            detail = (args["steps"] as? [Any]).map { "\($0.count)" } ?? ""
        default: return nil
        }
        self.id = id
        self.tool = tool
        self.startedAt = startedAt
    }
}

/// Feeds the chat's live preview of a server's Linux VM.
///
/// It reads only while the preview is on screen and the server is connected,
/// and pauses after a few idle minutes: reading the screen counts as activity
/// on the server and would keep the VM from stopping by itself. Frames,
/// commands and typed text stay in memory and are never logged.
///
/// `@Observable`, so a new frame redraws the card and not the whole chat.
@MainActor
@Observable
final class LinuxVMPreviewController {
    enum Face: Hashable { case screen, terminal }
    enum Link: Equatable { case live, reconnecting, disconnected, denied }

    static let idleLimit: TimeInterval = 5 * 60
    /// The VM's browser window is 1280 × 800.
    static let screenAspect: CGFloat = 1.6

    private(set) var isPresented = false
    private(set) var link: Link = .live
    private(set) var status: LinuxVMStatus?
    private(set) var frame: UIImage?
    private(set) var step: LinuxVMStep?
    private(set) var isPaused = false
    private(set) var controlExpiresAt: Date?
    private(set) var controlFailed = false
    var isCollapsed = false
    var isFullScreen = false { didSet { if !isFullScreen { releaseControl() } } }

    var face: Face { pickedFace ?? followedFace ?? (status?.hasScreen == true ? .screen : .terminal) }

    /// What the person chose; wins until their next message.
    private var pickedFace: Face?
    /// What the running tool acts on.
    private var followedFace: Face?

    @ObservationIgnored private var serverID: UUID?
    @ObservationIgnored private var client: LinuxVMCompanionClient? { didSet { addressChecked = false } }
    @ObservationIgnored private var addressChecked = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var inputTask: Task<Void, Never>?
    @ObservationIgnored private var queuedInputTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var controlEpoch: UInt64 = 0
    @ObservationIgnored private var controlToken: String?
    @ObservationIgnored private var etag: String?
    @ObservationIgnored private var frameWidth = 0
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var lastActivity = Date.distantPast
    @ObservationIgnored private var stoppedAt: Date?
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var closedForThisTurn = false
    /// Servers that have the tools but not the preview routes (older vzrmcp).
    @ObservationIgnored private var unsupported: Set<UUID> = []

    @ObservationIgnored private let makeClient: @MainActor (MCPServerConfig) -> LinuxVMCompanionClient?
    /// The server's settings while a preview is allowed, `nil` once it is
    /// removed, turned off or has previews off.
    @ObservationIgnored private let allowedServer: @MainActor (UUID) -> MCPServerConfig?
    @ObservationIgnored private let isConnected: @MainActor (UUID) -> Bool

    init(
        makeClient: @escaping @MainActor (MCPServerConfig) -> LinuxVMCompanionClient? = LinuxVMPreviewController.companionClient,
        allowedServer: @escaping @MainActor (UUID) -> MCPServerConfig? = { id in
            let manager = MCPManager.shared
            guard manager.settings.globalEnabled, let server = manager.server(for: id),
                  server.enabled, server.showsLivePreview else { return nil }
            return server
        },
        isConnected: @escaping @MainActor (UUID) -> Bool = { MCPManager.shared.state(for: $0).isConnected }
    ) {
        self.makeClient = makeClient
        self.allowedServer = allowedServer
        self.isConnected = isConnected
    }

    static func companionClient(for server: MCPServerConfig) -> LinuxVMCompanionClient? {
        guard let url = server.endpointURL else { return nil }
        let id = server.id, authMode = server.authMode
        return LinuxVMCompanionClient(
            endpointURL: url,
            allowInsecureLANHTTP: server.allowInsecureLANHTTP,
            pinnedFingerprint: server.tlsPinSHA256.isEmpty ? nil : server.tlsPinSHA256,
            authHeaderProvider: { MCPManager.buildAuthHeaders(for: id, authMode: authMode) }
        )
    }

    // MARK: Tool calls

    /// Call when a tool starts. Does nothing for tools that don't touch the VM.
    /// `startsTurn` is true for the first tool after a message from the person.
    func begin(id: UUID, serverID: UUID, tool: String, args: [String: Any], startsTurn: Bool) {
        if startsTurn {
            closedForThisTurn = false
            pickedFace = nil
        }
        guard !closedForThisTurn, !unsupported.contains(serverID),
              let server = allowedServer(serverID),
              let step = LinuxVMStep(id: id, tool: tool, args: args) else { return }
        if self.serverID != serverID {
            close()
            self.serverID = serverID
        }
        // Rebuilt per step, so an edited address, pin or sign-in applies at once.
        client = makeClient(server)
        self.step = step
        switch LinuxVMTool.surface(for: tool) {
        case .screen: followedFace = .screen
        case .terminal: followedFace = .terminal
        case .machine, nil: break
        }
        noteActivity()
    }

    func finish(id: UUID) {
        guard step?.id == id else { return }
        step = nil
        noteActivity()
    }

    // MARK: The person's actions

    func show(_ face: Face) {
        pickedFace = face
        noteActivity()
    }

    func resume() { noteActivity() }

    /// Hides the card until the person's next message.
    func dismiss() {
        close()
        closedForThisTurn = true
    }

    func close() {
        pollTask?.cancel()
        pollTask = nil
        releaseControl()
        isPresented = false
        isFullScreen = false
        isCollapsed = false
        isPaused = false
        status = nil
        frame = nil
        step = nil
        followedFace = nil
        serverID = nil
        client = nil
        etag = nil
        stoppedAt = nil
        failures = 0
        link = .live
    }

    /// Resets all cached preview state, including unsupported-server memory (e.g. after Wipe All Data).
    func resetForWipe() {
        unsupported.removeAll()
        closedForThisTurn = false
        pickedFace = nil
        close()
    }

    /// Closes immediately if the previewed server was removed, disabled, or wiped.
    func recheckServerAccess() {
        guard let serverID else { return }
        if allowedServer(serverID) == nil {
            close()
        }
    }

    /// The chat is on screen and the app is active.
    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            if let serverID, allowedServer(serverID) == nil {
                close()
                return
            }
            restartPolling()
        } else {
            pollTask?.cancel()
            pollTask = nil
            releaseControl()
            frame = nil
            status = nil
            etag = nil
        }
    }

    // MARK: Control

    /// Only call after the person confirmed.
    func takeControl() async {
        guard let client else { return }
        controlFailed = false
        do {
            let grant = try await client.requestControl()
            // The view may have closed while the server was answering.
            guard isFullScreen, isVisible, self.client === client else { return }
            controlToken = grant.token
            controlExpiresAt = grant.expiresAt
            noteActivity()
        } catch {
            controlFailed = true
        }
    }

    func releaseControl() {
        controlEpoch &+= 1
        controlToken = nil
        controlExpiresAt = nil
        for task in queuedInputTasks.values { task.cancel() }
        queuedInputTasks.removeAll()
        inputTask?.cancel()
        inputTask = nil
    }

    /// Sends in order: letters typed before Return must arrive before it.
    func send(_ input: LinuxVMCompanionClient.Input) {
        guard let client, controlToken != nil else { return }
        noteActivity()
        let epoch = controlEpoch
        let taskID = UUID()
        let previous = inputTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { self.queuedInputTasks.removeValue(forKey: taskID) }
            guard !Task.isCancelled, self.controlEpoch == epoch, let token = self.controlToken else { return }
            do {
                try await client.send(input, token: token)
            } catch LinuxVMCompanionClient.Failure.denied {
                if self.controlEpoch == epoch {
                    self.releaseControl()
                    self.controlFailed = true
                }
            } catch {
                // The next poll reports a lost connection.
            }
        }
        queuedInputTasks[taskID] = task
        inputTask = task
    }

    // MARK: Polling

    nonisolated static func pollDelay(
        isRunning: Bool, isControlling: Bool, sinceActivity: TimeInterval
    ) -> Duration {
        if isControlling { return .milliseconds(300) }
        if isRunning { return .milliseconds(450) }
        return sinceActivity < 60 ? .milliseconds(1500) : .seconds(4)
    }

    private func noteActivity() {
        lastActivity = Date()
        isPaused = false
        restartPolling()
    }

    private func restartPolling() {
        pollTask?.cancel()
        pollTask = nil
        guard isVisible, client != nil, !isPaused else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.poll() else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// Reads the VM once. Returns the wait before the next read, or `nil` to stop.
    private func poll() async -> Duration? {
        guard let serverID, let client else { return nil }
        guard allowedServer(serverID) != nil else {
            close()
            return nil
        }
        if let controlExpiresAt, controlExpiresAt <= Date() { releaseControl() }
        guard isConnected(serverID) else {
            link = .disconnected
            return .seconds(2)
        }
        let sinceActivity = Date().timeIntervalSince(lastActivity)
        if step == nil, controlToken == nil, sinceActivity > Self.idleLimit {
            isPaused = true
            return nil
        }

        do {
            if !addressChecked {
                try await client.validate()
                if Task.isCancelled { return nil }
                addressChecked = true
            }
            let next = try await client.status()
            if Task.isCancelled { return nil }
            follow(next)
            if status != next { status = next }
            link = .live
            failures = 0
            isPresented = true

            if next.hasScreen, face == .screen || isFullScreen {
                try await readFrame(from: client)
            }
            if Task.isCancelled { return nil }
        } catch LinuxVMCompanionClient.Failure.unsupported {
            guard !Task.isCancelled else { return nil }
            unsupported.insert(serverID)
            close()
            return nil
        } catch LinuxVMCompanionClient.Failure.denied, MCPTransportError.tlsPinMismatch {
            guard !Task.isCancelled else { return nil }
            link = .denied
            isPresented = true
            return nil
        } catch {
            guard !Task.isCancelled else { return nil }
            failures += 1
            link = .reconnecting
            return .seconds(min(8, 1 << min(failures, 3)))
        }

        if closesAfterStop() { return nil }
        return Self.pollDelay(
            isRunning: step != nil, isControlling: controlToken != nil, sinceActivity: sinceActivity
        )
    }

    /// `vm_task` mixes shell and browser work, so follow whichever one moved.
    private func follow(_ next: LinuxVMStatus) {
        guard let status, step?.kind == .task else { return }
        if next.history.last?.id != status.history.last?.id {
            followedFace = .terminal
        } else if next.pageURL != status.pageURL, next.hasScreen {
            followedFace = .screen
        }
    }

    private func readFrame(from client: LinuxVMCompanionClient) async throws {
        let width = isFullScreen ? 1280 : 960
        if width != frameWidth { etag = nil }
        guard case .image(let data, let tag) = try await client.frame(width: width, etag: etag),
              let image = await Self.decode(data, maxPixel: width) else { return }
        if Task.isCancelled { return }
        frame = image
        etag = tag
        frameWidth = width
    }

    private func closesAfterStop() -> Bool {
        guard step == nil, status?.state == .stopped || status?.state == .notCreated else {
            stoppedAt = nil
            return false
        }
        let stopped = stoppedAt ?? Date()
        stoppedAt = stopped
        guard Date().timeIntervalSince(stopped) > 4 else { return false }
        close()
        return true
    }

    /// Decodes off the main actor and never past `maxPixel`, so a small file
    /// that claims to be a huge picture can't exhaust memory.
    nonisolated static func decode(_ data: Data, maxPixel: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  (CGImageSourceGetType(source) as String?) == UTType.jpeg.identifier,
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int,
                  let height = info[kCGImagePropertyPixelHeight] as? Int,
                  (1...4096).contains(width), (1...4096).contains(height),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                  ] as CFDictionary) else { return nil }
            return UIImage(cgImage: image)
        }.value
    }
}
