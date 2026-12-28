import XCTest

/// Uses the production tab hierarchy without downloading or running a model.
final class AdaptiveLayoutUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
    }

    private func launch(largeText: Bool = false, dark: Bool = false, screen: String = "studio", language: String = "en") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-releaseUITestMode", "-localAPIEnabled", "NO", "-uiLanguage", language,
            "-legalAcceptedVersion", "6", "-aiDisclaimerAccepted", "YES",
            "-deviceSafetyAccepted", "YES", "-hasSeenOnboarding", "YES"
        ]
        app.launchEnvironment["RELEASE_SCREEN"] = screen
        app.launchEnvironment["RELEASE_LARGE"] = largeText ? "1" : "0"
        app.launchEnvironment["RELEASE_DARK"] = dark ? "1" : "0"
        app.launch()
        return app
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func selectTab(_ title: String, in app: XCUIApplication) {
        // A model-role button can also be named Assistant / Voice. Match
        // primary navigation, never the similarly named content control.
        let tab = app.buttons.matching(NSPredicate(
            format: "label == %@ AND NOT (identifier BEGINSWITH %@)", title, "models."
        )).firstMatch
        if tab.waitForExistence(timeout: 2), tab.isHittable {
            tab.tap()
            return
        }
        let ids = ["Home": "house", "Assistant": "brain", "Lens": "camera.viewfinder",
                   "Voice": "waveform", "Models": "cube.box"]
        let item = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND elementType != %d", ids[title]!, XCUIElement.ElementType.image.rawValue
        )).firstMatch
        if !item.exists || !item.isHittable {
            let reveal = sidebarReveal(in: app)
            XCTAssertTrue(reveal.waitForExistence(timeout: 10))
            reveal.tap()
        }
        XCTAssertTrue(item.waitForExistence(timeout: 10))
        XCTAssertTrue(item.isHittable)
        item.tap()
    }

    /// The full catalog lives on the Catalog segment.
    private func openDiscover(_ app: XCUIApplication) {
        let segment = app.buttons["Catalog"]
        if segment.waitForExistence(timeout: 5), segment.isHittable {
            segment.tap()
            return
        }
        // Accessibility text sizes turn the destination picker into a menu.
        let menu = app.buttons["modelsDestinationPicker"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        let item = app.buttons["Catalog"].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    private func sidebarReveal(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(
            format: "label CONTAINS[c] %@ AND NOT (label BEGINSWITH[c] %@)", "sidebar", "Hide"
        )).firstMatch
    }

    func testDraftSurvivesResizingAndTabNavigation() {
        let app = launch()
        selectTab("Assistant", in: app)
        let composer = app.descendants(matching: .any)
            .matching(identifier: "assistant.composer.input").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        composer.tap()
        let draft = "Keep this draft while the window changes."
        composer.typeText(draft)
        // XCTest can lose a synthesized keystroke under Simulator load. This
        // scenario verifies retention of the draft that reached the field.
        let enteredDraft = composer.value as? String
        XCTAssertFalse(enteredDraft?.isEmpty ?? true)

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, enteredDraft)
        capture(app, "Assistant-draft-landscape")

        // Turning with the keyboard up must leave the composer above it, so
        // the keyboard can still be dismissed and the tabs reached.
        let dismissKeyboard = app.buttons["Dismiss keyboard"]
        _ = XCTWaiter().wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == true"), object: dismissKeyboard)], timeout: 5)
        if app.keyboards.firstMatch.exists { XCTAssertTrue(dismissKeyboard.isHittable) }
        if dismissKeyboard.isHittable { dismissKeyboard.tap() }
        selectTab("Models", in: app)
        selectTab("Assistant", in: app)
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, enteredDraft)

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, enteredDraft)
        capture(app, "Assistant-draft-portrait")
    }

    func testDashboardShortcutAndSheetDismissalWithLargeText() {
        let app = launch(largeText: true)
        let shortcut = app.buttons["home.api.open"]
        let home = app.scrollViews.containing(.button, identifier: "home.settings").firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 15))
        for _ in 0..<12 {
            if shortcut.exists, shortcut.isHittable { break }
            home.swipeUp()
        }
        XCTAssertTrue(shortcut.exists)
        XCTAssertTrue(shortcut.isHittable)
        XCTAssertGreaterThanOrEqual(shortcut.frame.height, 44)
        capture(app, "Home-large-text")
        shortcut.tap()
        let close = app.buttons["api.workspace.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(close.isHittable)
        capture(app, "API-sheet-landscape-large-text")
        close.tap()
        for _ in 0..<12 {
            if shortcut.exists, shortcut.isHittable { break }
            // After rotating, Home may rest past the shortcut: scroll toward it.
            if shortcut.exists, shortcut.frame.minY < app.frame.midY { home.swipeDown() } else { home.swipeUp() }
        }
        XCTAssertTrue(shortcut.isHittable)
    }

    func testIdleAssistantShowsModelSetupInsteadOfPreparation() {
        let app = launch()
        selectTab("Assistant", in: app)
        let setup = app.buttons["assistant.model.setup"]
        XCTAssertTrue(setup.waitForExistence(timeout: 15))
        XCTAssertEqual(setup.label, "Choose a model")
        XCTAssertFalse(app.staticTexts["Your on-device model is getting ready."].exists)
        XCTAssertGreaterThanOrEqual(setup.frame.height, 44)
        setup.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 10))
        capture(app, "Assistant-explicit-model-setup")
    }

    /// The real app root, not the fixture: it sets up the window each time the
    /// scene becomes active. Painting iOS's keyboard window black there hid the
    /// whole app until it was force-quit (builds 250 to 257).
    func testReturningToTheAppWithTheKeyboardUpIsNotBlack() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "-localAPIEnabled", "NO", "-uiLanguage", "en", "-appearance", "light",
            "-legalAcceptedVersion", "6", "-aiDisclaimerAccepted", "YES",
            "-deviceSafetyAccepted", "YES", "-hasSeenOnboarding", "YES"
        ]
        app.launch()
        selectTab("Assistant", in: app)
        let input = app.descendants(matching: .any)
            .matching(identifier: "assistant.composer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        capture(app, "Before-leaving")
        XCTAssertGreaterThan(try brightness(of: app), 0.3)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        Thread.sleep(forTimeInterval: 2) // let the return animation finish
        capture(app, "After-returning")
        XCTAssertGreaterThan(try brightness(of: app), 0.3, "The app came back black")
    }

    /// Mean brightness of the screen, 0 (black) to 1 (white).
    private func brightness(of app: XCUIApplication) throws -> Double {
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let side = 40
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<side * side).reduce(0.0) { $0 + Double(pixels[$1]) } / Double(side * side * 255)
    }

    func testComposerReservesConversationSpaceAboveKeyboard() {
        let app = launch()
        selectTab("Assistant", in: app)
        let input = app.textFields["assistant.composer.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("Keep the editor below the conversation.")

        let keyboard = app.keyboards.firstMatch
        let composer = app.otherElements["assistant.composer"].firstMatch
        let conversation = app.scrollViews["assistant.conversation.scroll"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        XCTAssertTrue(conversation.exists)
        XCTAssertTrue(input.isHittable)
        XCTAssertFalse(app.buttons["assistant.model.setup"].exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", "Runtime status:"
        )).firstMatch.isHittable)
        XCTAssertLessThanOrEqual(conversation.frame.maxY, composer.frame.minY + 1)
        XCTAssertLessThanOrEqual(composer.frame.maxY, keyboard.frame.minY + 1)
        capture(app, "Assistant-composer-clear-of-conversation-and-keyboard")
    }

    func testModelsRoleTargetsRemainReadableWithLargeText() {
        let app = launch(largeText: true)
        selectTab("Models", in: app)
        // Check the full catalog column; sidebar recovery has its own test.
        let hideSidebar = app.buttons["ToggleSidebar"].firstMatch
        if hideSidebar.exists, hideSidebar.isHittable { hideSidebar.tap() }
        let catalog = app.scrollViews["models.catalog.scroll"]
        XCTAssertTrue(catalog.waitForExistence(timeout: 10))
        openDiscover(app)
        // The catalog stacks every role under its own header, in order.
        for role in ["Assistant", "Lens", "Voice", "Image"] {
            let header = catalog.descendants(matching: .any)
                .matching(identifier: "models.section.\(role)").firstMatch
            for _ in 0..<40 {
                if header.exists, header.isHittable { break }
                catalog.swipeUp()
            }
            XCTAssertTrue(header.exists)
            XCTAssertTrue(header.isHittable)
            XCTAssertEqual(header.label, role.uppercased())
        }
        capture(app, "Models-readable-large-text-roles")
    }

    func testModelsLibrarySearchAndPersistentActions() {
        let app = launch()
        selectTab("Models", in: app)
        let library = app.buttons["Installed"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        XCTAssertTrue(library.isSelected)
        // Search stays behind the header button; Import stays up top.
        XCTAssertFalse(app.textFields["Search downloaded models…"].exists)
        XCTAssertTrue(app.buttons["modelsImportButton"].isHittable)
        app.buttons["Catalog"].tap()
        XCTAssertTrue(app.buttons["Catalog"].isSelected)
        let search = app.buttons["models.search.button"]
        // Header icon buttons are Size.control: Apple's 44 pt minimum target.
        XCTAssertGreaterThanOrEqual(search.frame.width, 44)
        XCTAssertGreaterThanOrEqual(search.frame.height, 44)
        search.tap()
        XCTAssertTrue(app.textFields["Search online · Hugging Face…"].waitForExistence(timeout: 5))
        capture(app, "Models-discover-library-navigation")
    }

    func testCoreAICatalogShowsPacksAndSimulatorAvailability() {
        let app = launch()
        selectTab("Models", in: app)
        app.buttons["Catalog"].tap()
        let scroll = app.scrollViews["models.catalog.scroll"]
        // Core AI closes the Assistant section, the first in the catalog.
        let disclosure = app.buttons["coreai.catalog"]
        for _ in 0..<30 {
            if disclosure.isHittable { break }
            scroll.swipeUp()
        }
        XCTAssertTrue(disclosure.isHittable)
        disclosure.tap()
        let download = app.buttons["coreai.download.zoo-qwen3-0.6b-official-ios"]
        for _ in 0..<5 {
            if download.exists { break }
            scroll.swipeUp()
        }
        XCTAssertTrue(download.exists)
        XCTAssertFalse(download.isEnabled, "Simulator must not offer an unsupported Core AI download")
        XCTAssertTrue(app.staticTexts["Qwen3 0.6B · Official iOS"].exists)
        capture(app, "CoreAI-catalog-simulator-availability")
    }

    func testLFM3CatalogEntryShowsDownloadDetails() {
        let app = launch()
        selectTab("Models", in: app)
        app.buttons["Catalog"].tap()
        let catalog = app.scrollViews["models.catalog.scroll"]
        let seeAll = app.buttons["models.seeAll.Assistant"]
        XCTAssertTrue(seeAll.waitForExistence(timeout: 10))
        seeAll.tap()
        // The card's id also lands on its Get button; the header comes first.
        let row = catalog.buttons["models.catalog.lfm3-1.7b-gguf"].firstMatch
        for _ in 0..<40 {
            if row.exists, row.isHittable { break }
            // A slow swipe, so the lazy stack can't fling the row past us.
            catalog.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(row.isHittable)
        row.tap()
        XCTAssertTrue(app.buttons["models.details.close"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["LFM3 1.7B"].firstMatch.exists)
        capture(app, "Models-LFM3-details")
    }

    func testModelDetailsCloseBeforeOpeningSettings() {
        let app = launch()
        selectTab("Models", in: app)
        app.buttons["Catalog"].tap()
        let catalog = app.scrollViews["models.catalog.scroll"]
        let row = catalog.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "models.catalog."
        )).firstMatch
        for _ in 0..<5 {
            if row.exists, row.isHittable { break }
            catalog.swipeUp()
        }
        XCTAssertTrue(row.isHittable)
        row.tap()
        let close = app.buttons["models.details.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        capture(app, "Models-download-details")
        let settings = app.buttons["Model settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        XCTAssertFalse(close.exists)
        done.tap()
        XCTAssertTrue(catalog.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["modelsImportButton"].isHittable)
    }

    func testModelsDownloadsStayReachableFromEmptyLibrary() {
        let app = launch()
        selectTab("Models", in: app)
        let more = app.buttons["models.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        app.buttons["models.downloads"].tap()
        let close = app.buttons["models.downloads.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["No active downloads"].exists)
        capture(app, "Models-download-center-empty")
        close.tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertTrue(more.isHittable)
    }

    func testModelsDarkDiscoveryAndVoiceDetails() {
        let app = launch(dark: true)
        selectTab("Models", in: app)
        capture(app, "Models-library-dark")
        app.buttons["Catalog"].tap()
        let catalog = app.scrollViews["models.catalog.scroll"]
        let row = app.buttons["modelsVoiceCatalogCard.tts.apple.system"]
        for _ in 0..<40 {
            if row.exists, row.isHittable { break }
            catalog.swipeUp()
        }
        XCTAssertTrue(row.isHittable)
        capture(app, "Models-voice-discovery-dark")
        row.tap()
        let close = app.buttons["models.details.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        // System Voice is the default, so its page usually says In use.
        XCTAssertTrue(app.buttons["Select"].exists || app.staticTexts["In use"].exists)
        capture(app, "Models-voice-details-dark")
        close.tap()
        XCTAssertTrue(catalog.waitForExistence(timeout: 5))
    }

    func testSettingsSearchFindsPrivacyControls() {
        let app = launch(screen: "settings")
        let search = app.searchFields["Search settings"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("parental")
        let category = app.buttons["settings.category.privacyLegal"]
        XCTAssertTrue(category.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings.category.voice"].exists)
        capture(app, "Settings-search-parental-controls")
        category.tap()
        XCTAssertTrue(app.staticTexts["On-device & private"].waitForExistence(timeout: 5))
    }

    func testTurkishModelsAndNativeSheetControls() {
        let app = launch(screen: "models", language: "tr")
        XCTAssertTrue(app.buttons["Yüklü"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["İçe aktar"].exists)
        app.buttons["Katalog"].tap()
        let catalog = app.scrollViews["models.catalog.scroll"]
        let assistant = catalog.descendants(matching: .any)
            .matching(identifier: "models.section.Assistant").firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 5))
        XCTAssertNotEqual(assistant.label, "ASSISTANT")
        let row = catalog.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "models.catalog.")).firstMatch
        for _ in 0..<5 {
            if row.exists, row.isHittable { break }
            catalog.swipeUp()
        }
        XCTAssertTrue(row.isHittable)
        row.tap()
        XCTAssertTrue(app.buttons["models.details.close"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["models.details.close"].label, "Tamam")
        XCTAssertFalse(app.staticTexts["RECOMMENDED"].exists)
        // App-wide model settings live in Settings, not on each model page.
        XCTAssertFalse(app.staticTexts["SMART HANDLING"].exists)
        XCTAssertFalse(app.staticTexts["AKILLI YÖNETİM"].exists)
        capture(app, "Models-Turkish-details")
        app.buttons["Model ayarları"].tap()
        // This Done button is a native SwiftUI literal rather than loc.t(...).
        XCTAssertTrue(app.buttons["Tamam"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Done"].exists)
    }

    func testLanguageSwitchKeepsAssistantDraftAndUpdatesNavigation() {
        let app = launch()
        selectTab("Assistant", in: app)
        let input = app.textFields["assistant.composer.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("My Models")
        let enteredDraft = input.value as? String
        XCTAssertFalse(enteredDraft?.isEmpty ?? true)
        let dismissKeyboard = app.buttons["Dismiss keyboard"]
        if dismissKeyboard.isHittable { dismissKeyboard.tap() }
        selectTab("Home", in: app)
        app.buttons["home.settings"].tap()
        let appearance = app.descendants(matching: .any)
            .matching(identifier: "settings.category.appearance").firstMatch
        XCTAssertTrue(appearance.waitForExistence(timeout: 10))
        appearance.tap()
        let picker = app.buttons["settings.language"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        app.buttons["Türkçe"].tap()
        XCTAssertTrue(app.staticTexts["ARAYÜZ"].firstMatch.waitForExistence(timeout: 5))
        let close = app.buttons["settings.close"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertEqual(close.label, "Tamam")
        close.tap()
        let assistant = app.buttons.matching(NSPredicate(
            format: "label == %@ AND NOT (identifier BEGINSWITH %@)", "Asistan", "models."
        )).firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 5))
        assistant.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, enteredDraft)
        // With no model downloaded the localized setup button replaces the
        // runtime status strip; either way the screen is in Turkish.
        let status = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", "Çalışma zamanı durumu:"
        )).firstMatch
        let setup = app.buttons["assistant.model.setup"]
        XCTAssertTrue(status.exists || (setup.exists && setup.label != "Choose a model"))
        XCTAssertFalse(app.staticTexts["Not loaded"].exists)
        capture(app, "Assistant-Turkish-live-switch-keeps-draft")
    }

    func testArabicAndJapaneseModelsUseSelectedLanguage() {
        for (language, library) in [("ar", "مثبت"), ("ja", "インストール済み")] {
            let app = launch(screen: "models", language: language)
            XCTAssertTrue(app.buttons[library].waitForExistence(timeout: 10), language)
            XCTAssertFalse(app.buttons["Installed"].exists)
            capture(app, "Models-localized-\(language)")
            app.terminate()
        }
    }

    func testComposerKeepsPrimaryActionAndToolsReachableWithLargeText() {
        let app = launch(largeText: true, dark: true, screen: "composer")
        let primary = app.buttons["assistant.composer.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 10))
        XCTAssertEqual(primary.label, "Send message")
        XCTAssertTrue(primary.isEnabled)
        for identifier in ["assistant.composer.add", "assistant.composer.model", "assistant.composer.dictation"] {
            let control = app.buttons[identifier]
            XCTAssertTrue(control.isHittable, identifier)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
        }
        capture(app, "Composer-large-text-dark-send-action")
        primary.tap()
        XCTAssertEqual(primary.label, "Start voice conversation")
        XCTAssertTrue(primary.isEnabled)
    }

    /// Run on an unfolded Duo. Compact-only destinations cover the other tests.
    func testPrimaryRootsCanRevealCollapsedSidebar() throws {
        let app = launch()
        let hide = app.buttons["ToggleSidebar"].firstMatch
        if !hide.waitForExistence(timeout: 2) {
            let reveal = sidebarReveal(in: app)
            guard reveal.waitForExistence(timeout: 5) else {
                throw XCTSkip("This scenario requires the inner-display sidebar.")
            }
            reveal.tap()
        }
        for title in ["Home", "Models", "Voice"] {
            selectTab(title, in: app)
            XCTAssertTrue(hide.waitForExistence(timeout: 10))
            hide.tap()
            let reveal = sidebarReveal(in: app)
            XCTAssertTrue(reveal.waitForExistence(timeout: 10), "\(title) lost the native sidebar reveal control")
            XCTAssertTrue(reveal.isHittable)
            capture(app, "\(title)-sidebar-reveal")
            reveal.tap()
            XCTAssertTrue(hide.waitForExistence(timeout: 10))
        }
    }
}
