import Foundation
import XCTest

final class FDBaseUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testHermeticOnboardingSmoke() throws {
        let app = XCUIApplication()
        app.launch()

        // Either cold onboarding or previously restored authenticated shell must render cleanly without crash.
        let onboardingURL = app.textFields["onboarding_server_url"]
        let hubTab = app.buttons["tab_hub"]
        let rendered = onboardingURL.waitForExistence(timeout: 8) || hubTab.waitForExistence(timeout: 2)
        XCTAssertTrue(rendered, "FDBase.app should render Onboarding or Hub on cold launch")
    }

    /// Full live end-to-end verification against a real local `fdbased` instance.
    /// Env-gated via `TEST_RUNNER_FDBASE_LIVE_E2E_URL`, `TEST_RUNNER_FDBASE_LIVE_E2E_USERNAME`,
    /// `TEST_RUNNER_FDBASE_LIVE_E2E_PASSWORD` (and optional `TEST_RUNNER_FDBASE_E2E_SCREENSHOT_DIR`
    /// and `TEST_RUNNER_FDBASE_LIVE_E2E_PAIR_URI`); skips cleanly in hermetic CI.
    @MainActor
    func testLiveEndToEndFlows() throws {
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
        if app.buttons["tab_settings"].waitForExistence(timeout: 2) {
            app.buttons["tab_settings"].tap()
            let lightBtn = app.buttons["theme_light_btn"]
            if lightBtn.waitForExistence(timeout: 4) {
                lightBtn.tap()
                Thread.sleep(forTimeInterval: 0.3)
            }
            let logoutBtn = app.buttons["settings_logout_btn"]
            if scrollToElement(logoutBtn, in: app, maxSwipes: 4) {
                logoutBtn.tap()
            }
        }

        // MARK: Flow 1 — Onboarding (/capabilities handshake + password login)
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

        // MARK: Flow 2 — Hub (/shell/bootstrap, enterprise BrandPalette, pending badge, recent chats)
        let newChatBtn = app.buttons["hub_new_chat_btn"]
        XCTAssertTrue(newChatBtn.waitForExistence(timeout: 12), "Login should transition cleanly to Hub")
        // Allow /shell/bootstrap & /conversations to settle
        _ = app.staticTexts["待处理审批"].waitForExistence(timeout: 8)
        Thread.sleep(forTimeInterval: 1.0)
        captureScreenshot(named: "ios-e2e-02-hub-light.png", directory: screenshotDir)

        // MARK: Flow 3 — Chat (live URLSession.bytes SSE + L0 tool summary + ToneL2Disclosure + /read)
        newChatBtn.tap()
        let chatInput = app.textViews["chat_input"].exists ? app.textViews["chat_input"] : app.textFields["chat_input"]
        XCTAssertTrue(chatInput.waitForExistence(timeout: 10), "Chat composer should be visible")
        chatInput.tap()
        chatInput.typeText("请检查当前工作区概览")

        let sendBtn = app.buttons["chat_send_btn"]
        XCTAssertTrue(sendBtn.waitForExistence(timeout: 5))
        sendBtn.tap()

        // Wait for live SSE reply & L0 tool summary ("已查阅 2 项资料" / "查看过程记录")
        let traceToggle = app.buttons["查看过程记录"].firstMatch
        XCTAssertTrue(traceToggle.waitForExistence(timeout: 15), "Live SSE reply with L0 tool summary should arrive")
        traceToggle.tap()
        Thread.sleep(forTimeInterval: 0.6)
        captureScreenshot(named: "ios-e2e-03-chat-sse-light.png", directory: screenshotDir)

        // Navigate back to Hub
        let chatBackBtn = app.buttons["返回"]
        XCTAssertTrue(chatBackBtn.waitForExistence(timeout: 5))
        chatBackBtn.tap()
        XCTAssertTrue(app.buttons["tab_spaces"].waitForExistence(timeout: 8))

        // MARK: Flow 4 — Spaces (tree drill-down -> file preview -> global search + open hit)
        app.buttons["tab_spaces"].tap()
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
        Thread.sleep(forTimeInterval: 0.5)
        captureScreenshot(named: "ios-e2e-04-spaces-light.png", directory: screenshotDir)

        // Navigate back up to Spaces root to run global search
        for _ in 0..<3 {
            let upBtn = app.buttons["返回上一级"]
            if upBtn.waitForExistence(timeout: 3) {
                upBtn.tap()
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
        let searchInput = app.textFields["spaces_search_input"]
        XCTAssertTrue(searchInput.waitForExistence(timeout: 8), "Spaces search input should be visible")
        searchInput.tap()
        searchInput.typeText("巡检")
        let searchBtn = app.buttons["spaces_search_btn"]
        XCTAssertTrue(searchBtn.waitForExistence(timeout: 5))
        searchBtn.tap()

        // Wait for search results and open the document hit if present
        Thread.sleep(forTimeInterval: 1.5)
        let dailyCheckHit = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "daily-check")).firstMatch
        if dailyCheckHit.waitForExistence(timeout: 5) {
            dailyCheckHit.tap()
            _ = app.staticTexts["只读预览"].waitForExistence(timeout: 8)
            let upBtn = app.buttons["返回上一级"]
            if upBtn.exists { upBtn.tap() }
        }

        // MARK: Flow 5 — Approvals (pending queue -> detail + timeline -> Approve -> badge decrement)
        app.buttons["tab_approvals"].tap()
        let firstApproval = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "版本说明")).firstMatch
        let fallbackApproval = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "巡检脚本")).firstMatch
        let targetApproval = firstApproval.waitForExistence(timeout: 8) ? firstApproval : fallbackApproval
        XCTAssertTrue(targetApproval.waitForExistence(timeout: 8), "Pending approval should appear in queue")
        targetApproval.tap()

        let approveBtn = app.buttons["approval_approve_btn"]
        XCTAssertTrue(scrollToElement(approveBtn, in: app, maxSwipes: 3), "Approval detail actions should render")
        XCTAssertTrue(app.staticTexts["流转记录"].waitForExistence(timeout: 6), "Timeline section should render")
        Thread.sleep(forTimeInterval: 0.5)
        captureScreenshot(named: "ios-e2e-05-approvals-light.png", directory: screenshotDir)

        approveBtn.tap()
        XCTAssertTrue(app.staticTexts["已批准该项申请"].waitForExistence(timeout: 10), "Online approve should succeed")

        let backToList = app.buttons["返回审批列表"]
        if backToList.waitForExistence(timeout: 5) {
            backToList.tap()
        }

        // MARK: Flow 6 — Settings (Light -> Dark mode live switch, sessions, L2 diagnostics)
        app.buttons["tab_settings"].tap()
        let darkBtn = app.buttons["theme_dark_btn"]
        XCTAssertTrue(darkBtn.waitForExistence(timeout: 8), "Settings theme switcher should be visible")
        darkBtn.tap()
        Thread.sleep(forTimeInterval: 0.6)

        // Expand ToneL2Disclosure diagnostics
        let diagBtn = app.buttons["诊断与版本信息"]
        if scrollToElement(diagBtn, in: app, maxSwipes: 3) {
            diagBtn.tap()
            Thread.sleep(forTimeInterval: 0.4)
        }
        // Scroll slightly to show sessions + diagnostics cleanly
        app.swipeDown()
        Thread.sleep(forTimeInterval: 0.5)
        captureScreenshot(named: "ios-e2e-06-settings-dark.png", directory: screenshotDir)

        // Capture Dark Mode Chat screenshot (with SSE reply + expanded L2 trace)
        app.buttons["tab_hub"].tap()
        Thread.sleep(forTimeInterval: 0.6)
        let recentChatRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "发版前巡检沟通")).firstMatch
        let fallbackChatRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "新对话")).firstMatch
        let chatTarget = fallbackChatRow.waitForExistence(timeout: 4) ? fallbackChatRow : recentChatRow
        if chatTarget.waitForExistence(timeout: 6) {
            chatTarget.tap()
            Thread.sleep(forTimeInterval: 1.0)
            let darkTrace = app.buttons["查看过程记录"].firstMatch
            if darkTrace.waitForExistence(timeout: 4) {
                darkTrace.tap()
                Thread.sleep(forTimeInterval: 0.4)
            }
            captureScreenshot(named: "ios-e2e-03-chat-sse-dark.png", directory: screenshotDir)
            if app.buttons["返回"].exists {
                app.buttons["返回"].tap()
            }
        }

        // MARK: Flow 7 — fdb://pair two-step anti-CSRF deep link confirmation sheet
        let resolvedPairURI = (pairURI?.isEmpty == false)
            ? pairURI
            : mintFreshPairURI(baseURL: baseURL, username: username, password: password)
        if let resolvedPairURI, let parsedPairURL = URL(string: resolvedPairURI) {
            app.open(parsedPairURL)
            let confirmSheetBtn = app.buttons["pair_confirm_btn"]
            XCTAssertTrue(
                confirmSheetBtn.waitForExistence(timeout: 12),
                "fdb://pair deep link MUST show two-step confirmation sheet before redeeming"
            )
            Thread.sleep(forTimeInterval: 0.6)
            captureScreenshot(named: "ios-e2e-07-pair-confirm-dark.png", directory: screenshotDir)

            confirmSheetBtn.tap()
            XCTAssertTrue(
                app.buttons["hub_new_chat_btn"].waitForExistence(timeout: 12),
                "Confirming pair sheet should redeem and land cleanly in Hub"
            )
        }

        // MARK: Flow 8 — Clean Logout (wipes Keychain + SQLite WAL, returns to Onboarding)
        let shouldSkipLogout = env["FDBASE_E2E_KEEP_SESSION_FOR_OFFLINE_TEST"] == "1"
        if !shouldSkipLogout {
            app.buttons["tab_settings"].tap()
            let logoutBtn = app.buttons["settings_logout_btn"]
            XCTAssertTrue(scrollToElement(logoutBtn, in: app, maxSwipes: 5), "Logout button should be reachable")
            logoutBtn.tap()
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
        Thread.sleep(forTimeInterval: 0.5)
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

        let settingsTab = app.buttons["tab_settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "Authenticated session should restore before logout")
        settingsTab.tap()

        let logoutBtn = app.buttons["settings_logout_btn"]
        XCTAssertTrue(scrollToElement(logoutBtn, in: app, maxSwipes: 5), "Logout button should be reachable")
        logoutBtn.tap()

        XCTAssertTrue(
            app.textFields["onboarding_server_url"].waitForExistence(timeout: 10),
            "Logout should wipe Keychain & SQLite WAL and return cleanly to Onboarding"
        )
    }

    // MARK: - Helpers

    private func mintFreshPairURI(baseURL: String, username: String, password: String) -> String? {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let loginURL = URL(string: "\(trimmedBase)/api/v1/auth/login"),
              let pairURL = URL(string: "\(trimmedBase)/api/v1/auth/pair-codes") else {
            return nil
        }

        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var pairURI: String?
        }
        let box = Box()

        Task {
            defer { semaphore.signal() }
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
                    return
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
                    return
                }
                box.pairURI = uri
            } catch {
                box.pairURI = nil
            }
        }
        _ = semaphore.wait(timeout: .now() + 10)
        return box.pairURI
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
            if element.exists && element.isHittable {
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
