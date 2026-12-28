import CoreSpotlight
import MLXVLM
import SwiftUI

@main
struct IOSLocalLLMApp: App {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var localization = LocalizationService.shared
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var isShowingSplash = true

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-releaseUITestMode") {
                ReleaseUITestFixtureView()
            } else if VoiceUITestLaunch.isActive {
                VoiceUITestFixtureView()
                    .appearanceTheme()
            } else {
                appRoot
            }
            #else
            appRoot
            #endif
        }
        .onChange(of: scenePhase) { _, newPhase in
            LifecycleController.shared.handle(phase: newPhase)
        }
    }

    @ViewBuilder
    private var appRoot: some View {
        ZStack {
            // Shared content layer for screens and sheets that intentionally
            // leave their background transparent. Clear Liquid Glass needs
            // real pixels beneath it; this restrained canvas supplies them
            // without turning the UI into a decorative gradient demo.
            LiquidPinkBackdrop()
            ContentView()
            ToastOverlayView()
            // Mounted above toasts so the burst draws over them, but
            // pointer-transparent (allowsHitTesting=false inside the
            // overlay) so it can't intercept taps. Listens for
            // download-complete notifications below — single firing
            // point keeps the celebration consistent across MLX,
            // llama.cpp, and HF Search download paths.
            ConfettiOverlayView()
            if isShowingSplash {
                PlumDuskSplashView {
                    withAnimation(.easeOut(duration: 0.28)) {
                        isShowingSplash = false
                    }
                }
                .transition(.opacity)
                .zIndex(100)
            }
        }
        .onOpenURL { url in
            AppBridge.shared.handleIncomingURL(url)
        }
        // Tap on a Spotlight search result → deep-link into that chat.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let idString = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let id = UUID(uuidString: idString) else { return }
            AppBridge.shared.openConversation(id: id)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .hfModelDownloadCompleted
        )) { _ in
            ConfettiCenter.shared.burst()
        }
        .task {
            if settings.localAPIEnabled {
                await LocalAPIManager.shared.start()
            }
            // Subscribe to MetricKit (crash + perf reports stay on-device).
            MetricKitHandler.shared.subscribe()
            #if !targetEnvironment(simulator)
            // Compile llama.cpp's Metal shaders now rather than inside the
            // first GGUF "Preparing" (about 10 s on iPhone in build 213).
            let selected = AssistantModelCatalog.currentSelection()
            let thermal = ProcessInfo.processInfo.thermalState
            if selected.runtime == .llamaCpp,
               CodingAssistantService.isInstalled(selected),
               thermal == .nominal || thermal == .fair {
                Task.detached(priority: .utility) { LlamaCppVLM.warmUpBackend() }
            }
            #endif
            // NOTE: do NOT set MLX.GPU.cacheLimit here. An earlier
            // version of this code capped it at 256 MiB hoping to
            // bound OOM-driven Metal command-buffer SIGABRTs. The
            // opposite happened: a 2.3 GB Qwen3-4B with only 256 MiB
            // of transient cache forces constant buffer eviction and
            // reallocation, and the resulting churn was itself a
            // reliable path to `mlx::core::gpu::check_error` throwing.
            // MLX's default unbounded cache is what the upstream
            // example apps ship with — leave it alone.
            // Set the UIHostingController's backing view to black so no
            // white system background bleeds through during the 1-2 UIKit
            // compositing frames that elapse on camera ↔ assistant tab switch.
            // SwiftUI's Color.black.ignoresSafeArea() covers this in steady
            // state; the explicit backgroundColor ensures there is no gap.
            configureAllWindowScenes()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { notification in
            if let scene = notification.object as? UIWindowScene {
                configureWindowScene(scene)
            } else {
                configureAllWindowScenes()
            }
        }
        .appearanceTheme()
        .environment(\.locale, localization.resolvedLocale)
        .environment(\.layoutDirection, localization.resolvedLayoutDirection)
        .koduScaledType()
    }

    @MainActor
    private func configureAllWindowScenes() {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            configureWindowScene(windowScene)
        }
    }

    @MainActor
    private func configureWindowScene(_ scene: UIWindowScene) {
        // Only the app's own window, the lowest one. The scene also lists iOS's
        // transparent keyboard windows, which cover the whole screen: painting
        // those black hid the app until it was force-quit.
        if let window = scene.windows.first {
            window.backgroundColor = .black
            window.rootViewController?.view.backgroundColor = .black
        }

        #if targetEnvironment(macCatalyst)
        // Give the Mac workbench a freely resizable window with a
        // usable minimum for its navigation and controls. Hide the title bar so
        // the app's own chrome owns the full window.
        scene.sizeRestrictions?.minimumSize = CGSize(width: 480, height: 720)
        scene.sizeRestrictions?.maximumSize = CGSize(width: 2200, height: 3000)
        scene.titlebar?.titleVisibility = .hidden
        scene.titlebar?.toolbar = nil
        #endif
    }
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Disable ONNX Runtime POSIX telemetry once at single-threaded app
        // launch rather than calling setenv() concurrently from worker tasks.
        setenv("ORT_DISABLE_TELEMETRY", "1", 1)

        // Install the crash reporter as early as possible so the signal /
        // exception handlers are armed before any heavy work, and so a prior
        // session's crash (incl. jetsam) is detected and surfaced.
        CrashReporter.shared.install()
        Diagnostics.shared.breadcrumb("app launch · \(SystemSnapshot.appVersion()) · iOS \(SystemSnapshot.osVersion())")

        // Force all UINavigationBars to transparent by default. Without this,
        // switching from the assistant tab (which sets a cream toolbarBackground)
        // to the camera tab leaves a 1-2 frame UIKit cream strip at the top —
        // SwiftUI's disablesAnimations cannot suppress UIKit-level bar repaints.
        // Individual screens also keep toolbar backgrounds hidden so iOS 26 can
        // render its clear floating controls without an opaque strip underneath.
        let clear = UINavigationBarAppearance()
        clear.configureWithTransparentBackground()
        UINavigationBar.appearance().standardAppearance   = clear
        UINavigationBar.appearance().compactAppearance    = clear
        UINavigationBar.appearance().scrollEdgeAppearance = clear

        // LFM3 with DFlash2 runs on Liquid AI's engine where the GPU and iOS
        // version allow it (ThirdParty/lfm3-metal), else on llama.cpp.
        Metal4LFM3BackendRegistry.shared.register(LFM3MetalBackend())

        // Override the broken upstream SmolVLMProcessor with our
        // rescue implementation. Has to run before any VLM load
        // pulls from VLMProcessorTypeRegistry.shared — registering
        // here in didFinishLaunching is the earliest hook iOS gives
        // us, and is the same idempotent registration pattern used
        // by FastVLM (see FastVLMService.load()).
        // Registration is async in mlx-swift-lm 3.x (the registry is an
        // actor). Kick it off here at launch; it completes long before any
        // user-initiated VLM load looks up the processor type.
        Task { await SmolVLM2Rescue.register(modelFactory: VLMModelFactory.shared) }
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == "com.codelens.background-downloads" else {
            completionHandler()
            return
        }
        // UIKit calls this delegate method on the main thread and requires the
        // background URLSession to be recreated synchronously before returning.
        MainActor.assumeIsolated {
            BackgroundDownloadCoordinator.shared.onBackgroundFileCompleted = { _ in
                await ModelDownloadCenter.shared.resumeInterruptedDownloadsForBackgroundSession()
            }
            BackgroundDownloadCoordinator.shared.handleBackgroundSessionEvents(
                completionHandler: completionHandler
            )
        }
    }
}
