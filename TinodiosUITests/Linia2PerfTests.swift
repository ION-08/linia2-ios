//
//  Linia2PerfTests.swift
//  LINIA2 (1027, п. 5.6 владельца): скорость и плавность на iPhone SE (машина bgfg в uitest.yml).
//
//  Данные — ci/seed-perf.mjs: чат «Скорость CI» (300 сообщений, каждое 10-е — картинка) и 100 групп «Группа скорости N».
//  Замеры:
//    • XCTest-метрики (measure(metrics:)): XCTApplicationLaunchMetric — холодный запуск, XCTOSSignpostMetric.scrollDecelerationMetric /
//      scrollDraggingMetric + XCTClockMetric — прокрутка ленты и списка, XCTOSSignpostMetric приложения (подсистема
//      info.codix.liniya2, категория perf: chat-open, chatlist, scroll-feed, scroll-list). Видны в xcresult / Xcode.
//    • Свои числа — строки «L2-PERF <ключ> <значение>» в журнале xcodebuild: стенные часы теста и замеры самого приложения
//      (тестовый крючок l2.test.state: ff — первый кадр, list — список отрисован, co — открытие чата, hf/hl — hitch ms/s ×100).
//  Сравнение с ci/perf-baseline.json (хуже порога в 1,5 раза → шаг падает → TestFlight не запускается) — ci/perf-check.py.
//

import XCTest

final class TinodiosUITestsPerf: Linia2CallTestBase {
    private var perfName: String { env["L2_PERF_PEER_NAME"] ?? "Скорость CI" }
    private let lastText = "Скорость: последнее сообщение"

    override func setUpWithError() throws {
        try super.setUpWithError()
        app.launchArguments += ["-l2-perf-signposts"]   // интервалы приложения для XCTOSSignpostMetric / Instruments
    }

    private func out(_ key: String, _ v: Double) {
        print(String(format: "L2-PERF %@ %.1f", key, v))
    }

    private func median(_ a: [Double]) -> Double {
        let s = a.sorted()
        guard !s.isEmpty else { return -1 }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    private func opts(_ n: Int, manual: Bool = false) -> XCTMeasureOptions {
        let o = XCTMeasureOptions()
        o.iterationCount = n
        if manual { o.invocationOptions = [.manuallyStop] }
        return o
    }

    /// Значения тестового крючка приложения (пусто — крючка нет).
    private func hook() -> [String: Int] {
        let e = any("l2.test.state")
        guard e.exists || e.waitForExistence(timeout: 5), let v = e.value as? String else { return [:] }
        var res: [String: Int] = [:]
        for part in v.split(separator: " ") {
            let kv = part.split(separator: "=")
            if kv.count == 2, let n = Int(kv[1]) { res[String(kv[0])] = n }
        }
        return res
    }

    private func pinIfShown(_ timeout: TimeInterval) {
        let pin = app.staticTexts["Введите PIN-код"]
        if pin.waitForExistence(timeout: timeout) {
            enterPin()
            let end = Date().addingTimeInterval(10)
            while Date() < end && pin.exists { usleep(200_000) }
        }
    }

    private func labelContains(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    private func login() {
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        tab("l2.tab.chats").tap()
        wait(app.cells.firstMatch, "список чатов", timeout: 30)
        sleep(3)
    }

    private func backToList() {
        for _ in 0..<3 where app.textViews["l2.chat.input"].firstMatch.exists {
            let b = app.navigationBars.buttons.element(boundBy: 0)
            if b.exists { b.tap() } else { app.swipeRight() }
            usleep(800_000)
        }
        tab("l2.tab.chats").tap()
        usleep(500_000)
    }

    // MARK: - Холодный запуск

    func test1_ColdLaunch() {
        login()
        // XCTest-метрика запуска (до первого кадра / отзывчивости) — 5 замеров, видна в xcresult.
        measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)], options: opts(5)) {
            app.launch()
        }
        pinIfShown(10)
        var wall: [Double] = [], ff: [Double] = [], list: [Double] = [], ui: [Double] = []
        for _ in 0..<5 {
            app.terminate()
            let t0 = Date()
            app.launch()
            let pin = app.staticTexts["Введите PIN-код"]
            let chats = tab("l2.tab.chats")
            let end = t0.addingTimeInterval(30)
            while Date() < end && !(pin.exists || chats.exists) { usleep(50_000) }
            wall.append(Date().timeIntervalSince(t0) * 1000)
            pinIfShown(2)
            wait(app.cells.firstMatch, "список после запуска", timeout: 30)
            sleep(2)
            let h = hook()
            if let v = h["ff"], v > 0 { ff.append(Double(v)) }
            if let v = h["list"], v > 0 { list.append(Double(v)) }
            if let v = h["ui"], v > 0 { ui.append(Double(v)) }
        }
        out("launch_wall_ms", median(wall))
        if !ff.isEmpty { out("launch_ff_ms", median(ff)) }
        if !list.isEmpty { out("chatlist_ms", median(list)) }
        if !ui.isEmpty { out("launch_ui_ms", median(ui)) }
        screenshot("perf-launch")
    }

    // MARK: - Список 100 чатов

    func test2_ChatListScroll100() {
        login()
        let table = app.tables.firstMatch
        wait(table, "таблица списка чатов")
        let n = hook()["chats"] ?? -1
        out("list_chats", Double(n))
        if n >= 0 && n < 60 { XCTFail("в списке \(n) чатов вместо ~100 — данные ci/seed-perf.mjs не загрузились") }
        // Системные метрики прокрутки (hitch) — в xcresult.
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTOSSignpostMetric.scrollDraggingMetric], options: opts(5, manual: true)) {
            table.swipeUp(velocity: .fast)
            stopMeasuring()
            table.swipeDown(velocity: .fast)
            table.swipeDown(velocity: .fast)
        }
        // Стенные часы: 4 круга по 3 быстрых смахивания вверх и вниз (тест ждёт покоя приложения после каждого).
        var per: [Double] = []
        let h0 = hook()
        for _ in 0..<4 {
            for up in [true, true, true, false, false, false] {
                let t0 = Date()
                if up { table.swipeUp(velocity: .fast) } else { table.swipeDown(velocity: .fast) }
                per.append(Date().timeIntervalSince(t0) * 1000)
            }
        }
        out("list_swipe_ms", median(per))
        let h = hook()
        if let r = h["hl"], let s = h["hls"], s > (h0["hls"] ?? 0) {
            out("list_hitch_mss", Double(r) / 100)
            out("list_scroll_s", Double(s) / 1000)
        }
        screenshot("perf-list")
    }

    // MARK: - Длинный чат (300 сообщений с картинками)

    private func openPerfChat(timeout: TimeInterval = 30) -> Double {
        let cell = app.cells.matching(NSPredicate(format: "label CONTAINS[c] %@", perfName)).firstMatch
        if !cell.waitForExistence(timeout: 5) || !cell.isHittable {
            app.tables.firstMatch.swipeDown(velocity: .fast)
            app.tables.firstMatch.swipeDown(velocity: .fast)
        }
        let target = cell.exists ? cell : app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", perfName)).firstMatch
        wait(target, "чат «\(perfName)»", timeout: 30)
        let t0 = Date()
        target.tap()
        let last = labelContains(lastText)
        _ = last.waitForExistence(timeout: timeout)
        let ms = Date().timeIntervalSince(t0) * 1000
        XCTAssertTrue(last.exists, "последнее сообщение чата «\(perfName)» не появилось")
        return ms
    }

    func test3_LongChatOpenAndScroll() {
        login()
        // Первое открытие (история с сервера), затем 4 — из кэша.
        // Первое открытие — 300 сообщений ещё не в базе устройства (прогон 47028873174: 30 с не хватило один раз).
        let first = openPerfChat(timeout: 90)
        out("chat_open_first_wall_ms", first)
        sleep(2)
        var walls: [Double] = [], inApp: [Double] = []
        for _ in 0..<4 {
            backToList()
            walls.append(openPerfChat())
            sleep(1)
            if let v = hook()["co"], v > 0 { inApp.append(Double(v)) }
        }
        out("chat_open_wall_ms", median(walls))
        if !inApp.isEmpty { out("chat_open_ms", median(inApp)) }
        let feed = app.collectionViews.firstMatch
        wait(feed, "лента сообщений")
        // Догрузить историю вверх (страницы по 24): 12 быстрых смахиваний вниз — к старым сообщениям.
        var older: [Double] = []
        let h0 = hook()
        for _ in 0..<12 {
            let t0 = Date()
            feed.swipeDown(velocity: .fast)
            older.append(Date().timeIntervalSince(t0) * 1000)
        }
        out("feed_older_swipe_ms", median(older))
        // Системные метрики прокрутки ленты — в xcresult.
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric, XCTOSSignpostMetric.scrollDraggingMetric], options: opts(5, manual: true)) {
            feed.swipeUp(velocity: .fast)
            stopMeasuring()
            feed.swipeDown(velocity: .fast)
        }
        var per: [Double] = []
        for _ in 0..<3 {
            for up in [true, true, true, true, false, false, false, false] {
                let t0 = Date()
                if up { feed.swipeUp(velocity: .fast) } else { feed.swipeDown(velocity: .fast) }
                per.append(Date().timeIntervalSince(t0) * 1000)
            }
        }
        out("feed_swipe_ms", median(per))
        let h = hook()
        if let r = h["hf"], let s = h["hfs"], s > (h0["hfs"] ?? 0) {
            out("feed_hitch_mss", Double(r) / 100)
            out("feed_scroll_s", Double(s) / 1000)
        }
        if let m = h["mem"], m > 0 { out("mem_peak_mb", Double(m)) }
        screenshot("perf-feed")
        backToList()
    }

    // MARK: - Свои интервалы приложения (os_signpost) — только в xcresult

    func test4_AppSignposts() {
        login()
        let sub = "info.codix.liniya2"
        measure(metrics: [XCTOSSignpostMetric(subsystem: sub, category: "perf", name: "chat-open")], options: opts(3)) {
            _ = openPerfChat()
            backToList()
        }
    }
}
