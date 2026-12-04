//
//  Linia2Transport.swift
//  TinodeSDK
//
//  LINIA2 (сборка 1019): несколько транспортов канала Tinode с автоматическим переключением.
//  Из России ТСПУ режет TCP до зарубежного сервера после первых пакетов, а UDP/QUIC (HTTP/3) проходит.
//    ws    — WebSocket wss://host/v0/channels (как было; по умолчанию первым);
//    lp-h3 — long-polling Tinode https://host/v0/channels/lp через URLSession с assumesHTTP3Capable (QUIC сразу);
//    lp    — тот же long-polling поверх HTTP/2 / HTTP/1.1.
//  Маршрут = транспорт + адрес (+ порт). Порядок и параметры — из app-config (features.transports, см. приложение),
//  без списка — встроенный: для каждого адреса ws → lp-h3 → lp.
//

import Foundation

// MARK: - Транспорт

/// Транспорт канала Tinode: подключение, отправка, закрытие; события — через WebSocketConnectionDelegate.
protocol Linia2Transport: AnyObject {
    var state: WebSocket.State { get }
    /// Момент начала текущего подключения (для «не перебивать идущее подключение»).
    var connectingSince: Date? { get }
    /// Сетевой протокол последнего запроса: «ws», «h3», «h2», «http/1.1» (URLSessionTaskMetrics).
    var linia2NetProtocol: String? { get }
    func connect(url: URL, apiKey: String)
    /// byUs = true — закрыли мы (не обрыв): onDisconnected с Tinode.linia2ClientCancelReason.
    func close(byUs: Bool)
    func send(data: Data)
    func linia2Ping(timeout: TimeInterval, done: @escaping (Bool) -> Void)
}

public enum Linia2TransportKind: String, CaseIterable {
    case ws = "ws"
    case lpH3 = "lp-h3"
    case lp = "lp"

    /// Тип из конфига (допускаются синонимы).
    public init?(config: String) {
        switch config.lowercased().trimmingCharacters(in: .whitespaces) {
        case "ws", "wss", "websocket": self = .ws
        case "lp-h3", "lph3", "h3", "http3", "quic": self = .lpH3
        case "lp", "longpoll", "long-polling", "http", "https": self = .lp
        default: return nil
        }
    }
}

/// Маршрут подключения: транспорт + адрес (+ нестандартный порт).
public struct Linia2Route: Equatable, Hashable, CustomStringConvertible {
    public let kind: Linia2TransportKind
    public let host: String
    public let port: Int?

    public init(kind: Linia2TransportKind, host: String, port: Int? = nil) {
        self.kind = kind
        self.host = host.lowercased()
        self.port = (port == 443) ? nil : port
    }

    /// «lp-h3://v2.chat-linia.site» / «ws://v2b.chat-linia.site:8443» — для запоминания и диагностики.
    public var id: String { "\(kind.rawValue)://\(host)" + (port.map { ":\($0)" } ?? "") }
    public var description: String { id }

    public init?(id: String) {
        guard let r = id.range(of: "://"), let kind = Linia2TransportKind(rawValue: String(id[..<r.lowerBound])) else { return nil }
        let rest = String(id[r.upperBound...])
        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2, Linia2TransportPlan.isValidHost(String(parts[0])) else { return nil }
        var port: Int?
        if parts.count == 2 {
            guard let p = Int(parts[1]), (1...65535).contains(p) else { return nil }
            port = p
        }
        self.init(kind: kind, host: String(parts[0]), port: port)
    }

    /// Адрес канала: wss://host[:port]/v0/channels или https://host[:port]/v0/channels/lp.
    public func url(path: String = "/v0/channels") -> URL? {
        var c = URLComponents()
        c.scheme = kind == .ws ? "wss" : "https"
        c.host = host
        c.port = port ?? 443
        c.path = kind == .ws ? path : (path.hasSuffix("/") ? path + "lp" : path + "/lp")
        return c.url
    }
}

// MARK: - Порядок маршрутов (чистая логика, юнит-тесты в Linia2SDKTests)

public enum Linia2TransportPlan {
    public static let defaultKinds: [Linia2TransportKind] = [.ws, .lpH3, .lp]
    public static let maxRoutes = 24

    public static func isValidHost(_ h: String) -> Bool {
        h.count < 100 && h.range(of: "^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$",
                                 options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Встроенный порядок: для каждого адреса (по приоритету) ws → lp-h3 → lp.
    public static func defaultRoutes(hosts: [String]) -> [Linia2Route] {
        var seen = Set<Linia2Route>()
        return hosts.filter(isValidHost).flatMap { h in defaultKinds.map { Linia2Route(kind: $0, host: h) } }
            .filter { seen.insert($0).inserted }
    }

    /// Список из app-config (features.transports): [{"type":"ws","host":"…","port":443}, …].
    /// Записи без адреса — к первому адресу из hosts; неизвестный тип, неверный адрес/порт, "enabled": false — пропускаются;
    /// записи с "ip" (подключение по IP без DNS) этой версией не поддерживаются — пропускаются.
    /// Пустой / отсутствующий / целиком неверный список → встроенный порядок.
    public static func parse(_ spec: [[String: Any]]?, hosts: [String]) -> [Linia2Route] {
        let fallbackHost = hosts.first(where: isValidHost)
        guard let spec = spec, !spec.isEmpty else { return defaultRoutes(hosts: hosts) }
        var out: [Linia2Route] = []
        var seen = Set<Linia2Route>()
        for e in spec {
            guard let type = e["type"] as? String, let kind = Linia2TransportKind(config: type) else { continue }
            if let en = e["enabled"] as? Bool, !en { continue }
            if e["ip"] != nil { continue }
            var host = fallbackHost
            if let h = e["host"] as? String { host = h.lowercased().trimmingCharacters(in: .whitespaces) }
            guard let hh = host, isValidHost(hh) else { continue }
            var port: Int?
            if let p = e["port"] {
                guard let n = (p as? NSNumber)?.intValue ?? (p as? String).flatMap({ Int($0) }), (1...65535).contains(n) else { continue }
                port = n
            }
            let r = Linia2Route(kind: kind, host: hh, port: port)
            if seen.insert(r).inserted { out.append(r) }
            if out.count >= maxRoutes { break }
        }
        return out.isEmpty ? defaultRoutes(hosts: hosts) : out
    }

    /// Последний удачный маршрут (не старше maxAge) — первым, остальные в прежнем порядке.
    public static func order(_ routes: [Linia2Route], remembered: Linia2Route?, rememberedAt: Date?,
                             maxAge: TimeInterval, now: Date = Date()) -> [Linia2Route] {
        guard let r = remembered, let at = rememberedAt, at <= now.addingTimeInterval(60),
              now.timeIntervalSince(at) < maxAge, let i = routes.firstIndex(of: r), i > 0 else { return routes }
        var out = routes
        out.remove(at: i)
        out.insert(r, at: 0)
        return out
    }

    /// Следующий маршрут после неудачи на index (по кругу).
    public static func next(after index: Int, count: Int) -> Int {
        count > 0 ? (index + 1) % count : 0
    }

    /// Ожидает ли отправленное сообщение ответа сервера ({ctrl} по id). {note} (набор текста, прочтение) — без ответа.
    static func expectsReply(_ data: Data) -> Bool {
        data.range(of: Data("\"id\":\"".utf8)) != nil
    }

    /// Тело ответа long-polling: один или несколько JSON-объектов подряд (сервер пишет пачку без разделителей).
    static func splitMessages(_ data: Data) -> [String] {
        var out: [String] = []
        var depth = 0, inString = false, escape = false, start = -1
        let bytes = [UInt8](data)
        for (i, b) in bytes.enumerated() {
            if inString {
                if escape { escape = false } else if b == 0x5C { escape = true } else if b == 0x22 { inString = false }
                continue
            }
            switch b {
            case 0x22: inString = true
            case 0x7B, 0x5B:
                if depth == 0 { start = i }
                depth += 1
            case 0x7D, 0x5D:
                guard depth > 0 else { continue }
                depth -= 1
                if depth == 0, start >= 0 {
                    if let s = String(bytes: bytes[start...i], encoding: .utf8) { out.append(s) }
                    start = -1
                }
            default: break
            }
        }
        return out
    }
}

/// Состояние маршрута для диагностики (экран «О приложении», журнал, call-diag).
public struct Linia2RouteStatus {
    public let route: Linia2Route
    /// «ws», «h3», «h2», «http/1.1» или nil (ещё не известно).
    public let netProtocol: String?
    public let connected: Bool
    /// Номер маршрута в текущем списке (с 1) и длина списка.
    public let index: Int
    public let count: Int
    /// Сколько подряд маршрутов не удалось в текущем круге переключения (0 — переключения нет).
    public let failedInCycle: Int
}

// MARK: - Long-polling (lp-h3 / lp)

/// Long-polling Tinode (как в web SDK): POST без sid → 201 {ctrl params.sid}; далее GET ?sid — ожидание сообщений
/// (сервер отвечает через ~50 с пустым телом, если сообщений нет); POST ?sid с телом — отправка.
/// Порядок: один опрос и одна отправка одновременно, очередь отправки FIFO. Обрыв опроса — до 3 повторов с тем же sid.
final class Linia2LongPoll: NSObject, Linia2Transport, URLSessionTaskDelegate {
    static let kPollTimeout: TimeInterval = 75
    static let kSendTimeout: TimeInterval = 20
    static let kMaxPollRetries = 3
    /// LINIA2 (next24): во время звонка (сигнализация на lp-h3) обрыв опроса не закрывает сессию сразу — повторы с тем же
    /// sid в течение этого числа секунд (сессия long-polling на сервере живёт ~70 с без опроса, и звонок, привязанный
    /// к ней, не завершается сервером при смене сети / короткой потере связи). 0 — как раньше (3 повтора).
    static var linia2StickySeconds: TimeInterval = 0
    /// LINIA2 (1025, «как WhatsApp»; Free/роуминг: запросы опроса по QUIC пропадали на 14–73 с, затем новая сессия и «офлайн»):
    ///  • опрос обрывается клиентом через linia2PollTimeoutS (25) и сразу повторяется с тем же sid (сервер держит опрос ~49,5 с);
    ///  • keepalive: нет данных linia2KeepaliveS (12) — лёгкий запрос с ответом ({leave} несуществующего топика → ответ с id);
    ///    ответа нет 8 с (или нет ответа 8 с после отправки запроса, ждущего ответа) — сразу новый опрос, не ждать таймаута;
    ///  • отправка — таймаут 8 с: {note} — без повтора, {pub} — без повтора (ответ придёт опросом), остальное — 1 повтор;
    ///  • ошибки опроса — повтор через 1 с тем же sid, пока сессия жива (данные были < linia2SessionAliveS = 60 с назад;
    ///    сервер держит сессию ~70 с без опроса); 403/404/410 — новая сессия;
    ///  • QUIC: 2 запроса подряд по h3 без ответа — дальше h2 (assumesHTTP3Capable=false) на том же адресе;
    ///  • события lp-timeout / lp-retry / lp-h2-fallback — в журнал запуска и call_diag.
    /// Флаги (features.*): lpResilient (true — выкл. = прежнее поведение), lpPollTimeoutS (25), lpKeepaliveS (12; 0 — выкл.),
    /// lpH3FallbackH2 (true). Задаются приложением (Linia2Transports.rebuild).
    static var linia2Resilient = true
    static var linia2PollTimeoutS: TimeInterval = 25
    static var linia2KeepaliveS: TimeInterval = 12
    static var linia2H3FallbackH2 = true
    static let kReplyWait: TimeInterval = 8
    static let kSessionAliveS: TimeInterval = 60
    static let kKeepalivePrefix = "l2ka-"

    let http3: Bool
    private var delegate: WebSocketConnectionDelegate?
    private let q = DispatchQueue(label: "co.tinode.longpoll", qos: .default)
    private lazy var opQueue: OperationQueue = {
        let o = OperationQueue()
        o.name = "Linia2LongPoll.delegateQueue"
        o.maxConcurrentOperationCount = 1
        o.underlyingQueue = q
        return o
    }()

    private let lock = NSLock()
    private var stateValue: WebSocket.State = .unopened
    private var connectingSinceValue: Date?
    private var protoValue: String?
    private var lastPollOKValue = Date.distantPast
    var state: WebSocket.State { lock.lock(); defer { lock.unlock() }; return stateValue }
    var connectingSince: Date? { lock.lock(); defer { lock.unlock() }; return connectingSinceValue }
    var linia2NetProtocol: String? { lock.lock(); defer { lock.unlock() }; return protoValue }
    private func set(state s: WebSocket.State) { lock.lock(); stateValue = s; lock.unlock() }

    // Только на очереди q.
    private var session: URLSession?
    private var gen = 0
    private var endpoint: URL?
    private var apiKey = ""
    private var sid: String?
    private var outbox: [Data] = []
    private var sending = false
    private var pollFails = 0
    private var pollFailSince: Date?
    private var finished = false
    private var opened: Date?
    private var bytesIn = 0
    // LINIA2 (1025): устойчивый опрос (только на очереди q).
    private var sendSession: URLSession?
    private var pollTask: URLSessionDataTask?
    private var pollToken = 0
    private var lastRxAt = Date()
    private var kaSeq = 0
    private var kaPending: (id: String, at: Date)?
    private var lastKaAt = Date.distantPast
    private var replyWaitSince: Date?
    private var h3Fails = 0
    private var useH2 = false
    private var watchdog: DispatchSourceTimer?
    private var resilient: Bool { Self.linia2Resilient }
    private var pollTimeout: TimeInterval { resilient ? min(75, max(10, Self.linia2PollTimeoutS)) : Self.kPollTimeout }
    private var sendTimeout: TimeInterval { resilient ? 8 : Self.kSendTimeout }
    private var protoNow: String { useH2 ? "h2" : (http3 ? "h3" : "h2") }

    init(http3: Bool, delegate: WebSocketConnectionDelegate?) {
        self.http3 = http3
        self.delegate = delegate
        super.init()
    }

    private var name: String { http3 ? "lp-h3" : "lp" }

    func connect(url: URL, apiKey: String) {
        q.async {
            self.teardown()
            self.gen += 1
            self.endpoint = url
            self.apiKey = apiKey
            self.sid = nil
            self.outbox = []
            self.sending = false
            self.pollFails = 0
            self.finished = false
            self.opened = nil
            self.bytesIn = 0
            self.useH2 = false
            self.h3Fails = 0
            self.kaPending = nil
            self.replyWaitSince = nil
            self.lastRxAt = Date()
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = self.pollTimeout
            cfg.timeoutIntervalForResource = self.pollTimeout + 15
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.urlCache = nil
            cfg.httpMaximumConnectionsPerHost = 4
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg, delegate: self, delegateQueue: self.opQueue)
            // LINIA2 (1025): отправка — своя сессия (свои соединения: зависший опрос не держит отправку).
            let scfg = URLSessionConfiguration.default
            scfg.timeoutIntervalForRequest = self.sendTimeout
            scfg.timeoutIntervalForResource = self.sendTimeout + 10
            scfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            scfg.urlCache = nil
            scfg.httpMaximumConnectionsPerHost = 2
            scfg.waitsForConnectivity = false
            self.sendSession = self.resilient ? URLSession(configuration: scfg, delegate: self, delegateQueue: self.opQueue) : nil
            self.lock.lock(); self.connectingSinceValue = Date(); self.protoValue = nil; self.lock.unlock()
            self.set(state: .connecting)
            Tinode.linia2Event?("lp-connect", ["t": self.name, "host": url.host ?? ""])
            self.create(self.gen)
        }
    }

    private func teardown() {
        session?.invalidateAndCancel()
        session = nil
        sendSession?.invalidateAndCancel()
        sendSession = nil
        pollTask = nil
        watchdog?.cancel()
        watchdog = nil
    }

    private func request(sid: String?, body: Data?) -> URLRequest? {
        guard let e = endpoint, var c = URLComponents(url: e, resolvingAgainstBaseURL: false) else { return nil }
        var items = [URLQueryItem(name: "apikey", value: apiKey)]
        if let s = sid { items.append(URLQueryItem(name: "sid", value: s)) }
        c.queryItems = items
        guard let u = c.url else { return nil }
        let isPoll = sid != nil && body == nil
        var r = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData,
                           timeoutInterval: isPoll ? pollTimeout : (sid == nil ? Self.kSendTimeout : sendTimeout))
        r.assumesHTTP3Capable = http3 && !useH2
        r.setValue(apiKey, forHTTPHeaderField: "X-Tinode-APIKey")
        r.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if !isPoll {
            r.httpMethod = "POST"
            // Не application/x-www-form-urlencoded: сервер (FormValue) разобрал бы тело как форму и потерял сообщение.
            r.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
            r.httpBody = body ?? Data()
        } else {
            r.httpMethod = "GET"
        }
        return r
    }

    private static func status(_ r: URLResponse?) -> Int { (r as? HTTPURLResponse)?.statusCode ?? 0 }

    static func parseSid(_ d: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let ctrl = obj["ctrl"] as? [String: Any], let params = ctrl["params"] as? [String: Any],
              let sid = params["sid"] as? String, !sid.isEmpty else { return nil }
        return sid
    }

    private func create(_ g: Int) {
        guard g == gen, let s = session, let req = request(sid: nil, body: Data()) else { return }
        s.dataTask(with: req) { [weak self] d, resp, err in
            guard let self = self, g == self.gen else { return }
            if let e = err as NSError? { self.fail(code: e.code, desc: e.localizedDescription, stage: "create", server: false); return }
            let st = Self.status(resp)
            guard st == 201 || st == 200, let d = d, let sid = Self.parseSid(d) else {
                self.fail(code: st, desc: "create: HTTP \(st)", stage: "create", server: st >= 400)
                return
            }
            self.sid = sid
            self.opened = Date()
            self.set(state: .open)
            Tinode.linia2Event?("lp-open", ["t": self.name, "ms": Int(Date().timeIntervalSince(self.connectingSince ?? Date()) * 1000),
                                            "proto": self.linia2NetProtocol ?? ""])
            self.lastRxAt = Date()
            self.delegate?.onConnected(connection: self)
            self.poll(g)
            self.pumpSend(g)
            if self.resilient { self.startWatchdog(g) }
        }.resume()
    }

    private func poll(_ g: Int) {
        if resilient { pollResilient(g); return }
        guard g == gen, let s = session, let req = request(sid: sid, body: nil) else { return }
        s.dataTask(with: req) { [weak self] d, resp, err in
            guard let self = self, g == self.gen else { return }
            if let e = err as NSError? {
                // LINIA2 (next24): звонок — держим sid до linia2StickySeconds (повтор раз в 1–2 с).
                if self.pollFailSince == nil { self.pollFailSince = Date() }
                let sticky = Self.linia2StickySeconds
                if sticky > 0, let since = self.pollFailSince, Date().timeIntervalSince(since) < sticky {
                    self.pollFails += 1
                    Tinode.linia2Event?("lp-poll-sticky", ["t": self.name, "code": e.code, "n": self.pollFails])
                    self.q.asyncAfter(deadline: .now() + (self.pollFails < 5 ? 1 : 2)) { self.poll(g) }
                    return
                }
                // Таймаут опроса (сервер отвечает за ~50 с): LINIA2_NET (1020) — один повтор с тем же sid (QUIC-поток мог
                // молча пропасть в сети; сессия на сервере жива — без переподключения и плашки), второй — обрыв.
                if (e.code != NSURLErrorTimedOut || self.pollFails == 0) && self.pollFails + 1 < Self.kMaxPollRetries {
                    self.pollFails += 1
                    Tinode.linia2Event?("lp-poll-retry", ["t": self.name, "code": e.code, "n": self.pollFails])
                    self.q.asyncAfter(deadline: .now() + 1) { self.poll(g) }
                    return
                }
                self.fail(code: e.code, desc: e.localizedDescription, stage: "poll", server: false)
                return
            }
            let st = Self.status(resp)
            switch st {
            case 200:
                self.pollFails = 0
                self.pollFailSince = nil
                self.lock.lock(); self.lastPollOKValue = Date(); self.lock.unlock()
                if let d = d, !d.isEmpty {
                    self.bytesIn += d.count
                    for text in Linia2TransportPlan.splitMessages(d) {
                        guard g == self.gen else { return }
                        self.delegate?.onMessage(connection: self, text: text)
                    }
                }
                self.poll(g)
            case 403, 404, 410:
                // Сессия на сервере истекла / неизвестна — новое подключение (вход заново).
                self.fail(code: st, desc: "session expired (HTTP \(st))", stage: "poll", server: true)
            default:
                // 502/503 (сервер перезапускается) и т.п. — повтор с тем же sid.
                if self.pollFails + 1 < Self.kMaxPollRetries {
                    self.pollFails += 1
                    Tinode.linia2Event?("lp-poll-retry", ["t": self.name, "http": st, "n": self.pollFails])
                    self.q.asyncAfter(deadline: .now() + 1) { self.poll(g) }
                } else {
                    self.fail(code: st, desc: "poll: HTTP \(st)", stage: "poll", server: true)
                }
            }
        }.resume()
    }

    func send(data: Data) {
        q.async {
            guard !self.finished, self.state == .connecting || self.state == .open else { return }
            self.outbox.append(data)
            self.pumpSend(self.gen)
        }
    }

    /// Отправка строго по одной (порядок сообщений сохраняется).
    private func pumpSend(_ g: Int, retried: Int = 0) {
        guard g == gen, !sending, state == .open, !outbox.isEmpty, let s = sendSession ?? session else { return }
        let body = outbox.removeFirst()
        guard let req = request(sid: sid, body: body) else { return }
        sending = true
        // LINIA2_NET (1020): {note} («печатает…», прочтение) ответа не ждёт — его потеря не повод рвать рабочий канал.
        let lossy = !Linia2TransportPlan.expectsReply(body)
        s.dataTask(with: req) { [weak self] _, resp, err in
            guard let self = self, g == self.gen else { return }
            self.sending = false
            if self.resilient, self.sendDoneResilient(g, body: body, lossy: lossy, err: err as NSError?, status: Self.status(resp),
                                                      retried: retried) {
                return
            }
            if lossy, err != nil || !(200..<300).contains(Self.status(resp)) {
                Tinode.linia2Event?("lp-note-drop", ["t": self.name, "code": (err as NSError?)?.code ?? Self.status(resp)])
                self.pumpSend(g)
                return
            }
            if let e = err as NSError?, Self.linia2StickySeconds > 0, retried < 3,
               e.code == NSURLErrorNotConnectedToInternet || e.code == NSURLErrorCannotConnectToHost
                || e.code == NSURLErrorCannotFindHost || e.code == NSURLErrorDNSLookupFailed {
                // LINIA2 (next24): звонок — сети нет / сервер недоступен: запрос точно не ушёл (не задвоится) — повторить
                // тем же sid, не закрывая сессию (к ней привязан звонок).
                Tinode.linia2Event?("lp-send-retry", ["t": self.name, "code": e.code, "n": retried + 1])
                self.outbox.insert(body, at: 0)
                self.q.asyncAfter(deadline: .now() + 1.5) { self.pumpSend(g, retried: retried + 1) }
                return
            }
            if let e = err as NSError? {
                // Повтор мог бы задвоить сообщение — сообщаем об обрыве (ожидающие ответа получат ошибку, вход — заново).
                self.fail(code: e.code, desc: e.localizedDescription, stage: "send", server: false)
                return
            }
            let st = Self.status(resp)
            guard (200..<300).contains(st) else {
                self.fail(code: st, desc: "send: HTTP \(st)", stage: "send", server: true)
                return
            }
            self.pumpSend(g)
        }.resume()
    }

    // MARK: LINIA2 (1025): устойчивый опрос

    private func event(_ name: String, _ extra: [String: Any]) {
        var e = extra
        e["t"] = self.name
        e["proto"] = protoNow
        Tinode.linia2Event?(name, e)
    }

    private func noteH3Fail(_ why: String) {
        guard http3, Self.linia2H3FallbackH2, !useH2 else { return }
        h3Fails += 1
        if h3Fails >= 2 {
            useH2 = true
            event("lp-h2-fallback", ["why": why])
        }
    }

    private func gotData() {
        lastRxAt = Date()
        replyWaitSince = nil
        h3Fails = 0
        lock.lock(); lastPollOKValue = Date(); lock.unlock()
    }

    /// Новый опрос сейчас же (прежний отменяется; его ответ игнорируется).
    private func restartPoll(_ g: Int, why: String) {
        guard g == gen, state == .open else { return }
        event("lp-retry", ["why": why, "silent_s": Int(Date().timeIntervalSince(lastRxAt))])
        pollFails += 1
        pollResilient(g)
    }

    private func pollResilient(_ g: Int) {
        guard g == gen, let s = session, let req = request(sid: sid, body: nil) else { return }
        pollToken += 1
        let token = pollToken
        pollTask?.cancel()
        let task = s.dataTask(with: req) { [weak self] d, resp, err in
            guard let self = self, g == self.gen, token == self.pollToken else { return }
            self.pollTask = nil
            if let e = err as NSError? {
                if Date().timeIntervalSince(self.lastRxAt) > Self.kSessionAliveS {
                    self.fail(code: e.code, desc: e.localizedDescription, stage: "poll", server: false)
                    return
                }
                if e.code == NSURLErrorTimedOut {
                    // Опрос без ответа pollTimeout с (сервер ответил бы пустым телом через ~49,5 с) — сразу новый.
                    if Self.linia2KeepaliveS > 0 {
                        self.event("lp-timeout", ["kind": "poll", "s": Int(self.pollTimeout)])
                        self.noteH3Fail("poll-timeout")
                    } else {
                        self.lastRxAt = Date()   // без keepalive молчание опроса — норма
                    }
                    self.pollResilient(g)
                    return
                }
                self.pollFails += 1
                if self.pollFails <= 3 || self.pollFails % 10 == 0 { self.event("lp-retry", ["why": "poll-err", "code": e.code, "n": self.pollFails]) }
                self.q.asyncAfter(deadline: .now() + 1) { if token == self.pollToken { self.pollResilient(g) } }
                return
            }
            let st = Self.status(resp)
            switch st {
            case 200:
                self.pollFails = 0
                self.pollFailSince = nil
                self.gotData()
                if let d = d, !d.isEmpty {
                    self.bytesIn += d.count
                    for text in Linia2TransportPlan.splitMessages(d) {
                        guard g == self.gen else { return }
                        // Ответ на наш keepalive — не для Tinode.
                        if text.contains("\"" + Self.kKeepalivePrefix) {
                            self.kaPending = nil
                            continue
                        }
                        self.delegate?.onMessage(connection: self, text: text)
                    }
                }
                self.pollResilient(g)
            case 403, 404, 410:
                self.fail(code: st, desc: "session expired (HTTP \(st))", stage: "poll", server: true)
            default:
                if Date().timeIntervalSince(self.lastRxAt) > Self.kSessionAliveS {
                    self.fail(code: st, desc: "poll: HTTP \(st)", stage: "poll", server: true)
                    return
                }
                self.pollFails += 1
                self.event("lp-retry", ["why": "poll-http", "http": st, "n": self.pollFails])
                self.q.asyncAfter(deadline: .now() + 1) { if token == self.pollToken { self.pollResilient(g) } }
            }
        }
        pollTask = task
        task.resume()
    }

    /// Раз в 2 с: keepalive, «ответ не пришёл за 8 с» → новый опрос, сессия мертва > 60 с → новая сессия.
    private func startWatchdog(_ g: Int) {
        watchdog?.cancel()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(300))
        t.setEventHandler { [weak self] in self?.watchdogTick(g) }
        watchdog = t
        t.resume()
    }

    private func watchdogTick(_ g: Int) {
        guard g == gen else { return }
        guard !finished, state == .open else { watchdog?.cancel(); watchdog = nil; return }
        let now = Date()
        let silent = now.timeIntervalSince(lastRxAt)
        if silent > Self.kSessionAliveS {
            fail(code: NSURLErrorTimedOut, desc: "long-poll silent \(Int(silent)) s", stage: "stall", server: false)
            return
        }
        if let ka = kaPending, now.timeIntervalSince(ka.at) > Self.kReplyWait {
            kaPending = nil
            event("lp-timeout", ["kind": "keepalive", "silent_s": Int(silent)])
            noteH3Fail("ka-timeout")
            restartPoll(g, why: "ka-timeout")
            return
        }
        if let w = replyWaitSince, now.timeIntervalSince(w) > Self.kReplyWait {
            replyWaitSince = nil
            event("lp-timeout", ["kind": "reply", "silent_s": Int(silent)])
            noteH3Fail("reply-timeout")
            restartPoll(g, why: "reply-timeout")
            return
        }
        let ka = Self.linia2KeepaliveS
        if ka > 0, kaPending == nil, silent >= ka, now.timeIntervalSince(lastKaAt) >= ka {
            kaSeq += 1
            lastKaAt = now
            let id = Self.kKeepalivePrefix + String(kaSeq)
            kaPending = (id, now)
            // {leave} топика, к которому сессия не подключена: сервер сразу отвечает (304 / ошибка) с этим id, без БД.
            let body = "{\"leave\":{\"id\":\"\(id)\",\"topic\":\"grpL2keepalive\"}}"
            outbox.append(Data(body.utf8))
            pumpSend(g)
        }
    }

    /// Итог отправки (устойчивый режим). true — обработано здесь.
    private func sendDoneResilient(_ g: Int, body: Data, lossy: Bool, err: NSError?, status: Int, retried: Int) -> Bool {
        let isKa = body.range(of: Data(Self.kKeepalivePrefix.utf8)) != nil
        if err == nil && (200..<300).contains(status) {
            if !lossy && !isKa && replyWaitSince == nil { replyWaitSince = Date() }
            pumpSend(g)
            return true
        }
        if lossy || isKa {
            if isKa { kaPending = nil }
            event("lp-retry", ["why": "send-drop", "code": err?.code ?? status, "ka": isKa ? 1 : 0])
            pumpSend(g)
            return true
        }
        if status == 403 || status == 404 || status == 410 { return false }   // сессии нет — как раньше (обрыв)
        if let e = err, e.code == NSURLErrorTimedOut {
            noteH3Fail("send-timeout")
            event("lp-timeout", ["kind": "send", "s": Int(sendTimeout)])
            // {pub}: сервер мог получить — ответ придёт опросом; повтор задвоил бы сообщение.
            let isPub = body.range(of: Data("\"pub\"".utf8)) != nil
            if !isPub && retried < 1 {
                outbox.insert(body, at: 0)
                pumpSend(g, retried: retried + 1)
            } else {
                pumpSend(g)
            }
            restartPoll(g, why: "send-timeout")
            return true
        }
        if Date().timeIntervalSince(lastRxAt) < Self.kSessionAliveS, retried < 3 {
            // Сеть/сервер недоступны — тем же sid через 1,5 с (сессия на сервере жива).
            event("lp-retry", ["why": "send-err", "code": err?.code ?? status, "n": retried + 1])
            outbox.insert(body, at: 0)
            q.asyncAfter(deadline: .now() + 1.5) { self.pumpSend(g, retried: retried + 1) }
            return true
        }
        return false
    }

    private func fail(code: Int, desc: String, stage: String, server: Bool) {
        guard !finished else { return }
        finished = true
        gen += 1
        teardown()
        set(state: .closed)
        Tinode.linia2Event?("lp-error", ["t": name, "stage": stage, "code": code, "desc": String(desc.prefix(120)),
                                         "open_s": Int(Date().timeIntervalSince(opened ?? Date())), "in_kb": bytesIn / 1024])
        delegate?.onDisconnected(connection: self, isServerOriginated: server,
                                 closeCode: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .abnormalClosure, reason: desc)
    }

    func close(byUs: Bool) {
        q.async {
            let st = self.state
            guard !self.finished, st == .connecting || st == .open else { return }
            self.finished = true
            self.gen += 1
            self.teardown()
            self.set(state: .closed)
            Tinode.linia2Event?("lp-close", ["t": self.name, "by": byUs ? "client" : "drop",
                                             "open_s": Int(Date().timeIntervalSince(self.opened ?? Date()))])
            self.delegate?.onDisconnected(connection: self, isServerOriginated: !byUs, closeCode: .goingAway,
                                          reason: byUs ? Tinode.linia2ClientCancelReason : "long-poll dropped")
        }
    }

    /// Живость: опрос отвечал недавно (сервер отвечает не реже ~50 с).
    func linia2Ping(timeout: TimeInterval, done: @escaping (Bool) -> Void) {
        lock.lock(); let last = lastPollOKValue; let st = stateValue; lock.unlock()
        // LINIA2 (1025): с keepalive данные приходят не реже ~12 с — молчание дольше 30 с уже плохой знак.
        let limit: TimeInterval = Self.linia2Resilient && Self.linia2KeepaliveS > 0 ? 30 : 65
        let ok = st == .open && (Date().timeIntervalSince(last) < limit || Date().timeIntervalSince(connectingSince ?? .distantPast) < limit)
        done(ok)
    }

    // MARK: URLSessionTaskDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let p = metrics.transactionMetrics.last?.networkProtocolName, !p.isEmpty else { return }
        lock.lock(); let changed = protoValue != p; protoValue = p; lock.unlock()
        if changed { Tinode.linia2Event?("lp-proto", ["t": name, "proto": p]) }
    }
}

// MARK: - Только автотесты: «WebSocket заблокирован» (как ТСПУ: подключение висит)

final class Linia2BlackholeTransport: Linia2Transport {
    private let lock = NSLock()
    private var stateValue: WebSocket.State = .unopened
    private var since: Date?
    var state: WebSocket.State { lock.lock(); defer { lock.unlock() }; return stateValue }
    var connectingSince: Date? { lock.lock(); defer { lock.unlock() }; return since }
    var linia2NetProtocol: String? { "blocked" }
    func connect(url: URL, apiKey: String) {
        lock.lock(); stateValue = .connecting; since = Date(); lock.unlock()
        Tinode.linia2Event?("ws-blocked-test", [:])
    }
    func close(byUs: Bool) { lock.lock(); stateValue = .closed; lock.unlock() }
    func send(data: Data) {}
    func linia2Ping(timeout: TimeInterval, done: @escaping (Bool) -> Void) { done(false) }
}

// MARK: - Проверка маршрута без входа (возврат на основной)

/// Открывает отдельное соединение по маршруту, отправляет {hi} и ждёт ответ сервера; закрывает. Вход не выполняется.
public final class Linia2RouteProbe: WebSocketConnectionDelegate {
    private var transport: Linia2Transport?
    private var done: ((Bool, String?) -> Void)?
    private let lock = NSLock()
    private var keepAlive: Linia2RouteProbe?
    /// LINIA2_NET (1020): holdSeconds > 0 — после первого ответа подождать столько и проверить второй ответ.
    private var hold: TimeInterval = 0
    private var replies = 0

    public static func probe(_ route: Linia2Route, apiKey: String, timeout: TimeInterval = 6, holdSeconds: TimeInterval = 0,
                             done: @escaping (_ ok: Bool, _ netProtocol: String?) -> Void) {
        let p = Linia2RouteProbe()
        p.done = done
        p.keepAlive = p
        p.hold = max(0, holdSeconds)
        guard let url = route.url() else { p.finish(false); return }
        let t: Linia2Transport
        switch route.kind {
        case .ws: t = Connection.linia2TestBlockWS ? Linia2BlackholeTransport() : WebSocket(timeout: timeout, delegate: p)
        case .lpH3: t = Linia2LongPoll(http3: true, delegate: p)
        case .lp: t = Linia2LongPoll(http3: false, delegate: p)
        }
        p.transport = t
        t.connect(url: url, apiKey: apiKey)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout + p.hold) { p.finish(false) }
    }

    private func finish(_ ok: Bool) {
        lock.lock()
        let d = done; done = nil
        let t = transport; transport = nil
        lock.unlock()
        guard let d = d else { return }
        let proto = t?.linia2NetProtocol
        t?.close(byUs: true)
        d(ok, proto)
        // Отпустить себя после закрытия (события закрытия приходят асинхронно и игнорируются).
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { self.keepAlive = nil }
    }

    func onConnected(connection: Linia2Transport) {
        let hi = "{\"hi\":{\"id\":\"l2probe\",\"ver\":\"0.22\",\"ua\":\"Linia2-probe\"}}"
        connection.send(data: Data(hi.utf8))
    }
    func onDisconnected(connection: Linia2Transport, isServerOriginated clean: Bool, closeCode: URLSessionWebSocketTask.CloseCode, reason: String) {
        finish(false)
    }
    func onError(connection: Linia2Transport, error: Error) {}
    func onMessage(connection: Linia2Transport, text: String) {
        guard text.contains("\"ctrl\"") else { finish(false); return }
        lock.lock(); replies += 1; let n = replies; let h = hold; lock.unlock()
        if h <= 0 || n >= 2 { finish(true); return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + h) { [weak connection] in
            let hi = "{\"hi\":{\"id\":\"l2probe2\",\"ver\":\"0.22\",\"ua\":\"Linia2-probe\"}}"
            connection?.send(data: Data(hi.utf8))
        }
    }
    func onMessage(connection: Linia2Transport, data: Data) {}
}

// MARK: - LINIA2 (next24): «лестница маскировки» звонка — ступени ICE/TURN
//
// 1 direct — напрямую / TURN 3478 (UDP/TCP), политика all (как раньше);
// 2 udp443 — TURN по UDP 443 (только relay; выключена, пока не включена features.turnUdp443);
// 3 tls443 — TURN TLS 443 по TCP (turns:…:443, только relay); «Всегда маскировать» (turnTlsOnly) — сразу она;
// 4 ru     — мост RU-TURN (сервер ставит его первым для российских IP; если он пришёл — начинаем с него).
// Нет медиа 5 с после ответа — ICE restart со следующей ступенью; рабочая запоминается для сети (тип + /16 srflx).
public enum Linia2IceStage: String, CaseIterable {
    case direct, udp443, tls443, ru

    /// Номер ступени (как в задаче владельца): 1…4.
    public var number: Int {
        switch self {
        case .direct: return 1
        case .udp443: return 2
        case .tls443: return 3
        case .ru: return 4
        }
    }
    /// Только через ретранслятор (iceTransportPolicy = relay).
    public var relayOnly: Bool { self != .direct }
}

public enum Linia2IceLadder {
    /// Разбор URL ICE-сервера: схема, хост, порт, транспорт.
    public static func parse(_ url: String) -> (scheme: String, host: String, port: Int?, transport: String?)? {
        guard let colon = url.firstIndex(of: ":") else { return nil }
        let scheme = String(url[..<colon]).lowercased()
        var rest = String(url[url.index(after: colon)...])
        var transport: String?
        if let q = rest.firstIndex(of: "?") {
            let query = rest[rest.index(after: q)...]
            for item in query.split(separator: "&") where item.lowercased().hasPrefix("transport=") {
                transport = String(item.dropFirst("transport=".count)).lowercased()
            }
            rest = String(rest[..<q])
        }
        var host = rest
        var port: Int?
        if rest.hasPrefix("[") {   // IPv6 [::1]:3478
            if let end = rest.firstIndex(of: "]") {
                host = String(rest[rest.index(after: rest.startIndex)..<end])
                let after = rest[rest.index(after: end)...]
                if after.hasPrefix(":") { port = Int(after.dropFirst()) }
            }
        } else if let c = rest.lastIndex(of: ":") {
            host = String(rest[..<c])
            port = Int(rest[rest.index(after: c)...])
        }
        guard !host.isEmpty else { return nil }
        return (scheme, host.lowercased(), port, transport)
    }

    /// Ступень URL. `mainHosts` — адреса наших TURN (не мост); TURN на другом адресе — мост RU (ступень 4).
    /// STUN (stun:) — ступень 1.
    public static func stage(of url: String, mainHosts: Set<String>, ruHosts: Set<String> = []) -> Linia2IceStage? {
        guard let u = parse(url) else { return nil }
        switch u.scheme {
        case "stun", "stuns":
            return .direct
        case "turns":
            return .tls443
        case "turn":
            if ruHosts.contains(u.host) { return .ru }
            if u.port == 443 && (u.transport == nil || u.transport == "udp") { return .udp443 }
            if !mainHosts.isEmpty && !mainHosts.contains(u.host) { return .ru }
            return .direct
        default:
            return nil
        }
    }

    /// Порядок ступеней для звонка.
    ///  - `available` — ступени, для которых есть URL;
    ///  - `order` — порядок с сервера (features.iceStages), иначе встроенный;
    ///  - `ruFirst` — сервер поставил мост RU первым (российский IP) — начинать с него;
    ///  - `udp443Enabled` — ступень 2 включена (features.turnUdp443);
    ///  - `tlsOnly` — «Всегда маскировать»: только ступень 3.
    public static func plan(available: Set<Linia2IceStage>, order: [String]?, ruFirst: Bool,
                            udp443Enabled: Bool, tlsOnly: Bool) -> [Linia2IceStage] {
        if tlsOnly { return available.contains(.tls443) ? [.tls443] : [.direct] }
        var base: [Linia2IceStage] = (order ?? []).compactMap { Linia2IceStage(rawValue: $0) }
        if base.isEmpty {
            base = ruFirst ? [.ru, .direct, .udp443, .tls443] : [.direct, .udp443, .tls443, .ru]
        }
        var seen = Set<Linia2IceStage>()
        let out = base.filter { st in
            guard seen.insert(st).inserted else { return false }
            if st == .direct { return true }   // напрямую — всегда возможна
            if st == .udp443 && !udp443Enabled { return false }
            return available.contains(st)
        }
        return out.isEmpty ? [.direct] : out
    }

    /// С какой ступени начинать: запомненная для этой сети (если есть в плане), иначе первая.
    public static func startIndex(plan: [Linia2IceStage], remembered: Linia2IceStage?) -> Int {
        if let r = remembered, let i = plan.firstIndex(of: r) { return i }
        return 0
    }

    /// Ключ сети без разрешений: тип интерфейса + /16 публичного IPv4 (srflx), для IPv6 — первые 32 бита.
    public static func networkKey(interface: String, publicIP: String?) -> String {
        guard let ip = publicIP, !ip.isEmpty else { return interface }
        if ip.contains(":") {
            let parts = ip.split(separator: ":", omittingEmptySubsequences: false).prefix(2).map(String.init)
            return interface + "/" + parts.joined(separator: ":")
        }
        let p = ip.split(separator: ".")
        guard p.count == 4 else { return interface }
        return interface + "/" + String(p[0]) + "." + String(p[1])
    }

    /// URL этой ступени из списка (для relay-ступеней — только они; для direct — всё, кроме выключенной UDP 443).
    public static func urls(_ all: [String], for stage: Linia2IceStage, mainHosts: Set<String>,
                            ruHosts: Set<String> = [], udp443Enabled: Bool) -> [String] {
        if stage == .direct {
            return all.filter { u in
                let s = self.stage(of: u, mainHosts: mainHosts, ruHosts: ruHosts)
                return s != nil && (s != .udp443 || udp443Enabled)
            }
        }
        return all.filter { self.stage(of: $0, mainHosts: mainHosts, ruHosts: ruHosts) == stage }
    }
}

// MARK: - LINIA2 (1025): сигнализация звонка v2 (резерв через /invite/api/call-sig) и правила медиа — чистая логика
//
// Контракт — /opt/linia2/CONTRACTS.md, «Сигнализация звонка v2 (1025)». Здесь — то, что проверяется юнит-тестами:
// id сигналов и отбрасывание дублей (Tinode-копия несёт тот же id в поле l2id), разбор ответа fetch, ufrag кандидата,
// «медиа идёт» (растут входящие И исходящие аудиобайты два замера подряд), «Плохая связь» (RTT / потери за 5 с),
// ступени видео (360p/15 → ниже → выкл.; звук важнее).
public enum Linia2CallSigLogic {
    /// Новый id сигнала: «o-…» offer, «a-…» answer, «c-…» кандидат, «h-…» hangup, «ac-…» accept, «r-…» offer-req.
    public static func newId(_ kind: String) -> String {
        let p: String
        switch kind {
        case "offer": p = "o"
        case "answer": p = "a"
        case "cand": p = "c"
        case "hangup": p = "h"
        case "accept": p = "ac"
        case "offer-req": p = "r"
        default: p = "x"
        }
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return p + "-" + String((0..<12).map { _ in chars[Int.random(in: 0..<chars.count)] })
    }

    /// JSONValue → объект для JSONSerialization.
    public static func any(_ v: JSONValue) -> Any {
        switch v {
        case .string(let s): return s
        case .int(let i): return i
        case .int64(let i): return i
        case .double(let d): return d
        case .bool(let b): return b
        case .dict(let d): return d.mapValues { any($0) }
        case .array(let a): return a.map { any($0) }
        case .bytes(let b): return b.base64EncodedString()
        case .null: return NSNull()
        }
    }

    /// Объект JSONSerialization → JSONValue (числа: целые — int, остальные — double; NSNumber-логическое — bool).
    public static func jsonValue(_ a: Any) -> JSONValue? {
        switch a {
        case let s as String: return .string(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            if CFNumberIsFloatType(n as CFNumber) { return .double(n.doubleValue) }
            return .int(n.intValue)
        case let d as [String: Any]:
            var out: [String: JSONValue] = [:]
            for (k, v) in d { if let j = jsonValue(v) { out[k] = j } }
            return .dict(out)
        case let arr as [Any]: return .array(arr.compactMap { jsonValue($0) })
        case is NSNull: return .null
        default: return nil
        }
    }

    /// Сигнал из ответа fetch.
    public struct Item: Equatable {
        public let n: Int
        public let id: String
        public let kind: String
        public let payload: [String: JSONValue]
        public init(n: Int, id: String, kind: String, payload: [String: JSONValue]) {
            self.n = n; self.id = id; self.kind = kind; self.payload = payload
        }
    }

    /// {"ok":true,"items":[{n,id,kind,from,t,payload}],"next":N} → сигналы по возрастанию n и курсор.
    /// Записи без id/kind пропускаются; next нет — максимум n.
    public static func parseFetch(_ json: [String: Any]?) -> (items: [Item], next: Int?) {
        guard let json = json else { return ([], nil) }
        var out: [Item] = []
        for raw in (json["items"] as? [Any]) ?? [] {
            guard let e = raw as? [String: Any], let id = e["id"] as? String, !id.isEmpty,
                  let kind = e["kind"] as? String, !kind.isEmpty else { continue }
            let n = (e["n"] as? NSNumber)?.intValue ?? 0
            var payload: [String: JSONValue] = [:]
            if let p = e["payload"], case .dict(let d)? = jsonValue(p) { payload = d }
            out.append(Item(n: n, id: id, kind: kind, payload: payload))
        }
        out.sort { $0.n < $1.n }
        var next = (json["next"] as? NSNumber)?.intValue
        if next == nil, let m = out.map({ $0.n }).max(), m > 0 { next = m }
        return (out, next)
    }

    /// ufrag кандидата: поле usernameFragment или « ufrag X» в строке candidate.
    public static func candidateUfrag(_ d: [String: JSONValue]) -> String? {
        if case .string(let u)? = d["usernameFragment"], !u.isEmpty { return u }
        guard case .string(let c)? = d["candidate"] else { return nil }
        let t = c.split(separator: " ").map(String.init)
        if let i = t.firstIndex(of: "ufrag"), i + 1 < t.count { return t[i + 1] }
        return nil
    }

    /// Полный ufrag из SDP (a=ice-ufrag:).
    public static func sdpUfrag(_ sdp: String) -> String? {
        for line in sdp.components(separatedBy: "\n") where line.hasPrefix("a=ice-ufrag:") {
            let u = line.dropFirst("a=ice-ufrag:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            return u.isEmpty ? nil : u
        }
        return nil
    }

    /// next30: тот же offer повторно — SDP совпадает без учёта строки «o=» (версия сессии меняется при повторном
    /// createOffer) и с тем же ufrag. Другой ufrag (ICE restart) или другие медиа — не тот же.
    public static func sameOffer(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        guard let ua = sdpUfrag(a), ua == sdpUfrag(b) else { return false }
        func norm(_ s: String) -> [String] {
            s.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("o=") }
        }
        return norm(a) == norm(b)
    }

    /// Кандидат прошлого ICE (ufrag одного из прежних описаний собеседника, не текущего) — отбросить.
    public static func isStaleCandidate(ufrag: String?, current: String?, previous: Set<String>) -> Bool {
        guard let u = ufrag, !u.isEmpty else { return false }
        if let c = current, c == u { return false }
        return previous.contains(u)
    }
}

/// next30 (features.callGlareMerge): встречный вызов — оба нажали «позвонить» друг другу одновременно. Сервер
/// принимает первое приглашение, второму отвечает 486 (busy here). У получившего 486 входящий от того же собеседника
/// не сбрасывается «занято», а принимается автоматически (как в WhatsApp); свой исходящий закрывается тихо.
public enum Linia2GlareLogic {
    /// Входящий — встречный: наш исходящий в том же чате ещё без seq (сервер его не принял), входящий — от собеседника.
    public static func isGlare(outTopic: String, outFrom: String, outSeq: Int, myUid: String?,
                               inTopic: String, inFrom: String) -> Bool {
        guard let me = myUid, !me.isEmpty, outFrom == me, !inFrom.isEmpty, inFrom != me else { return false }
        return outTopic == inTopic && outSeq <= 0
    }

    /// Отложенный встречный входящий ещё годен для автоответа (не старше `window` с).
    public static func usable(stashedAt: Date, now: Date = Date(), window: TimeInterval = 8) -> Bool {
        let age = now.timeIntervalSince(stashedAt)
        return age >= 0 && age <= window
    }

    /// 486 по нашему приглашению: «принять встречный» — если он уже есть (или придёт за `wait` с после 486).
    public static func mergeOnBusy(busyAt: Date?, topic: String, busyTopic: String?, now: Date = Date(), wait: TimeInterval = 3.5) -> Bool {
        guard let b = busyAt, busyTopic == topic else { return false }
        let age = now.timeIntervalSince(b)
        return age >= 0 && age <= wait
    }
}

/// Увиденные id сигналов (оба пути) — 60 с.
public final class Linia2SeenIds {
    private var seen: [String: Date] = [:]
    private let ttl: TimeInterval
    private let lock = NSLock()
    public init(ttl: TimeInterval = 60) { self.ttl = ttl }

    /// true — id встречается впервые (обработать); false — дубль.
    public func firstTime(_ id: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if seen.count > 400 { seen = seen.filter { now.timeIntervalSince($0.value) < ttl } }
        if let t = seen[id], now.timeIntervalSince(t) < ttl { return false }
        seen[id] = now
        return true
    }
    public func contains(_ id: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return seen[id].map { now.timeIntervalSince($0) < ttl } ?? false
    }
}

/// «Медиа идёт» — ICE connected и растут входящие И исходящие аудиобайты два замера подряд (исходящие не нужны,
/// если отправка и не ожидается: микрофон выключен/запрещён, удержание).
public struct Linia2MediaFlow {
    public private(set) var ok = false
    private var prevRx: Double = -1
    private var prevTx: Double = -1
    private var streak = 0
    public static let need = 2
    public init() {}

    /// Замер статистики; true — медиа только что пошло (один раз).
    public mutating func sample(rx: Double, tx: Double, iceConnected: Bool, txExpected: Bool) -> Bool {
        defer { prevRx = rx; prevTx = tx }
        guard !ok else { return false }
        guard iceConnected, prevRx >= 0 else { streak = 0; return false }
        // Тот же замер (статистика движка WKWebView обновляется раз в 2 с) — не новый: не считать и не сбрасывать.
        if rx == prevRx && tx == prevTx { return false }
        let rxGrew = rx > prevRx
        let txGrew = tx > prevTx || !txExpected
        streak = (rxGrew && txGrew) ? streak + 1 : 0
        if streak >= Self.need { ok = true; return true }
        return false
    }
}

/// Потери входящего аудио за окно (по умолчанию 5 с): Δlost / (Δlost + Δreceived).
public struct Linia2LossWindow {
    private var samples: [(t: Date, lost: Double, recv: Double)] = []
    private let window: TimeInterval
    public init(window: TimeInterval = 5) { self.window = window }

    public mutating func add(lost: Double, received: Double, now: Date = Date()) -> Double {
        samples.append((now, lost, received))
        // Самый старый замер окна — не старше window (но хотя бы один предыдущий).
        while samples.count > 2, now.timeIntervalSince(samples[1].t) >= window { samples.removeFirst() }
        guard let first = samples.first, samples.count >= 2 else { return 0 }
        let dl = max(0, lost - first.lost), dr = max(0, received - first.recv)
        return dl + dr > 0 ? dl / (dl + dr) : 0
    }
}

public enum Linia2NetQuality {
    /// «Плохая связь»: RTT > rttLimitMs или потери > lossLimit (доля).
    public static func isBad(rttMs: Double, loss: Double, rttLimitMs: Double = 400, lossLimit: Double = 0.05) -> Bool {
        rttMs > rttLimitMs || loss > lossLimit
    }
    /// «Очень плохая» — повод выключить видео: RTT > 2,5 порога или потери > 3 порогов.
    public static func isVeryBad(rttMs: Double, loss: Double, rttLimitMs: Double = 400, lossLimit: Double = 0.05) -> Bool {
        rttMs > rttLimitMs * 2.5 || loss > lossLimit * 3
    }
}

/// Ступени исходящего видео: off (выключено из-за сети, звук важнее) → low 320×180/12 → start 640×360/15 → high 1280×720/24.
/// Старт — start (360p/15). Плохая связь 4 с — на ступень ниже; очень плохая 6 с на low — off; хорошая 15 с — выше.
public struct Linia2VideoAdapter {
    public enum Level: Int, Comparable {
        case off = 0, low, start, high
        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
        public var width: Int32 { self == .high ? 1280 : (self == .start ? 640 : 320) }
        public var height: Int32 { self == .high ? 720 : (self == .start ? 360 : 180) }
        public var fps: Int32 { self == .high ? 24 : (self == .start ? 15 : 12) }
        public var maxBitrate: Int { self == .high ? 1_500_000 : (self == .start ? 500_000 : 150_000) }
    }
    public private(set) var level: Level = .start
    private var badSince: Date?
    private var veryBadSince: Date?
    private var goodSince: Date?
    public var downAfter: TimeInterval = 4
    public var offAfter: TimeInterval = 6
    public var upAfter: TimeInterval = 15
    public init() {}

    /// Замер качества; новая ступень — если сменилась.
    public mutating func update(bad: Bool, veryBad: Bool, now: Date = Date()) -> Level? {
        if bad || veryBad {
            goodSince = nil
            if badSince == nil { badSince = now }
            if veryBad { if veryBadSince == nil { veryBadSince = now } } else { veryBadSince = nil }
        } else {
            badSince = nil; veryBadSince = nil
            if goodSince == nil { goodSince = now }
        }
        var next = level
        if level == .low, let v = veryBadSince, now.timeIntervalSince(v) >= offAfter {
            next = .off
        } else if level > .low, let b = badSince, now.timeIntervalSince(b) >= downAfter {
            next = Level(rawValue: level.rawValue - 1) ?? .low
        } else if level < .high, let g = goodSince, now.timeIntervalSince(g) >= upAfter {
            next = Level(rawValue: level.rawValue + 1) ?? .high
        }
        guard next != level else { return nil }
        level = next
        // Новый отсчёт после смены ступени.
        badSince = (bad || veryBad) ? now : nil
        veryBadSince = veryBad ? now : nil
        goodSince = (bad || veryBad) ? nil : now
        return next
    }
}
