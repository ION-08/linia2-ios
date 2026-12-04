//
//  Linia2CallTests.swift
//  Линия 2.0: сквозные звонки (обязательны для выпуска; «пропущен» недопустим).
//
//  Linia2CallTests — основной симулятор, пользователь A (L2_LOGIN):
//    1. iOS → iOS (аудио): A звонит C — на втором симуляторе Linia2CallPeerTests принимает;
//    2. iOS → веб (аудио) и 3. iOS → веб (видео): веб-собеседник B (ci/web-tests/call-scenario.mjs) принимает;
//    4. веб → iOS (аудио) и 5. веб → iOS (видео): B звонит, A принимает.
//  В каждом: гудки → «Принять» → соединение держится 60+ с («Идёт звонок» и таймер ≥ 01:00) →
//  микрофон и камера выкл/вкл → «Положить трубку» (кладёт iOS) → экран звонка закрылся → запись в «Звонках».
//  Linia2CallPeerTests — второй симулятор, пользователь C: ждёт входящий, принимает, держит, проверяет кнопки,
//  ждёт завершения со стороны A и запись в «Звонках».
//  7–9. Обрыв сети посреди звонка iOS → веб (аудио) на 5, 15 и 35 с: тестовые кнопки экрана звонка (только под
//  -l2-uitest) закрывают веб-сокет Tinode и запрещают переподключение на N с, останавливают отправку RTP и
//  помечают медиапуть потерянным (как при смене сети) → после паузы — вход, подписка, ICE restart (offer/answer
//  через Tinode, тот же seq). 5 и 15 с: «Переподключение…», затем снова «Идёт звонок» и байты аудио растут в обе
//  стороны; 35 с: через 30 с «Связь потеряна» и экран звонка закрывается. Веб (B) в это время держит звонок.
//
//  Окружение (TEST_RUNNER_*): L2_LOGIN/L2_PASSWORD (A), L2_PEER_NAME (B, «Собеседник CI»),
//  L2_C_LOGIN/L2_C_PASSWORD (C), L2_C_NAME («Собеседник iOS»), L2_A_NAME (имя A у C, «Тест CI»).
//

import XCTest
import UIKit

class Linia2CallTestBase: XCTestCase {
    var app: XCUIApplication!
    let env = ProcessInfo.processInfo.environment
    private var shot = 0
    private let pin = ["1", "3", "5", "7"]
    static let holdSeconds = 62

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-l2-uitest"]
        // Диагностика (uitest.yml, perf_ab): замеры скорости в приложении выключены — сравнить с включёнными.
        if env["L2_PERF_OFF"] == "1" { app.launchArguments += ["-l2-feature-off=perfMetrics"] }
        XCUIDevice.shared.orientation = .portrait
        addUIInterruptionMonitor(withDescription: "Системные запросы") { alert in
            let full = alert.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Full Access' OR label CONTAINS[c] 'полный доступ' OR label CONTAINS[c] 'All Photos' OR label CONTAINS[c] 'всем фото'")).firstMatch
            if full.exists { full.tap(); return true }
            for t in ["Allow", "Разрешить", "OK", "Allow While Using App"] where alert.buttons[t].exists {
                alert.buttons[t].tap(); return true
            }
            return false
        }
    }

    override func tearDownWithError() throws {
        if let run = testRun, run.failureCount > 0 || run.unexpectedExceptionCount > 0 {
            screenshot("ПАДЕНИЕ")
        }
    }

    func screenshot(_ name: String) {
        shot += 1
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = String(format: "%@-%02d-%@", String(self.name.split(separator: " ").last ?? "t").replacingOccurrences(of: "]", with: ""), shot, name)
        a.lifetime = .keepAlways
        add(a)
    }

    func requireEnv(_ k: String) -> String {
        guard let v = env[k], !v.isEmpty else { XCTFail("Нет переменной окружения \(k)"); return "" }
        return v
    }

    @discardableResult
    func wait(_ e: XCUIElement, _ what: String, timeout: TimeInterval = 20) -> XCUIElement {
        if !e.waitForExistence(timeout: timeout) {
            screenshot("НЕ НАЙДЕНО-" + what)
            XCTFail("Не появился элемент: \(what)")
        }
        return e
    }

    func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    func tab(_ id: String) -> XCUIElement {
        app.otherElements[id].firstMatch.exists ? app.otherElements[id].firstMatch : any(id)
    }

    func dismissSpringboardAlerts() {
        let sb = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for t in ["Allow", "Разрешить", "OK", "Allow While Using App"] where sb.buttons[t].exists { sb.buttons[t].tap() }
    }

    func enterPin() { for d in pin { app.buttons[d].firstMatch.tap() } }

    private func back() {
        let b = app.navigationBars.buttons.element(boundBy: 0)
        if b.exists { b.tap() }
        sleep(1)
    }

    /// Запуск и вход нужным пользователем (если уже вошёл кто-то другой — выход).
    func ensureLoggedIn(_ login: String, _ password: String) {
        app.launch()
        dismissSpringboardAlerts()
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            if app.staticTexts["Введите PIN-код"].exists { enterPin(); _ = tab("l2.tab.chats").waitForExistence(timeout: 20) }
            if tab("l2.tab.chats").exists || app.buttons["l2.welcome.login"].exists { break }
            usleep(300_000)
        }
        // Экран PIN может появиться поверх уже видимых вкладок (rel30: «failed to scroll to visible l2.tab.chats»).
        if app.staticTexts["Введите PIN-код"].waitForExistence(timeout: 2) { enterPin(); _ = tab("l2.tab.chats").waitForExistence(timeout: 20) }
        if tab("l2.tab.chats").exists {
            if currentLogin() == login { tab("l2.tab.chats").tap(); sleep(1); return }
            logout()
        }
        if !app.buttons["l2.welcome.login"].exists { for _ in 0..<3 where !app.buttons["l2.welcome.login"].exists { back() } }
        wait(app.buttons["l2.welcome.login"], "стартовый экран").tap()
        let lf = wait(app.textFields["l2.login.login"], "поле логина")
        lf.tap()
        for t in ["Continue", "Продолжить"] where app.buttons[t].firstMatch.waitForExistence(timeout: 1) { app.buttons[t].firstMatch.tap() }
        lf.typeText(login + "\n")
        app.typeText(password + "\n")
        wait(app.staticTexts["Придумайте PIN-код"], "создание PIN", timeout: 40)
        enterPin()
        wait(app.staticTexts["Повторите PIN-код"], "повтор PIN", timeout: 10)
        enterPin()
        let skip = app.buttons["Не сейчас"]
        if skip.waitForExistence(timeout: 3) { skip.tap() }
        wait(tab("l2.tab.chats"), "вкладки после входа", timeout: 30)
        UserDefaults.standard.set(login, forKey: "l2.calltests.login")
        sleep(2)
    }

    /// Кто вошёл — запоминаем сами (в пределах симулятора тест-раннер один).
    private func currentLogin() -> String? { UserDefaults.standard.string(forKey: "l2.calltests.login") }

    func logout() {
        tab("l2.tab.settings").tap(); sleep(1)
        let out = app.staticTexts["Выйти"].firstMatch
        if !out.isHittable { app.swipeUp() }
        wait(out, "«Выйти»").tap()
        let confirm = app.alerts.buttons["Выйти"].firstMatch.waitForExistence(timeout: 4) ? app.alerts.buttons["Выйти"].firstMatch : app.sheets.buttons["Выйти"].firstMatch
        wait(confirm, "подтверждение выхода").tap()
        wait(app.buttons["l2.welcome.login"], "стартовый экран после выхода", timeout: 20)
        UserDefaults.standard.removeObject(forKey: "l2.calltests.login")
    }

    func openChat(with name: String) {
        tab("l2.tab.chats").tap(); sleep(1)
        let cell = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
        wait(cell, "чат с «\(name)»", timeout: 30).tap()
        let input = app.textViews["l2.chat.input"].firstMatch
        _ = input.waitForExistence(timeout: 15)
        sleep(2)
    }

    /// Позвонить из открытого чата.
    func startCall(video: Bool) {
        // Отдельные кнопки 📞 / 📹 в шапке — звонок начинается сразу.
        let direct = app.buttons[video ? "l2.chat.video" : "l2.chat.call"].firstMatch
        if direct.waitForExistence(timeout: 5) {
            direct.tap()
            dismissSpringboardAlerts()
            let allowMic = any("l2.call.micAllow")
            if allowMic.waitForExistence(timeout: 3) { allowMic.tap(); sleep(1); dismissSpringboardAlerts() }
            wait(any("l2.call.state"), "экран звонка", timeout: 20)
            screenshot(video ? "video-dialing" : "audio-dialing")
            return
        }
        let call = app.buttons["l2.chat.call"].firstMatch.exists ? app.buttons["l2.chat.call"].firstMatch : app.navigationBars.buttons["Позвонить"].firstMatch
        wait(call, "кнопка звонка в шапке чата").tap()
        let item = video ? (app.buttons["Видео"].firstMatch.exists ? app.buttons["Видео"].firstMatch : app.buttons["Video"].firstMatch)
                         : (app.buttons["Только звук"].firstMatch.exists ? app.buttons["Только звук"].firstMatch : app.buttons["Audio-only"].firstMatch)
        if !item.waitForExistence(timeout: 5) {
            // Подписи меню могут быть другими — ищем по смыслу.
            let p = video ? NSPredicate(format: "label CONTAINS[c] 'видео' OR label CONTAINS[c] 'video'")
                          : NSPredicate(format: "label CONTAINS[c] 'звук' OR label CONTAINS[c] 'аудио' OR label CONTAINS[c] 'audio'")
            wait(app.buttons.matching(p).firstMatch, video ? "пункт «Видео»" : "пункт «Аудио»", timeout: 5).tap()
        } else {
            item.tap()
        }
        dismissSpringboardAlerts()
        wait(any("l2.call.state"), "экран звонка", timeout: 20)
        screenshot(video ? "video-dialing" : "audio-dialing")
    }

    /// Ждать входящий (алерт приложения под -l2-uitest) и принять.
    func acceptIncoming(timeout: TimeInterval) {
        let alert = app.alerts["Входящий звонок"].firstMatch
        if !alert.waitForExistence(timeout: timeout) {
            screenshot("нет-входящего")
            XCTFail("Не пришёл входящий звонок за \(Int(timeout)) с")
            return
        }
        screenshot("incoming")
        alert.buttons["Принять"].tap()
        dismissSpringboardAlerts()
        wait(any("l2.call.state"), "экран звонка после «Принять»", timeout: 30)
    }

    /// Байты аудио (приём, передача) из accessibilityValue «arx=N atx=M» у l2.call.state.
    func audioBytes() -> (rx: Int, tx: Int)? {
        let e = any("l2.call.state")
        guard e.exists, let v = e.value as? String else { return nil }
        let nums = v.split(separator: " ").compactMap { Int($0.split(separator: "=").last ?? "") }
        return nums.count == 2 ? (nums[0], nums[1]) : nil
    }

    /// Байты аудио растут в обе стороны (за `timeout` с); возвращает время ожидания или nil.
    func waitAudioBothWays(timeout: TimeInterval) -> TimeInterval? {
        let t0 = Date()
        var base: (rx: Int, tx: Int)?
        while Date().timeIntervalSince(t0) < timeout {
            if let b = audioBytes() {
                if let b0 = base {
                    if b.rx > b0.rx && b.tx > b0.tx { return Date().timeIntervalSince(t0) }
                } else {
                    base = b
                }
            }
            usleep(250_000)
        }
        return nil
    }

    var callStateLabel: String { any("l2.call.state").exists ? any("l2.call.state").label : "нет экрана" }

    /// Секунды из «Идёт звонок мм:сс» / «Плохая связь · мм:сс»; nil — не соединено.
    func connectedSeconds() -> Int? {
        let e = any("l2.call.state")
        guard e.exists else { return nil }
        let s = e.label
        guard s.hasPrefix("Идёт звонок") || s.hasPrefix("Разговор") || s.hasPrefix("Плохая связь ·") || s.hasPrefix("У собеседника") else { return nil }
        let parts = s.split(separator: " ").last?.split(separator: ":") ?? []
        guard parts.count == 2, let m = Int(parts[0]), let sec = Int(parts[1]) else { return nil }
        return m * 60 + sec
    }

    /// Соединение установилось и держится не меньше holdSeconds (таймер идёт).
    func holdConnected(_ what: String) {
        let end = Date().addingTimeInterval(90)
        while connectedSeconds() == nil && Date() < end { usleep(500_000) }
        guard let first = connectedSeconds() else {
            screenshot("не-соединилось")
            XCTFail("\(what): не соединилось за 90 с (состояние: \(any("l2.call.state").exists ? any("l2.call.state").label : "нет экрана"))")
            return
        }
        screenshot("connected")
        let holdEnd = Date().addingTimeInterval(TimeInterval(Self.holdSeconds - first + 3))
        var last = first
        while Date() < holdEnd {
            guard any("l2.call.state").exists, let s = connectedSeconds() else {
                screenshot("обрыв")
                XCTFail("\(what): звонок оборвался через \(last) с")
                return
            }
            last = s
            sleep(2)
        }
        XCTAssertGreaterThanOrEqual(last, 60, "\(what): таймер не дошёл до 01:00 (\(last) с)")
        screenshot("held-\(last)s")
    }

    /// Подпись элемента стала (`equal: true`) или перестала быть (`false`) равной `label` — ждём до `timeout` с.
    private func waitLabel(_ id: String, _ label: String, equal: Bool, timeout: TimeInterval) -> String {
        let end = Date().addingTimeInterval(timeout)
        var cur = any(id).label
        while (cur == label) != equal && Date() < end { usleep(200_000); cur = any(id).label }
        return cur
    }

    /// Микрофон и камера: выкл → вкл (по подписям доступности). Подпись должна смениться не позже чем через 2 с.
    func toggleMicAndCamera(_ what: String) {
        let mic = any("l2.call.mic")
        wait(mic, "кнопка микрофона")
        let mic0 = mic.label
        mic.tap()
        XCTAssertNotEqual(waitLabel("l2.call.mic", mic0, equal: false, timeout: 2), mic0, "\(what): микрофон не переключился")
        screenshot("mic-off")
        any("l2.call.mic").tap()
        XCTAssertEqual(waitLabel("l2.call.mic", mic0, equal: true, timeout: 2), mic0, "\(what): микрофон не вернулся")
        let cam = any("l2.call.video")
        wait(cam, "кнопка камеры")
        let cam0 = cam.label
        cam.tap()
        XCTAssertNotEqual(waitLabel("l2.call.video", cam0, equal: false, timeout: 2), cam0, "\(what): камера не переключилась")
        screenshot("camera-toggled")
        any("l2.call.video").tap()
        XCTAssertEqual(waitLabel("l2.call.video", cam0, equal: true, timeout: 2), cam0, "\(what): камера не вернулась")
        XCTAssertNotNil(connectedSeconds(), "\(what): звонок оборвался после переключения микрофона/камеры")
        screenshot("toggled")
    }

    /// «Положить трубку» — экран звонка должен исчезнуть мгновенно (< 300 мс):
    ///  • в приложении — hupms (от «Завершить» до закрытия экрана, тестовый крючок l2.test.state);
    ///  • в тесте — от возврата tap() до первого «экрана нет» (опрос каждые 20 мс; с накладными XCUI — < 1000 мс).
    /// Время нажатия (мс с 1970) — в $L2_SYNC_DIR/ios-hangup.txt: веб (call-scenario.mjs) проверяет, что у него
    /// звонок закрылся < 2 с после нажатия (симулятор и браузер на одном Mac — общие часы).
    func hangUp(_ what: String) {
        let button = wait(any("l2.call.hangup"), "«Положить трубку»")
        let tapAt = Date()
        button.tap()
        let tapped = Date()
        syncWrite("ios-hangup", tapAt)
        while any("l2.call.hangup").exists && Date().timeIntervalSince(tapped) < 15 { usleep(20_000) }
        let goneMs = Int(Date().timeIntervalSince(tapped) * 1000)
        let totalMs = Int(Date().timeIntervalSince(tapAt) * 1000)
        let appMs = callHook("hangup")["hupms"] ?? -1
        note("\(what): «Завершить» → экран закрыт: в приложении \(appMs) мс, в тесте \(goneMs) мс после tap (всего с tap \(totalMs) мс)")
        XCTAssertTrue(appMs >= 0 && appMs < 300, "\(what): экран звонка закрывается \(appMs) мс после «Завершить» (нужно < 300)")
        // Строгое требование < 300 мс проверяет hupms (время в самом приложении). Внешний замер включает
        // накладные расходы XCUITest (возврат tap(), снимок дерева элементов на каждый опрос ~150–250 мс):
        // в прогоне 45969849562 hupms < 300, а внешний — 571–826 мс. Допуск внешнего замера — 1000 мс.
        XCTAssertLessThan(goneMs, 1000, "\(what): экран звонка исчез через \(goneMs) мс после нажатия (в тесте, с XCUI — нужно < 1000)")
        assertCallClosed(what, timeout: 15)
    }

    /// Звонок завершил собеседник (веб): экран звонка у iOS закрывается < 2 с после его «Завершить»
    /// (метка времени веба — $L2_SYNC_DIR/web-hangup.txt, пишет call-scenario.mjs).
    func waitRemoteHangup(_ what: String, timeout: TimeInterval) {
        let start = Date()
        while any("l2.call.hangup").exists && Date().timeIntervalSince(start) < timeout { usleep(20_000) }
        let closedAt = Date()
        XCTAssertFalse(any("l2.call.hangup").exists, "\(what): собеседник не завершил / экран звонка не закрылся за \(Int(timeout)) с")
        if let web = syncRead("web-hangup"), web > start.addingTimeInterval(-120) {
            let ms = Int(closedAt.timeIntervalSince(web) * 1000)
            note("\(what): веб завершил → экран iOS закрыт через \(ms) мс")
            XCTAssertLessThan(ms, 2000, "\(what): после завершения у веба экран iOS закрылся через \(ms) мс (нужно < 2 с)")
        } else {
            XCTFail("\(what): нет метки времени завершения от веба (L2_SYNC_DIR)")
        }
        assertCallClosed(what, timeout: 5)
    }

    // MARK: Обмен метками времени с веб-собеседником (общий каталог на Mac)

    private var syncDir: String? { env["L2_SYNC_DIR"].flatMap { $0.isEmpty ? nil : $0 } }

    func syncWrite(_ name: String, _ t: Date) {
        guard let d = syncDir else { return }
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        try? String(Int64(t.timeIntervalSince1970 * 1000)).write(toFile: d + "/" + name + ".txt", atomically: true, encoding: .utf8)
    }

    func syncRead(_ name: String) -> Date? {
        guard let d = syncDir, let s = try? String(contentsOfFile: d + "/" + name + ".txt", encoding: .utf8),
              let ms = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    func note(_ text: String) {
        let a = XCTAttachment(string: text)
        a.name = "timing"
        a.lifetime = .keepAlways
        add(a)
        print("L2TIMING " + text)
    }

    /// Значения тестового крючка l2.test.state (hupms, rend, …).
    func callHook(_ step: String) -> [String: Int] {
        let e = any("l2.test.state")
        guard e.waitForExistence(timeout: 5), let v = e.value as? String else { return [:] }
        var out: [String: Int] = [:]
        for part in v.split(separator: " ") {
            let kv = part.split(separator: "=")
            if kv.count == 2, let n = Int(kv[1]) { out[String(kv[0])] = n }
        }
        return out
    }

    /// next30 (баг 1029, call_diag 04.12): после «media-ok» за время разговора — ни одного offer-req и ни одного
    /// пересогласования (наш offer / новый offer собеседника = ICE restart). Счётчики coreq/creneg — l2.test.state.
    /// Также offer-resent (cresent), ice-restart (crestart), переподключение (crec). renego=false — без creneg (видео).
    func assertNoMidCallRenego(_ what: String, renego: Bool = true) {
        let h = callHook(what)
        Self.checkNoMidCallRenego(h, what, renego: renego)
    }

    static func checkNoMidCallRenego(_ h: [String: Int], _ what: String, renego: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let keys = ["coreq": "offer-req после соединения", "cresent": "offer-resent после соединения",
                    "crestart": "ICE restart посреди разговора", "crec": "переподключение посреди разговора"]
            .merging(renego ? ["creneg": "пересогласование посреди разговора"] : [:]) { a, _ in a }
        print("L2-RENEGO \(what): " + keys.keys.sorted().map { "\($0)=\(h[$0].map(String.init) ?? "нет")" }.joined(separator: " "))
        for (k, text) in keys.sorted(by: { $0.key < $1.key }) {
            guard let v = h[k] else { XCTFail("\(what): нет счётчика \(k) в l2.test.state", file: file, line: line); continue }
            XCTAssertEqual(v, 0, "\(what): \(text) (\(k)=\(v))", file: file, line: line)
        }
    }

    func assertCallClosed(_ what: String, timeout: TimeInterval) {
        let end = Date().addingTimeInterval(timeout)
        while any("l2.call.hangup").exists && Date() < end { usleep(500_000) }
        XCTAssertFalse(any("l2.call.hangup").exists, "\(what): экран звонка не закрылся")
        XCTAssertEqual(app.state, .runningForeground, "\(what): вылет после звонка")
        screenshot("ended")
    }

    /// Запись в «Звонках»: имя собеседника и тип звонка (длительность — разговор состоялся).
    func assertInCallLog(name: String, video: Bool, _ what: String) {
        tab("l2.tab.calls").tap(); sleep(2)
        let kind = video ? "Видеозвонок" : "Аудиозвонок"
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@ AND label CONTAINS[c] %@", name, kind)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(what): нет записи «\(name) · \(kind)» в «Звонках»")
        screenshot("call-log")
        tab("l2.tab.chats").tap(); sleep(1)
    }
}

// MARK: - Основной симулятор (A)

final class Linia2CallTests: Linia2CallTestBase {
    private var peerName: String { env["L2_PEER_NAME"] ?? "Собеседник CI" }
    private var cName: String { env["L2_C_NAME"] ?? "Собеседник iOS" }

    private func login() { ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD")) }

    /// Позвонить из открытого чата и дождаться соединения: собеседник может быть ещё не готов — до 4 попыток.
    private func dial(video: Bool, _ what: String) -> Bool {
        for attempt in 1...4 {
            startCall(video: video)
            let end = Date().addingTimeInterval(75)
            while connectedSeconds() == nil && any("l2.call.hangup").exists && Date() < end { usleep(500_000) }
            if connectedSeconds() != nil { return true }
            screenshot("no-answer-\(attempt)")
            if any("l2.call.hangup").exists { any("l2.call.hangup").tap() }
            assertCallClosed(what + " (не ответили, попытка \(attempt))", timeout: 15)
            if attempt == 4 { XCTFail("\(what): собеседник не ответил за 4 попытки"); return false }
            sleep(15)
        }
        return false
    }

    private func outgoing(to name: String, video: Bool, _ what: String) {
        login()
        openChat(with: name)
        guard dial(video: video, what) else { return }
        holdConnected(what)
        if !video { assertNoMidCallRenego(what) }
        toggleMicAndCamera(what)
        hangUp(what)
        assertInCallLog(name: name, video: video, what)
    }

    private func incoming(from name: String, video: Bool, _ what: String) {
        login()
        tab("l2.tab.chats").tap()
        acceptIncoming(timeout: 600)
        holdConnected(what)
        if !video { assertNoMidCallRenego(what) }
        toggleMicAndCamera(what)
        hangUp(what)
        assertInCallLog(name: name, video: video, what)
    }

    /// LINIA2 (next24): iOS → iOS с эмуляцией сотовой сети (-l2-test-cellular): сигнализация звонка переключается
    /// на lp-h3 до invite, во время звонка — пинг сигнализации каждые 10 с.
    func test1_IOSToIOSAudio() {
        app.launchArguments.append("-l2-test-cellular")
        outgoing(to: cName, video: false, "iOS → iOS (аудио, сотовая: lp-h3)")
    }
    /// LINIA2 (next24): «звук не включился» (-l2-test-audio-stuck: аудиомодуль WebRTC выключен, как при didActivate,
    /// который не пришёл) — сторож звука включает его: исходящие байты аудио растут вскоре после соединения.
    func test2_IOSToWebAudio() {
        app.launchArguments.append("-l2-test-audio-stuck")
        let what = "iOS → веб (аудио, сторож звука)"
        login()
        openChat(with: peerName)
        guard dial(video: false, what) else { return }
        assertAudioSent(what, within: 15)
        holdConnected(what)
        toggleMicAndCamera(what)
        hangUp(what)
        assertInCallLog(name: peerName, video: false, what)
    }
    func test3_IOSToWebVideo() { outgoing(to: peerName, video: true, "iOS → веб (видео)") }
    /// LINIA2 (next24): данных TURN нет первые 3 с (-l2-test-turn-late) — соединение заранее ждёт TURN / добавляет позже.
    func test4_WebToIOSAudio() {
        app.launchArguments.append("-l2-test-turn-late")
        incoming(from: peerName, video: false, "веб → iOS (аудио, TURN позже)")
    }

    /// Исходящие байты аудио (atx в l2.call.state) растут в течение `within` с после соединения.
    private func assertAudioSent(_ what: String, within: TimeInterval) {
        let end = Date().addingTimeInterval(within)
        var first = -1, grew = false
        while Date() < end && !grew {
            if let v = any("l2.call.state").value as? String,
               let tx = v.split(separator: " ").first(where: { $0.hasPrefix("atx=") }).flatMap({ Int($0.dropFirst(4)) }) {
                if first < 0 { first = tx } else if tx > first && tx > 0 { grew = true }
            }
            usleep(500_000)
        }
        if !grew { screenshot("нет-исходящего-звука") }
        XCTAssertTrue(grew, "\(what): за \(Int(within)) с после соединения исходящий звук не пошёл (сторож звука не сработал)")
    }
    /// Веб → iOS (видео); трубку кладёт ВЕБ (call-scenario.mjs, звонок 4, через ~90 с): экран iOS закрывается < 2 с.
    func test5_WebToIOSVideo() {
        let what = "веб → iOS (видео, завершает веб)"
        login()
        tab("l2.tab.chats").tap()
        acceptIncoming(timeout: 600)
        holdConnected(what)
        toggleMicAndCamera(what)
        waitRemoteHangup(what, timeout: 90)
        assertInCallLog(name: peerName, video: true, what)
    }

    /// Звонок веб → iOS сразу после перезапуска приложения (вход, загрузка и звонок одновременно):
    /// ответ — и уже через ≤ 5 с соединение и звук в обе стороны (байты аудио растут на приём и на передачу).
    /// Веб (call-scenario.mjs, шаг 5) звонит через ~40 с после предыдущего звонка — перезапускаемся к этому моменту.
    func test6_WebToIOSAudioColdStart() {
        let what = "веб → iOS (аудио, холодный старт)"
        login()
        app.terminate()
        sleep(34)
        app.launch()
        dismissSpringboardAlerts()
        if app.staticTexts["Введите PIN-код"].waitForExistence(timeout: 15) { for d in ["1", "3", "5", "7"] { app.buttons[d].firstMatch.tap() } }
        acceptIncoming(timeout: 420)
        let accepted = Date()
        // Соединение и аудио в обе стороны — не позже 5 с после «Принять» (+1 с на опрос статистики).
        var rx0 = -1, tx0 = -1, bothAt: Date?
        while Date().timeIntervalSince(accepted) < 20 && bothAt == nil {
            if connectedSeconds() != nil, let v = any("l2.call.state").value as? String {
                let nums = v.split(separator: " ").compactMap { Int($0.split(separator: "=").last ?? "") }
                if nums.count == 2 {
                    if rx0 < 0 { rx0 = nums[0]; tx0 = nums[1] } else if nums[0] > rx0 && nums[1] > tx0 { bothAt = Date() }
                }
            }
            usleep(250_000)
        }
        let dt = bothAt.map { $0.timeIntervalSince(accepted) }
        screenshot(dt == nil ? "нет-звука" : "audio-both-ways")
        XCTAssertNotNil(dt, "\(what): за 20 с после ответа нет звука в обе стороны (состояние: \(any("l2.call.state").exists ? any("l2.call.state").label : "нет экрана"))")
        // 1025: таймер — только после двух замеров роста аудиобайт в обе стороны (+~2 с к прежним 6 с).
        if let dt = dt { XCTAssertLessThanOrEqual(dt, 8.0, "\(what): звук в обе стороны только через \(String(format: "%.1f", dt)) с после ответа") }
        holdConnected(what)
        assertNoMidCallRenego(what)
        hangUp(what)
        assertInCallLog(name: peerName, video: false, what)
        XCTAssertEqual(app.state, .runningForeground, "\(what): вылет")
    }

    func test7_ReconnectAfter5s() { reconnect(outage: 5) }
    func test8_ReconnectAfter15s() { reconnect(outage: 15) }
    func test9_ConnectionLostAfter35s() { reconnect(outage: 35) }

    /// Обрыв сети посреди звонка iOS → веб (аудио) на `outage` с (эмуляция — см. CallViewController.linia2AddUITestHooks).
    private func reconnect(outage: Int) {
        let what = "обрыв связи \(outage) с (iOS → веб, аудио)"
        login()
        openChat(with: peerName)
        guard dial(video: false, what) else { return }
        // До обрыва: звук идёт в обе стороны.
        XCTAssertNotNil(waitAudioBothWays(timeout: 20), "\(what): до обрыва нет звука в обе стороны (\(callStateLabel))")
        sleep(5)
        screenshot("before-drop")
        let drop = any("l2.call.uitest.drop\(outage)")
        wait(drop, "тестовая кнопка обрыва \(outage) с").tap()
        let dropped = Date()
        // «Переподключение…» — сразу (≤ 3 с).
        while !callStateLabel.contains("Переподключение") && Date().timeIntervalSince(dropped) < 3 { usleep(100_000) }
        XCTAssertTrue(callStateLabel.contains("Переподключение"), "\(what): нет «Переподключение…» (\(callStateLabel))")
        screenshot("reconnecting")
        // Пока связи нет — звонок не завершается и остаётся «Переподключение…».
        let holdUntil = Double(min(outage, 28)) - 1
        while Date().timeIntervalSince(dropped) < holdUntil {
            guard any("l2.call.hangup").exists else {
                screenshot("закрылся-при-обрыве")
                XCTFail("\(what): экран звонка закрылся через \(Int(Date().timeIntervalSince(dropped))) с обрыва")
                return
            }
            let l = callStateLabel
            if !l.contains("Переподключение") {
                XCTFail("\(what): во время обрыва состояние «\(l)» через \(Int(Date().timeIntervalSince(dropped))) с")
                break
            }
            usleep(500_000)
        }
        if outage < 30 {
            // Связь вернулась: снова «Идёт звонок» (ICE restart + повторная подписка) не позже чем через 20 с.
            let end = dropped.addingTimeInterval(TimeInterval(outage + 20))
            while connectedSeconds() == nil && any("l2.call.hangup").exists && Date() < end { usleep(250_000) }
            guard connectedSeconds() != nil else {
                screenshot("не-восстановился")
                XCTFail("\(what): звонок не восстановился за \(outage + 20) с (\(callStateLabel))")
                return
            }
            let restoredIn = Date().timeIntervalSince(dropped) - Double(outage)
            screenshot(String(format: "restored-%.0fs", max(0, restoredIn)))
            // Звук снова идёт в обе стороны.
            let dt = waitAudioBothWays(timeout: 15)
            let bytes = audioBytes()
            let bytesText = bytes == nil ? "нет байтов" : "rx=\(bytes!.rx) tx=\(bytes!.tx)"
            XCTAssertNotNil(dt, "\(what): после восстановления нет звука в обе стороны (\(callStateLabel), \(bytesText))")
            screenshot("audio-both-ways")
            // И держится дальше (ещё 15 с без нового обрыва).
            let holdEnd = Date().addingTimeInterval(15)
            while Date() < holdEnd {
                guard any("l2.call.hangup").exists, connectedSeconds() != nil || callStateLabel.hasPrefix("Плохая") else {
                    screenshot("обрыв-после-восстановления")
                    XCTFail("\(what): после восстановления звонок оборвался (\(callStateLabel))")
                    return
                }
                sleep(1)
            }
            hangUp(what)
        } else {
            // 30 с без связи — «Связь потеряна», затем экран закрывается (сам, без «Завершить»).
            var lostAt: Date?
            let end = dropped.addingTimeInterval(45)
            while Date() < end && any("l2.call.hangup").exists {
                if callStateLabel == "Связь потеряна" { lostAt = Date(); break }
                usleep(200_000)
            }
            guard let lost = lostAt else {
                screenshot("нет-связь-потеряна")
                XCTFail("\(what): нет «Связь потеряна» за 45 с (\(callStateLabel))")
                return
            }
            screenshot("connection-lost")
            let after = lost.timeIntervalSince(dropped)
            XCTAssertGreaterThanOrEqual(after, 28, "\(what): «Связь потеряна» слишком рано — через \(Int(after)) с")
            XCTAssertLessThanOrEqual(after, 36, "\(what): «Связь потеряна» слишком поздно — через \(Int(after)) с")
            assertCallClosed(what, timeout: 10)
            // Сеть «вернулась» (35 с) — приложение снова на связи, вылета нет.
            sleep(8)
            XCTAssertEqual(app.state, .runningForeground, "\(what): вылет")
        }
    }
}

// MARK: - Второй симулятор (C, «принимающий»)

final class Linia2CallPeerTests: Linia2CallTestBase {
    func testAnswerIncomingCall() {
        let what = "iOS ← iOS (принимающий)"
        ensureLoggedIn(requireEnv("L2_C_LOGIN"), requireEnv("L2_C_PASSWORD"))
        tab("l2.tab.chats").tap()
        acceptIncoming(timeout: 900)
        holdConnected(what)
        assertNoMidCallRenego(what)
        toggleMicAndCamera(what)
        // Трубку кладёт звонящий (A) — ждём завершения у себя.
        assertCallClosed(what, timeout: 120)
        assertInCallLog(name: env["L2_A_NAME"] ?? "Тест CI", video: false, what)
    }
}

// MARK: - Гость по ссылке → приложение iOS (ci/web-tests/guest-to-ios.mjs)
//
// Владелец ссылки — пользователь A (L2_LOGIN); веб-скрипт создаёт аудиоссылку, headless Chrome (гость) звонит по ней.
// Синхронизация — $L2_SYNC_DIR: guest-ready-N (iOS готов) → гость звонит → guest-connected-N (ICE у гостя) →
// ios-phase-N (iOS проверил у себя) → iOS кладёт трубку. Сценарии:
//   1 — приложение на экране: входящий (алерт под -l2-uitest) → «Принять» → движок по серверному флагу;
//   2 — приложение в фоне (Home перед звонком): CallKit в симуляторе нет — крючок L2_TEST_BG_ANSWER принимает
//       звонок сразу, как «Ответить» CallKit на заблокированном экране; разговор на нативном движке (native-bg),
//       соединяется в фоне; потом приложение открывается — звук в обе стороны, перехода нет;
//   3 — то же + L2_FORCE_WEB_SWITCH: после выхода на экран переход «нативный → WKWebView» посреди звонка
//       (новое соединение, offer/answer заново по той же сигнализации) — ICE нового соединения и звук в обе стороны.
final class Linia2GuestLinkCallTests: Linia2CallTestBase {
    private func login() { ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD")) }

    /// Ждать файл синхронизации от гостя (метка не раньше `after`).
    private func waitSync(_ name: String, after: Date, timeout: TimeInterval) -> Date? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let d = syncRead(name), d >= after.addingTimeInterval(-1) { return d }
            usleep(500_000)
        }
        return nil
    }

    /// Соединено, звук в обе стороны; затем гость перепроверяет у себя, и трубку кладёт iOS.
    private func finishCall(_ n: Int, _ what: String) {
        let end = Date().addingTimeInterval(40)
        while connectedSeconds() == nil && any("l2.call.hangup").exists && Date() < end { usleep(300_000) }
        XCTAssertNotNil(connectedSeconds(), "\(what): не соединилось (\(callStateLabel))")
        let dt = waitAudioBothWays(timeout: 25)
        let b = audioBytes()
        screenshot(dt == nil ? "нет-звука" : "audio-both-ways")
        XCTAssertNotNil(dt, "\(what): нет звука в обе стороны (\(callStateLabel), \(b.map { "rx=\($0.rx) tx=\($0.tx)" } ?? "нет байтов"))")
        syncWrite("ios-phase-\(n)", Date())
        sleep(9)   // гость перепроверяет ICE и байты у себя
        XCTAssertNotNil(connectedSeconds(), "\(what): звонок оборвался во время проверки гостя (\(callStateLabel))")
        hangUp(what)
    }

    func test1_GuestToIOSForeground() {
        let what = "гость по ссылке → iOS (на экране)"
        login()
        tab("l2.tab.chats").tap()
        syncWrite("guest-ready-1", Date())
        acceptIncoming(timeout: 240)
        note("\(what): движок \(callHook("eng")["eng"] ?? -1) (1 — нативный, 2 — WKWebView)")
        finishCall(1, what)
    }

    func test2_GuestToIOSBackgroundNative() { background(2, forceSwitch: false) }
    func test3_GuestToIOSBackgroundSwitchToWeb() { background(3, forceSwitch: true) }

    private func background(_ n: Int, forceSwitch: Bool) {
        let what = forceSwitch ? "гость по ссылке → iOS (в фоне → переход на WKWebView)" : "гость по ссылке → iOS (в фоне, нативный движок)"
        app.launchEnvironment["L2_TEST_BG_ANSWER"] = "1"
        if forceSwitch { app.launchEnvironment["L2_FORCE_WEB_SWITCH"] = "1" }
        login()
        tab("l2.tab.chats").tap()
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(1)
        let ready = Date()
        syncWrite("guest-ready-\(n)", ready)
        // Ответ уходит в фоне, нативный движок соединяется в фоне (ICE у гостя — guest-connected).
        let connected = waitSync("guest-connected-\(n)", after: ready, timeout: 75)
        note("\(what): ICE у гостя, пока приложение в фоне: " + (connected.map { String(format: "%.1f с", $0.timeIntervalSince(ready)) } ?? "нет за 75 с"))
        sleep(3)
        app.activate()
        dismissSpringboardAlerts()
        // Звонок пришёл уже после открытия (фоновая задача истекла) — принять алерт, сценарий не тот, но звонок проверим.
        let alert = app.alerts["Входящий звонок"].firstMatch
        if alert.waitForExistence(timeout: 2) { screenshot("incoming-after-activate"); alert.buttons["Принять"].tap() }
        wait(any("l2.call.state"), "экран звонка после открытия приложения", timeout: 20)
        screenshot("activated")
        if forceSwitch {
            // Переход: через ~2 с после выхода на экран — новое соединение WKWebView, ICE connected.
            let end = Date().addingTimeInterval(30)
            var h = callHook("switch")
            while ((h["wsw"] ?? 0) < 1 || (h["wswice"] ?? -1) < 0) && Date() < end { sleep(1); h = callHook("switch") }
            note("\(what): переходов \(h["wsw"] ?? -1), ICE после перехода через \(h["wswice"] ?? -1) мс, движок \(h["eng"] ?? -1)")
            XCTAssertGreaterThanOrEqual(h["wsw"] ?? 0, 1, "\(what): перехода на WKWebView не было")
            XCTAssertGreaterThanOrEqual(h["wswice"] ?? -1, 0, "\(what): после перехода ICE нового соединения не connected за 30 с")
            XCTAssertEqual(h["eng"] ?? -1, 2, "\(what): движок после перехода не WKWebView")
            sleep(3)   // статистика страницы (раз в 2 с)
        }
        let h = callHook("bg")
        note("\(what): ответов из фона \(h["bga"] ?? -1), native-bg \(h["nbg"] ?? -1), движок \(h["eng"] ?? -1)")
        finishCall(n, what)
        XCTAssertGreaterThanOrEqual(h["bga"] ?? 0, 1, "\(what): звонок не был принят в фоне (крючок L2_TEST_BG_ANSWER)")
        XCTAssertGreaterThanOrEqual(h["nbg"] ?? 0, 1, "\(what): в фоне не выбран нативный движок сразу (native-bg)")
        XCTAssertNotNil(connected, "\(what): пока приложение в фоне, соединение не установилось (guest-connected)")
        if !forceSwitch { XCTAssertEqual(callHook("end")["wsw"] ?? -1, 0, "\(what): лишний переход на WKWebView при соединённом нативном") }
    }
}

// MARK: - LINIA2 (1027): картинка-в-картинке видеозвонка (features.callPipVideo)
//
// Баг 1026: при сворачивании видеозвонка окно PiP чёрное. Видеозвонок веб-собеседнику (call-peer.mjs, доп. звонки,
// фальшивая камера Chrome) → «Домой» → PiP должен запуститься и получать кадры собеседника → вернуться: звонок идёт,
// кадры собеседника продолжают приходить. Состояние — тестовый крючок экрана звонка «l2.call.pip» (только -l2-uitest):
// pips — запусков PiP, pipf — кадров, положенных в окно PiP, rvf — всего кадров собеседника, n — окно PiP создано.
// Имя на «Z» — идёт после TinodiosUITestsZCallSig (веб-собеседник уже в режиме доп. звонков).
final class TinodiosUITestsZPiPVideo: Linia2CallTestBase {
    private var peerName: String { env["L2_PEER_NAME"] ?? "Собеседник CI" }

    override class func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "l2.calltests.login")
    }

    private func pipState() -> [String: Int] {
        let e = any("l2.call.pip")
        guard e.waitForExistence(timeout: 5), let v = e.value as? String else { return [:] }
        var out: [String: Int] = [:]
        for part in v.split(separator: " ") {
            let kv = part.split(separator: "=")
            if kv.count == 2, let n = Int(kv[1]) { out[String(kv[0])] = n }
        }
        return out
    }

    private func waitPip(_ what: String, timeout: TimeInterval, _ cond: ([String: Int]) -> Bool) -> [String: Int] {
        let end = Date().addingTimeInterval(timeout)
        var s = pipState()
        while !cond(s) && Date() < end { sleep(1); s = pipState() }
        note("pip \(what): \(s.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        return s
    }

    private func returnToCall() {
        app.activate()
        if app.staticTexts["Введите PIN-код"].waitForExistence(timeout: 3) { enterPin() }
        if !any("l2.call.state").waitForExistence(timeout: 5) {
            let banner = any("l2.call.banner")
            if banner.exists { banner.tap() }
        }
        wait(any("l2.call.state"), "экран звонка после возврата", timeout: 15)
    }

    func test1_VideoCallPiPOnHomeAndBack() throws {
        guard env["L2_WEB_PEER"] == "1" else { throw XCTSkip("веб-собеседник не запущен (L2_WEB_PEER != 1)") }
        app.launchArguments += ["-l2-feature-on=callPipVideo"]
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        openChat(with: peerName)
        let talking = NSPredicate(format: "label BEGINSWITH 'Разговор' OR label BEGINSWITH 'Идёт звонок' OR label BEGINSWITH 'Плохая связь' OR label BEGINSWITH 'У собеседника'")
        // Веб-собеседник иногда ещё не готов / приглашение не дошло (rel30: 90 с «Соединение с сервером…», у веба звонка не было) —
        // до 2 попыток набора, как dial() в Linia2CallTests.
        var reached = false
        for attempt in 1...2 where !reached {
            startCall(video: true)
            let end = Date().addingTimeInterval(attempt == 1 ? 60 : 90)
            while Date() < end && any("l2.call.state").exists && !talking.evaluate(with: any("l2.call.state")) { usleep(500_000) }
            reached = any("l2.call.state").exists && talking.evaluate(with: any("l2.call.state"))
            if !reached {
                note("видеозвонок, попытка \(attempt): не соединилось (\(callStateLabel))")
                screenshot("no-talk-\(attempt)")
                if any("l2.call.hangup").exists { any("l2.call.hangup").tap() }
                assertCallClosed("видеозвонок (попытка \(attempt))", timeout: 15)
                sleep(10)
            }
        }
        XCTAssertTrue(reached, "видеозвонок: не соединилось за 2 попытки")
        guard reached else { return }
        let talkStart = Date()
        let state = any("l2.call.state")
        // Видео собеседника пошло, окно PiP подготовлено.
        let s0 = waitPip("до сворачивания", timeout: 30) { ($0["rvf"] ?? 0) > 10 && (($0["n"] ?? 0) == 1 || $0["ok"] == 0) }
        XCTAssertEqual(s0["v2"], 1, "PiP v2 не включён (features.callPipVideo)")
        // Симулятор GitHub: AVPictureInPictureController.isPictureInPictureSupported() == false (прогон 47126493964) —
        // тогда проверяется только «свернуть → вернуться: звонок идёт, видео собеседника идёт, без вылета».
        let pipOK = s0["ok"] == 1
        if pipOK { XCTAssertEqual(s0["n"], 1, "окно PiP не создано (видео собеседника не пришло?)") }
        else { note("PiP не поддерживается на этом устройстве (симулятор) — проверка окна PiP пропущена") }
        XCTAssertGreaterThan(s0["rvf"] ?? 0, 10, "нет кадров видео собеседника до сворачивания")
        screenshot("pip-before")
        // next30: 30 с разговора без offer-req / offer-resent / ICE restart / переподключения.
        // Время разговора — по часам теста (надпись «У собеседника плохая связь…» таймера не содержит).
        while Date().timeIntervalSince(talkStart) < 31 {
            XCTAssertTrue(any("l2.call.hangup").exists, "видеозвонок оборвался до 30 с разговора (\(callStateLabel))")
            if !any("l2.call.hangup").exists { return }
            sleep(2)
        }
        note("видеозвонок через 30 с: \(callStateLabel)")
        assertNoMidCallRenego("iOS → веб (видео, PiP)", renego: false)

        XCUIDevice.shared.press(.home)
        sleep(8)
        screenshot("pip-home")   // окно PiP на рабочем столе
        XCTAssertNotEqual(app.state, .notRunning, "приложение закрылось в фоне (вылет)")

        returnToCall()
        let s1 = waitPip("после возврата", timeout: pipOK ? 10 : 2) { ($0["pips"] ?? 0) > (s0["pips"] ?? 0) && ($0["act"] ?? 1) == 0 }
        if pipOK {
            XCTAssertGreaterThan(s1["pips"] ?? 0, s0["pips"] ?? 0, "PiP не запустился при сворачивании видеозвонка")
            XCTAssertGreaterThan((s1["pipf"] ?? 0) - (s0["pipf"] ?? 0), 0, "в окне PiP не было ни одного кадра собеседника (чёрное окно)")
            XCTAssertEqual(s1["act"], 0, "окно PiP не закрылось после возврата в приложение")
        }
        XCTAssertTrue(talking.evaluate(with: state), "звонок оборвался после сворачивания: \(state.label)")
        // Видео собеседника продолжает идти.
        let rvf1 = s1["rvf"] ?? 0
        let s2 = waitPip("видео идёт", timeout: 10) { ($0["rvf"] ?? 0) > rvf1 + 10 }
        XCTAssertGreaterThan(s2["rvf"] ?? 0, rvf1 + 10, "после возврата нет новых кадров собеседника")
        screenshot("pip-back")
        any("l2.call.hangup").tap()
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "вылет после звонка")
    }
}
