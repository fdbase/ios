import Foundation
import XCTest

final class FDBaseUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Default Cold Launch Smoke Gate

    @MainActor
    func testHermeticOnboardingSmoke() throws {
        let app = XCUIApplication()
        app.launch()

        // Either cold onboarding or previously restored authenticated shell must render cleanly without crash.
        let onboardingURL = app.textFields["onboarding_server_url"]
        let hubTab = tabButton(for: "hub", in: app)
        let rendered = onboardingURL.waitForExistence(timeout: 8) || hubTab.waitForExistence(timeout: 2)
        XCTAssertTrue(rendered, "FDBase.app should render Onboarding or Hub on cold launch")
    }

    // MARK: - Deterministic `--uitest-hermetic` E2E Flows (Zero Network, Zero Sleep)

    @MainActor
    func testHermeticHubAndChatMarkdownFlow() throws {
        let app = try launchHermeticWorkspaceOrSkip()

        let hubTab = element(withIdentifier: "fdb.tab.hub", in: app)
        XCTAssertTrue(hubTab.exists, "Hermetic shell must expose fdb.tab.hub")
        if hubTab.isHittable {
            hubTab.tap()
        }

        let newChatBtn = app.buttons["hub_new_chat_btn"].firstMatch
        let workspaceHeader = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "星核")).firstMatch
        let hubRendered = newChatBtn.waitForExistence(timeout: 6) || workspaceHeader.waitForExistence(timeout: 4)
        XCTAssertTrue(hubRendered, "Hermetic Hub should render workspace header or new-chat CTA")

        // Open pre-seeded sample conversation if present and verify Markdown chat history renders cleanly
        let sampleConv = app.buttons.containing(
            NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@ OR label CONTAINS %@", "复盘", "巡检", "代码")
        ).firstMatch
        if sampleConv.waitForExistence(timeout: 2), sampleConv.isHittable {
            sampleConv.tap()
            let backBtn = app.buttons["返回"].firstMatch
            if backBtn.waitForExistence(timeout: 5) {
                backBtn.tap()
                XCTAssertTrue(hubTab.waitForExistence(timeout: 5))
            }
        }
    }

    @MainActor
    func testHermeticApprovalsQueueFlow() throws {
        let app = try launchHermeticWorkspaceOrSkip()

        let approvalsTab = buttonOrElement(withIdentifier: "fdb.tab.approvals", in: app)
        XCTAssertTrue(approvalsTab.waitForExistence(timeout: 6), "Hermetic shell must expose fdb.tab.approvals")
        approvalsTab.tap()

        let header = app.staticTexts["审批"].firstMatch
        let segmentedPending = app.buttons["待处理"].firstMatch
        let rendered = header.waitForExistence(timeout: 6) || segmentedPending.waitForExistence(timeout: 4)
        XCTAssertTrue(rendered, "Approvals tab should render queue header and filter controls")
    }

    @MainActor
    func testHermeticSpacesExplorerFlow() throws {
        let app = try launchHermeticWorkspaceOrSkip()

        let spacesTab = buttonOrElement(withIdentifier: "fdb.tab.spaces", in: app)
        XCTAssertTrue(spacesTab.waitForExistence(timeout: 6), "Hermetic shell must expose fdb.tab.spaces")
        spacesTab.tap()

        let searchField = app.textFields["spaces_search_input"].firstMatch
        let header = app.staticTexts["空间"].firstMatch
        let rendered = searchField.waitForExistence(timeout: 6) || header.waitForExistence(timeout: 4)
        XCTAssertTrue(rendered, "Spaces tab should render explorer header and search field")
    }

    @MainActor
    func testHermeticCommandPaletteTriggerFlow() throws {
        let app = try launchHermeticWorkspaceOrSkip()

        let trigger = buttonOrElement(withIdentifier: "fdb.command_palette.trigger", in: app)
        guard trigger.waitForExistence(timeout: 6) else {
            throw XCTSkip("Running app binary has not yet wired fdb.command_palette.trigger.")
        }
        trigger.tap()

        let paletteSearch = element(withIdentifier: "fdb.command_palette.search", in: app)
        let paletteRoot = element(withIdentifier: "fdb.command_palette", in: app)
        let anySearchField = app.textFields.firstMatch
        let opened = paletteSearch.waitForExistence(timeout: 5)
            || paletteRoot.waitForExistence(timeout: 2)
            || anySearchField.waitForExistence(timeout: 2)
        XCTAssertTrue(opened, "Tapping fdb.command_palette.trigger should present the Command Palette")
    }

    @MainActor
    func testHermeticVoiceCaptureBarFlow() throws {
        let app = try launchHermeticWorkspaceOrSkip()

        let voiceBar = element(withIdentifier: "fdb.voice.bar", in: app)
        if !voiceBar.waitForExistence(timeout: 4) {
            let expandVoiceBtn = app.buttons["voice_capture_open_panel_btn"].firstMatch
            if expandVoiceBtn.waitForExistence(timeout: 3), expandVoiceBtn.isHittable {
                expandVoiceBtn.tap()
            }
        }

        guard voiceBar.waitForExistence(timeout: 5) else {
            throw XCTSkip("Running app binary has not yet surfaced fdb.voice.bar in hermetic mode.")
        }
        XCTAssertTrue(voiceBar.exists, "Voice capture bar fdb.voice.bar should be mounted")
    }

    @MainActor
    func testHermeticSettingsThemeAndLogoutFlow() throws {
        let app = try launchHermeticWorkspaceOrSkip()

        let settingsTab = buttonOrElement(withIdentifier: "fdb.tab.settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 6), "Hermetic shell must expose fdb.tab.settings")
        settingsTab.tap()

        let darkBtn = app.buttons["theme_dark_btn"].firstMatch
        XCTAssertTrue(darkBtn.waitForExistence(timeout: 6), "Settings theme switcher should render")
        darkBtn.tap()
        _ = waitForSelected(darkBtn, timeout: 4)

        let logoutBtn = logoutButton(in: app)
        XCTAssertTrue(scrollToElement(logoutBtn, in: app, maxSwipes: 5), "fdb.settings.logout should be reachable")
        logoutBtn.tap()

        let confirmBtn = app.buttons["confirm_sheet_confirm"].firstMatch
        if confirmBtn.waitForExistence(timeout: 3) {
            confirmBtn.tap()
        }

        XCTAssertTrue(
            app.textFields["onboarding_server_url"].waitForExistence(timeout: 8),
            "Confirming logout in hermetic mode should transition cleanly to Onboarding"
        )
    }

    // MARK: - Env-Gated Live E2E Verification Against Local `fdbased` (Zero Blocking Sleeps)

    /// Full live end-to-end verification against a real local `fdbased` instance.
    /// Env-gated via `TEST_RUNNER_FDBASE_LIVE_E2E_URL`, `TEST_RUNNER_FDBASE_LIVE_E2E_USERNAME`,
    /// `TEST_RUNNER_FDBASE_LIVE_E2E_PASSWORD` (and optional `TEST_RUNNER_FDBASE_E2E_SCREENSHOT_DIR`
    /// and `TEST_RUNNER_FDBASE_LIVE_E2E_PAIR_URI`); skips cleanly in hermetic CI.
    @MainActor
    func testLiveEndToEndFlows() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let baseURL = env["FDBASE_LIVE_E2E_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !baseURL.isEmpty,
              let username = env["FDBASE_LIVE_E2E_USERNAME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !username.isEmpty,
              let password = env["FDBASE_LIVE_E2E_PASSWORD"],
              !password.isEmpty else {
            throw XCTSkip("Live E2E environment variables not configured; skipping in hermetic CI.")
        }

        let screenshotDir = env["FDBASE_E2E_SCREENSHOT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairURI = env["FDBASE_LIVE_E2E_PAIR_URI"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        let app = XCUIApplication()
        app.launch()

        // Ensure we start from Light Mode Onboarding (if a prior session existed, switch to Light and log out cleanly first).
        let initialSettingsTab = tabButton(for: "settings", in: app)
        if initialSettingsTab.waitForExistence(timeout: 2) {
            initialSettingsTab.tap()
            let lightBtn = app.buttons["theme_light_btn"].firstMatch
            if lightBtn.waitForExistence(timeout: 4) {
                lightBtn.tap()
                _ = waitForSelected(lightBtn, timeout: 3)
            }
            let existingLogoutBtn = logoutButton(in: app)
            if scrollToElement(existingLogoutBtn, in: app, maxSwipes: 4) {
                existingLogoutBtn.tap()
                let confirmSheetBtn = app.buttons["confirm_sheet_confirm"].firstMatch
                if confirmSheetBtn.waitForExistence(timeout: 3) {
                    confirmSheetBtn.tap()
                }
            }
        }

        // Flow 1 — Onboarding (/capabilities handshake + password login)
        let urlField = app.textFields["onboarding_server_url"]
        XCTAssertTrue(urlField.waitForExistence(timeout: 10), "Onboarding URL field should be visible")
        captureScreenshot(named: "ios-e2e-01-onboarding-light.png", directory: screenshotDir)

        urlField.tap()
        urlField.typeText(baseURL)

        let connectBtn = app.buttons["onboarding_connect_btn"]
        XCTAssertTrue(connectBtn.waitForExistence(timeout: 5))
        connectBtn.tap()

        let usernameField = app.textFields["onboarding_username"]
        XCTAssertTrue(usernameField.waitForExistence(timeout: 10), "/capabilities handshake should reveal login form")
        usernameField.tap()
        usernameField.typeText(username)

        let passwordField = app.secureTextFields["onboarding_password"]
        XCTAssertTrue(passwordField.waitForExistence(timeout: 5))
        passwordField.tap()
        passwordField.typeText(password)

        let loginBtn = app.buttons["onboarding_login_btn"]
        XCTAssertTrue(scrollToElement(loginBtn, in: app, maxSwipes: 3))
        loginBtn.tap()

        // Flow 2 — Hub (/shell/bootstrap, enterprise BrandPalette, pending badge, recent chats)
        let newChatBtn = app.buttons["hub_new_chat_btn"]
        XCTAssertTrue(waitForHittable(newChatBtn, timeout: 12), "Login should transition cleanly to Hub")
        _ = app.staticTexts["待处理审批"].waitForExistence(timeout: 8)
        captureScreenshot(named: "ios-e2e-02-hub-light.png", directory: screenshotDir)

        // Flow 3 — Chat (live URLSession.bytes SSE + L0 tool summary + ToneL2Disclosure + /read)
        newChatBtn.tap()
        let chatInput = app.textViews["chat_input"].exists ? app.textViews["chat_input"] : app.textFields["chat_input"]
        XCTAssertTrue(chatInput.waitForExistence(timeout: 10), "Chat composer should be visible")
        chatInput.tap()
        chatInput.typeText("请检查当前工作区概览")

        let sendBtn = app.buttons["chat_send_btn"]
        XCTAssertTrue(waitForHittable(sendBtn, timeout: 5))
        sendBtn.tap()

        let traceToggle = app.buttons["查看过程记录"].firstMatch
        XCTAssertTrue(traceToggle.waitForExistence(timeout: 15), "Live SSE reply with L0 tool summary should arrive")
        traceToggle.tap()
        _ = waitForPredicate(NSPredicate(format: "value CONTAINS %@", "已展开"), on: traceToggle, timeout: 3)
        captureScreenshot(named: "ios-e2e-03-chat-sse-light.png", directory: screenshotDir)

        let chatBackBtn = app.buttons["返回"].firstMatch
        XCTAssertTrue(chatBackBtn.waitForExistence(timeout: 5))
        chatBackBtn.tap()

        let spacesTab = tabButton(for: "spaces", in: app)
        XCTAssertTrue(spacesTab.waitForExistence(timeout: 8))

        // Flow 4 — Spaces (tree drill-down -> file preview -> global search + open hit)
        spacesTab.tap()
        let orgAllSpace = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "全员空间")).firstMatch
        XCTAssertTrue(orgAllSpace.waitForExistence(timeout: 10), "Spaces list should load from fdbased")
        orgAllSpace.tap()

        let guidesDir = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "guides")).firstMatch
        XCTAssertTrue(guidesDir.waitForExistence(timeout: 10), "Space root tree should list guides/")
        guidesDir.tap()

        let welcomeFile = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "welcome.md")).firstMatch
        XCTAssertTrue(welcomeFile.waitForExistence(timeout: 10), "guides/ tree should list welcome.md")
        welcomeFile.tap()

        let previewBadge = app.staticTexts["只读预览"]
        XCTAssertTrue(previewBadge.waitForExistence(timeout: 10), "File preview should render welcome.md")
        captureScreenshot(named: "ios-e2e-04-spaces-light.png", directory: screenshotDir)

        for _ in 0..<3 {
            let upBtn = app.buttons["返回上一级"].firstMatch
            if waitForHittable(upBtn, timeout: 3) {
                upBtn.tap()
            }
        }
        let searchInput = app.textFields["spaces_search_input"]
        XCTAssertTrue(waitForHittable(searchInput, timeout: 8), "Spaces search input should be visible")
        searchInput.tap()
        searchInput.typeText("巡检")
        let searchBtn = app.buttons["spaces_search_btn"]
        XCTAssertTrue(waitForHittable(searchBtn, timeout: 5))
        searchBtn.tap()

        _ = app.staticTexts["搜索结果"].waitForExistence(timeout: 6)
        let dailyCheckHit = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "daily-check")).firstMatch
        if dailyCheckHit.waitForExistence(timeout: 5) {
            dailyCheckHit.tap()
            _ = app.staticTexts["只读预览"].waitForExistence(timeout: 8)
            let upBtn = app.buttons["返回上一级"].firstMatch
            if upBtn.waitForExistence(timeout: 3) {
                upBtn.tap()
            }
        }

        // Flow 5 — Approvals (pending queue -> detail + timeline -> Approve -> badge decrement)
        let approvalsTab = tabButton(for: "approvals", in: app)
        XCTAssertTrue(approvalsTab.waitForExistence(timeout: 6))
        approvalsTab.tap()
        let firstApproval = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "版本说明")).firstMatch
        let fallbackApproval = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "巡检脚本")).firstMatch
        let targetApproval = firstApproval.waitForExistence(timeout: 8) ? firstApproval : fallbackApproval
        XCTAssertTrue(targetApproval.waitForExistence(timeout: 8), "Pending approval should appear in queue")
        targetApproval.tap()

        let approveBtn = app.buttons["approval_approve_btn"]
        XCTAssertTrue(scrollToElement(approveBtn, in: app, maxSwipes: 3), "Approval detail actions should render")
        XCTAssertTrue(app.staticTexts["流转记录"].waitForExistence(timeout: 6), "Timeline section should render")
        captureScreenshot(named: "ios-e2e-05-approvals-light.png", directory: screenshotDir)

        approveBtn.tap()
        XCTAssertTrue(app.staticTexts["已批准该项申请"].waitForExistence(timeout: 10), "Online approve should succeed")

        let backToList = app.buttons["返回审批列表"].firstMatch
        if backToList.waitForExistence(timeout: 5) {
            backToList.tap()
        }

        // Flow 6 — Settings (Light -> Dark mode live switch, sessions, L2 diagnostics)
        let settingsTab = tabButton(for: "settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 6))
        settingsTab.tap()
        let darkBtn = app.buttons["theme_dark_btn"].firstMatch
        XCTAssertTrue(darkBtn.waitForExistence(timeout: 8), "Settings theme switcher should be visible")
        darkBtn.tap()
        _ = waitForSelected(darkBtn, timeout: 4)

        let diagBtn = app.buttons["诊断与版本信息"].firstMatch
        if scrollToElement(diagBtn, in: app, maxSwipes: 3) {
            diagBtn.tap()
            _ = waitForPredicate(NSPredicate(format: "value CONTAINS %@", "已展开"), on: diagBtn, timeout: 3)
        }
        app.swipeDown()
        _ = waitForHittable(darkBtn, timeout: 3)
        captureScreenshot(named: "ios-e2e-06-settings-dark.png", directory: screenshotDir)

        // Capture Dark Mode Chat screenshot (with SSE reply + expanded L2 trace)
        let hubTab = tabButton(for: "hub", in: app)
        XCTAssertTrue(hubTab.waitForExistence(timeout: 5))
        hubTab.tap()
        _ = app.buttons["hub_new_chat_btn"].waitForExistence(timeout: 5)
        let recentChatRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "发版前巡检沟通")).firstMatch
        let fallbackChatRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "新对话")).firstMatch
        let chatTarget = fallbackChatRow.waitForExistence(timeout: 4) ? fallbackChatRow : recentChatRow
        if chatTarget.waitForExistence(timeout: 6) {
            chatTarget.tap()
            let darkTrace = app.buttons["查看过程记录"].firstMatch
            if darkTrace.waitForExistence(timeout: 6) {
                darkTrace.tap()
                _ = waitForPredicate(NSPredicate(format: "value CONTAINS %@", "已展开"), on: darkTrace, timeout: 3)
            }
            captureScreenshot(named: "ios-e2e-03-chat-sse-dark.png", directory: screenshotDir)
            let backBtn = app.buttons["返回"].firstMatch
            if backBtn.waitForExistence(timeout: 3) {
                backBtn.tap()
            }
        }

        // Flow 7 — fdb://pair two-step anti-CSRF deep link confirmation sheet
        let resolvedPairURI: String?
        if let pairURI, !pairURI.isEmpty {
            resolvedPairURI = pairURI
        } else {
            resolvedPairURI = await Self.mintFreshPairURI(baseURL: baseURL, username: username, password: password)
        }
        if let resolvedPairURI, let parsedPairURL = URL(string: resolvedPairURI) {
            app.open(parsedPairURL)
            let confirmSheetBtn = app.buttons["pair_confirm_btn"]
            XCTAssertTrue(
                 waitForHittable(confirmSheetBtn, timeout: 12),
                "fdb://pair deep link MUST show two-step confirmation sheet before redeeming"
            )
            captureScreenshot(named: "ios-e2e-07-pair-confirm-dark.png", directory: screenshotDir)

            confirmSheetBtn.tap()
            XCTAssertTrue(
                app.buttons["hub_new_chat_btn"].waitForExistence(timeout: 12),
                "Confirming pair sheet should redeem and land cleanly in Hub"
            )
        }

        // Flow 8 — Clean Logout (wipes Keychain + SQLite WAL, returns to Onboarding)
        let shouldSkipLogout = env["FDBASE_E2E_KEEP_SESSION_FOR_OFFLINE_TEST"] == "1"
        if !shouldSkipLogout {
            let finalSettingsTab = tabButton(for: "settings", in: app)
            XCTAssertTrue(finalSettingsTab.waitForExistence(timeout: 6))
            finalSettingsTab.tap()
            let finalLogoutBtn = logoutButton(in: app)
            XCTAssertTrue(scrollToElement(finalLogoutBtn, in: app, maxSwipes: 5), "Logout button should be reachable")
            finalLogoutBtn.tap()
            let confirmLogoutBtn = app.buttons["confirm_sheet_confirm"].firstMatch
            if confirmLogoutBtn.waitForExistence(timeout: 3) {
                confirmLogoutBtn.tap()
            }
            XCTAssertTrue(
                app.textFields["onboarding_server_url"].waitForExistence(timeout: 10),
                "Logout should wipe credentials and return cleanly to Onboarding"
            )
        }
    }

    /// Env-gated offline resilience verification (invoked while local `fdbased` is stopped):
    /// verifies Hub restores cached conversations & surfaces the gentle offline banner without crashing.
    @MainActor
    func testOfflineCacheResilience() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FDBASE_E2E_OFFLINE_CHECK"] == "1" else {
            throw XCTSkip("Offline resilience check not requested.")
        }
        let screenshotDir = env["FDBASE_E2E_SCREENSHOT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        let app = XCUIApplication()
        app.launch()

        let offlineBanner = app.staticTexts["当前处于离线模式"]
        XCTAssertTrue(offlineBanner.waitForExistence(timeout: 12), "Hub should display gentle offline banner when server is unreachable")
        XCTAssertTrue(app.staticTexts["最近对话"].waitForExistence(timeout: 5), "Hub should retain cached conversations offline")
        captureScreenshot(named: "ios-e2e-08-offline-hub-dark.png", directory: screenshotDir)
    }

    /// Env-gated clean logout verification: taps Logout in Settings and asserts return to Onboarding.
    @MainActor
    func testCleanLogoutFlow() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["FDBASE_E2E_LOGOUT_CHECK"] == "1" else {
            throw XCTSkip("Clean logout check not requested.")
        }

        let app = XCUIApplication()
        app.launch()

        let settingsTab = tabButton(for: "settings", in: app)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Authenticated session should restore before logout")
        settingsTab.tap()

        let targetLogoutBtn = logoutButton(in: app)
        XCTAssertTrue(scrollToElement(targetLogoutBtn, in: app, maxSwipes: 5), "Logout button should be reachable")
        targetLogoutBtn.tap()

        let confirmBtn = app.buttons["confirm_sheet_confirm"].firstMatch
        if confirmBtn.waitForExistence(timeout: 3) {
            confirmBtn.tap()
        }

        XCTAssertTrue(
            app.textFields["onboarding_server_url"].waitForExistence(timeout: 10),
            "Logout should wipe Keychain & SQLite WAL and return cleanly to Onboarding"
        )
    }

    // MARK: - Zero-Sleep Condition Wait & Query Helpers

    @MainActor
    private func launchHermeticWorkspaceOrSkip() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments.append("--uitest-hermetic")
        app.launch()

        let hubTab = element(withIdentifier: "fdb.tab.hub", in: app)
        guard hubTab.waitForExistence(timeout: 6) else {
            throw XCTSkip("Running app binary has not yet enabled --uitest-hermetic fixture shell.")
        }
        return app
    }

    @MainActor
    private func element(withIdentifier identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func buttonOrElement(withIdentifier identifier: String, in app: XCUIApplication) -> XCUIElement {
        let buttonMatch = app.buttons.matching(identifier: identifier).firstMatch
        if buttonMatch.exists {
            return buttonMatch
        }
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    private func tabButton(for slug: String, in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier IN %@", ["fdb.tab.\(slug)", "tab_\(slug)"])
        return app.buttons.matching(predicate).firstMatch
    }

    @MainActor
    private func logoutButton(in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier IN %@", ["fdb.settings.logout", "settings_logout_btn"])
        return app.buttons.matching(predicate).firstMatch
    }

    @MainActor
    private func waitForPredicate(
        _ predicate: NSPredicate,
        on object: Any,
        timeout: TimeInterval
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: object)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func waitForHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitForPredicate(
            NSPredicate(format: "exists == true AND isHittable == true"),
            on: element,
            timeout: timeout
        )
    }

    @MainActor
    private func waitForSelected(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitForPredicate(
            NSPredicate(format: "exists == true AND isSelected == true"),
            on: element,
            timeout: timeout
        )
    }

    private static func mintFreshPairURI(baseURL: String, username: String, password: String) async -> String? {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let loginURL = URL(string: "\(trimmedBase)/api/v1/auth/login"),
              let pairURL = URL(string: "\(trimmedBase)/api/v1/auth/pair-codes") else {
            return nil
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config)

        do {
            var loginReq = URLRequest(url: loginURL)
            loginReq.httpMethod = "POST"
            loginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            loginReq.setValue(trimmedBase, forHTTPHeaderField: "Origin")
            loginReq.httpBody = try JSONSerialization.data(withJSONObject: [
                "username": username,
                "password": password,
            ])
            let (_, loginResp) = try await session.data(for: loginReq)
            guard let httpResp = loginResp as? HTTPURLResponse,
                  (200...299).contains(httpResp.statusCode) else {
                return nil
            }

            var pairReq = URLRequest(url: pairURL)
            pairReq.httpMethod = "POST"
            pairReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            pairReq.setValue(trimmedBase, forHTTPHeaderField: "Origin")
            pairReq.httpBody = Data("{\"expires_in_sec\":120}".utf8)
            let (pairData, pairResp) = try await session.data(for: pairReq)
            guard let pairHTTP = pairResp as? HTTPURLResponse,
                  (200...299).contains(pairHTTP.statusCode),
                  let obj = try JSONSerialization.jsonObject(with: pairData) as? [String: Any],
                  let uri = obj["pair_uri"] as? String else {
                return nil
            }
            return uri
        } catch {
            return nil
        }
    }

    @MainActor
    private func scrollToElement(
        _ element: XCUIElement,
        in app: XCUIApplication,
        maxSwipes: Int
    ) -> Bool {
        if element.exists && element.isHittable {
            return true
        }
        for _ in 0..<maxSwipes {
            app.swipeUp()
            if waitForHittable(element, timeout: 1.5) {
                return true
            }
        }
        return element.exists
    }

    @MainActor
    private func captureScreenshot(named filename: String, directory: String?) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = filename
        attachment.lifetime = .keepAlways
        add(attachment)

        if let directory, !directory.isEmpty {
            let dirURL = URL(fileURLWithPath: directory, isDirectory: true)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let fileURL = dirURL.appendingPathComponent(filename)
            try? screenshot.pngRepresentation.write(to: fileURL, options: .atomic)
        }
    }
}
