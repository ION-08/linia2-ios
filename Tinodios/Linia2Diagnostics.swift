//
//  Linia2Diagnostics.swift
//  Линия 2.0: Firebase (Crashlytics + Analytics) и доставка push-токенов на сервер.
//
//  Firebase включается, только если в сборке настоящий GoogleService-Info.plist (в CI-тестах — заглушка
//  ci/GoogleService-Info.stub.plist, тогда всё здесь молча ничего не делает).
//  В журнал событий НЕ пишутся персональные данные: ни тексты сообщений, ни логины, ни имена, ни топики.
//

import AVFoundation
import Foundation
import MetricKit
import UIKit
import TinodiosDB
import WebRTC
import FirebaseCore
import FirebaseCrashlytics
import MachO
import FirebaseAnalytics
import FirebaseMessaging
import TinodeSDK

enum Linia2Firebase {
    /// Firebase настроен (FirebaseApp.configure вызван ровно один раз).
    private(set) static var configured = false

    /// Вызывать как можно раньше в didFinishLaunching (Crashlytics должен успеть поймать ранние вылеты).
    /// Только с главного потока.
    static func configureIfNeeded() {
        guard !configured, UiUtils.firebaseAvailable else { return }
        if FirebaseApp.app() == nil { FirebaseApp.configure() }
        configured = true
        Crashlytics.crashlytics().setCrashlyticsCollectionEnabled(true)
        let info = Bundle.main.infoDictionary
        Crashlytics.crashlytics().setCustomValue(info?["CFBundleShortVersionString"] as? String ?? "?", forKey: "l2_version")
        Crashlytics.crashlytics().setCustomValue(info?["CFBundleVersion"] as? String ?? "?", forKey: "l2_build")
    }
}

/// Журнал ключевых событий: Crashlytics.log (виден рядом с отчётом о вылете) + Analytics.logEvent.
/// Параметры — только технические (тип чата, вид звонка, состояние приложения), без персональных данных.
enum L2Log {
    static func event(_ name: String, _ params: [String: Any] = [:]) {
        let line = params.isEmpty ? name : name + " " + params.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        Cache.log.info("L2: %@", line)
        guard Linia2Firebase.configured else { return }
        Crashlytics.crashlytics().log(line)
        Analytics.logEvent(name, parameters: params.isEmpty ? nil : params)
    }

    /// Тип чата по имени топика (без самого имени).
    static func topicKind(_ name: String?) -> String {
        guard let n = name else { return "none" }
        if n.hasPrefix("usr") || n.hasPrefix("p2p") { return "p2p" }
        if n.hasPrefix("grp") || n.hasPrefix("new") { return "grp" }
        if n.hasPrefix("chn") || n.hasPrefix("nch") { return "chn" }
        if n == "slf" { return "slf" }
        return "other"
    }
}

// MARK: - Push: FCM-токен → сервер Tinode, VoIP-токен → linia2-auth

/// Отвечает за то, чтобы сервер Tinode ВСЕГДА знал FCM-токен этого устройства:
/// при каждом запуске, при обновлении токена (MessagingDelegate) и после каждого входа (если токен пришёл
/// раньше, чем установилось соединение, — Tinode отбрасывает его, поэтому повторяем после onLogin).
final class Linia2Push: TinodeEventListener {
    static let shared = Linia2Push()
    private let kFcm = "linia2.fcm.token"

    private(set) var fcmToken: String? {
        get { UserDefaults.standard.string(forKey: kFcm) }
        set { UserDefaults.standard.set(newValue, forKey: kFcm) }
    }

    /// Новый (или тот же) FCM-токен от Firebase.
    func didReceive(fcmToken token: String) {
        guard !token.isEmpty else { return }
        let changed = token != fcmToken
        fcmToken = token
        L2Log.event("l2_push_token", ["kind": "fcm", "changed": changed ? 1 : 0])
        send()
    }

    /// Выход из аккаунта: токен удаляется в Firebase (Cache.invalidate), забываем и мы.
    func forget() { fcmToken = nil }

    /// Отправить токен на сервер Tinode ({hi dev}). Без соединения Tinode токен теряет — тогда ждём onLogin.
    func send() {
        DispatchQueue.main.async {
            guard let token = self.fcmToken, !token.isEmpty else { return }
            let tinode = Cache.tinode
            // LINIA2: {hi dev} до входа сервер отвергает («device ID update requires authentication») — только после входа.
            guard tinode.isConnected, tinode.isConnectionAuthenticated else {
                Cache.log.info("Linia2Push: нет соединения, FCM-токен уйдёт после входа")
                return
            }
            tinode.setDeviceToken(token: token).thenApply { _ in
                L2Log.event("l2_push_token_sent", ["kind": "fcm"])
                return nil
            }
        }
    }

    // Успешный вход (в т.ч. автоматический по токену при запуске/переподключении).
    func onLogin(code: Int, text: String) {
        guard code < 300 else {
            L2Log.event("l2_login_failed", ["code": code])
            return
        }
        L2Log.event("l2_login", ["code": code])
        send()
        Linia2Voip.shared.register()
        Linia2Turn.shared.prefetch()
    }
}

// MARK: - Диагностика звонка → сервер (POST /invite/api/call-diag), формат как у веба (l2Diag в linia2.js)

/// Только технические данные соединения: ICE, тип кандидатов, протокол, аудиотрек, уровень, байты, RTT, потери.
/// Содержимое разговора не передаётся. Отчёты копятся и отправляются пачками (каждые 5 с и в конце звонка).
/// Переподключение (смена сети, обрыв): события
///   reconnect {state: start|update|done|lost, reason, ws, ice, ms} — начало/конец «Переподключение…» (ms — длительность);
///   ice-restart {relay, signaling} — наш ICE restart offer; ice-restart {state: answer-applied|answered};
///   signaling {state: down|restored, reason, seq}, resubscribe, net {status, if} — смена сети (NWPathMonitor);
///   glare {action: ignore|rollback} — встречные offer; uitest-outage {s}, uitest-media {paused} — эмуляция в автотестах.
/// В stats: rc=1 — идёт переподключение. Пачки, не ушедшие из-за отсутствия сети, отправляются повторно.
final class Linia2CallDiag {
    let sid = "i" + String(Int(Date().timeIntervalSince1970 * 1000), radix: 36) + String(Int.random(in: 0..<1_000_000), radix: 36)
    private let topic: String
    private let seqProvider: () -> Int
    private var seq = 0
    private weak var client: WebRTCClient?
    private var events: [[String: Any]] = []
    private var timer: Timer?
    private var ended = false
    private let started = Date()
    private var acceptedAt: Date?
    private var mediaOK = false
    /// Дополнительные поля для stats (состояние переподключения) — с главного потока.
    var stateProvider: (() -> [String: Any])?

    init(topic: String, seq: @escaping () -> Int, client: WebRTCClient) {
        self.topic = topic
        self.seqProvider = seq
        self.client = client
    }

    /// Только с главного потока.
    func start(_ info: [String: Any]) {
        var ev = info
        ev["type"] = "start"
        ev["tr"] = Linia2Transports.shared.statusLine   // LINIA2 (1019): канал сигнализации (ws / lp-h3 / lp · адрес · h3/h2)
        add(ev)
        flush()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.sample() }
    }

    /// LINIA2: было ли событие такого типа (главный поток), напр. «offer» — accept дошёл до звонящего.
    func has(_ type: String) -> Bool { events.contains { ($0["type"] as? String) == type } }

    /// Событие (с любого потока).
    func add(_ ev: [String: Any]) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.add(ev) }
            return
        }
        guard !ended || (ev["type"] as? String) == "end" else { return }
        var e = ev
        e["t"] = Int(Date().timeIntervalSince1970 * 1000)
        e["ms"] = Int(Date().timeIntervalSince(started) * 1000)   // от начала звонка на устройстве
        // LINIA2 (1018): «msAcc» — от ответа (звонящий: «accepted», принимающий: «accept-sent»): до/после по шагам
        // cam-ready, pc, gather-complete, offer-sent/answer, ice checking/connected, first-video-frame, first-audio.
        let ty = (ev["type"] as? String) ?? ""
        if acceptedAt == nil && (ty == "accepted" || ty == "accept-sent") { acceptedAt = Date() }
        // next30: после «media-ok» — счётчики для автотестов (l2.test.state): offer-req (отправлен нами), offer-resent,
        // ice-restart (наш или ответ на чужой), reconnect start. В спокойном разговоре все должны быть 0.
        if ty == "media-ok" {
            mediaOK = true
            Linia2TestProbe.callOfferReqAfterMedia = 0
            Linia2TestProbe.callOfferResentAfterMedia = 0
            Linia2TestProbe.callIceRestartAfterMedia = 0
            Linia2TestProbe.callReconnectAfterMedia = 0
        } else if mediaOK {
            switch ty {
            case "offer-req": Linia2TestProbe.callOfferReqAfterMedia += 1
            case "offer-resent": Linia2TestProbe.callOfferResentAfterMedia += 1
            case "ice-restart": Linia2TestProbe.callIceRestartAfterMedia += 1
            case "reconnect" where (ev["state"] as? String) == "start": Linia2TestProbe.callReconnectAfterMedia += 1
            default: break
            }
        }
        if let a = acceptedAt { e["msAcc"] = Int(Date().timeIntervalSince(a) * 1000) }
        events.append(e)
        let s = seqProvider()
        if s > 0 { seq = s }
        // LINIA2: ключевые шаги сигнализации — сразу на сервер: если поток звонка зависнет или приложение
        // закроется, видно, до какого шага дошли (раньше уходили только «start», stats и «end»).
        let key: Set<String> = ["pair", "pc", "accept-sent", "accepted", "offer", "answer", "offer-sent", "answer-sent", "error", "ice",
                                "ringing", "first-video-frame", "first-audio"]
        if events.count >= 40 || key.contains((ev["type"] as? String) ?? "") { flush() }
    }

    func end(_ reason: String) {
        guard !ended else { return }
        timer?.invalidate()
        timer = nil
        add(["type": "end", "reason": reason])
        ended = true
        flush()
    }

    private func sample() {
        guard !ended, let client = client else { return }
        let rtc = RTCAudioSession.sharedInstance()
        let rtcState: [String: Any] = ["rtcAudio": rtc.isAudioEnabled ? 1 : 0, "rtcActive": rtc.isActive ? 1 : 0,
                                       "atrack": client.hasLocalAudioTrack, "aon": client.isAudioEnabled,
                                       "route": AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "none"]
        // Движок WKWebView: статистика собрана страницей (getStats) — те же поля arx/atx/vrx/vtx/alevel.
        if let w = client.web {
            let s = w.lastStats
            func n(_ k: String) -> Double { (s[k] as? NSNumber)?.doubleValue ?? 0 }
            var ev: [String: Any] = ["type": "stats", "engine": "web", "arx": Int(n("aIn")), "atx": Int(n("aOut")),
                                     "vrx": Int(n("vIn")), "vtx": Int(n("vOut")), "alevel": n("level"), "llevel": n("micLevel"),
                                     "lost": Int(n("lost")), "rtt": Int(n("rtt") * 1000), "lt": (s["pair"] as? String) ?? "?",
                                     "akind": (s["aKind"] as? String) ?? "", "ein": n("energyIn"),
                                     "rtp": (s["rtp"] as? String) ?? "", "tr": (s["tr"] as? String) ?? "",
                                     "aout": AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "none",
                                     "ain": AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType.rawValue ?? "none",
                                     "acat": AVAudioSession.sharedInstance().category.rawValue]
            for (k, v) in rtcState { ev[k] = v }
            ev["ice"] = client.iceStateName
            for (k, v) in stateProvider?() ?? [:] { ev[k] = v }
            add(ev)
            flush()
            return
        }
        client.statistics { report in
            var ev: [String: Any] = ["type": "stats", "arx": 0, "atx": 0, "vrx": 0, "vtx": 0, "alevel": 0.0]
            var arx = 0.0, atx = 0.0, vrx = 0.0, vtx = 0.0
            var cands: [String: [String: NSObject]] = [:]
            var pair: [String: NSObject]?
            for (id, st) in report.statistics {
                let v = st.values
                let kind = (v["kind"] as? String) ?? (v["mediaType"] as? String) ?? ""
                func num(_ k: String) -> Double { (v[k] as? NSNumber)?.doubleValue ?? 0 }
                switch st.type {
                case "candidate-pair":
                    if (v["state"] as? String) == "succeeded", (v["nominated"] as? NSNumber)?.boolValue ?? false { pair = v }
                case "local-candidate", "remote-candidate":
                    cands[id] = v
                case "inbound-rtp":
                    if kind == "audio" {
                        arx += num("bytesReceived")
                        if v["audioLevel"] != nil { ev["alevel"] = num("audioLevel") }
                        ev["lost"] = Int(num("packetsLost"))
                    } else if kind == "video" { vrx += num("bytesReceived") }
                case "outbound-rtp":
                    if kind == "audio" { atx += num("bytesSent") } else if kind == "video" { vtx += num("bytesSent") }
                case "media-source":
                    if kind == "audio", v["audioLevel"] != nil { ev["llevel"] = num("audioLevel") }
                default: break
                }
            }
            ev["arx"] = Int(arx); ev["atx"] = Int(atx); ev["vrx"] = Int(vrx); ev["vtx"] = Int(vtx)
            // LINIA2: кандидаты, ошибки addIceCandidate, ufrag, пары и STUN-проверки — в каждом stats (не только в конце).
            for (k, v) in client.diagStatsFields(report) { ev[k] = v }
            if let p = pair {
                let l = cands[(p["localCandidateId"] as? String) ?? ""] ?? [:]
                let r = cands[(p["remoteCandidateId"] as? String) ?? ""] ?? [:]
                ev["lt"] = (l["candidateType"] as? String) ?? "?"
                ev["rt"] = (r["candidateType"] as? String) ?? "?"
                ev["proto"] = (l["protocol"] as? String) ?? ""
                if let rtt = (p["currentRoundTripTime"] as? NSNumber)?.doubleValue { ev["rtt"] = Int(rtt * 1000) }
            }
            for (k, v) in rtcState { ev[k] = v }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                ev["ice"] = client.iceStateName
                for (k, v) in self.stateProvider?() ?? [:] { ev[k] = v }
                self.add(ev)
                self.flush()
            }
        }
    }

    /// LINIA2: не больше одной отправки одновременно. Сервер дописывает события чтением-записью строки (SELECT, затем
    /// UPDATE) — параллельные POST одного звонка затирали друг друга: в call_diag пропадали offer/ice/pair
    /// (звонок 27.11 15:36, id 574/575), а другие события дублировались.
    private var flushInFlight = false

    private func flush() {
        guard !flushInFlight else { return }   // уйдёт после завершения текущей отправки
        guard !events.isEmpty, let token = Cache.tinode.authToken, !token.isEmpty,
              let url = URL(string: Linia2API.base + "call-diag") else { return }
        let batch = Array(events.prefix(60))
        events.removeFirst(batch.count)
        let body: [String: Any] = ["sid": sid, "topic": topic, "seq": seq, "client": "ios", "events": batch]
        guard JSONSerialization.isValidJSONObject(body), let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.httpBody = data
        flushInFlight = true
        Linia2API.send(req, retries: 1) { [weak self] _, resp, err in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let failed = err != nil || status >= 500
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.flushInFlight = false
                if failed {
                    // Нет сети (обрыв во время звонка) — вернуть пачку в очередь, уйдёт со следующей отправкой.
                    if self.events.count < 300 { self.events.insert(contentsOf: batch, at: 0) }
                } else if !self.events.isEmpty {
                    self.flush()
                }
            }
        }
    }
}


// MARK: - LINIA2: «чёрный ящик» запуска (шаги старта с временем) + MetricKit → POST /invite/api/call-diag

/// Шаги запуска пишутся сразу в файл App Group (переживают вылет и убийство сторожем iOS). При следующем запуске
/// прошлый журнал отправляется на сервер (call-diag, topic = "launch", sid = "launch-<id>") после входа;
/// текущий — через 90 с после запуска. Отчёты MetricKit (вылеты, зависания) — туда же (topic = "metrickit").
final class Linia2LaunchLog: NSObject, MXMetricManagerSubscriber {
    static let shared = Linia2LaunchLog()
    private let queue = DispatchQueue(label: "info.codix.liniya2.launchlog", qos: .utility)
    private let started = Date()
    private let launchId = String(UUID().uuidString.prefix(8)).lowercased()
    /// Id этого запуска (как в журнале launch-<lid>); прошлого — для отчёта MetricKit о вылете.
    var lid: String { launchId }
    private(set) var prevLid: String = ""
    private var handle: FileHandle?
    private var count = 0
    private var netCount = 0
    private var uploadedPrev = false

    private static var dir: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: BaseDb.kAppGroupId)?
            .appendingPathComponent("l2launch", isDirectory: true)
    }
    private var curURL: URL? { Self.dir?.appendingPathComponent("cur.jsonl") }
    private var prevURL: URL? { Self.dir?.appendingPathComponent("prev.jsonl") }

    /// Первым делом в didFinishLaunching.
    func start() {
        // События сокета/входа из TinodeSDK — в журнал (первые 150 за запуск — их хватает на разбор входа).
        Tinode.linia2Event = { name, extra in
            Linia2LaunchLog.shared.step("net-" + name, extra)
            // LINIA2 (1025): сбои long-polling во время звонка — и в call_diag.
            if name == "lp-timeout" || name == "lp-retry" || name == "lp-h2-fallback" || name == "lp-error" {
                var ev = extra
                ev["type"] = name
                DispatchQueue.main.async {
                    if let vc = Linia2CallCenter.shared.active, !vc.closed { vc.diag?.add(ev) }
                }
            }
        }
        queue.sync {
            guard let dir = Self.dir, let cur = curURL, let prev = prevURL else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            if fm.fileExists(atPath: cur.path) {
                // Прошлый журнал ещё не отправлен — не затирать (дописать к нему).
                if fm.fileExists(atPath: prev.path), let old = try? Data(contentsOf: cur), let h = try? FileHandle(forWritingTo: prev) {
                    _ = try? h.seekToEnd(); try? h.write(contentsOf: old); try? h.close()
                    try? fm.removeItem(at: cur)
                } else {
                    try? fm.moveItem(at: cur, to: prev)
                }
            }
            fm.createFile(atPath: cur.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            handle = try? FileHandle(forWritingTo: cur)
        }
        let info = Bundle.main.infoDictionary
        step("launch", ["build": info?["CFBundleVersion"] as? String ?? "", "ver": info?["CFBundleShortVersionString"] as? String ?? "",
                        "os": UIDevice.current.systemVersion, "state": UIApplication.shared.applicationState.rawValue,
                        "prot": UIApplication.shared.isProtectedDataAvailable ? 1 : 0])
        // LINIA2 (1025): id прошлого запуска — для отчёта MetricKit о вылете (lid).
        prevLid = UserDefaults.standard.string(forKey: "linia2.launch.lid") ?? ""
        UserDefaults.standard.set(launchId, forKey: "linia2.launch.lid")
        MXMetricManager.shared.add(self)
        let past = MXMetricManager.shared.pastDiagnosticPayloads
        if !past.isEmpty { didReceive(past) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { self.uploadCurrent() }
    }

    /// Шаг запуска (с любого потока). ms — от старта процесса.
    func step(_ name: String, _ extra: [String: Any] = [:]) {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        let main = Thread.isMainThread ? 1 : 0
        Linia2CrashCatcher.crumb(name, ms)
        if !name.hasPrefix("net-") {
            stepsLock.lock()
            if stepsMem.count < 150 { stepsMem.append("\(name):\(ms)" + ((extra["dur"] as? Int).map { "/\($0)" } ?? "")) }
            stepsLock.unlock()
        }
        queue.async {
            // LINIA2 (сборка 1011): цикл переподключения забивал все 400 мест событиями net-* — отметки
            // сторожа главного потока (main-stall / main-blocked) и этапы после цикла терялись.
            // net-* — не больше 250; сторож — всегда (до 450).
            let isNet = name.hasPrefix("net-"), isWatchdog = name.hasPrefix("main-")
            if isNet {
                guard self.netCount < 250 else { return }
                self.netCount += 1
            }
            guard self.count < (isWatchdog ? 450 : 400) else { return }
            self.count += 1
            var e: [String: Any] = ["type": "launch", "step": name, "ms": ms, "main": main,
                                    "t": Int(Date().timeIntervalSince1970 * 1000), "lid": self.launchId]
            for (k, v) in extra { e[k] = v }
            guard JSONSerialization.isValidJSONObject(e), var d = try? JSONSerialization.data(withJSONObject: e) else { return }
            d.append(0x0A)
            try? self.handle?.write(contentsOf: d)
        }
    }

    /// Автотесты (-l2-uitest): шаги текущего запуска «имя:мс[/длительность]» — из памяти, без чтения файла
    /// (значение читается при каждом снимке доступности XCUITest).
    private let stepsLock = NSLock()
    private var stepsMem: [String] = []
    func debugSteps() -> String {
        stepsLock.lock(); defer { stepsLock.unlock() }
        return stepsMem.joined(separator: " ")
    }

    /// Шаг с замером длительности блока.
    @discardableResult
    func measure<T>(_ name: String, _ block: () -> T) -> T {
        let t0 = Date()
        let r = block()
        step(name, ["dur": Int(Date().timeIntervalSince(t0) * 1000)])
        return r
    }

    /// Вход выполнен — отправить журнал прошлого запуска.
    func onLogin() {
        Linia2CrashCatcher.uploadPending()
        queue.async { self.sendPerfPending() }   // отчёты MetricKit о скорости, не ушедшие раньше
        queue.async {
            guard !self.uploadedPrev, let prev = self.prevURL, let data = try? Data(contentsOf: prev) else { return }
            self.uploadedPrev = true
            let events = Self.parse(data)
            let lid = (events.last?["lid"] as? String) ?? "prev"
            var summary: [String: Any] = ["type": "launch", "step": "prev-summary", "n": events.count,
                                          "last": (events.last?["step"] as? String) ?? "", "last_ms": (events.last?["ms"] as? Int) ?? 0]
            // LINIA2 (1025): «чисто» — terminate или фон, проживший ≥ 10 с (шаг bg-alive); последний шаг background — нет
            // (вылет 1024 случился через 0 с после ухода в фон и был помечен clean_exit:1).
            let lastStep = (events.last?["step"] as? String) ?? ""
            let clean = events.contains(where: { ($0["step"] as? String) == "terminate" }) || lastStep == "bg-alive"
            summary["clean_exit"] = clean ? 1 : 0
            self.upload(sid: "launch-" + lid, topic: "launch", events: events + [summary]) { ok in
                if ok { self.queue.async { try? FileManager.default.removeItem(at: prev) } }
            }
        }
    }

    private var lastSoon = Date.distantPast
    /// LINIA2_CHAT_LOAD: ошибка (например, не загрузилась переписка) — отправить текущий журнал, не чаще раза в 2 мин.
    func uploadSoon() {
        DispatchQueue.main.async {
            guard Date().timeIntervalSince(self.lastSoon) > 120 else { return }
            self.lastSoon = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.uploadCurrent() }
        }
    }

    private func uploadCurrent() {
        queue.async {
            guard let cur = self.curURL, let data = try? Data(contentsOf: cur) else { return }
            self.upload(sid: "launch-" + self.launchId, topic: "launch", events: Self.parse(data)) { _ in }
        }
    }

    private static func parse(_ data: Data) -> [[String: Any]] {
        data.split(separator: 0x0A).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }

    /// LINIA2 (1025): отчёт своего обработчика сбоев — call-diag topic «crash».
    func uploadCrash(_ e: [String: Any], done: @escaping (Bool) -> Void) {
        let rid = String(UUID().uuidString.prefix(12)).lowercased()
        queue.async { self.upload(sid: "crash-ios-" + rid, topic: "crash", events: [e], done: done) }
    }

    /// Отправка пачками по 50 событий (сервер: ≤60 событий и ≤64 КБ на запрос, значения — только скаляры).
    private func upload(sid: String, topic: String, events: [[String: Any]], done: @escaping (Bool) -> Void) {
        guard !events.isEmpty, let token = Cache.tinode.authToken ?? SharedUtils.getAuthToken(), !token.isEmpty,
              let url = URL(string: Linia2API.base + "call-diag") else { done(false); return }
        var rest = events
        func next() {
            guard !rest.isEmpty else { done(true); return }
            let batch = Array(rest.prefix(50))
            rest.removeFirst(batch.count)
            let body: [String: Any] = ["sid": sid, "topic": topic, "seq": 0, "client": "ios", "events": batch]
            guard JSONSerialization.isValidJSONObject(body), let data = try? JSONSerialization.data(withJSONObject: body),
                  data.count < 60_000 else { next(); return }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            req.httpBody = data
            Linia2API.send(req, retries: 1) { _, resp, err in
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if err != nil || status >= 300 { done(false); return }
                next()
            }
        }
        next()
    }

    // MARK: MetricKit

    /// LINIA2 (1027): MXMetricPayload (раз в сутки) — запуск, hitch, зависания, память → call-diag topic «perf».
    func didReceive(_ payloads: [MXMetricPayload]) { Linia2Perf.didReceive(payloads) }

    private let kPerfPending = "linia2.perf.pending"
    private var perfSending = false   // только на queue

    /// LINIA2 (1027): отчёты MetricKit о скорости — sid «perf-ios-<id>», topic «perf». Не ушли (нет входа/сети) —
    /// сохраняются (до 10) и отправляются после следующего входа.
    func uploadPerf(_ events: [[String: Any]]) {
        queue.async {
            var all = (UserDefaults.standard.array(forKey: self.kPerfPending) as? [[String: Any]]) ?? []
            all.append(contentsOf: events)
            all = Array(all.suffix(10))
            UserDefaults.standard.set(all, forKey: self.kPerfPending)
            self.sendPerfPending()
        }
    }

    private func sendPerfPending() {
        guard !perfSending, let all = UserDefaults.standard.array(forKey: kPerfPending) as? [[String: Any]], !all.isEmpty else { return }
        perfSending = true
        let rid = String(UUID().uuidString.prefix(12)).lowercased()
        upload(sid: "perf-ios-" + rid, topic: "perf", events: all) { ok in
            self.queue.async {
                self.perfSending = false
                guard ok else { return }
                let now = (UserDefaults.standard.array(forKey: self.kPerfPending) as? [[String: Any]]) ?? []
                UserDefaults.standard.set(Array(now.dropFirst(all.count)), forKey: self.kPerfPending)
            }
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var events: [[String: Any]] = []
        for p in payloads {
            let range = ["from": Int(p.timeStampBegin.timeIntervalSince1970), "to": Int(p.timeStampEnd.timeIntervalSince1970)]
            func add(_ kind: String, _ d: MXDiagnostic, _ extra: [String: Any]) {
                var e: [String: Any] = ["type": "mx-" + kind, "build": d.metaData.applicationBuildVersion,
                                        "os": d.metaData.osVersion, "device": d.metaData.deviceType]
                for (k, v) in range { e[k] = v }
                for (k, v) in extra { e[k] = v }
                // LINIA2 (1025, контракт «Сбои» п. 1): компактный JSON, сбойный поток — первым и отдельно в att.
                let (compact, att) = Self.compactDiagnostic(d.jsonRepresentation())
                if !att.isEmpty { e["att"] = att }
                if !self.prevLid.isEmpty { e["lid"] = self.prevLid }
                // Стек вызовов — частями по 7 КБ (значения на сервере — строки).
                if let json = String(data: compact, encoding: .utf8) {
                    let chars = Array(json)
                    var i = 0, part = 0
                    while i < chars.count && part < 7 {
                        e["js\(part)"] = String(chars[i..<min(i + 7000, chars.count)])
                        i += 7000; part += 1
                    }
                    e["js_len"] = chars.count
                }
                events.append(e)
            }
            for c in p.crashDiagnostics ?? [] {
                add("crash", c, ["exc": c.exceptionType?.intValue ?? -1, "code": c.exceptionCode?.intValue ?? -1,
                                 "signal": c.signal?.intValue ?? -1, "reason": c.terminationReason ?? "",
                                 "vm": c.virtualMemoryRegionInfo ?? ""])
            }
            for h in p.hangDiagnostics ?? [] {
                add("hang", h, ["dur_ms": Int(h.hangDuration.converted(to: .milliseconds).value)])
            }
            for c in p.cpuExceptionDiagnostics ?? [] {
                add("cpu", c, ["cpu_s": Int(c.totalCPUTime.converted(to: .seconds).value)])
            }
            for w in p.diskWriteExceptionDiagnostics ?? [] {
                add("disk", w, ["mb": Int(w.totalWritesCaused.converted(to: .megabytes).value)])
            }
        }
        guard !events.isEmpty else { return }
        step("metrickit", ["n": events.count])
        // По одному отчёту в запросе (большие стеки). До входа токена может не быть — повтор при входе.
        queue.async {
            self.pendingMX.append(contentsOf: events)
            self.flushMX()
        }
    }

    /// Компактный JSON отчёта MetricKit (без отступов) и кадры сбойного потока «binary offset uuid» (сверху вниз).
    /// Сбойный поток (threadAttributed) — первым; не влезает в 49 000 символов — только он и следующий.
    static func compactDiagnostic(_ raw: Data) -> (Data, String) {
        guard var obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return (raw, "") }
        var att = ""
        let payloadKey = obj["callStackTree"] != nil ? "callStackTree" : nil
        if let key = payloadKey, var tree = obj[key] as? [String: Any], var stacks = tree["callStacks"] as? [[String: Any]] {
            if let i = stacks.firstIndex(where: { ($0["threadAttributed"] as? Bool) == true }) {
                let st = stacks.remove(at: i)
                stacks.insert(st, at: 0)
                var lines: [String] = []
                var frame = (st["callStackRootFrames"] as? [[String: Any]])?.first
                while let f = frame, lines.count < 60 {
                    let off = (f["offsetIntoBinaryTextSegment"] as? NSNumber)?.stringValue ?? "?"
                    lines.append("\((f["binaryName"] as? String) ?? "?") \(off) \((f["binaryUUID"] as? String) ?? "")")
                    frame = (f["subFrames"] as? [[String: Any]])?.first
                }
                att = String(lines.joined(separator: "\n").prefix(7000))
            }
            tree["callStacks"] = stacks
            obj[key] = tree
            if let d = try? JSONSerialization.data(withJSONObject: obj), d.count > 49_000, stacks.count > 2 {
                tree["callStacks"] = Array(stacks.prefix(2))
                obj[key] = tree
            }
        }
        return ((try? JSONSerialization.data(withJSONObject: obj)) ?? raw, att)
    }

    private var pendingMX: [[String: Any]] = []
    func flushMX() {
        queue.async {
            guard !self.pendingMX.isEmpty else { return }
            let e = self.pendingMX.removeFirst()
            self.upload(sid: "mx-" + self.launchId + "-\(self.pendingMX.count)", topic: "metrickit", events: [e]) { ok in
                if ok { self.flushMX() } else { self.queue.async { self.pendingMX.insert(e, at: 0) } }
            }
        }
    }
}


/// LINIA2 (1025): Int(Double/CGFloat) без вылета — Int(NaN/∞) или вне диапазона Int = SIGTRAP (как вылет 1024 на iPhone 17
/// Pro Max). Нечисловое значение — `fallback`.
func L2Int(_ v: Double, _ fallback: Int = -1) -> Int { v.isFinite ? Int(min(max(v, -1e15), 1e15)) : fallback }
func L2Int(_ v: CGFloat, _ fallback: Int = -1) -> Int { L2Int(Double(v), fallback) }

// MARK: - LINIA2 (1025): свой обработчик сбоев (контракт CONTRACTS.md «Сбои», п. 2; в дополнение к MetricKit и Crashlytics)
//
// Сигналы SIGTRAP/SIGABRT/SIGSEGV/SIGBUS/SIGILL/SIGFPE: sigaction с SA_ONSTACK + sigaltstack; в обработчике только
// async-signal-safe: заранее открытый fd, write() сигнала, времени, lid, потока (main/bg), адресов backtrace() и шагов
// журнала (кольцевой буфер); затем прежний обработчик (Crashlytics) и raise(sig). Таблица образов (имя, адрес заголовка)
// пишется при запуске в images-<lid>.txt — при следующем запуске адреса переводятся в смещения «<binary> <offset>».
// Необработанное исключение Objective-C — имя, причина, callStackReturnAddresses → dladdr (обычным кодом).
// Отправка — после входа: call-diag sid «crash-ios-<id>», topic «crash», событие type=crash; не больше 5 за запуск.
private let l2CrumbN = 40
private let l2CrumbS = 64
private let l2MaxAddrs = 64
private var l2CrumbBuf: UnsafeMutablePointer<CChar>?
private var l2CrumbIdx = 0
private var l2CrashFd: Int32 = -1
private var l2CrashHeader: UnsafeMutablePointer<CChar>?
private var l2NumBuf: UnsafeMutablePointer<CChar>?
private var l2AddrBuf: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
private var l2OldActions: UnsafeMutablePointer<sigaction>?
private var l2OldExceptionHandler: (@convention(c) (NSException) -> Void)?
private var l2Handling: Int32 = 0

private func l2SigWrite(_ fd: Int32, _ p: UnsafePointer<CChar>) {
    _ = write(fd, p, strlen(p))
}

private func l2SigWriteUInt(_ fd: Int32, _ value: UInt) {
    guard let b = l2NumBuf else { return }
    var v = value
    var i = 30
    b[31] = 0
    repeat {
        b[i] = CChar(48 + Int(v % 10))
        v /= 10
        i -= 1
    } while v > 0 && i > 0
    l2SigWrite(fd, b + i + 1)
}

private let l2SignalHandler: @convention(c) (Int32) -> Void = { sig in
    l2Handling += 1
    let fd = l2CrashFd
    if fd >= 0 && l2Handling == 1 {
        l2SigWrite(fd, "kind=signal\nsignal=")
        l2SigWriteUInt(fd, UInt(sig))
        l2SigWrite(fd, "\nt=")
        l2SigWriteUInt(fd, UInt(max(0, time(nil))))
        l2SigWrite(fd, "000\nthread=")
        l2SigWrite(fd, pthread_main_np() != 0 ? "main" : "bg")
        l2SigWrite(fd, "\n")
        if let h = l2CrashHeader { l2SigWrite(fd, h) }
        l2SigWrite(fd, "addrs=")
        if let a = l2AddrBuf {
            let n = backtrace(a, Int32(l2MaxAddrs))
            if n > 0 {
                for k in 0..<Int(n) {
                    l2SigWriteUInt(fd, UInt(bitPattern: a[k]))
                    l2SigWrite(fd, " ")
                }
            }
        }
        l2SigWrite(fd, "\ncrumbs=")
        if let buf = l2CrumbBuf {
            let start = l2CrumbIdx
            for k in 0..<l2CrumbN {
                let p = buf + ((start + k) % l2CrumbN) * l2CrumbS
                if p[0] != 0 { l2SigWrite(fd, p); l2SigWrite(fd, " ") }
            }
        }
        l2SigWrite(fd, "\n")
        _ = fsync(fd)
    }
    // Прежний обработчик (Crashlytics) — и сигнал снова.
    if let old = l2OldActions, sig > 0, sig < 32 {
        _ = sigaction(sig, old + Int(sig), nil)
    } else {
        _ = signal(sig, SIG_DFL)
    }
    raise(sig)
}

enum Linia2CrashCatcher {
    private static var installed = false
    private static let crumbLock = NSLock()
    private static var sentThisLaunch = 0

    private static var dir: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: BaseDb.kAppGroupId)?
            .appendingPathComponent("l2launch", isDirectory: true)
    }

    static func install() {
        guard !installed, Linia2Config.shared.feature("crashCatcher", default: true), let dir = dir else { return }
        installed = true
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Прошлый запуск упал — его запись в очередь на отправку.
        let pending = dir.appendingPathComponent("crash-pending.txt")
        if let a = try? fm.attributesOfItem(atPath: pending.path), ((a[.size] as? NSNumber)?.intValue ?? 0) > 0 {
            try? fm.moveItem(at: pending, to: dir.appendingPathComponent("crash-ready-\(Int(Date().timeIntervalSince1970 * 1000)).txt"))
        }
        let lid = Linia2LaunchLog.shared.lid
        // Таблица образов этого запуска: «адрес_заголовка имя» (для перевода адресов в смещения при следующем запуске).
        var table = ""
        for i in 0..<_dyld_image_count() {
            guard let h = _dyld_get_image_header(i), let n = _dyld_get_image_name(i) else { continue }
            let name = (String(cString: n) as NSString).lastPathComponent
            table += "\(UInt(bitPattern: h)) \(name)\n"
        }
        try? table.write(to: dir.appendingPathComponent("images-\(lid).txt"), atomically: true, encoding: .utf8)
        // Старые таблицы (больше 5) — удалить.
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let imgs = files.filter { $0.lastPathComponent.hasPrefix("images-") }.sorted {
                ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
                ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }
            for f in imgs.dropFirst(5) { try? fm.removeItem(at: f) }
        }
        fm.createFile(atPath: pending.path, contents: nil)
        l2CrashFd = open(pending.path, O_WRONLY | O_TRUNC)
        let info = Bundle.main.infoDictionary
        let header = "lid=\(lid)\nbuild=\(info?["CFBundleVersion"] as? String ?? "")\nver=\(info?["CFBundleShortVersionString"] as? String ?? "")\n"
            + "os=\(UIDevice.current.systemVersion)\ndevice=\(deviceModel)\n"
        l2CrashHeader = strdup(header)
        l2NumBuf = UnsafeMutablePointer<CChar>.allocate(capacity: 32)
        l2AddrBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: l2MaxAddrs)
        l2AddrBuf?.initialize(repeating: nil, count: l2MaxAddrs)
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: l2CrumbN * l2CrumbS)
        buf.initialize(repeating: 0, count: l2CrumbN * l2CrumbS)
        l2CrumbBuf = buf
        // Свой стек для обработчика (переполнение стека — SIGSEGV на исчерпанном стеке).
        let altSize = 64 * 1024
        var ss = stack_t()
        ss.ss_sp = UnsafeMutableRawPointer.allocate(byteCount: altSize, alignment: 16)
        ss.ss_size = altSize
        ss.ss_flags = 0
        _ = sigaltstack(&ss, nil)
        let olds = UnsafeMutablePointer<sigaction>.allocate(capacity: 32)
        olds.initialize(repeating: sigaction(), count: 32)
        l2OldActions = olds
        for sig in [SIGTRAP, SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE] {
            var act = sigaction()
            act.__sigaction_u.__sa_handler = l2SignalHandler
            sigemptyset(&act.sa_mask)
            act.sa_flags = SA_ONSTACK
            _ = sigaction(sig, &act, olds + Int(sig))
        }
        l2OldExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { ex in
            Linia2CrashCatcher.writeException(ex)
            l2OldExceptionHandler?(ex)
        }
    }

    static var deviceModel: String {
        var sysinfo = utsname()
        uname(&sysinfo)
        return withUnsafePointer(to: &sysinfo.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
    }

    /// Шаг журнала — в кольцевой буфер (читает обработчик сигнала).
    static func crumb(_ name: String, _ ms: Int) {
        guard let buf = l2CrumbBuf else { return }
        let text = Array("\(name):\(ms)".utf8.prefix(l2CrumbS - 1))
        crumbLock.lock()
        let p = buf + (l2CrumbIdx % l2CrumbN) * l2CrumbS
        for (i, b) in text.enumerated() { p[i] = CChar(bitPattern: b) }
        p[text.count] = 0
        l2CrumbIdx = (l2CrumbIdx + 1) % l2CrumbN
        crumbLock.unlock()
    }

    private static func crumbsString() -> String {
        guard let buf = l2CrumbBuf else { return "" }
        var out: [String] = []
        for k in 0..<l2CrumbN {
            let p = buf + ((l2CrumbIdx + k) % l2CrumbN) * l2CrumbS
            if p[0] != 0 { out.append(String(cString: p)) }
        }
        return out.joined(separator: " ")
    }

    /// Исключение Objective-C: кадры через dladdr — «<binary> <смещение> [символ]» (обычный код допустим).
    private static func writeException(_ ex: NSException) {
        guard let dir = dir else { return }
        var frames: [String] = []
        for n in ex.callStackReturnAddresses.prefix(80) {
            let addr = UnsafeRawPointer(bitPattern: n.uintValue)
            var info = Dl_info()
            if let a = addr, dladdr(a, &info) != 0, let base = info.dli_fbase {
                let bin = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
                let off = n.uintValue &- UInt(bitPattern: base)
                let sym = info.dli_sname.map { String(cString: $0) } ?? ""
                frames.append("\(bin) \(off)" + (sym.isEmpty ? "" : " " + sym))
            } else {
                frames.append("? \(n.uintValue)")
            }
        }
        var text = "kind=exception\nt=\(Int(Date().timeIntervalSince1970 * 1000))\nthread=\(Thread.isMainThread ? "main" : (Thread.current.name ?? "bg"))\n"
        if let h = l2CrashHeader { text += String(cString: h) }
        text += "name=\(ex.name.rawValue)\nreason=\((ex.reason ?? "").replacingOccurrences(of: "\n", with: " ").prefix(500))\n"
        text += "frames=" + frames.joined(separator: "|") + "\n"
        text += "crumbs=\(crumbsString())\n"
        try? text.data(using: .utf8)?.write(to: dir.appendingPathComponent("crash-ready-\(Int(Date().timeIntervalSince1970 * 1000))x.txt"), options: .atomic)
    }

    private static let signalNames: [Int: String] = [Int(SIGTRAP): "SIGTRAP", Int(SIGABRT): "SIGABRT", Int(SIGSEGV): "SIGSEGV",
                                                    Int(SIGBUS): "SIGBUS", Int(SIGILL): "SIGILL", Int(SIGFPE): "SIGFPE"]

    /// Адреса сигнала → «<binary> <смещение>» по таблице образов того запуска.
    private static func symbolicate(_ addrs: [UInt], lid: String) -> [String] {
        guard let dir = dir, let table = try? String(contentsOf: dir.appendingPathComponent("images-\(lid).txt"), encoding: .utf8) else {
            return addrs.map { "? \($0)" }
        }
        let images: [(UInt, String)] = table.split(separator: "\n").compactMap { line in
            let p = line.split(separator: " ", maxSplits: 1)
            guard p.count == 2, let a = UInt(p[0]) else { return nil }
            return (a, String(p[1]))
        }.sorted { $0.0 < $1.0 }
        return addrs.map { a in
            if let img = images.last(where: { $0.0 <= a }) { return "\(img.1) \(a - img.0)" }
            return "? \(a)"
        }
    }

    /// После входа: отчёты прошлых вылетов — на сервер (не больше 5 за запуск); после ответа 200 файл удаляется.
    static func uploadPending() {
        guard let dir = dir, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in files.filter({ $0.lastPathComponent.hasPrefix("crash-ready-") }).sorted(by: { $0.path < $1.path }) {
            guard sentThisLaunch < 5 else { return }
            guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            sentThisLaunch += 1
            var kv: [String: String] = [:]
            for line in text.components(separatedBy: "\n") {
                guard let eq = line.firstIndex(of: "=") else { continue }
                kv[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
            let lid = kv["lid"] ?? ""
            var e: [String: Any] = ["type": "crash", "platform": "ios", "build": kv["build"] ?? "", "ver": kv["ver"] ?? "",
                                    "os": kv["os"] ?? "", "device": kv["device"] ?? "", "t": Int(kv["t"] ?? "") ?? 0,
                                    "kind": kv["kind"] ?? "", "lid": lid, "thread": kv["thread"] ?? ""]
            var frames: [String] = []
            if kv["kind"] == "signal" {
                let sig = Int(kv["signal"] ?? "") ?? 0
                e["signal"] = sig
                e["name"] = signalNames[sig] ?? "SIG\(sig)"
                e["reason"] = ""
                frames = symbolicate((kv["addrs"] ?? "").split(separator: " ").compactMap { UInt($0) }, lid: lid)
            } else {
                e["name"] = kv["name"] ?? ""
                e["reason"] = String((kv["reason"] ?? "").prefix(500))
                frames = (kv["frames"] ?? "").components(separatedBy: "|").filter { !$0.isEmpty }
            }
            let st = Array(frames.joined(separator: "\n"))
            var i = 0, part = 0
            while i < st.count && part < 7 {
                e["st\(part)"] = String(st[i..<min(i + 7000, st.count)])
                i += 7000; part += 1
            }
            if let c = kv["crumbs"], !c.isEmpty { e["crumbs"] = String(c.suffix(3000)) }
            L2Log.event("l2_crash_report", ["kind": kv["kind"] ?? "", "name": e["name"] as? String ?? ""])
            Linia2LaunchLog.shared.uploadCrash(e) { ok in
                if ok { try? FileManager.default.removeItem(at: url) }
            }
        }
    }
}
