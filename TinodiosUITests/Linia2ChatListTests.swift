//
//  Linia2ChatListTests.swift
//  Линия 2.0: список чатов как в Telegram (XCUITest) — свайпы «пилюлями», меню по долгому нажатию, «Архив» сверху,
//  закреплённые и их порядок, «Убрать звук» на срок, «Прочитано»/«Непрочитано», окно «Удалить у меня / у обоих».
//  Каждое действие проверяется на сервере вторым клиентом (WebSocket под тем же пользователем A: me desc/sub —
//  tpin, private, want, read) — то же, что в вебе (web-tests/chatlist-check.mjs).
//  Чаты: «Собеседник CI» (B) и «Собеседник iOS» (C) из ci/seed-chat.mjs; в конце состояние возвращается
//  (откреплены, со звуком, не в архиве) — тесты после этого не меняются. Чат не удаляется (только окно и «Отмена»).
//

import XCTest

/// Второй клиент под тем же пользователем: состояние подписок на сервере.
final class L2MeState {
    struct Sub { var priv: [String: Any]; var want: String; var read: Int; var seq: Int; var name: String }
    var tpin: [String] = []
    /// me.private: «linia2-arch» / «linia2-mute» / «linia2-unread» {топик: значение}
    var arch: [String: Any] = [:], mute: [String: Any] = [:], umark: [String: Any] = [:]
    var subs: [String: Sub] = [:]
    func byName(_ n: String) -> Sub? { subs.values.first { $0.name == n } }
    func topic(_ n: String) -> String? { subs.first { $0.value.name == n }?.key }

    static func fetch(login: String, password: String) -> L2MeState? { run(login: login, password: password, reset: []) }

    /// Вернуть исходное состояние: чаты с этими именами — не в архиве, со звуком; закреплённых и отметок нет.
    @discardableResult
    static func reset(login: String, password: String, names: [String]) -> L2MeState? { run(login: login, password: password, reset: names) }

    private static func run(login: String, password: String, reset: [String]) -> L2MeState? {
        let url = URL(string: "wss://v2.chat-linia.site/v0/channels?apikey=AQEAAAABAAD_rAp4DJh05a1HAwFT3A6K")!
        let task = URLSession.shared.webSocketTask(with: url)
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        func send(_ o: [String: Any]) -> Bool {
            guard let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) else { return false }
            let sem = DispatchSemaphore(value: 0); var err: Error?
            task.send(.string(s)) { e in err = e; sem.signal() }
            return sem.wait(timeout: .now() + 10) == .success && err == nil
        }
        func recv(_ t: TimeInterval) -> [String: Any]? {
            let sem = DispatchSemaphore(value: 0); var out: [String: Any]?
            task.receive { r in
                if case .success(let m) = r, case .string(let s) = m { out = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] }
                sem.signal()
            }
            return sem.wait(timeout: .now() + t) == .success ? out : nil
        }
        let st = L2MeState()
        func until(_ id: String) -> Bool {
            let end = Date().addingTimeInterval(15)
            while Date() < end {
                guard let m = recv(5) else { continue }
                if let meta = m["meta"] as? [String: Any] {
                    if let d = meta["desc"] as? [String: Any], let p = d["private"] as? [String: Any] {
                        st.tpin = p["tpin"] as? [String] ?? []
                        st.arch = p["linia2-arch"] as? [String: Any] ?? [:]
                        st.mute = p["linia2-mute"] as? [String: Any] ?? [:]
                        st.umark = p["linia2-unread"] as? [String: Any] ?? [:]
                    }
                    for s in meta["sub"] as? [[String: Any]] ?? [] {
                        guard let t = s["topic"] as? String else { continue }
                        let acs = s["acs"] as? [String: Any]
                        st.subs[t] = Sub(priv: s["private"] as? [String: Any] ?? [:], want: acs?["want"] as? String ?? "",
                                         read: s["read"] as? Int ?? 0, seq: s["seq"] as? Int ?? 0,
                                         name: ((s["public"] as? [String: Any])?["fn"] as? String) ?? "")
                    }
                }
                if let c = m["ctrl"] as? [String: Any], c["id"] as? String == id { return (c["code"] as? Int ?? 500) < 300 }
            }
            return false
        }
        let secret = Data((login + ":" + password).utf8).base64EncodedString()
        guard send(["hi": ["id": "1", "ver": "0.25"]]), until("1"),
              send(["login": ["id": "2", "scheme": "basic", "secret": secret]]), until("2"),
              send(["sub": ["id": "3", "topic": "me", "get": ["what": "desc sub"]]]), until("3") else { return nil }
        // meta (desc, sub) приходят после ctrl — дочитать
        func drain() {
            let end = Date().addingTimeInterval(2)
            while Date() < end, let m = recv(0.7) {
                if let meta = m["meta"] as? [String: Any] {
                    if let d = meta["desc"] as? [String: Any], let p = d["private"] as? [String: Any] {
                        st.tpin = p["tpin"] as? [String] ?? []
                        st.arch = p["linia2-arch"] as? [String: Any] ?? [:]
                        st.mute = p["linia2-mute"] as? [String: Any] ?? [:]
                        st.umark = p["linia2-unread"] as? [String: Any] ?? [:]
                    }
                    for s in meta["sub"] as? [[String: Any]] ?? [] {
                        guard let t = s["topic"] as? String else { continue }
                        let acs = s["acs"] as? [String: Any]
                        st.subs[t] = Sub(priv: s["private"] as? [String: Any] ?? [:], want: acs?["want"] as? String ?? "",
                                         read: s["read"] as? Int ?? 0, seq: s["seq"] as? Int ?? 0,
                                         name: ((s["public"] as? [String: Any])?["fn"] as? String) ?? "")
                    }
                }
            }
        }
        drain()
        if !reset.isEmpty {
            var n = 10
            for name in reset {
                guard let t = st.topic(name) else { continue }
                n += 1
                _ = send(["set": ["id": "\(n)", "topic": t, "desc": ["private": ["arch": "\u{2421}"]], "sub": ["mode": "JRWPAD"]]]); _ = until("\(n)")
            }
            _ = send(["set": ["id": "9", "topic": "me", "desc": ["private": ["tpin": "\u{2421}", "linia2-arch": "\u{2421}", "linia2-mute": "\u{2421}", "linia2-unread": "\u{2421}"]]]])
            _ = until("9")
        }
        return st
    }
}

final class TinodiosUITestsChatList: Linia2CallTestBase {
    private var bName: String { env["L2_PEER_NAME"] ?? "Собеседник CI" }
    private let cName = "Собеседник iOS"

    private func state(_ what: String, timeout: TimeInterval = 15, _ ok: (L2MeState) -> Bool) -> L2MeState? {
        let end = Date().addingTimeInterval(timeout)
        var last: L2MeState?
        while Date() < end {
            if let s = L2MeState.fetch(login: requireEnv("L2_LOGIN"), password: requireEnv("L2_PASSWORD")) {
                last = s
                if ok(s) { return s }
            }
            sleep(1)
        }
        XCTFail("сервер: \(what) — не дождались (tpin=\(last?.tpin ?? []), subs=\(last?.subs.mapValues { "\($0.name) want=\($0.want) read=\($0.read)/\($0.seq) priv=\($0.priv)" } ?? [:]))")
        return last
    }

    private func row(_ name: String) -> XCUIElement {
        let byId = app.cells["l2.chats.row." + name].firstMatch
        if byId.exists { return byId }
        return app.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
    }

    private func swipeButton(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// Кнопки свайпа (свой свайп L2SwipeHost: id «l2.swipe.<действие>», подпись — для VoiceOver) — слева направо.
    private func swipeButtons(_ cell: XCUIElement) -> [XCUIElement] {
        let f = cell.frame
        return app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'l2.swipe.'")).allElementsBoundByIndex.filter {
            $0.exists && abs($0.frame.midY - f.midY) < f.height / 2
        }.sorted { $0.frame.minX < $1.frame.minX }
    }

    /// Вид кнопок свайпа: одинаковые, крупные (на всю высоту строки с отступами), внутри экрана с отступом от края,
    /// строка сдвинута целиком и видна (имя не пропало).
    private func checkSwipeLook(_ cell: XCUIElement, name: String, count: Int, right: Bool, _ tag: String) {
        let list = swipeButtons(cell)
        XCTAssertEqual(list.count, count, "\(tag): кнопок \(list.count), ожидалось \(count)")
        guard list.count == count, let first = list.first else { return }
        let screen = app.windows.firstMatch.frame
        let cf = cell.frame
        for b in list {
            let f = b.frame
            XCTAssertGreaterThanOrEqual(f.minX, screen.minX + 6, "\(tag): кнопка \(b.identifier) за левым краем: \(f)")
            XCTAssertLessThanOrEqual(f.maxX, screen.maxX - 6, "\(tag): кнопка \(b.identifier) за правым краем: \(f)")
            XCTAssertGreaterThanOrEqual(f.width, 60, "\(tag): узкая кнопка \(b.identifier): \(f)")
            XCTAssertGreaterThanOrEqual(f.height, cf.height * 0.75, "\(tag): низкая кнопка \(b.identifier): \(f) при строке \(cf)")
            XCTAssertLessThan(abs(f.width - first.frame.width), 1.5, "\(tag): кнопки разной ширины")
            XCTAssertLessThan(abs(f.height - first.frame.height), 1.5, "\(tag): кнопки разной высоты")
            XCTAssertFalse(b.label.isEmpty, "\(tag): у кнопки \(b.identifier) нет подписи для VoiceOver")
        }
        // строка уехала, но имя видно
        let title = cell.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
        XCTAssertTrue(title.exists, "\(tag): в строке пропало имя «\(name)»")
        if title.exists {
            let tf = title.frame
            let sw = app.windows.firstMatch.frame.width
            XCTAssertGreaterThan(tf.width, 30, "\(tag): имя «\(name)» сжалось: \(tf)")
            XCTAssertGreaterThanOrEqual(tf.minX, -1, "\(tag): имя «\(name)» уехало за левый край: \(tf)")
            XCTAssertLessThanOrEqual(tf.maxX, sw + 1, "\(tag): имя «\(name)» уехало за правый край: \(tf)")
            if right { XCTAssertGreaterThan(tf.minX, list.last!.frame.maxX - 1, "\(tag): имя под кнопками") }
            else { XCTAssertLessThan(tf.minX, list.first!.frame.minX, "\(tag): имя под кнопками") }
        }
    }

    /// Свайп по строке: dx > 0 — вправо. full — до конца (выполнить крайнее действие).
    private func swipe(_ cell: XCUIElement, right: Bool, full: Bool = false) {
        let y = 0.5
        let from = cell.coordinate(withNormalizedOffset: CGVector(dx: right ? 0.15 : 0.85, dy: y))
        let to = cell.coordinate(withNormalizedOffset: CGVector(dx: right ? (full ? 1.3 : 0.6) : (full ? -0.3 : 0.4), dy: y))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: full ? .fast : .default, thenHoldForDuration: 0.1)
        sleep(1)
    }

    /// Нажать кнопку свайпа по подписи VoiceOver (accessibilityLabel); нет — по положению среди кнопок «l2.swipe.*».
    private func tapSwipe(_ cell: XCUIElement, _ label: String, index: Int, count: Int, right: Bool) {
        let b = swipeButton(label)
        if b.waitForExistence(timeout: 3) { b.tap(); return }
        let list = swipeButtons(cell)
        XCTAssertEqual(list.count, count, "кнопок свайпа \(list.count), ожидалось \(count) (нет «\(label)»)")
        if index < list.count { list[index].tap() }
    }

    private func pickSheet(_ title: String) {
        let b = app.sheets.buttons[title].firstMatch.exists ? app.sheets.buttons[title].firstMatch : app.buttons[title].firstMatch
        wait(b, "«\(title)»", timeout: 8).tap()
        sleep(1)
    }

    private func openList() {
        L2MeState.reset(login: requireEnv("L2_LOGIN"), password: requireEnv("L2_PASSWORD"), names: [bName, cName])
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        tab("l2.tab.chats").tap(); sleep(2)
        wait(row(bName), "строка «\(bName)»", timeout: 30)
        wait(row(cName), "строка «\(cName)»", timeout: 30)
    }

    func testCL1_SwipesPillsMuteReadPin() {
        openList()
        // свайп влево — справа «Убрать звук» / «Удалить» / «В архив»
        swipe(row(bName), right: false)
        screenshot("chatlist-swipe-left")
        checkSwipeLook(row(bName), name: bName, count: 3, right: false, "свайп влево")
        XCTAssertTrue(swipeButton("Убрать звук").exists && swipeButton("Удалить").exists && swipeButton("В архив").exists, "свайп влево: нет «Убрать звук»/«Удалить»/«В архив»")
        tapSwipe(row(bName), "Убрать звук", index: 0, count: 3, right: false)
        pickSheet("На 1 час")
        let t0 = Int64(Date().timeIntervalSince1970 * 1000)
        if let s = state("«\(bName)» без звука на 1 час", { s in s.byName(self.bName).map { !$0.want.contains("P") } == true && s.topic(self.bName).map { s.mute[$0] != nil } == true }),
           let tb = s.topic(bName) {
            let until = (s.mute[tb] as? NSNumber)?.int64Value ?? 0
            XCTAssertLessThan(abs(until - (t0 + 3_600_000)), 120_000, "linia2-mute-until не ≈ сейчас + 1 ч: \(until)")
        }
        sleep(1)
        screenshot("chatlist-muted")
        // включить звук — свайп влево, «Включить звук»
        swipe(row(bName), right: false)
        tapSwipe(row(bName), "Включить звук", index: 0, count: 3, right: false)
        _ = state("«\(bName)» со звуком, срок убран", { s in s.byName(self.bName).map { $0.want.contains("P") } == true && s.topic(self.bName).map { s.mute[$0] == nil } == true })

        // свайп вправо — «Прочитано»/«Непрочитано», «Закрепить»
        swipe(row(cName), right: true)
        screenshot("chatlist-swipe-right")
        checkSwipeLook(row(cName), name: cName, count: 2, right: true, "свайп вправо")
        tapSwipe(row(cName), "Закрепить", index: 1, count: 2, right: true)
        _ = state("«\(cName)» закреплён", { s in s.topic(self.cName).map { s.tpin.contains($0) } ?? false })
        sleep(1)
        let cells = app.tables.firstMatch.cells
        XCTAssertTrue(cells.element(boundBy: 0).label.contains(cName) || cells.element(boundBy: 0).identifier.contains(cName), "закреплённый «\(cName)» не первый в списке")
        // длинный свайп вправо — «Прочитано»/«Непрочитано» (крайняя)
        let before = L2MeState.fetch(login: requireEnv("L2_LOGIN"), password: requireEnv("L2_PASSWORD"))?.byName(cName)
        let st0 = L2MeState.fetch(login: requireEnv("L2_LOGIN"), password: requireEnv("L2_PASSWORD"))
        let wasUnread = (before.map { $0.read < $0.seq } ?? false) || (st0?.topic(cName).map { st0?.umark[$0] as? Bool == true } ?? false)
        swipe(row(cName), right: true, full: true)
        if wasUnread {
            _ = state("длинный свайп вправо → «Прочитано»", { s in s.byName(self.cName).map { $0.read >= $0.seq } == true && s.topic(self.cName).map { s.umark[$0] == nil } == true })
        } else {
            _ = state("длинный свайп вправо → «Непрочитано»", { s in s.topic(self.cName).map { s.umark[$0] as? Bool == true } == true })
            swipe(row(cName), right: true, full: true)
            _ = state("ещё раз → «Прочитано»", { s in s.topic(self.cName).map { s.umark[$0] == nil } == true })
        }
    }

    /// Строка «Архив» (как в Telegram: свёрнута, пока список не потянули вниз за верх).
    private var archiveRow: XCUIElement { any("l2.chats.archive") }

    /// Список прокручен вниз (длинный список) — вернуть к началу (шапка «Чаты» с кнопкой «Новый чат» видна).
    private func scrollListToTop() {
        let compose = app.buttons["Новый чат"].firstMatch
        for _ in 0..<4 where !(compose.exists && compose.isHittable) { app.tables.firstMatch.swipeDown(); sleep(1) }
    }

    /// Потянуть список вниз за верх (оверскролл ≫ высоты строки «Архив»).
    private func pullListDown() {
        scrollListToTop()
        let t = app.tables.firstMatch
        let from = t.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let to = t.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        sleep(1)
    }

    /// Смахнуть список вверх.
    private func pullListUp() {
        let t = app.tables.firstMatch
        let from = t.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let to = t.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0)
        sleep(2)
    }

    private func waitGone(_ e: XCUIElement, _ what: String, timeout: TimeInterval = 6) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, e.exists { usleep(300_000) }
        if e.exists { screenshot("ВИДНО-" + what); XCTFail("\(what): элемент ещё виден") }
    }

    /// Строка «Архив» появилась после потягивания; нет — в сообщении состояние из приложения (accessibilityValue таблицы).
    @discardableResult
    private func waitArchiveRow(_ what: String) -> XCUIElement {
        if !archiveRow.waitForExistence(timeout: 6) {
            screenshot("НЕ НАЙДЕНО-" + what)
            XCTFail("Не появился элемент: \(what) [\((app.tables.firstMatch.value as? String) ?? "-")]")
        }
        return archiveRow
    }

    /// Строка «Архив» видна целиком: под шапкой «Чаты»/поиском, над списком, в пределах экрана, нужной высоты.
    private func checkArchiveRowLook(_ arch: XCUIElement) {
        let f = arch.frame, screen = app.windows.firstMatch.frame
        XCTAssertTrue(arch.isHittable, "строка «Архив» не нажимается: \(f)")
        XCTAssertGreaterThanOrEqual(f.minX, screen.minX, "«Архив» за левым краем: \(f)")
        XCTAssertLessThanOrEqual(f.maxX, screen.maxX, "«Архив» за правым краем: \(f)")
        XCTAssertGreaterThanOrEqual(f.height, 56, "«Архив» сжата: \(f)")
        let first = app.tables.firstMatch.cells.element(boundBy: 0)
        if first.exists { XCTAssertLessThanOrEqual(f.maxY, first.frame.minY + 1, "«Архив» не над списком: \(f) / \(first.frame)") }
    }

    /// Упал посреди теста — вернуть «Собеседник CI» из архива через приложение (иначе следующие тесты не найдут строку:
    /// сброс на сервере в openList локальную отметку архива не снимает).
    private func restoreFromArchiveIfNeeded() {
        guard app.state == .runningForeground, !row(bName).exists else { return }
        for _ in 0..<3 where app.navigationBars.buttons.firstMatch.exists && !archiveRow.exists && !row(cName).exists { app.navigationBars.buttons.firstMatch.tap(); sleep(1) }
        if !archiveRow.exists { pullListDown() }
        guard archiveRow.exists else { return }
        archiveRow.tap()
        let r = row(bName)
        guard r.waitForExistence(timeout: 8) else { return }
        swipe(r, right: false)
        let b = swipeButton("Вернуть")
        if b.waitForExistence(timeout: 3) { b.tap() }
        sleep(2)
        if app.navigationBars.buttons.firstMatch.exists { app.navigationBars.buttons.firstMatch.tap() }
    }

    func testCL2_ArchiveRowAndBack() {
        addTeardownBlock { [weak self] in self?.restoreFromArchiveIfNeeded() }
        openList()
        // пустой архив — строки нет и потягиванием не появляется
        XCTAssertFalse(archiveRow.exists, "архив пуст, а строка «Архив» есть")
        pullListDown()
        XCTAssertFalse(archiveRow.exists, "архив пуст, а после потягивания вниз строка «Архив» появилась")
        // длинный свайп влево — «В архив»
        swipe(row(bName), right: false, full: true)
        _ = state("«\(bName)» в архиве", { s in s.topic(self.bName).map { s.arch[$0] as? Bool == true } == true })
        sleep(2)
        XCTAssertFalse(row(bName).exists, "«\(bName)» остался в списке после «В архив»")
        // как в Telegram: строка «Архив» свёрнута…
        XCTAssertFalse(archiveRow.exists, "строка «Архив» видна сразу — должна быть свёрнута до потягивания вниз")
        screenshot("chatlist-archive-hidden")
        // …потянули вниз за верх — раскрылась и осталась
        pullListDown()
        let arch = waitArchiveRow("строка «Архив» после потягивания вниз")
        sleep(1)
        XCTAssertTrue(arch.exists, "строка «Архив» снова свернулась сама")
        XCTAssertTrue(arch.label.contains(bName), "в строке «Архив» нет имени: \(arch.label)")
        checkArchiveRowLook(arch)
        screenshot("chatlist-archive-row")
        // нажатие — экран архива с этим чатом
        arch.tap()
        let r = wait(row(bName), "«\(bName)» в архиве", timeout: 10)
        screenshot("chatlist-archive")
        // назад — строка осталась раскрытой (состояние на сеанс)
        app.navigationBars.buttons.firstMatch.tap(); sleep(2)
        wait(row(cName), "список чатов после «Назад»", timeout: 10)
        XCTAssertTrue(archiveRow.waitForExistence(timeout: 4), "после возврата из архива строка «Архив» свернулась")
        // смахнули вверх — спряталась
        pullListUp()
        waitGone(archiveRow, "строка «Архив» после смахивания вверх")
        screenshot("chatlist-archive-swiped-up")
        // снова потянули — видна; свайп влево по ней → «Скрыть»
        pullListDown()
        let arch2 = waitArchiveRow("строка «Архив» после второго потягивания")
        let from = arch2.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        let to = arch2.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.1)
        let hide = wait(any("l2.chats.archive.hide"), "кнопка «Скрыть» на строке «Архив»", timeout: 4)
        XCTAssertEqual(hide.label, "Скрыть")
        screenshot("chatlist-archive-hide-swipe")
        hide.tap()
        waitGone(archiveRow, "строка «Архив» после «Скрыть»")
        // вернуть чат из архива (через раскрытую строку)
        pullListDown()
        waitArchiveRow("строка «Архив» перед возвратом чата").tap()
        let r2 = wait(row(bName), "«\(bName)» в архиве (2)", timeout: 10)
        _ = r
        swipe(r2, right: false)
        tapSwipe(r2, "Вернуть", index: 2, count: 3, right: false)
        _ = state("«\(bName)» возвращён из архива", { s in s.topic(self.bName).map { s.arch[$0] == nil } == true })
        sleep(2)
        if app.navigationBars.buttons.firstMatch.exists, !row(cName).exists { app.navigationBars.buttons.firstMatch.tap() }
        wait(row(bName), "«\(bName)» снова в списке", timeout: 10)
        // архив пуст — строки нет, потягивание вниз её не показывает
        sleep(1)
        XCTAssertFalse(archiveRow.exists, "архив пуст, а строка «Архив» есть")
        pullListDown()
        XCTAssertFalse(archiveRow.exists, "архив пуст, а после потягивания строка «Архив» появилась")
    }

    /// features.archiveRowTG=false — прежнее поведение: строка «Архив» видна сразу после архивирования.
    func testCL2b_ArchiveRowFlagOff() {
        addTeardownBlock { [weak self] in self?.restoreFromArchiveIfNeeded() }
        app.launchArguments += ["-l2-feature-off=archiveRowTG"]
        openList()
        swipe(row(bName), right: false, full: true)
        _ = state("«\(bName)» в архиве", { s in s.topic(self.bName).map { s.arch[$0] as? Bool == true } == true })
        let arch = wait(archiveRow, "строка «Архив» сверху (флаг выключен — видна сразу)", timeout: 10)
        XCTAssertTrue(arch.label.contains(bName), "в строке «Архив» нет имени: \(arch.label)")
        pullListUp()
        XCTAssertTrue(archiveRow.exists, "флаг выключен, а строка «Архив» спряталась")
        scrollListToTop()
        arch.tap()
        let r = wait(row(bName), "«\(bName)» в архиве", timeout: 10)
        swipe(r, right: false)
        tapSwipe(r, "Вернуть", index: 2, count: 3, right: false)
        _ = state("«\(bName)» возвращён из архива", { s in s.topic(self.bName).map { s.arch[$0] == nil } == true })
        sleep(2)
        if app.navigationBars.buttons.firstMatch.exists, !row(cName).exists { app.navigationBars.buttons.firstMatch.tap() }
        wait(row(bName), "«\(bName)» снова в списке", timeout: 10)
    }

    func testCL3_MenuPinOrderDeleteSheet() {
        openList()
        // меню по долгому нажатию
        row(bName).press(forDuration: 1.2)
        wait(app.buttons["Закрепить"].firstMatch, "меню: «Закрепить»", timeout: 5)
        XCTAssertTrue(app.buttons["Убрать звук"].exists || app.buttons["Включить звук"].exists, "меню: нет «Убрать звук»")
        XCTAssertTrue(app.buttons["В архив"].exists && app.buttons["Удалить чат"].exists, "меню: нет «В архив» / «Удалить чат»")
        screenshot("chatlist-menu")
        app.buttons["Закрепить"].firstMatch.tap(); sleep(1)
        // закрепить и второй (C), если ещё не закреплён
        let s0 = state("«\(bName)» закреплён", { s in s.topic(self.bName).map { s.tpin.contains($0) } ?? false })
        if let s0 = s0, let c = s0.topic(cName), !s0.tpin.contains(c) {
            row(cName).press(forDuration: 1.2)
            wait(app.buttons["Закрепить"].firstMatch, "меню C", timeout: 5).tap(); sleep(1)
        }
        guard let s1 = state("закреплены B и C", { $0.tpin.count >= 2 }), s1.tpin.count >= 2 else { return }
        let firstName = s1.subs[s1.tpin[0]]?.name ?? ""
        let secondName = s1.subs[s1.tpin[1]]?.name ?? ""
        // «Изменить порядок» → второй наверх
        row(secondName).press(forDuration: 1.2)
        wait(app.buttons["Изменить порядок"].firstMatch, "меню: «Изменить порядок»", timeout: 5).tap()
        wait(any("l2.chats.pinSortDone"), "«Готово»", timeout: 5)
        screenshot("chatlist-pin-sort")
        let src = row(secondName), dst = row(firstName)
        let handle = src.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Reorder' OR label CONTAINS[c] 'Переместить' OR label CONTAINS[c] 'Изменить порядок'")).firstMatch
        let from = handle.exists ? handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) : src.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        from.press(forDuration: 0.6, thenDragTo: dst.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.2)))
        sleep(1)
        any("l2.chats.pinSortDone").tap()
        _ = state("порядок: «\(secondName)» первым", { s in s.tpin.first.flatMap { s.subs[$0]?.name } == secondName })
        // «Удалить» — окно с «Удалить у меня» / «Удалить у обоих», отмена
        row(bName).press(forDuration: 1.2)
        wait(app.buttons["Удалить чат"].firstMatch, "меню: «Удалить чат»", timeout: 5).tap()
        wait(app.buttons["Удалить у меня"].firstMatch, "«Удалить у меня»", timeout: 5)
        XCTAssertTrue(app.buttons["Удалить у обоих"].exists, "нет «Удалить у обоих»")
        screenshot("chatlist-delete-sheet")
        pickSheet("Отмена")
        // вернуть: открепить оба
        for n in [bName, cName] {
            row(n).press(forDuration: 1.2)
            if app.buttons["Открепить"].firstMatch.waitForExistence(timeout: 4) { app.buttons["Открепить"].firstMatch.tap() } else { app.tap() }
            sleep(1)
        }
        _ = state("закреплённых нет", { $0.tpin.isEmpty })
    }

    /// Вид свайпов в тёмной/светлой теме и с крупным шрифтом (Dynamic Type): снимки + проверка размеров/краёв.
    func testCL4_SwipeLooksThemesAndFonts() {
        let base = app.launchArguments
        for (theme, large) in [("light", false), ("dark", false), ("dark", true), ("light", true)] {
            app.launchArguments = base + ["-l2-theme", theme] + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] : [])
            openList()   // ensureLoggedIn перезапускает приложение с этими аргументами
            let tag = theme + (large ? "-large" : "")
            swipe(row(bName), right: false)
            screenshot("chatlist-swipe-left-" + tag)
            checkSwipeLook(row(bName), name: bName, count: 3, right: false, "влево \(tag)")
            // нажатие по строке — закрыть
            row(bName).coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap(); sleep(1)
            XCTAssertTrue(swipeButtons(row(bName)).isEmpty, "\(tag): после нажатия по строке кнопки не закрылись")
            swipe(row(cName), right: true)
            screenshot("chatlist-swipe-right-" + tag)
            checkSwipeLook(row(cName), name: cName, count: 2, right: true, "вправо \(tag)")
            // прокрутка списка — открытая строка закрывается
            app.tables.firstMatch.swipeDown(); sleep(1)
        }
    }
}

// MARK: - LINIA2_UNREAD (владелец 30.11): новые чаты и непрочитанные без перезапуска — то же, что web-tests/unread-check.mjs.
//  Второй клиент (L2PeerClient, собеседник B) создаёт группу и приглашает A → группа появляется в списке без перезапуска;
//  новый пользователь N (L2_N_LOGIN, если задан) пишет A первым → чат появляется; приложение в фоне, B пишет ещё 2 →
//  возврат → бейдж 3; открыть группу → разделитель «Новые сообщения». Группа удаляется в конце.
final class TinodiosUITestsUnread: Linia2CallTestBase {
    private static let stamp = String(Int(Date().timeIntervalSince1970) % 100000)

    private func row(_ name: String) -> XCUIElement { app.cells["l2.chats.row." + name].firstMatch }

    private func unlockIfNeeded() {
        if app.staticTexts["Введите PIN-код"].waitForExistence(timeout: 3) { enterPin() }
    }

    private func waitValue(_ e: XCUIElement, _ v: String, _ what: String, timeout: TimeInterval = 25) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if e.exists, (e.value as? String) == v || e.label == v { return }
            usleep(400_000)
        }
        screenshot("НЕТ-" + what)
        XCTFail("\(what): ожидалось «\(v)», сейчас «\(e.exists ? ((e.value as? String) ?? e.label) : "нет элемента")»")
    }

    func testU1_NewChatsAppearWithoutRestartAndUnreadSeparator() throws {
        guard let pl = env["L2_PEER_LOGIN"], let pp = env["L2_PEER_PASSWORD"], !pl.isEmpty, !pp.isEmpty else {
            throw XCTSkip("нет L2_PEER_LOGIN / L2_PEER_PASSWORD — второй клиент не управляется из теста")
        }
        let stamp = Self.stamp
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        tab("l2.tab.chats").tap(); sleep(2)
        let me = L2PeerClient()
        XCTAssertTrue(me.login(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD")), "A не вошёл вторым клиентом")
        let a = try XCTUnwrap(me.uid, "нет uid A")
        let b = L2PeerClient()
        XCTAssertTrue(b.login(pl, pp), "собеседник B не вошёл")

        // 1. Приглашение в группу: чат появляется сразу
        let g = "Новая группа \(stamp)"
        let r = b.request("sub", ["topic": "new", "set": ["desc": ["public": ["fn": g]]]])
        let grp = try XCTUnwrap(r?["topic"] as? String, "группа не создана: \(String(describing: r))")
        defer { b.request("del", ["topic": grp, "what": "topic", "hard": true]) }
        b.request("set", ["topic": grp, "sub": ["user": a, "mode": "JRWPS"]])
        b.publish(grp, content: "привет группе \(stamp)", head: [:])
        wait(row(g), "группа «\(g)» в списке без перезапуска", timeout: 25)
        waitValue(row(g).staticTexts["l2.chats.unread"], "1", "бейдж группы после приглашения")
        screenshot("unread-new-group")

        // 2. Новый собеседник пишет первым
        if let nl = env["L2_N_LOGIN"], let np = env["L2_N_PASSWORD"], !nl.isEmpty, !np.isEmpty {
            let n = L2PeerClient()
            XCTAssertTrue(n.login(nl, np), "новый собеседник N не вошёл")
            let nName = "Новый CI \(stamp)"
            n.request("sub", ["topic": "me"])
            n.request("set", ["topic": "me", "desc": ["public": ["fn": nName]]])
            n.open(a)
            n.publish(a, content: "первое от нового \(stamp)", head: [:])
            wait(row(nName), "новый чат «\(nName)» без перезапуска", timeout: 25)
            waitValue(row(nName).staticTexts["l2.chats.unread"], "1", "бейдж нового чата")
            let first = app.tables.firstMatch.cells.element(boundBy: 0)
            XCTAssertTrue(first.identifier.contains(nName), "новый чат не сверху: первая строка «\(first.identifier)»")
            screenshot("unread-new-p2p")
        }

        // 3. Сообщения, пока приложение в фоне → возврат → бейдж верен
        XCUIDevice.shared.press(.home)
        sleep(4)
        b.publish(grp, content: "в фоне 1 \(stamp)", head: [:])
        b.publish(grp, content: "в фоне 2 \(stamp)", head: [:])
        sleep(2)
        app.activate()
        unlockIfNeeded()
        tab("l2.tab.chats").tap()
        waitValue(row(g).staticTexts["l2.chats.unread"], "3", "бейдж группы после возврата из фона", timeout: 30)
        screenshot("unread-after-background")

        // 4. Открыть группу — разделитель «Новые сообщения»
        row(g).tap()
        wait(any("l2.unread.separator"), "разделитель «Новые сообщения»", timeout: 20)
        screenshot("unread-separator")
    }
}
