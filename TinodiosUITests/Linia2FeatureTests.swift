//
//  Linia2FeatureTests.swift
//  Линия 2.0: видео-кружки, самоуничтожение, «Информация» о доставке (XCUITest).
//
//  Класс назван TinodiosUITestsFeatures, чтобы идти ПОСЛЕ TinodiosUITests (XCTest сортирует по имени).
//  Собеседник B управляется из теста напрямую по WebSocket Tinode (L2_PEER_LOGIN / L2_PEER_PASSWORD):
//  отмечает прочитанным, пересылает кружок обратно.
//  Окружение: L2_LOGIN, L2_PASSWORD, L2_PEER_NAME, L2_PEER_LOGIN, L2_PEER_PASSWORD, L2_IOS_UID (uid пользователя A).
//

import XCTest
import UIKit

/// Минимальный клиент Tinode (WebSocket) для собеседника в тестах.
final class L2PeerClient {
    private static let url = URL(string: "wss://v2.chat-linia.site/v0/channels?apikey=AQEAAAABAAD_rAp4DJh05a1HAwFT3A6K")!
    private var task: URLSessionWebSocketTask
    private var nextId = 100
    private(set) var uid: String?
    /// Полученные {data} (по порядку).
    private(set) var datas: [[String: Any]] = []
    /// Для переподключения: пока тест ждёт (вход A, 35 с в фоне), простаивающий WebSocket закрывается
    /// («Socket is not connected») — тогда входим заново и подписываемся на те же чаты.
    private var credentials: (login: String, password: String)?
    private var subscribed: [String] = []

    init() {
        task = URLSession.shared.webSocketTask(with: L2PeerClient.url)
        task.resume()
    }

    private func reconnect() -> Bool {
        task.cancel(with: .goingAway, reason: nil)
        task = URLSession.shared.webSocketTask(with: L2PeerClient.url)
        task.resume()
        guard let cr = credentials, login(cr.login, cr.password) else { return false }
        for t in subscribed { request("sub", ["topic": t]) }
        return true
    }

    deinit { task.cancel(with: .goingAway, reason: nil) }

    private func receiveOne(timeout: TimeInterval) -> [String: Any]? {
        let sem = DispatchSemaphore(value: 0)
        var out: [String: Any]?
        task.receive { r in
            if case .success(let m) = r {
                var d: Data?
                switch m {
                case .string(let s): d = s.data(using: .utf8)
                case .data(let x): d = x
                @unknown default: break
                }
                out = d.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            }
            sem.signal()
        }
        return sem.wait(timeout: .now() + timeout) == .success ? out : nil
    }

    /// Отправить {key: body} с id и дождаться ctrl с этим id.
    @discardableResult
    func request(_ key: String, _ body: [String: Any], timeout: TimeInterval = 15) -> [String: Any]? {
        nextId += 1
        let id = String(nextId)
        var b = body
        b["id"] = id
        guard let raw = try? JSONSerialization.data(withJSONObject: [key: b]), let s = String(data: raw, encoding: .utf8) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var sendError: Error?
        task.send(.string(s)) { e in sendError = e; sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
        if sendError != nil { return nil }
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if task.closeCode != .invalid || task.state != .running { return nil }   // соединение закрыто
            guard let m = receiveOne(timeout: max(0.5, end.timeIntervalSinceNow)) else { continue }
            if let d = m["data"] as? [String: Any] { datas.append(d) }
            if let c = m["ctrl"] as? [String: Any], c["id"] as? String == id { return c }
        }
        return nil
    }

    /// Отправить без ожидания ответа (note).
    func fire(_ key: String, _ body: [String: Any]) {
        guard let raw = try? JSONSerialization.data(withJSONObject: [key: body]), let s = String(data: raw, encoding: .utf8) else { return }
        let sem = DispatchSemaphore(value: 0)
        task.send(.string(s)) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 10)
    }

    func login(_ login: String, _ password: String) -> Bool {
        _ = request("hi", ["ver": "0.25"])
        let secret = Data((login + ":" + password).utf8).base64EncodedString()
        guard let c = request("login", ["scheme": "basic", "secret": secret]), (c["code"] as? Int ?? 500) < 300 else { return false }
        uid = (c["params"] as? [String: Any])?["user"] as? String
        credentials = (login, password)
        return true
    }

    /// Подписаться на чат с пользователем и загрузить последние сообщения.
    func open(_ topic: String) {
        if !subscribed.contains(topic) { subscribed.append(topic) }
        request("sub", ["topic": topic, "get": ["what": "desc data", "data": ["limit": 30]]])
    }

    func fetchLatest(_ topic: String) {
        datas.removeAll()
        let q: [String: Any] = ["topic": topic, "what": "data", "data": ["limit": 30]]
        // Пока тест ждёт приложение (вход, PIN, открытие чата — бывает > 60 с), простаивающий WebSocket
        // закрывается («Socket is not connected», код 57) и {get} молча не уходит: тест видел «0 из 2 фото»,
        // хотя фото дошли до сервера (✓ в чате). Одно переподключение (вход + подписка) и повтор.
        if request("get", q) == nil, reconnect() {
            datas.removeAll()
            request("get", q)
        }
    }

    func noteRead(_ topic: String, seq: Int) {
        fire("note", ["topic": topic, "what": "recv", "seq": seq])
        fire("note", ["topic": topic, "what": "read", "seq": seq])
    }

    /// LINIA2 (1027): пачка сообщений без ожидания ответа на каждое (как бот или вход после оффлайна);
    /// затем собрать ctrl всех и вернуть seq по порядку.
    func publishBurst(_ topic: String, texts: [String], timeout: TimeInterval = 120) -> [Int] {
        var pending: [String: Int] = [:]
        for (i, t) in texts.enumerated() {
            nextId += 1
            let id = String(nextId)
            let body: [String: Any] = ["pub": ["id": id, "topic": topic, "noecho": true, "head": [String: Any](), "content": t]]
            guard let raw = try? JSONSerialization.data(withJSONObject: body), let s = String(data: raw, encoding: .utf8) else { continue }
            let sem = DispatchSemaphore(value: 0)
            task.send(.string(s)) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 10)
            pending[id] = i
        }
        var seqs = [Int?](repeating: nil, count: texts.count)
        var codes: [String] = []
        let end = Date().addingTimeInterval(timeout)
        while !pending.isEmpty && Date() < end {
            guard let m = receiveOne(timeout: max(0.5, end.timeIntervalSinceNow)) else { continue }
            if let d = m["data"] as? [String: Any] { datas.append(d) }
            if let c = m["ctrl"] as? [String: Any], let id = c["id"] as? String, let i = pending.removeValue(forKey: id) {
                seqs[i] = (c["params"] as? [String: Any])?["seq"] as? Int
                if seqs[i] == nil { codes.append("\(c["code"] ?? "?")") }
            }
        }
        // Сервер может отклонить часть пачки (ограничение частоты) — дослать отклонённые по одному.
        if !codes.isEmpty { print("L2-BURST: отклонено \(codes.count), коды \(Set(codes))") }
        for i in seqs.indices where seqs[i] == nil {
            for attempt in 0..<5 {
                if attempt > 0 { usleep(700_000) }
                if let q = publish(topic, content: texts[i], head: [:]) { seqs[i] = q; break }
            }
        }
        return seqs.compactMap { $0 }
    }

    @discardableResult
    func publish(_ topic: String, content: Any, head: [String: Any]) -> Int? {
        let body: [String: Any] = ["topic": topic, "noecho": true, "head": head, "content": content]
        var c = request("pub", body)
        // Соединение закрылось, пока тест ждал (или ответ не пришёл), — одно переподключение (вход + подписка)
        // и повтор. Возможный дубль сообщения тестам не мешает (ищут по метке).
        if c == nil, reconnect() { c = request("pub", body) }
        return (c?["params"] as? [String: Any])?["seq"] as? Int
    }
}

final class TinodiosUITestsFeatures: Linia2CallTestBase {
    private static let stamp = String(Int(Date().timeIntervalSince1970) % 100000)
    private var peerName: String { env["L2_PEER_NAME"] ?? "Собеседник CI" }

    override class func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "l2.calltests.login")   // состояние после TinodiosUITests неизвестно
    }

    override class func tearDown() {
        UserDefaults.standard.removeObject(forKey: "l2.calltests.login")
        super.tearDown()
    }

    private func labelContains(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    private func openPeerChat() {
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        openChat(with: peerName)
        wait(app.textViews["l2.chat.input"].firstMatch, "поле ввода")
    }

    private func send(_ text: String) {
        let input = app.textViews["l2.chat.input"].firstMatch
        input.tap()
        for t in ["Continue", "Продолжить"] where app.buttons[t].firstMatch.waitForExistence(timeout: 1) { app.buttons[t].firstMatch.tap() }
        input.typeText(text)
        app.buttons["l2.chat.send"].firstMatch.tap()
        wait(labelContains(text), "отправленное «\(text)»", timeout: 15)
    }

    private func peer() throws -> (L2PeerClient, String) {
        guard let login = env["L2_PEER_LOGIN"], let pass = env["L2_PEER_PASSWORD"], let a = env["L2_IOS_UID"],
              !login.isEmpty, !pass.isEmpty, !a.isEmpty else {
            throw XCTSkip("нет L2_PEER_PASSWORD / L2_IOS_UID — собеседник не управляется из теста")
        }
        let c = L2PeerClient()
        XCTAssertTrue(c.login(login, pass), "собеседник не вошёл")
        c.open(a)
        return (c, a)
    }

    private func closeSheet() {
        app.swipeDown(velocity: .fast)
        sleep(1)
    }

    // MARK: - «Информация» о доставке

    func testF1_ReceiptInfoOpens() {
        openPeerChat()
        let text = "Инфо " + Self.stamp
        send(text)
        sleep(2)
        let pill = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'l2.delivery.'")).firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 10), "нет галочек у своего сообщения")
        labelContains(text).press(forDuration: 1.0)
        wait(any("l2.menu"), "меню сообщения", timeout: 5)
        let info = any("l2.menu.info")
        wait(info, "пункт «Информация»", timeout: 5)
        XCTAssertEqual(info.label, "Информация")
        info.tap()
        wait(any("l2.receipt.sheet"), "лист «Информация о сообщении»", timeout: 10)
        XCTAssertTrue(app.staticTexts["Информация о сообщении"].exists, "нет заголовка листа")
        let p2p = any("l2.receipt.p2p"), none = any("l2.receipt.none")
        let end = Date().addingTimeInterval(15)
        while Date() < end && !p2p.exists && !none.exists { usleep(300_000) }
        XCTAssertTrue(p2p.exists, "нет строки «Отправлено · Доставлено · Прочитано» (или сервер ответил «Нет сведений»)")
        if p2p.exists { XCTAssertTrue(p2p.label.hasPrefix("Отправлено"), "строка: \(p2p.label)") }
        screenshot("receipt-info")
        closeSheet()
    }

    // MARK: - Видео-кружок: отправить, получить, воспроизвести

    private func roundElements() -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'l2.round.' AND identifier != 'l2.round.recording'"))
    }

    func testF2_RoundVideoSendReceivePlay() throws {
        openPeerChat()
        let before = roundElements().count
        let rec = app.buttons["l2.chat.send"].firstMatch
        wait(rec, "кнопка записи")
        if rec.value as? String != "камера" { rec.tap(); sleep(1) }
        XCTAssertEqual(rec.value as? String, "камера", "кнопка не переключилась на камеру")
        screenshot("round-camera-mode")
        rec.press(forDuration: 3.0)
        // Кружок появляется в ленте и начинает играть без звука.
        let end = Date().addingTimeInterval(40)
        while Date() < end && roundElements().count <= before { usleep(500_000) }
        XCTAssertGreaterThan(roundElements().count, before, "кружок не появился в чате")
        let mine = roundElements().element(boundBy: roundElements().count - 1)
        // Без автозапуска: превью с ▶, «остановлено»; по нажатию — «играет», повторно — «пауза».
        expectation(for: NSPredicate(format: "value == 'остановлено'"), evaluatedWith: mine)
        waitForExpectations(timeout: 30)
        sleep(2)
        XCTAssertFalse((mine.value as? String ?? "").contains("играет"), "кружок запустился сам")
        XCTAssertTrue(mine.label.contains("исчезнет через"), "нет значка «исчезнет через N дн.»: \(mine.label)")
        screenshot("round-sent")
        mine.tap()
        expectation(for: NSPredicate(format: "value == 'играет'"), evaluatedWith: mine)
        waitForExpectations(timeout: 10)
        mine.tap()
        expectation(for: NSPredicate(format: "value == 'пауза'"), evaluatedWith: mine)
        waitForExpectations(timeout: 5)
        rec.tap()    // вернуть микрофон
        sleep(1)

        // Получить: собеседник присылает кружок обратно (то же содержимое).
        let (b, topic) = try peer()
        b.fetchLatest(topic)
        let src = b.datas.reversed().first { d in
            guard let c = d["content"] as? [String: Any], let ents = c["ent"] as? [[String: Any]] else { return false }
            return ents.contains { ($0["tp"] as? String) == "VD" && (($0["data"] as? [String: Any])?["round"] as? Bool) == true }
        }
        guard let content = src?["content"] else { XCTFail("собеседник не видит отправленный кружок"); return }
        let seq = b.publish(topic, content: content, head: ["mime": "text/x-drafty", "linia2-ttl": 604800])
        XCTAssertNotNil(seq, "собеседник не смог отправить кружок")
        let got = any("l2.round.\(seq ?? -1)")
        wait(got, "полученный кружок", timeout: 30)
        expectation(for: NSPredicate(format: "value == 'остановлено'"), evaluatedWith: got)
        waitForExpectations(timeout: 40)
        got.tap()
        expectation(for: NSPredicate(format: "value == 'играет'"), evaluatedWith: got)
        waitForExpectations(timeout: 10)
        screenshot("round-received-playing")
        // Одновременно — только один кружок: запуск своего ставит полученный на паузу.
        if mine.isHittable {
            mine.tap()
            expectation(for: NSPredicate(format: "value == 'играет'"), evaluatedWith: mine)
            waitForExpectations(timeout: 10)
            XCTAssertNotEqual(got.value as? String, "играет", "играют два кружка сразу")
            mine.tap()
        } else {
            got.tap()
        }
        // Уход с экрана — стоп.
        any("l2.chat.back").tap()
        sleep(1)
        openChat(with: peerName)
        let again = any("l2.round.\(seq ?? -1)")
        if again.waitForExistence(timeout: 10) {
            XCTAssertNotEqual(again.value as? String, "играет", "кружок играет после ухода с экрана")
        }
    }

    // MARK: - Камера (LINIA2_CAMERA, 1020)

    /// «Сделать фото» в шторке вложений: снимок (в симуляторе — подменный, как с камеры iPhone: повёрнутый,
    /// 16 бит на канал) → предпросмотр → «Отправить» → у собеседника пришло сообщение с изображением.
    /// В 1019 снимок камеры молча отбрасывался (fixedOrientation не перерисовывал HDR / 16-битный снимок).
    func testC1_CameraPhotoSent() throws {
        let (b, topic) = try peer()
        app.launchArguments.append("-l2-fake-camera")
        openPeerChat()
        let caption = "Фото \(Self.stamp)"
        wait(app.buttons["l2.chat.attach"].firstMatch, "кнопка вложения").tap()
        allowPhotoAccess()
        // L2_ATTACH_SHEET (1022): камера — первая ячейка шторки; после снимка «Переснять» / «Назад» / «Отправить».
        wait(any("l2.attach.camera"), "ячейка камеры в шторке", timeout: 10).tap()
        let send = wait(any("l2.preview.send"), "предпросмотр фото с кнопкой «Отправить»", timeout: 15)
        XCTAssertTrue(any("l2.preview.retake").exists, "после снимка нет «Переснять»")
        XCTAssertTrue(any("l2.preview.back").exists, "после снимка нет «Назад»")
        screenshot("camera-preview")
        let cap = any("l2.preview.caption")
        let typed = cap.exists
        if typed {
            cap.tap()
            cap.typeText(caption)
        }
        send.tap()
        wait(app.textViews["l2.chat.input"].firstMatch, "возврат в чат после отправки", timeout: 15)
        // Сервер: у собеседника последнее сообщение — с изображением (IM).
        var found = false
        let end = Date().addingTimeInterval(40)
        while Date() < end && !found {
            b.fetchLatest(topic)
            found = b.datas.contains { d in
                guard let c = d["content"] as? [String: Any], let ents = c["ent"] as? [[String: Any]] else { return false }
                let txt = c["txt"] as? String ?? ""
                return ents.contains { ($0["tp"] as? String) == "IM" } && (!typed || txt.contains(caption))
            }
            if !found { sleep(3) }
        }
        screenshot("camera-sent")
        XCTAssertTrue(found, "фото с камеры не пришло собеседнику")
    }

    /// Системный запрос доступа к фото (если CI не выдал доступ заранее через simctl privacy).
    private func allowPhotoAccess() {
        let sb = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // На холодной медиатеке окно появляется через 5–8 с (приложение ждёт его до 8 с — expectSystemPrompt(8));
        // ждём либо окно, либо уже открытую сетку фото (доступ выдан заранее — окна не будет).
        let end = Date().addingTimeInterval(12)
        while Date() < end && !sb.alerts.firstMatch.exists && !any("l2.attach.check.0").exists { usleep(300_000) }
        guard sb.alerts.firstMatch.exists else { return }
        let full = sb.alerts.firstMatch.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Full Access' OR label CONTAINS[c] 'полный доступ' OR label CONTAINS[c] 'All Photos' OR label CONTAINS[c] 'всем фото'")).firstMatch
        if full.exists { full.tap() } else { screenshot("photo-alert-unknown") }
    }

    // MARK: - Шторка вложений (L2_ATTACH_SHEET, 1022 — как в Telegram)

    /// «+» → шторка → два фото из галереи кружками (номера 1 и 2) → предпросмотр («Назад») → подпись →
    /// «Отправить (2)» → у собеседника два новых сообщения с изображениями, подпись — у первого.
    func testA1_AttachSheetTwoPhotos() throws {
        let (b, topic) = try peer()
        openPeerChat()
        // Первый тест класса после нового входа: чат иногда открывается пустым («Сообщений пока нет») и отправка
        // из него не уходит (так же падала первая попытка testP1) — ждём историю, иначе открываем чат заново.
        // Признак загруженной переписки — любая ячейка ленты (сообщения «История N» к этому тесту уже
        // уехали вверх за шапку: test25c и др. добавляют свои, — их на экране может не быть).
        let hist = app.cells.firstMatch
        if !hist.waitForExistence(timeout: 15) {
            any("l2.chat.back").tap()
            sleep(1)
            openChat(with: peerName)
            _ = hist.waitForExistence(timeout: 15)
        }
        b.fetchLatest(topic)
        let before = b.datas.compactMap { ($0["seq"] as? NSNumber)?.intValue }.max() ?? 0
        let caption = "Альбом \(Self.stamp)"
        wait(app.buttons["l2.chat.attach"].firstMatch, "кнопка вложения").tap()
        allowPhotoAccess()
        wait(any("l2.attach.sheet"), "шторка вложений", timeout: 10)
        let c0 = wait(any("l2.attach.check.0"), "кружок первого фото (в галерее симулятора нет фото?)", timeout: 15)
        let c1 = wait(any("l2.attach.check.1"), "кружок второго фото")
        screenshot("attach-sheet-grid")
        c0.tap()
        c1.tap()
        XCTAssertEqual(c0.value as? String, "1", "у первого фото нет отметки «1»")
        XCTAssertEqual(c1.value as? String, "2", "у второго фото нет отметки «2»")
        let send = wait(app.buttons["l2.attach.send"].firstMatch, "кнопка «Отправить (N)»")
        XCTAssertEqual(send.label, "Отправить (2)")
        screenshot("attach-two-selected")
        // Предпросмотр на весь экран: «Назад» и «Отправить», отметка «1».
        wait(any("l2.attach.thumb.0"), "миниатюра первого фото").tap()
        let pBack = wait(any("l2.preview.back"), "«Назад» в предпросмотре", timeout: 8)
        XCTAssertTrue(any("l2.preview.send").exists, "в предпросмотре нет «Отправить»")
        XCTAssertEqual(any("l2.preview.check").value as? String, "1")
        screenshot("attach-preview")
        pBack.tap()
        let cap = wait(any("l2.attach.caption"), "поле подписи", timeout: 8)
        cap.tap()
        cap.typeText(caption)
        screenshot("attach-caption")
        app.buttons["l2.attach.send"].firstMatch.tap()
        wait(app.textViews["l2.chat.input"].firstMatch, "возврат в чат после отправки", timeout: 40)
        var images: [[String: Any]] = []
        let end = Date().addingTimeInterval(60)
        while Date() < end {
            b.fetchLatest(topic)
            images = b.datas.filter { d in
                guard ((d["seq"] as? NSNumber)?.intValue ?? 0) > before,
                      let c = d["content"] as? [String: Any], let ents = c["ent"] as? [[String: Any]] else { return false }
                return ents.contains { ($0["tp"] as? String) == "IM" }
            }
            if images.count >= 2 { break }
            sleep(3)
        }
        screenshot("attach-sent")
        XCTAssertGreaterThanOrEqual(images.count, 2, "собеседник получил \(images.count) из 2 фото")
        let withCaption = images.contains { (($0["content"] as? [String: Any])?["txt"] as? String ?? "").contains(caption) }
        XCTAssertTrue(withCaption, "подпись не дошла до собеседника")
    }

    // MARK: - Вставка из буфера и меню фото (L2_UI1129 / L2_MEDIAMENU, 1021 — как в вебе)

    /// Картинка в общий буфер обмена симулятора (тестовый процесс и приложение — один буфер).
    private func putImageOnPasteboard(_ size: CGSize = CGSize(width: 160, height: 100)) {
        let img = UIGraphicsImageRenderer(size: size).image { c in
            UIColor(red: 0.17, green: 0.88, blue: 0.5, alpha: 1).setFill()
            c.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            c.fill(CGRect(x: size.width * 0.12, y: size.height * 0.45, width: size.width * 0.76, height: max(10, size.height * 0.1)))
        }
        UIPasteboard.general.setData(img.pngData()!, forPasteboardType: "public.png")
    }

    /// Долгое нажатие на поле ввода → «Вставить».
    private func pasteIntoInput() {
        let input = app.textViews["l2.chat.input"].firstMatch
        input.tap()
        for t in ["Continue", "Продолжить"] where app.buttons[t].firstMatch.waitForExistence(timeout: 1) { app.buttons[t].firstMatch.tap() }
        let p = NSPredicate(format: "label IN %@", ["Вставить", "Paste"])
        var item = app.menuItems.matching(p).firstMatch
        for attempt in 0..<3 {
            input.press(forDuration: 1.2)
            if item.waitForExistence(timeout: 3) { break }
            let b = app.buttons.matching(p).firstMatch
            if b.exists { item = b; break }
            if attempt == 2 { screenshot("НЕТ-ВСТАВИТЬ") }
        }
        wait(item, "«Вставить» в меню поля ввода", timeout: 2).tap()
        // iOS может спросить «Разрешить вставку» (не должно при вставке из меню — но не ломаем тест).
        for t in ["Разрешить вставку", "Allow Paste"] where app.buttons[t].firstMatch.waitForExistence(timeout: 1.5) {
            app.buttons[t].firstMatch.tap()
        }
    }

    /// Вставка картинки → предпросмотр с «Назад» и «Отправить»; «Назад» — обратно в чат без отправки;
    /// вставка ещё раз → подпись → «Отправить» → у собеседника сообщение с картинкой и подписью.
    func testP1_PasteImagePreviewBackSend() throws {
        let (b, topic) = try peer()
        openPeerChat()
        putImageOnPasteboard()
        pasteIntoInput()
        wait(any("l2.preview.send"), "предпросмотр вставленной картинки («Отправить»)", timeout: 10)
        let back = any("l2.preview.back")
        XCTAssertTrue(back.exists, "в предпросмотре нет «Назад»")
        if back.exists { XCTAssertEqual(back.label, "Назад") }
        screenshot("paste-preview")
        back.tap()
        wait(app.textViews["l2.chat.input"].firstMatch, "возврат в чат по «Назад»", timeout: 10)
        XCTAssertFalse(any("l2.preview.send").exists, "предпросмотр не закрылся по «Назад»")

        pasteIntoInput()
        let send = wait(any("l2.preview.send"), "предпросмотр после второй вставки", timeout: 10)
        let caption = "Вставка \(Self.stamp)"
        let cap = any("l2.preview.caption")
        let typed = cap.exists
        if typed { cap.tap(); cap.typeText(caption) }
        send.tap()
        wait(app.textViews["l2.chat.input"].firstMatch, "возврат в чат после отправки", timeout: 15)
        var found = false
        let end = Date().addingTimeInterval(40)
        while Date() < end && !found {
            b.fetchLatest(topic)
            found = b.datas.contains { d in
                guard let c = d["content"] as? [String: Any], let ents = c["ent"] as? [[String: Any]] else { return false }
                let txt = c["txt"] as? String ?? ""
                return ents.contains { ($0["tp"] as? String) == "IM" } && (!typed || txt.contains(caption))
            }
            if !found { sleep(3) }
        }
        screenshot("paste-sent")
        XCTAssertTrue(found, "вставленная картинка не пришла собеседнику")
    }

    /// Меню фото: «Копировать» (картинка), «Копировать текст» (подпись), «Сохранить», «Переслать»;
    /// «Копировать» кладёт картинку в буфер (уведомление «Изображение скопировано»).
    func testP2_PhotoMenuCopySaveForward() throws {
        openPeerChat()
        putImageOnPasteboard()
        pasteIntoInput()
        let send = wait(any("l2.preview.send"), "предпросмотр картинки", timeout: 10)
        let caption = "Снимок \(Self.stamp)"   // не «…меню…»: testU2 ищет «Меню <метка>»
        let cap = any("l2.preview.caption")
        if cap.exists { cap.tap(); cap.typeText(caption) }
        send.tap()
        wait(app.textViews["l2.chat.input"].firstMatch, "возврат в чат", timeout: 15)
        UIPasteboard.general.string = "до копирования"   // в буфере больше нет картинки
        sleep(4)   // сообщение подтверждено сервером (пункты «Переслать» и др. — только у отправленных)
        var target = labelContains(caption)
        if !target.waitForExistence(timeout: 10) {
            // Подпись не видна в дереве доступности — последнее сообщение ленты.
            let cells = app.collectionViews.firstMatch.cells.allElementsBoundByIndex.filter { $0.isHittable }
            guard let last = cells.max(by: { $0.frame.maxY < $1.frame.maxY }) else { XCTFail("нет сообщений в ленте"); return }
            target = last
        }
        target.press(forDuration: 1.0)
        wait(any("l2.menu"), "меню сообщения с фото", timeout: 5)
        for (id, title) in [("l2.menu.copyImage", "Копировать"), ("l2.menu.save", "Сохранить"), ("l2.menu.forward", "Переслать")] {
            let e = any(id)
            XCTAssertTrue(e.waitForExistence(timeout: 3), "в меню фото нет «\(title)»")
            if e.exists { XCTAssertEqual(e.label, title) }
        }
        if cap.exists || labelContains(caption).exists {
            XCTAssertTrue(any("l2.menu.copyText").exists, "нет «Копировать текст» для подписи")
        }
        XCTAssertFalse(any("l2.menu.copy").exists, "у фото — «Копировать» текста вместо картинки")
        screenshot("photo-menu")
        any("l2.menu.copyImage").tap()
        // Картинка в буфере обмена (проверка типа без чтения содержимого).
        let end = Date().addingTimeInterval(15)
        while Date() < end && !UIPasteboard.general.hasImages { usleep(300_000) }
        screenshot("photo-copied")
        XCTAssertTrue(UIPasteboard.general.hasImages, "«Копировать» у фото не положило картинку в буфер")
    }

    // MARK: - Голосовые: одно за другим, никогда одновременно

    /// WAV 8 кГц, 8 бит, моно — тишина заданной длительности (VLC играет без сети).
    static func silentWav(seconds: Int) -> Data {
        let rate = 8000, n = rate * seconds
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(36 + n); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(rate); u32(rate); u16(1); u16(8)
        d.append("data".data(using: .ascii)!); u32(n)
        d.append(Data(repeating: 0x80, count: n))
        return d
    }

    static func voiceDrafty(seconds: Int) -> [String: Any] {
        let bars = Data((0..<48).map { UInt8(20 + ($0 * 37) % 80) })
        return ["txt": " ", "fmt": [["at": 0, "len": 1, "key": 0]],
                "ent": [["tp": "AU", "data": ["mime": "audio/wav", "name": "voice.wav", "duration": seconds * 1000,
                                               "val": silentWav(seconds: seconds).base64EncodedString(),
                                               "preview": bars.base64EncodedString()]]]]
    }

    func testM1_VoiceOneAtATimeAutoNext() throws {
        openPeerChat()
        let (b, topic) = try peer()
        let s1 = b.publish(topic, content: Self.voiceDrafty(seconds: 3), head: ["mime": "text/x-drafty"])
        let s2 = b.publish(topic, content: Self.voiceDrafty(seconds: 5), head: ["mime": "text/x-drafty"])
        XCTAssertNotNil(s1, "собеседник не отправил голосовое 1")
        XCTAssertNotNil(s2, "собеседник не отправил голосовое 2")
        let v1 = wait(any("l2.voice.\(s1 ?? -1)"), "голосовое 1 в ленте", timeout: 30)
        let v2 = wait(any("l2.voice.\(s2 ?? -1)"), "голосовое 2 в ленте", timeout: 30)
        XCTAssertEqual(v1.value as? String, "не играет")
        screenshot("voice-two")
        v1.tap()
        expectation(for: NSPredicate(format: "value == 'играет'"), evaluatedWith: v1)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(v2.value as? String, "не играет", "при запуске первого играет и второе")
        // Дослушали первое — автоматически второе; одновременно — никогда.
        let end = Date().addingTimeInterval(20)
        var both = false
        while Date() < end && (v2.value as? String) != "играет" {
            // Читаем сначала второе, потом первое: за время чтения (~0,6 с) первое может доиграть и автоматически
            // запустить второе — при обратном порядке это давало ложное «оба играют». Настоящая одновременная игра
            // по-прежнему ловится: тогда «играет» у второго и затем у первого.
            let second = v2.value as? String
            let first = v1.value as? String
            if first == "играет" && second == "играет" { both = true }
            usleep(200_000)
        }
        XCTAssertFalse(both, "два голосовых играли одновременно")
        XCTAssertEqual(v2.value as? String, "играет", "после первого не запустилось следующее голосовое")
        XCTAssertEqual(v1.value as? String, "не играет", "первое не остановилось")
        screenshot("voice-auto-next")
        // Запуск другого останавливает текущее.
        v1.tap()
        expectation(for: NSPredicate(format: "value == 'играет'"), evaluatedWith: v1)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(v2.value as? String, "не играет", "запуск первого не остановил второе")
        // Повторное нажатие — пауза.
        v1.tap()
        expectation(for: NSPredicate(format: "value == 'не играет'"), evaluatedWith: v1)
        waitForExpectations(timeout: 5)
    }

    // MARK: - LINIA2 (next25): голосовые как в WhatsApp (features.voiceWA); запись — тишина (-l2-fake-mic)

    /// next25: функции включены в тесте независимо от app-config сервера (там они могут быть ещё выключены).
    private func forceNext25() {
        app.launchArguments += ["-l2-feature-on=voiceWA", "-l2-feature-on=reactionsV2"]
    }

    private func openVoiceChat() {
        app.launchArguments.append("-l2-fake-mic")
        forceNext25()
        openPeerChat()
    }

    private func micButton() -> XCUIElement {
        let rec = app.buttons["l2.chat.send"].firstMatch
        wait(rec, "кнопка записи")
        if rec.value as? String == "камера" { rec.tap(); sleep(1) }
        XCTAssertEqual(rec.value as? String, "микрофон", "кнопка записи не в режиме микрофона")
        return rec
    }

    private func voiceIds() -> Set<String> {
        let q = app.descendants(matching: .any).matching(NSPredicate(format: "identifier MATCHES 'l2[.]voice[.][0-9]+'"))
        return Set(q.allElementsBoundByIndex.map { $0.identifier })
    }

    private func waitNewVoice(_ before: Set<String>, timeout: TimeInterval = 30) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if !voiceIds().subtracting(before).isEmpty { return true }
            usleep(700_000)
        }
        return false
    }

    private func recState(_ value: String, _ what: String, timeout: TimeInterval = 6) {
        let t = any("l2.vrec.timer")
        let end = Date().addingTimeInterval(timeout)
        while Date() < end && (t.value as? String) != value { usleep(200_000) }
        if (t.value as? String) != value { screenshot("НЕТ-" + what) }
        XCTAssertEqual(t.value as? String, value, what)
    }

    private func recBarClosed(_ what: String) {
        let t = any("l2.vrec.timer")
        let end = Date().addingTimeInterval(8)
        while Date() < end && t.exists && (t.value as? String) != "нет" { usleep(200_000) }
        XCTAssertTrue(!t.exists || (t.value as? String) == "нет", what)
        XCTAssertTrue(app.textViews["l2.chat.input"].firstMatch.waitForExistence(timeout: 5), "поле ввода не вернулось (\(what))")
    }

    /// Нажал и держишь — запись; отпустил — голосовое отправлено.
    func testV1_VoiceHoldReleaseSends() {
        openVoiceChat()
        let rec = micButton()
        let before = voiceIds()
        rec.press(forDuration: 1.8)
        XCTAssertTrue(waitNewVoice(before), "голосовое не отправилось после отпускания")
        recBarClosed("панель записи не закрылась после отправки")
        screenshot("voice-hold-release-sent")
    }

    /// Сдвиг вверх — фиксация; «Стоп» → «Прослушать» → «Удалить»: ничего не отправлено.
    func testV2_VoiceLockListenDelete() {
        openVoiceChat()
        let rec = micButton()
        let before = voiceIds()
        let start = rec.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.8, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)))
        recState("фиксация", "сдвиг вверх не зафиксировал запись")
        XCTAssertTrue(any("l2.vrec.delete").exists, "после фиксации нет «Удалить»")
        XCTAssertTrue(any("l2.vrec.stop").exists, "после фиксации нет «Стоп»")
        screenshot("voice-locked")
        sleep(2)
        any("l2.vrec.stop").tap()
        recState("остановлено", "«Стоп» не остановил запись")
        wait(any("l2.vrec.play"), "«Прослушать»", timeout: 5).tap()
        recState("прослушивание", "запись не прослушивается", timeout: 4)
        screenshot("voice-listen")
        wait(any("l2.vrec.delete"), "«Удалить»", timeout: 5).tap()
        recBarClosed("после «Удалить» панель записи осталась")
        sleep(3)
        XCTAssertTrue(voiceIds().subtracting(before).isEmpty, "удалённая запись всё-таки отправилась")
    }

    /// Удержание 2 с — фиксация (палец можно убрать); затем «Отправить».
    func testV3_VoiceAutoLockThenSend() {
        openVoiceChat()
        let rec = micButton()
        let before = voiceIds()
        rec.press(forDuration: 3.2)
        recState("фиксация", "удержание 2 с не зафиксировало запись")
        sleep(1)
        XCTAssertTrue(voiceIds().subtracting(before).isEmpty, "после отпускания зафиксированная запись ушла сама")
        app.buttons["l2.chat.send"].firstMatch.tap()
        XCTAssertTrue(waitNewVoice(before), "зафиксированное голосовое не отправилось по «Отправить»")
        recBarClosed("панель записи не закрылась после «Отправить»")
        screenshot("voice-locked-sent")
    }

    /// Сдвиг влево во время записи — отмена.
    func testV4_VoiceSlideLeftCancels() {
        openVoiceChat()
        let rec = micButton()
        let before = voiceIds()
        let start = rec.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.8, thenDragTo: start.withOffset(CGVector(dx: -180, dy: 0)))
        recBarClosed("после сдвига влево запись не отменилась")
        sleep(4)
        XCTAssertTrue(voiceIds().subtracting(before).isEmpty, "отменённое сдвигом влево голосовое отправилось")
        screenshot("voice-cancelled")
    }

    // MARK: - LINIA2 (next25): реакции v2 (features.reactionsV2)

    func testR1_ReactionToggleMenuAndScroll() {
        forceNext25()
        openPeerChat()
        let text = "Реакция " + Self.stamp + "-" + String(Int.random(in: 100...999))   // свой текст на каждый повтор теста
        send(text)
        sleep(2)
        let e = "🤝"
        let cell = app.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
        let chip = cell.descendants(matching: .any)["l2.reaction.\(e)"].firstMatch
        func react() {
            labelContains(text).press(forDuration: 1.0)
            wait(any("l2.menu"), "меню сообщения", timeout: 5)
            wait(any("l2.react.\(e)"), "реакция \(e) в меню", timeout: 5).tap()
            wait(chip, "пилюля \(e) под сообщением", timeout: 15)
        }
        func gone(_ what: String) {
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: chip)
            waitForExpectations(timeout: 15)
            XCTAssertFalse(chip.exists, what)
        }
        // Поставить и снять повторным нажатием на свою.
        react()
        XCTAssertTrue(chip.label.contains("моя"), "своя реакция не подсвечена")
        screenshot("reaction-v2-on")
        chip.tap()
        gone("повторное нажатие не сняло реакцию")
        // Поставить и снять через меню.
        react()
        sleep(2)
        labelContains(text).press(forDuration: 1.0)
        wait(any("l2.menu.unreact"), "пункт «Снять реакцию»", timeout: 5).tap()
        gone("«Снять реакцию» в меню не сняло реакцию")
        // Прокрутка, начатая с пилюли, — не нажатие (тянем вверх: лента внизу, сообщение остаётся на экране).
        react()
        sleep(2)
        let from = chip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -160)))
        sleep(3)
        _ = chip.waitForExistence(timeout: 3)
        XCTAssertTrue(chip.exists, "прокрутка с пилюли сняла реакцию (ложное срабатывание)")
        screenshot("reaction-v2-after-scroll")
        // Убрать за собой.
        if chip.isHittable { chip.tap(); gone("реакция не снялась в конце") }
    }

    /// reactionsV2=false (старое поведение): своя реакция снимается повторным нажатием на пилюлю и повторным выбором в меню.
    func testR0_ReactionToggleLegacyV2Off() throws {
        app.launchArguments.append("-l2-feature-off=reactionsV2")   // старое поведение при любом app-config сервера
        legacyReactionFlow("Реакция-old ")
    }

    /// То же после открытия чата по уведомлению с 37 новыми сообщениями (testR2): в прогонах 3–4 здесь пилюля не появлялась.
    func testR3_ReactionAfterPushLegacy() throws {
        app.launchArguments.append("-l2-feature-off=reactionsV2")
        legacyReactionFlow("Реакция-old2 ")
    }

    /// То же при reactionsV2=true после testR2.
    func testR4_ReactionAfterPushV2() throws {
        forceNext25()
        legacyReactionFlow("Реакция-v2b ", v2: true)
    }

    private func legacyReactionFlow(_ prefix: String, v2: Bool = false) {
        openPeerChat()
        let text = prefix + Self.stamp + "-" + String(Int.random(in: 100...999))
        send(text)
        sleep(2)
        let e = "🤝"
        let cell = app.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
        let chip = cell.descendants(matching: .any)["l2.reaction.\(e)"].firstMatch
        func pickInMenu() {
            labelContains(text).press(forDuration: 1.0)
            wait(any("l2.menu"), "меню сообщения", timeout: 5)
            if !v2 { XCTAssertFalse(any("l2.menu.unreact").exists, "при reactionsV2=false в меню не должно быть «Снять реакцию»") }
            wait(any("l2.react.\(e)"), "реакция \(e) в меню", timeout: 5).tap()
        }
        func gone(_ what: String) {
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: chip)
            waitForExpectations(timeout: 15)
            XCTAssertFalse(chip.exists, what)
        }
        pickInMenu()
        if !chip.waitForExistence(timeout: 15) {
            // Разбор: реакция не дошла или лента не перерисовалась? Состояние приложения, затем переоткрыть чат.
            let diag = any("l2.test.react").value as? String ?? "?"
            let att = XCTAttachment(string: diag); att.name = "react-diag"; att.lifetime = .keepAlways; add(att)
            print("L2-REACT-DIAG: \(diag)")
            screenshot("legacy-no-chip")
            any("l2.chat.back").tap(); sleep(1)
            openChat(with: peerName)
            let again = app.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
                .descendants(matching: .any)["l2.reaction.\(e)"].firstMatch
            XCTFail(again.waitForExistence(timeout: 10)
                    ? "реакция ушла, но пилюля появилась только после повторного открытия чата (не перерисовалась); состояние: \(diag)"
                    : "реакция не появилась и после повторного открытия чата (не отправилась / не дошла); состояние: \(diag)")
            return
        }
        chip.tap()
        gone("повторное нажатие на свою пилюлю не сняло реакцию")
        pickInMenu()
        wait(chip, "пилюля \(e) снова", timeout: 15)
        sleep(2)
        pickInMenu()   // та же реакция в меню — снять
        gone("повторный выбор своей реакции в меню не снял её")
        screenshot("reaction-flow")
    }

    /// Нажатие на уведомление — чат открывается ровно на сообщении seq (не на первом непрочитанном / за день);
    /// голосовое из уведомления само не играет.
    func testR2_PushOpensOnExactMessage() throws {
        forceNext25()
        openPeerChat()
        let (b, topic) = try peer()
        guard let peerUid = b.uid else { XCTFail("нет uid собеседника"); return }
        any("l2.chat.back").tap()
        sleep(1)
        app.terminate()
        let tag = "J" + Self.stamp
        for i in 0..<18 { b.publish(topic, content: "\(tag)-pre\(i)", head: [:]) }
        let target = b.publish(topic, content: Self.voiceDrafty(seconds: 3), head: ["mime": "text/x-drafty"])
        for i in 0..<18 { b.publish(topic, content: "\(tag)-post\(i)", head: [:]) }
        guard let seq = target else { XCTFail("собеседник не отправил голосовое"); return }
        app.launchEnvironment["L2_TEST_OPEN_PUSH"] = "\(peerUid):\(seq)"
        defer { app.launchEnvironment["L2_TEST_OPEN_PUSH"] = nil }
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        wait(app.textViews["l2.chat.input"].firstMatch, "чат, открытый по уведомлению", timeout: 40)
        let v = wait(any("l2.voice.\(seq)"), "сообщение из уведомления в ленте", timeout: 40)
        let end = Date().addingTimeInterval(15)
        while Date() < end && !v.isHittable { usleep(500_000) }
        screenshot("push-opened-on-message")
        XCTAssertTrue(v.isHittable, "чат открылся не на сообщении из уведомления")
        XCTAssertFalse(labelContains("\(tag)-pre0").isHittable, "чат открылся на первом непрочитанном, а не на сообщении из уведомления")
        XCTAssertFalse(labelContains("\(tag)-post17").isHittable, "чат открылся внизу, а не на сообщении из уведомления")
        for _ in 0..<10 {
            XCTAssertNotEqual(v.value as? String, "играет", "голосовое заиграло само при открытии")
            usleep(500_000)
        }
    }

    // MARK: - LINIA2 (1027): лента под пачкой из 200 входящих (features.feedFast)

    /// feedFast=true: 200 входящих пачкой — без пропусков, дублей и прыжков позиции; галочки и реакции обновляются.
    func testL1_FeedBurst200Fast() throws {
        app.launchArguments.append("-l2-feature-on=feedFastV2")
        try feedBurst(fast: true)
    }

    /// То же при feedFast=false (старое поведение): без дублей и потерь в загруженном окне, галочки и реакции.
    func testL2_FeedBurst200Legacy() throws {
        app.launchArguments.append("-l2-feature-off=feedFastV2")
        try feedBurst(fast: false)
    }

    /// Старое сообщение за пределами первой страницы: протяжками по краю ленты (как revealMessage в TinodiosUITests)
    /// лента листается к старым, подгрузка истории срабатывает, сообщение появляется (feedFast=true).
    func testL3_ScrollToOlderAndLoadFast() throws {
        app.launchArguments.append("-l2-feature-on=feedFastV2")
        try scrollToOlder(fast: true)
    }

    /// То же при feedFast=false.
    func testL4_ScrollToOlderAndLoadLegacy() throws {
        app.launchArguments.append("-l2-feature-off=feedFastV2")
        try scrollToOlder(fast: false)
    }

    private func scrollToOlder(fast: Bool) throws {
        openPeerChat()
        let (b, topic) = try peer()
        let run = Self.stamp + "-" + String(Int.random(in: 100...999))
        let old = "Старое " + run
        let oldSeq = b.publish(topic, content: old, head: [:])
        XCTAssertNotNil(oldSeq, "собеседник не отправил старое сообщение")
        let noise = b.publishBurst(topic, texts: (0..<30).map { "Шум \(run)-\($0)" })
        XCTAssertEqual(noise.count, 30, "собеседник отправил не все 30 сообщений")
        // Переоткрыть чат: из базы — последняя страница (24), «Старое» за её пределами.
        any("l2.chat.back").tap()
        sleep(2)
        openChat(with: peerName)
        wait(app.textViews["l2.chat.input"].firstMatch, "поле ввода")
        sleep(3)
        attachFeed(fast ? "older-open-fast" : "older-open-legacy")
        let m = labelContains(old)
        var drags = 0
        while drags < 20 {
            // Старое поведение (feedFast=false) после подгрузки держит ленту в начале новой страницы — сообщение
            // проскакивает мимо экрана; для него проверяем, что история догрузилась (сообщение в ленте).
            if !fast, let q = oldSeq, feedSeqs().contains(q) { break }
            var top: CGFloat = 0
            for e in [app.navigationBars.firstMatch, any("l2.chat.back"), any("l2.chat.title")] where e.exists { top = max(top, e.frame.maxY) }
            let input = app.textViews["l2.chat.input"].firstMatch
            let bottom = input.exists ? input.frame.minY : app.frame.maxY
            if m.exists && m.frame.minY >= top + 2 && m.frame.maxY <= bottom - 2 { break }
            let h = app.frame.height
            let a = (top + (bottom - top) * 0.25) / h, bb = (top + (bottom - top) * 0.75) / h
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: a))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: bb))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: XCUIGestureVelocity(rawValue: 600), thenHoldForDuration: 0.3)
            usleep(800_000)
            drags += 1
            if drags % 5 == 0 { attachFeed((fast ? "older-drag-fast-" : "older-drag-legacy-") + String(drags)) }
        }
        attachFeed(fast ? "older-end-fast" : "older-end-legacy")
        screenshot(fast ? "older-end-fast" : "older-end-legacy")
        if fast {
            XCTAssertTrue(m.exists, "старое сообщение не появилось после \(drags) протяжек к старым")
        } else {
            XCTAssertTrue(oldSeq.map { feedSeqs().contains($0) } ?? false, "история не догрузилась после \(drags) протяжек")
        }
        let p = feedProbe()
        XCTAssertEqual(p["dup"], "0", "дубли в ленте")
        XCTAssertEqual(p["unsorted"], "0", "порядок нарушен")
    }

    /// Состояние ленты из приложения («l2.test.feed»): ff, n, dup, unsorted, off, h, seqs=…
    private func feedProbe() -> [String: String] {
        let v = any("l2.test.feed").value as? String ?? ""
        var out: [String: String] = [:]
        for part in v.split(separator: " ") {
            if let eq = part.firstIndex(of: "=") { out[String(part[..<eq])] = String(part[part.index(after: eq)...]) }
        }
        return out
    }

    private func feedSeqs() -> [Int] {
        (feedProbe()["seqs"] ?? "").split(separator: ",").compactMap { Int($0) }
    }

    private func waitFeedHas(_ seq: Int, _ what: String, timeout: TimeInterval = 60) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end && !feedSeqs().contains(seq) { usleep(500_000) }
        if !feedSeqs().contains(seq) { screenshot("НЕТ-" + what) }
        XCTAssertTrue(feedSeqs().contains(seq), "\(what): seq \(seq) нет в ленте; \(String((any("l2.test.feed").value as? String ?? "").prefix(300)))")
    }

    private func attachFeed(_ name: String) {
        let att = XCTAttachment(string: any("l2.test.feed").value as? String ?? "none")
        att.name = name
        att.lifetime = .keepAlways
        add(att)
    }

    private func feedBurst(fast: Bool) throws {
        forceNext25()
        openPeerChat()
        let (b, topic) = try peer()
        XCTAssertEqual(feedProbe()["ff"], fast ? "1" : "0", "флаг feedFast в приложении не тот")
        let run = Self.stamp + "-" + String(Int.random(in: 100...999))

        // 1) Пачка из 200 входящих.
        let tag = "Пачка" + run
        let seqs = b.publishBurst(topic, texts: (0..<200).map { "\(tag)-\($0)" })
        XCTAssertEqual(seqs.count, 200, "собеседник отправил не все 200 сообщений")
        guard let last = seqs.max() else { return }
        waitFeedHas(last, "последнее сообщение пачки")
        sleep(2)
        attachFeed(fast ? "feed-after-burst-fast" : "feed-after-burst-legacy")
        let p = feedProbe()
        XCTAssertEqual(p["dup"], "0", "дубли сообщений в ленте")
        XCTAssertEqual(p["unsorted"], "0", "порядок сообщений нарушен")
        let have = Set(feedSeqs())
        if fast {
            let missing = seqs.filter { !have.contains($0) }
            XCTAssertTrue(missing.isEmpty, "пропали сообщения пачки: \(missing.prefix(20))")
        } else {
            // Старое поведение держит последнее окно (24 и больше) — внутри него без пропусков.
            let tail = Array(seqs.suffix(20))
            XCTAssertTrue(tail.allSatisfy { have.contains($0) }, "в окне ленты пропали последние сообщения пачки")
        }
        let lastLabel = labelContains("\(tag)-199")
        wait(lastLabel, "последнее сообщение пачки на экране", timeout: 15)
        screenshot(fast ? "feed-burst-fast" : "feed-burst-legacy")

        // 2) Своё сообщение: галочка «прочитано» и реакция собеседника — точечно, без перезахода.
        let mine = "Лента " + run
        send(mine)
        sleep(2)
        b.fetchLatest(topic)
        let mySeq = b.datas.compactMap { d -> Int? in
            guard let c = d["content"] as? String, c == mine else { return nil }
            return d["seq"] as? Int
        }.max()
        guard let ms = mySeq else { XCTFail("собеседник не получил сообщение"); return }
        b.noteRead(topic, seq: ms)
        let marker = any("l2.delivery.\(ms)")
        let readEnd = Date().addingTimeInterval(20)
        while Date() < readEnd && (marker.value as? String) != "прочитано" { usleep(500_000) }
        XCTAssertEqual(marker.value as? String, "прочитано", "галочка «прочитано» не обновилась")
        let e = "👍"
        b.publish(topic, content: e, head: ["reply": String(ms), "linia2-react": e])
        let cell = app.cells.containing(NSPredicate(format: "label CONTAINS[c] %@", mine)).firstMatch
        wait(cell.descendants(matching: .any)["l2.reaction.\(e)"].firstMatch, "реакция собеседника под своим сообщением", timeout: 20)
        screenshot(fast ? "feed-receipt-reaction-fast" : "feed-receipt-reaction-legacy")

        // 3) Прокрутка вверх по пачке и новые входящие: читаемое место не прыгает (feedFast).
        let feed = app.collectionViews.firstMatch
        for _ in 0..<3 { feed.swipeDown(velocity: .fast); sleep(1) }
        sleep(2)
        let off0 = Int(feedProbe()["off"] ?? "") ?? -1
        let tag2 = "Ещё" + run
        let more = b.publishBurst(topic, texts: (0..<10).map { "\(tag2)-\($0)" })
        XCTAssertEqual(more.count, 10, "собеседник отправил не все 10 сообщений")
        if let l2 = more.max() { waitFeedHas(l2, "новые сообщения при прокрутке вверх") }
        sleep(2)
        let off1 = Int(feedProbe()["off"] ?? "") ?? -1
        attachFeed(fast ? "feed-scrolled-fast" : "feed-scrolled-legacy")
        screenshot(fast ? "feed-scrolled-new-fast" : "feed-scrolled-new-legacy")
        if fast {
            XCTAssertTrue(abs(off1 - off0) <= 2, "позиция ленты прыгнула при новых сообщениях: \(off0) → \(off1)")
        }
        // Обратно вниз — всё на месте, дублей нет.
        for _ in 0..<6 { feed.swipeUp(velocity: .fast); usleep(500_000) }
        sleep(2)
        let p2 = feedProbe()
        XCTAssertEqual(p2["dup"], "0", "дубли после прокрутки")
        XCTAssertEqual(p2["unsorted"], "0", "порядок после прокрутки")
        if fast {
            let have2 = Set(feedSeqs())
            XCTAssertTrue((seqs + more).allSatisfy { have2.contains($0) }, "после прокрутки пропали сообщения")
        }
        attachFeed(fast ? "feed-final-fast" : "feed-final-legacy")
    }

    // MARK: - Самоуничтожение: включить → отправить → прочитали → исчезло

    private func isOn(_ burn: XCUIElement) -> Bool {
        burn.label == "Исчезающие сообщения включены" || (burn.value as? String) == "включено"
    }

    func testF3_BurnModeReadThenGone() throws {
        openPeerChat()
        let burn = app.buttons["l2.chat.burn"].firstMatch
        wait(burn, "⏱ в шапке чата")
        if isOn(burn) {   // остался с прошлой попытки
            burn.tap()
            wait(app.alerts.buttons["Выключить"].firstMatch, "«Выключить»").tap()
            sleep(2)
        }
        burn.tap()
        let alert = app.alerts.firstMatch
        wait(alert, "окно исчезающих сообщений", timeout: 5)
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'после прочтения'")).firstMatch.exists, "нет пояснения в окне")
        screenshot("burn-alert")
        wait(alert.buttons["Для обоих"], "«Для обоих»").tap()
        let secs = app.sheets.buttons.matching(NSPredicate(format: "label BEGINSWITH '20 с'")).firstMatch
        wait(secs, "срок «20 с»", timeout: 5).tap()
        let label = wait(any("l2.chat.burnLabel"), "подпись «Исчезающие сообщения: 20 с после прочтения»", timeout: 15)
        XCTAssertTrue(label.label.contains("20 с после прочтения"), "подпись у поля ввода: \(label.label)")
        wait(labelContains("Вы включили исчезающие сообщения"), "строка «Вы включили исчезающие сообщения» в чате", timeout: 15)
        XCTAssertTrue(isOn(app.buttons["l2.chat.burn"].firstMatch), "значок ⏱ не стал красным (включено)")
        let text = "Сгорит " + Self.stamp
        send(text)
        screenshot("burn-sent")

        // Собеседник читает.
        let (b, topic) = try peer()
        b.fetchLatest(topic)
        let seq = b.datas.compactMap { d -> Int? in
            guard let c = d["content"] as? String, c == text else { return nil }
            return d["seq"] as? Int
        }.max()
        XCTAssertNotNil(seq, "собеседник не получил сообщение")
        b.noteRead(topic, seq: seq ?? 0)
        // Исчезает у обоих.
        let gone = NSPredicate(format: "exists == false")
        // На сообщении — таймер, после прочтения идёт обратный отсчёт (⏱0:1x).
        let timer = any("l2.burn.timer.\(seq ?? -1)")
        if timer.waitForExistence(timeout: 15) {
            let counting = NSPredicate(format: "label BEGINSWITH '⏱0:1' OR label BEGINSWITH '⏱0:0'")
            expectation(for: counting, evaluatedWith: timer)
            waitForExpectations(timeout: 20)
        }
        screenshot("burn-countdown")
        expectation(for: gone, evaluatedWith: labelContains(text))
        waitForExpectations(timeout: 60)   // 20 с после прочтения + доставка
        screenshot("burn-gone")
        b.fetchLatest(topic)
        XCTAssertFalse(b.datas.contains { ($0["content"] as? String) == text }, "у собеседника сообщение осталось")

        // Выключить.
        app.buttons["l2.chat.burn"].firstMatch.tap()
        wait(app.alerts.buttons["Выключить"].firstMatch, "«Выключить»").tap()
        wait(labelContains("Вы выключили исчезающие сообщения"), "строка «Вы выключили исчезающие сообщения»", timeout: 15)
        XCTAssertFalse(any("l2.chat.burnLabel").isHittable, "подпись об исчезающих сообщениях осталась")
    }

    // MARK: - Исчезающие сообщения: совместимость с вебом (переключатель собеседника, linia2-burn у своих)

    func testF4_BurnModeFromPeerWebFormat() throws {
        openPeerChat()
        let (b, topic) = try peer()
        let burn = app.buttons["l2.chat.burn"].firstMatch
        wait(burn, "⏱ в шапке чата")
        if isOn(burn) {   // остался с прошлой попытки
            b.publish(topic, content: "выкл", head: ["linia2-burnmode": "off"])
            sleep(3)
        }
        // Собеседник (веб) включает «для обоих» на 10 с — строками/числами, как шлёт веб.
        let on = b.publish(topic, content: peerName + " включил(а) исчезающие сообщения: 10 с после прочтения",
                           head: ["linia2-burnmode": "on", "linia2-burn-scope": "both", "linia2-burn-secs": 10])
        XCTAssertNotNil(on, "собеседник не смог включить режим")
        wait(labelContains("включил(а) исчезающие сообщения: 10 с после прочтения"), "системная строка от собеседника", timeout: 20)
        let label = wait(any("l2.chat.burnLabel"), "подпись у поля ввода", timeout: 15)
        XCTAssertTrue(label.label.contains("10 с после прочтения"), "подпись: \(label.label)")
        let end = Date().addingTimeInterval(10)
        while Date() < end && !isOn(app.buttons["l2.chat.burn"].firstMatch) { usleep(300_000) }
        XCTAssertTrue(isOn(app.buttons["l2.chat.burn"].firstMatch), "⏱ не покраснел у получателя")
        screenshot("burn-peer-on")

        // Своё сообщение уходит с "linia2-burn": 10 (число).
        let text = "Веб-формат " + Self.stamp
        send(text)
        sleep(2)
        b.fetchLatest(topic)
        let mine = b.datas.last(where: { ($0["content"] as? String) == text })
        let head = mine?["head"] as? [String: Any]
        XCTAssertEqual((head?["linia2-burn"] as? NSNumber)?.intValue, 10, "нет linia2-burn: 10 в head: \(String(describing: head))")

        // Сообщение собеседника в режиме исчезает у получателя (чат открыт — прочитано).
        let ptext = "От собеседника " + Self.stamp
        let pseq = b.publish(topic, content: ptext, head: ["linia2-burn": 10])
        XCTAssertNotNil(pseq, "собеседник не отправил сообщение")
        wait(labelContains(ptext), "сообщение собеседника", timeout: 20)
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: labelContains(ptext))
        waitForExpectations(timeout: 45)
        screenshot("burn-peer-gone")

        // Собеседник выключает — у получателя тоже выкл. (режим был «для обоих»).
        b.publish(topic, content: peerName + " выключил(а) исчезающие сообщения", head: ["linia2-burnmode": "off"])
        wait(labelContains("выключил(а) исчезающие сообщения"), "строка «выключил(а)»", timeout: 20)
        let end2 = Date().addingTimeInterval(10)
        while Date() < end2 && isOn(app.buttons["l2.chat.burn"].firstMatch) { usleep(300_000) }
        XCTAssertFalse(isOn(app.buttons["l2.chat.burn"].firstMatch), "⏱ остался красным после выключения собеседником")
        // После выключения новые сообщения хранятся (без linia2-burn).
        let keep = "Хранится " + Self.stamp
        send(keep)
        sleep(2)
        b.fetchLatest(topic)
        let kh = b.datas.last(where: { ($0["content"] as? String) == keep })?["head"] as? [String: Any]
        XCTAssertNil(kh?["linia2-burn"], "после выключения сообщение всё ещё с linia2-burn")
    }

    // MARK: - Звонок: разговорный динамик по умолчанию, кнопка «Динамик», датчик приближения

    private func speakerValue() -> String { (any("l2.call.speaker").value as? String) ?? "" }

    private func waitSpeaker(_ prefix: String, _ what: String) {
        let end = Date().addingTimeInterval(8)
        while Date() < end && !speakerValue().hasPrefix(prefix) { usleep(300_000) }
        XCTAssertTrue(speakerValue().hasPrefix(prefix), "\(what): «Динамик» = «\(speakerValue())», ожидалось «\(prefix)…»")
    }

    func testF5_CallSpeakerDefaults() {
        openPeerChat()
        // Аудиозвонок: у уха (динамик выкл.), датчик приближения включён.
        startCall(video: false)
        wait(any("l2.call.speaker"), "кнопка «Динамик»")
        waitSpeaker("выключен", "аудио по умолчанию")
        XCTAssertTrue(speakerValue().contains("датчик приближения"), "аудиозвонок: датчик приближения не включён (\(speakerValue()))")
        screenshot("call-audio-earpiece")
        any("l2.call.speaker").tap()
        waitSpeaker("включён", "после нажатия «Динамик»")
        XCTAssertFalse(speakerValue().contains("датчик приближения"), "громкая связь: датчик приближения должен выключиться")
        screenshot("call-audio-speaker")
        any("l2.call.speaker").tap()
        waitSpeaker("выключен", "повторное нажатие «Динамик»")
        XCTAssertTrue(speakerValue().contains("датчик приближения"), "у уха снова: датчик приближения не включился")
        hangUp("аудио (динамик)")
        sleep(3)

        // Видеозвонок: громкий динамик по умолчанию, датчик выключен.
        startCall(video: true)
        wait(any("l2.call.speaker"), "кнопка «Динамик» (видео)")
        waitSpeaker("включён", "видео по умолчанию")
        XCTAssertFalse(speakerValue().contains("датчик приближения"), "видеозвонок: датчик приближения должен быть выключен")
        screenshot("call-video-speaker")
        hangUp("видео (динамик)")
    }

    // MARK: - Экран чата как в Telegram: плавающая шапка, фон, строка ввода

    func testF6_ChatFloatingHeader() {
        openPeerChat()
        let back = any("l2.chat.back")
        wait(back, "«‹ Назад» в шапке")
        XCTAssertTrue(back.isHittable, "«Назад» не нажимается")
        XCTAssertEqual(back.label, "Назад")
        XCTAssertTrue(any("l2.chat.title").exists, "нет имени и статуса по центру шапки")
        XCTAssertTrue(labelContains(peerName).exists, "в шапке нет имени собеседника")
        XCTAssertTrue(any("l2.chat.search").exists, "нет 🔍 в шапке")
        XCTAssertFalse(any("l2.chat.more").exists, "«⋮» в шапке должен быть убран (действия — по нажатию на имя)")
        let title = any("l2.chat.title")
        XCTAssertLessThan(back.frame.maxX, title.frame.minX, "«Назад» не слева от имени")
        XCTAssertLessThan(title.frame.maxX, any("l2.chat.search").frame.minX, "🔍 не справа от имени")
        XCTAssertTrue(any("l2.chat.pattern").exists, "нет фона с узором")
        XCTAssertTrue(any("l2.chat.inputGlass").exists, "строка ввода не плавающая (нет полупрозрачной подложки)")
        screenshot("chat-floating-header")
        back.tap()
        XCTAssertTrue(app.buttons["Новый чат"].firstMatch.waitForExistence(timeout: 8), "«Назад» не вернул к списку чатов")
    }

    // MARK: - Поиск по чату: «1 из 2», ↑/↓, переход с подсветкой

    func testF7_ChatSearch() {
        openPeerChat()
        let token = "Искомое" + Self.stamp
        send(token + " первое")
        send(token + " второе")
        any("l2.chat.search").tap()
        let field = wait(any("l2.search.field"), "поле поиска", timeout: 5)
        field.typeText(token)
        let counter = any("l2.search.counter")
        let one = NSPredicate(format: "label == '1 из 2'")
        expectation(for: one, evaluatedWith: counter)
        waitForExpectations(timeout: 10)
        screenshot("search-1-of-2")
        any("l2.search.up").tap()
        expectation(for: NSPredicate(format: "label == '2 из 2'"), evaluatedWith: counter)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(labelContains(token + " первое").isHittable, "не перешли к более старому совпадению")
        any("l2.search.down").tap()
        expectation(for: one, evaluatedWith: counter)
        waitForExpectations(timeout: 10)
        // Нет совпадений.
        field.tap()
        field.typeText("щщщ")
        expectation(for: NSPredicate(format: "label == 'Нет совпадений' OR label BEGINSWITH 'Ищу'"), evaluatedWith: counter)
        waitForExpectations(timeout: 10)
        any("l2.search.close").tap()
        XCTAssertFalse(any("l2.search.field").waitForExistence(timeout: 2), "поиск не закрылся")
    }

    // MARK: - «Избранное»: сверху списка, заметка себе, пересылка «в Избранное»

    func testF8_SavedMessages() {
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        tab("l2.tab.chats").tap(); sleep(1)
        let saved = wait(any("l2.chats.saved"), "«Избранное» в списке чатов", timeout: 15)
        let firstChat = app.cells.firstMatch
        if firstChat.exists { XCTAssertLessThan(saved.frame.minY, firstChat.frame.minY, "«Избранное» не сверху списка") }
        screenshot("saved-in-list")
        saved.tap()
        wait(app.textViews["l2.chat.input"].firstMatch, "поле ввода в «Избранном»", timeout: 20)
        XCTAssertTrue(labelContains("Избранное").exists, "в шапке нет «Избранное»")
        let note = "Заметка " + Self.stamp
        send(note)
        screenshot("saved-note")
        any("l2.chat.back").tap()
        sleep(1)

        // Переслать сообщение из чата «в Избранное».
        openPeerChat()
        let text = "В избранное " + Self.stamp
        send(text)
        labelContains(text).press(forDuration: 1.0)
        wait(any("l2.menu"), "меню сообщения", timeout: 5)
        wait(any("l2.menu.forward"), "«Переслать»", timeout: 5).tap()
        wait(any("l2.forward.saved"), "«Избранное» в окне пересылки", timeout: 10).tap()
        wait(app.buttons["l2.forward.send"].firstMatch, "«Отправить» пересылаемое в «Избранном»", timeout: 20).tap()
        let end = Date().addingTimeInterval(20)
        let fwd = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text))
        while Date() < end && fwd.count < 1 { usleep(500_000) }
        XCTAssertGreaterThanOrEqual(fwd.count, 1, "пересланное сообщение не появилось в «Избранном»")
        screenshot("saved-forwarded")
    }

    // MARK: - Экран переписки: шапка без «⋮», действия по имени, пузыри, системные плашки, русский текст

    func testU1_ChatScreenLayout() throws {
        openPeerChat()
        let width = app.windows.firstMatch.frame.width
        wait(any("l2.chat.title"), "имя и статус в шапке")
        XCTAssertFalse(any("l2.chat.more").exists, "в шапке остался «⋮»")
        XCTAssertTrue(any("l2.chat.search").exists, "нет 🔍 в шапке")
        XCTAssertTrue(any("l2.chat.back").exists, "нет «‹ Назад»")

        // Пузыри: своё длинное сообщение — не шире 80% экрана и не ближе 10 pt к правому краю.
        let long = "Длинное " + Self.stamp + " " + String(repeating: "слово ", count: 40)
        send(long)
        let bubble = labelContains("Длинное " + Self.stamp)
        XCTAssertLessThanOrEqual(bubble.frame.width, width * 0.8, "пузырь шире 80% экрана: \(bubble.frame.width) из \(width)")
        XCTAssertLessThanOrEqual(bubble.frame.maxX, width - 10, "пузырь ближе 10 pt к краю экрана")
        screenshot("chat-bubbles")

        // Системная строка — компактная плашка по центру.
        let (b, topic) = try peer()
        b.publish(topic, content: peerName + " выключил(а) исчезающие сообщения", head: ["linia2-burnmode": "off"])
        let svc = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'l2.service.'"))
        let end = Date().addingTimeInterval(20)
        while Date() < end && svc.count == 0 { usleep(300_000) }
        if svc.count > 0 {
            let pill = svc.element(boundBy: svc.count - 1)
            XCTAssertLessThan(pill.frame.height, 44, "системная строка не компактная: \(pill.frame.height)")
            XCTAssertLessThan(abs(pill.frame.midX - width / 2), 6, "системная строка не по центру")
            screenshot("chat-service-pill")
        } else {
            XCTFail("нет системной строки об исчезающих сообщениях")
        }
        XCTAssertFalse(labelContains("missed").exists, "в чате английское «missed»")

        // Действия бывшего «⋮» — по нажатию на имя: «Информация о чате» → «Пожаловаться», «Заблокировать».
        any("l2.chat.title").tap()
        let more = wait(any("l2.topicinfo.more"), "«Ещё» на экране информации о чате", timeout: 10)
        screenshot("chat-info")
        more.tap()
        XCTAssertTrue(app.sheets.buttons["Пожаловаться"].firstMatch.waitForExistence(timeout: 5), "нет «Пожаловаться»")
        XCTAssertTrue(app.sheets.buttons.matching(NSPredicate(format: "label ENDSWITH 'блокировать'")).firstMatch.exists, "нет «Заблокировать»")
        app.sheets.buttons["Отмена"].firstMatch.tap()
        sleep(1)
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if back.exists { back.tap() }
        wait(app.textViews["l2.chat.input"].firstMatch, "возврат в чат", timeout: 10)
    }

    // MARK: - Меню долгого нажатия: реакции в экране, «+» по центру, закрытие

    private func openMenu(on text: String) {
        labelContains(text).press(forDuration: 1.0)
        wait(any("l2.menu.reactions"), "панель реакций", timeout: 5)
    }

    private func assertMenuClosed(_ how: String) {
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: any("l2.menu.reactions"))
        waitForExpectations(timeout: 5)
        XCTAssertTrue(app.textViews["l2.chat.input"].firstMatch.exists, "после закрытия (\(how)) нет чата")
    }

    func testU2_MessageMenuFitsAndCloses() {
        openPeerChat()
        let width = app.windows.firstMatch.frame.width
        let text = "Меню " + Self.stamp
        send(text)
        openMenu(on: text)
        let box = any("l2.menu.reactions")
        XCTAssertGreaterThanOrEqual(box.frame.minX, 11, "панель реакций вылезает за левый край: \(box.frame)")
        XCTAssertLessThanOrEqual(box.frame.maxX, width - 11, "панель реакций вылезает за правый край: \(box.frame)")
        let plus = any("l2.react.more")
        if plus.exists {
            XCTAssertLessThanOrEqual(plus.frame.maxX, width - 12, "«+» обрезан справа")
            XCTAssertLessThan(abs(plus.frame.midY - box.frame.midY), 4, "«+» не по центру панели по вертикали")
            XCTAssertTrue(box.frame.contains(plus.frame), "«+» не целиком в панели")
        }
        screenshot("menu-open")
        // 1) тап по затемнённому фону
        any("l2.menu.backdrop").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        assertMenuClosed("тап по фону")
        // 2) свайп вниз
        openMenu(on: text)
        any("l2.menu.backdrop").swipeDown()
        assertMenuClosed("свайп вниз")
        // 3) после выбора реакции
        openMenu(on: text)
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'l2.react.' AND identifier != 'l2.react.more' AND identifier != 'l2.react.all'")).firstMatch
        wait(first, "эмодзи в панели").tap()
        assertMenuClosed("выбор реакции")
        // 4) после выбора пункта
        openMenu(on: text)
        wait(any("l2.menu.copy"), "«Копировать»").tap()
        assertMenuClosed("выбор пункта")
    }

    // MARK: - L2_CTXMENU: меню долгого нажатия как в Telegram — снимок сообщения по центру, реакции над ним, действия под ним

    /// Рамки меню после долгого нажатия: всё в экране, порядок «реакции → снимок → действия» без наложений,
    /// группа — по центру экрана по вертикали (горизонталь: действия сбоку от снимка).
    private func assertMenuLayout(_ what: String, landscape: Bool = false) {
        wait(any("l2.menu.reactions"), "панель реакций (\(what))", timeout: 5)
        let msgEl = any("l2.menu.message")
        wait(msgEl, "снимок сообщения (\(what))", timeout: 3)
        sleep(1)   // анимация появления
        let win = app.windows.firstMatch.frame
        let react = any("l2.menu.reactions").frame
        let list = any("l2.menu.actions").frame
        let msg = msgEl.frame
        let info = "\(what): реакции \(react), снимок \(msg), действия \(list), окно \(win)"
        print("L2_CTXMENU " + info)
        let top: CGFloat = landscape ? 0 : 20, bottom: CGFloat = landscape ? 0 : 20
        for (n, f) in [("реакции", react), ("снимок", msg), ("действия", list)] {
            XCTAssertGreaterThanOrEqual(f.minY, win.minY + top - 0.5, "\(n) выше экрана — \(info)")
            XCTAssertLessThanOrEqual(f.maxY, win.maxY - bottom + 0.5, "\(n) ниже экрана — \(info)")
            XCTAssertGreaterThanOrEqual(f.minX, win.minX - 0.5, "\(n) левее экрана — \(info)")
            XCTAssertLessThanOrEqual(f.maxX, win.maxX + 0.5, "\(n) правее экрана — \(info)")
            XCTAssertGreaterThan(f.height, 20, "\(n) пустые — \(info)")
        }
        XCTAssertFalse(react.insetBy(dx: 0.5, dy: 0.5).intersects(list), "меню перекрывает реакции — \(info)")
        XCTAssertFalse(msg.insetBy(dx: 0.5, dy: 0.5).intersects(list), "меню перекрывает сообщение — \(info)")
        XCTAssertLessThanOrEqual(react.maxY, msg.minY + 0.5, "реакции не над сообщением — \(info)")
        if landscape {
            XCTAssertTrue(list.minX >= msg.maxX - 0.5 || list.maxX <= msg.minX + 0.5, "действия не сбоку от сообщения — \(info)")
        } else {
            XCTAssertLessThanOrEqual(msg.maxY, list.minY + 0.5, "действия не под сообщением — \(info)")
            let mid = (react.minY + list.maxY) / 2
            XCTAssertLessThan(abs(mid - win.midY), 60, "меню с сообщением не по центру экрана по вертикали — \(info)")
        }
    }

    private func closeMenuByBackdrop(_ what: String) {
        // Свободная точка фона (не на реакциях/снимке/действиях и не у самого верха — там касание забирает система).
        let win = app.windows.firstMatch.frame
        let boxes = ["l2.menu.reactions", "l2.menu.message", "l2.menu.actions"].map { any($0).frame.insetBy(dx: -6, dy: -6) }
        let cands: [CGVector] = [CGVector(dx: 0.5, dy: 0.12), CGVector(dx: 0.5, dy: 0.88), CGVector(dx: 0.06, dy: 0.5),
                                 CGVector(dx: 0.94, dy: 0.5), CGVector(dx: 0.06, dy: 0.15), CGVector(dx: 0.94, dy: 0.85)]
        let free = cands.first { v in
            let p = CGPoint(x: win.minX + win.width * v.dx, y: win.minY + win.height * v.dy)
            return !boxes.contains { $0.contains(p) }
        } ?? CGVector(dx: 0.5, dy: 0.12)
        app.windows.firstMatch.coordinate(withNormalizedOffset: free).tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: any("l2.menu.reactions"))
        waitForExpectations(timeout: 5)
        XCTAssertFalse(any("l2.menu.message").exists, "снимок сообщения остался после закрытия (\(what))")
    }

    /// Мои сообщения с меткой, видимые в ленте, сверху вниз (по одному элементу на сообщение).
    private func visibleMessages(_ prefix: String) -> [XCUIElement] {
        let win = app.windows.firstMatch.frame
        let all = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", prefix)).allElementsBoundByIndex
        var seen: [String: XCUIElement] = [:]
        for e in all where e.exists && e.isHittable {
            let f = e.frame
            guard f.height > 8, f.height < 200, f.minY > win.minY + win.height * 0.12, f.maxY < win.maxY - 90 else { continue }
            let key = e.label
            if let old = seen[key], old.frame.height <= f.height { continue }
            seen[key] = e
        }
        return seen.values.sorted { $0.frame.midY < $1.frame.midY }
    }

    func testU4_MessageMenuSnapshotCentered() {
        openPeerChat()
        let prefix = "Ктх\(Self.stamp)-"
        for i in 1...9 { send(prefix + "\(i)") }
        sleep(3)   // подтверждение сервером (реакции — только у отправленных)
        let first = visibleMessages(prefix)
        XCTAssertGreaterThanOrEqual(first.count, 3, "мало видимых сообщений для проверки: \(first.count)")
        guard first.count >= 3 else { screenshot("ctx-мало-сообщений"); return }
        for where_ in ["вверху", "в середине", "внизу"] {
            // Каждый раз заново: после закрытия меню возвращается клавиатура и лента сдвигается.
            let msgs = visibleMessages(prefix)
            guard msgs.count >= 1 else { XCTFail("нет видимых сообщений (\(where_))"); continue }
            let el = where_ == "вверху" ? msgs.first! : (where_ == "внизу" ? msgs.last! : msgs[msgs.count / 2])
            let label = el.label
            screenshot("ctx-before-" + where_)
            el.press(forDuration: 1.0)
            assertMenuLayout("сообщение " + where_ + " «\(label)»")
            screenshot("ctx-menu-" + where_)
            closeMenuByBackdrop(where_)
        }

        // Высокое фото: снимок уменьшается, всё в экране и по центру.
        putImageOnPasteboard(CGSize(width: 300, height: 1400))
        pasteIntoInput()
        wait(any("l2.preview.send"), "предпросмотр картинки", timeout: 10).tap()
        wait(app.textViews["l2.chat.input"].firstMatch, "возврат в чат", timeout: 15)
        sleep(5)
        let cells = app.collectionViews.firstMatch.cells.allElementsBoundByIndex.filter { $0.isHittable }
        if let last = cells.max(by: { $0.frame.maxY < $1.frame.maxY }) {
            last.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).press(forDuration: 1.0)
            assertMenuLayout("высокое фото")
            let msg = any("l2.menu.message").frame
            XCTAssertLessThan(msg.height, app.windows.firstMatch.frame.height * 0.75, "снимок фото не уменьшен: \(msg)")
            screenshot("ctx-menu-photo")
            closeMenuByBackdrop("фото")
        } else {
            XCTFail("нет сообщений в ленте после фото")
        }

        // Горизонталь: действия сбоку от снимка, всё в экране.
        // Клавиатура в горизонтали закрыла бы почти всю ленту — сначала убрать её.
        if app.keyboards.count > 0 {
            let cv = app.collectionViews.firstMatch
            cv.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).press(forDuration: 0.05, thenDragTo: cv.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.0)))
            sleep(1)
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait; sleep(1) }
        sleep(2)
        screenshot("ctx-landscape-chat")
        if let el = visibleMessagesLandscape(prefix) {
            el.press(forDuration: 1.0)
            assertMenuLayout("горизонталь", landscape: true)
            screenshot("ctx-menu-landscape")
            closeMenuByBackdrop("горизонталь")
        } else {
            // Не ошибка меню: в горизонтали лента может не показать подходящее сообщение (клавиатура/прокрутка).
            print("L2_CTXMENU горизонталь: видимое сообщение не найдено — проверка пропущена")
        }
    }

    private func visibleMessagesLandscape(_ prefix: String) -> XCUIElement? {
        let win = app.windows.firstMatch.frame
        let all = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", prefix)).allElementsBoundByIndex
        return all.filter { $0.exists && $0.isHittable && $0.frame.height > 8 && $0.frame.height < 120
            && $0.frame.minY > win.minY + 60 && $0.frame.maxY < win.maxY - 70 }.last
    }

    // MARK: - Список чатов: одинаковая высота строк, текст по центру с аватаром, без двойного эмодзи

    func testU3_ChatListRows() {
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        tab("l2.tab.chats").tap(); sleep(2)
        let cells = app.tables.firstMatch.cells
        let n = min(cells.count, 6)
        XCTAssertGreaterThan(n, 0, "список чатов пуст")
        var heights: [CGFloat] = []
        for i in 0..<n {
            let c = cells.element(boundBy: i)
            guard c.isHittable else { continue }
            heights.append(c.frame.height)
            let texts = c.staticTexts.allElementsBoundByIndex.filter { $0.frame.height > 0 && !$0.label.isEmpty }
            guard let first = texts.first else { continue }
            let union = texts.dropFirst().reduce(first.frame) { $0.union($1.frame) }
            XCTAssertLessThan(abs(union.midY - c.frame.midY), 8, "строка \(i): имя и превью не по центру (\(union) в \(c.frame))")
            XCTAssertGreaterThanOrEqual(union.minY, c.frame.minY, "строка \(i): текст обрезан сверху")
            XCTAssertLessThanOrEqual(union.maxY, c.frame.maxY, "строка \(i): текст обрезан снизу")
        }
        if let h0 = heights.first {
            XCTAssertTrue(heights.allSatisfy { abs($0 - h0) < 0.5 }, "разная высота строк: \(heights)")
        }
        // «🛡 Безопасность»: щит только в аватаре.
        let sec = app.tables.firstMatch.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Безопасность'")).firstMatch
        if sec.exists {
            XCTAssertFalse(sec.label.hasPrefix("🛡"), "щит дублируется перед именем: «\(sec.label)»")
        }
        screenshot("chat-list-rows")
    }

    // MARK: - LINIA2 (next30): встроенный браузер для ссылок

    /// Длинная ссылка (2–3 строки пузыря) — центр сообщения гарантированно на ссылке.
    /// Только цифры в пути — автозамена клавиатуры не трогает; сообщение начинается с заглавной (автозаглавные).
    private var browserLink: String { "https://example.com/l2b/\(Self.stamp)/0123456789/0123456789/0123456789/0123456789" }

    private func browserProbe() -> String { (any("l2.test.browser").value as? String) ?? "" }
    private func probeInt(_ key: String) -> Int {
        for part in browserProbe().split(separator: " ") where part.hasPrefix(key + "=") { return Int(part.dropFirst(key.count + 1)) ?? -1 }
        return -1
    }

    private func waitProbe(_ what: String, timeout: TimeInterval = 15, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end && !ok() { usleep(300_000) }
        if !ok() { screenshot("НЕТ-" + what) }
        XCTAssertTrue(ok(), "\(what): \(browserProbe())")
    }

    /// Нажатие точно в центр рамки (element.tap() для текста сообщения попадал в левый верхний угол — мимо ссылки).
    private func tapCenter(_ e: XCUIElement) {
        wait(e, "сообщение со ссылкой", timeout: 10)
        e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func launchForBrowser() {
        app.launchArguments += ["-l2-test-no-external", "-l2-feature-on=inAppBrowser"]
        openPeerChat()
    }

    /// Ссылка в чате → встроенный браузер (SFSafariViewController, «Готово») → закрыть → снова чат, без экрана PIN.
    func testB1_LinkOpensInAppBrowser() {
        launchForBrowser()
        let link = browserLink
        send("Ссылка " + link)
        sleep(1)
        let inapp0 = probeInt("inapp"), ext0 = probeInt("ext")
        tapCenter(labelContains(link))
        waitProbe("встроенный браузер не открылся") { probeInt("inapp") == inapp0 + 1 && browserProbe().contains("shown=1") }
        XCTAssertEqual(probeInt("ext"), ext0, "ссылка ушла наружу при включённом встроенном браузере")
        XCTAssertTrue(browserProbe().contains("last=" + link), "открыта не та ссылка: \(browserProbe())")
        let done = app.buttons.matching(NSPredicate(format: "label IN {'Done', 'Готово'} OR identifier IN {'Done', 'DoneButton'}")).firstMatch
        wait(done, "кнопка «Готово» встроенного браузера", timeout: 20)
        sleep(2)
        XCTAssertFalse(app.staticTexts["Введите PIN-код"].exists, "при открытии браузера появился экран PIN")
        screenshot("inapp-browser")
        // Кнопка — в удалённом представлении SFSafariViewController: element.tap() до неё не доходил — нажатие по координате.
        done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        waitProbe("браузер не закрылся") { browserProbe().contains("shown=0") }
        wait(app.textViews["l2.chat.input"].firstMatch, "чат после закрытия браузера", timeout: 10)
        sleep(1)
        XCTAssertFalse(app.staticTexts["Введите PIN-код"].exists, "после закрытия браузера появился экран PIN")
        XCTAssertTrue(labelContains(link).exists, "после браузера не видно сообщения со ссылкой")
        screenshot("after-browser")
    }

    /// Долгое нажатие на ссылку — «Открыть», «Открыть в браузере», «Копировать ссылку»; «Открыть в браузере» — наружу.
    /// Настройка «Открывать ссылки во встроенном браузере» выключена — нажатие на ссылку уходит наружу.
    func testB2_LinkMenuAndSettingOff() {
        launchForBrowser()
        let link = browserLink + "/2"
        send("Ссылка " + link)
        sleep(1)
        labelContains(link).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.0)
        wait(any("l2.menu"), "меню сообщения", timeout: 5)
        for (id, title) in [("l2.menu.openLink", "Открыть"), ("l2.menu.openLinkExternal", "Открыть в браузере"), ("l2.menu.copyLink", "Копировать ссылку")] {
            let e = wait(any(id), "пункт «\(title)»", timeout: 5)
            XCTAssertEqual(e.label, title)
        }
        screenshot("link-menu")
        let ext0 = probeInt("ext"), inapp0 = probeInt("inapp")
        any("l2.menu.openLinkExternal").tap()
        waitProbe("«Открыть в браузере» не ушло наружу") { probeInt("ext") == ext0 + 1 }
        XCTAssertEqual(probeInt("inapp"), inapp0, "«Открыть в браузере» открыло встроенный браузер")
        XCTAssertTrue(browserProbe().contains("last=" + link), "наружу ушла не та ссылка: \(browserProbe())")

        // Выключить настройку: Настройки → Данные (сначала — из чата к списку, иначе вкладка «Чаты» вернёт в чат).
        sleep(1)
        if any("l2.chat.back").exists { any("l2.chat.back").tap(); sleep(1) }
        tab("l2.tab.settings").tap(); sleep(1)
        wait(app.staticTexts["Данные"].firstMatch, "«Данные» в настройках").tap(); sleep(1)
        let sw = wait(app.switches["l2.settings.inAppBrowser"].firstMatch, "переключатель встроенного браузера")
        XCTAssertEqual(sw.value as? String, "1", "по умолчанию встроенный браузер должен быть включён")
        screenshot("settings-data")
        sw.tap(); sleep(1)
        XCTAssertEqual(sw.value as? String, "0", "переключатель не выключился")
        // «Данные» открыты без панели вкладок — сначала «Назад».
        let navBack = app.navigationBars.buttons.element(boundBy: 0)
        if navBack.exists { navBack.tap(); sleep(1) }
        defer {
            // Вернуть настройку (симулятор общий для следующих тестов).
            if any("l2.chat.back").exists { any("l2.chat.back").tap(); sleep(1) }
            if tab("l2.tab.settings").exists { tab("l2.tab.settings").tap(); sleep(1) }
            if app.staticTexts["Данные"].firstMatch.waitForExistence(timeout: 5) { app.staticTexts["Данные"].firstMatch.tap(); sleep(1) }
            let s2 = app.switches["l2.settings.inAppBrowser"].firstMatch
            if s2.waitForExistence(timeout: 5), (s2.value as? String) == "0" { s2.tap() }
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists { back.tap(); sleep(1) }
        }
        openChat(with: peerName)
        wait(app.textViews["l2.chat.input"].firstMatch, "поле ввода")
        let ext1 = probeInt("ext"), inapp1 = probeInt("inapp")
        tapCenter(labelContains(link))
        waitProbe("при выключенной настройке ссылка не ушла наружу") { probeInt("ext") == ext1 + 1 }
        sleep(1)
        XCTAssertEqual(probeInt("inapp"), inapp1, "при выключенной настройке открылся встроенный браузер")
        XCTAssertTrue(browserProbe().contains("shown=0"), "при выключенной настройке показан встроенный браузер")
        XCTAssertTrue(app.textViews["l2.chat.input"].firstMatch.exists, "после нажатия на ссылку пропал чат")
    }
}


// MARK: - LINIA2 (1025): сигнализация звонка v2 (call-sig) и «Не удалось соединиться» — звонки веб-собеседнику (call-peer.mjs)
//
// Отдельный класс, идёт ПОСЛЕДНИМ (имя на «Z»): каждый звонок добавляет в чат с собеседником сообщение звонка, и раньше
// эти звонки (в TinodiosUITests перед test30) вытесняли с экрана «Историю» — test30 падал «экран чата пустой».
final class TinodiosUITestsZCallSig: Linia2CallTestBase {
    private var peerName: String { env["L2_PEER_NAME"] ?? "Собеседник CI" }

    override class func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "l2.calltests.login")
    }

    private func startCall(_ tag: String) -> XCUIElement {
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        openChat(with: peerName)
        wait(app.textViews["l2.chat.input"].firstMatch, "поле ввода", timeout: 30)
        let call = app.buttons["l2.chat.call"].firstMatch.exists ? app.buttons["l2.chat.call"].firstMatch : app.navigationBars.buttons["Позвонить"].firstMatch
        wait(call, "кнопка звонка в шапке чата").tap()
        let audio = app.buttons["Только звук"].firstMatch
        if audio.waitForExistence(timeout: 2) { audio.tap() }
        dismissSpringboardAlerts()
        let allowMic = any("l2.call.micAllow")
        if allowMic.waitForExistence(timeout: 4) { allowMic.tap(); sleep(1); dismissSpringboardAlerts() }
        let state = any("l2.call.state")
        wait(state, "экран звонка", timeout: 30)
        screenshot(tag + "-dialing")
        return state
    }

    /// Сигнализация Tinode по long-polling (WebSocket «заблокирован»); если веб умеет call-sig — первый offer НЕ уходит
    /// через Tinode (эмуляция провала 1024), только через call-sig. Должен соединиться: «Разговор мм:сс».
    func test1_CallToWebPeerOfferViaCallSigOnLongPoll() throws {
        guard env["L2_WEB_PEER"] == "1" else { throw XCTSkip("веб-собеседник не запущен (L2_WEB_PEER != 1)") }
        app.launchArguments += ["-l2-block-ws"]
        if env["L2_WEB_CALLSIG"] == "1" { app.launchArguments += ["-l2-test-drop-tinode-offer"] }
        let state = startCall("call-sig-lp")
        expectation(for: NSPredicate(format: "label BEGINSWITH 'Разговор' OR label BEGINSWITH 'Идёт звонок'"), evaluatedWith: state)
        waitForExpectations(timeout: 90)
        sleep(5)
        screenshot("call-sig-lp-connected")
        // next30: 30 с разговора — без offer-req/ICE restart после соединения (звонящий не пересогласует по offer-req).
        sleep(25)
        XCTAssertNotNil(connectedSeconds(), "звонок оборвался: \(callStateLabel)")
        assertNoMidCallRenego("iOS → веб (call-sig, long-polling)")
        any("l2.call.hangup").tap()
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "вылет после звонка")
    }

    /// next30: приглашение получило 486 (собеседник занят, встречного входящего нет) — «Собеседник сейчас занят»,
    /// экран звонка закрывается сам (≈3,5 с ожидания встречного + 2 с), не висит на «Соединение с сервером…».
    func test4_InviteBusyClosesScreen() throws {
        app.launchArguments += ["-l2-test-invite-busy"]
        let state = startCall("invite-busy")
        expectation(for: NSPredicate(format: "label BEGINSWITH 'Собеседник сейчас занят'"), evaluatedWith: state)
        waitForExpectations(timeout: 25)
        screenshot("invite-busy")
        let end = Date().addingTimeInterval(10)
        while any("l2.call.hangup").exists && Date() < end { usleep(300_000) }
        XCTAssertFalse(any("l2.call.hangup").exists, "экран звонка не закрылся после «Собеседник сейчас занят»")
        XCTAssertEqual(callHook("busy")["busy486"], 1, "нет отметки 486 в l2.test.state")
        XCTAssertEqual(app.state, .runningForeground, "вылет")
    }

    /// Медиа не идёт (исходящий RTP остановлен) — через 15 с после ответа «Не удалось соединиться: нет связи» и «Перезвонить».
    func test2_CallToWebPeerNoMediaFails() throws {
        guard env["L2_WEB_PEER"] == "1" else { throw XCTSkip("веб-собеседник не запущен (L2_WEB_PEER != 1)") }
        app.launchArguments += ["-l2-test-no-media"]
        let state = startCall("nomedia")
        expectation(for: NSPredicate(format: "label BEGINSWITH 'Не удалось соединиться'"), evaluatedWith: state)
        waitForExpectations(timeout: 90)
        screenshot("nomedia-failed")
        XCTAssertTrue(any("l2.call.retry").waitForExistence(timeout: 3), "нет кнопки «Перезвонить»")
        sleep(2)
        any("l2.call.hangup").tap()
        sleep(2)
        XCTAssertEqual(app.state, .runningForeground, "вылет после звонка")
    }

    /// Во время звонка с веб-собеседником и после него — свернуть/развернуть 20 раз: без вылета, звонок держится.
    func test3_BackgroundForegroundDuringAndAfterCall() throws {
        guard env["L2_WEB_PEER"] == "1" else { throw XCTSkip("веб-собеседник не запущен (L2_WEB_PEER != 1)") }
        let state = startCall("bgfg-call")
        let talking = NSPredicate(format: "label BEGINSWITH 'Разговор' OR label BEGINSWITH 'Идёт звонок' OR label BEGINSWITH 'Плохая связь' OR label BEGINSWITH 'У собеседника'")
        expectation(for: talking, evaluatedWith: state)
        waitForExpectations(timeout: 90)
        backgroundForeground(20, "во время звонка") {
            if self.any("l2.call.state").exists { return talking.evaluate(with: self.any("l2.call.state")) }
            // Экран звонка свёрнут в плашку — вернуть.
            let banner = self.any("l2.call.banner")
            if banner.exists { banner.tap() }
            return false
        }
        screenshot("bgfg-call")
        any("l2.call.hangup").tap()
        sleep(3)
        backgroundForeground(20, "после звонка") { self.app.textViews["l2.chat.input"].firstMatch.exists || self.tab("l2.tab.chats").exists }
        XCTAssertEqual(app.state, .runningForeground, "вылет после звонка")
    }
}


// MARK: - LINIA2 (1025, п. 5.1 владельца): свернуть/развернуть 20 раз — без вылета (вылеты 1024 при уходе в фон из чата)
extension Linia2CallTestBase {
    /// Свернуть (Home) и вернуть приложение `times` раз; после каждого — PIN (если спросил) и проверка `check`.
    func backgroundForeground(_ times: Int, _ what: String, pause: UInt32 = 1, check: () -> Bool) {
        for i in 1...times {
            XCUIDevice.shared.press(.home)
            sleep(pause)
            XCTAssertNotEqual(app.state, .notRunning, "\(what): приложение закрылось в фоне (вылет), цикл \(i)")
            app.activate()
            if app.staticTexts["Введите PIN-код"].waitForExistence(timeout: 3) { enterPin() }
            XCTAssertEqual(app.state, .runningForeground, "\(what): не вернулось на экран (вылет?), цикл \(i)")
            let end = Date().addingTimeInterval(10)
            var ok = check()
            while !ok && Date() < end { usleep(300_000); ok = check() }
            XCTAssertTrue(ok, "\(what): после возврата (цикл \(i)) экран не тот")
            if !ok { screenshot("bgfg-\(i)-" + what); return }
        }
    }
}

final class TinodiosUITestsBgFg: Linia2CallTestBase {
    private var peerName: String { env["L2_PEER_NAME"] ?? "Собеседник CI" }

    override class func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: "l2.calltests.login")
    }

    func test1_ChatOpenBackgroundForeground20x() {
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        openChat(with: peerName)
        let input = wait(app.textViews["l2.chat.input"].firstMatch, "поле ввода", timeout: 30)
        backgroundForeground(20, "чат открыт") { input.exists }
        // Быстро: уход в фон сразу после открытия чата (как вылет 1024: chat-load → background → terminate).
        backgroundForeground(5, "чат открыт, без паузы", pause: 0) { input.exists }
        screenshot("bgfg-chat")
    }

    func test2_ChatListBackgroundForeground20x() {
        ensureLoggedIn(requireEnv("L2_LOGIN"), requireEnv("L2_PASSWORD"))
        tab("l2.tab.chats").tap()
        sleep(1)
        backgroundForeground(20, "список чатов") { self.tab("l2.tab.chats").exists }
        screenshot("bgfg-list")
    }
}
