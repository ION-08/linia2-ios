//
//  Linia2Turn.swift
//  Линия 2.0: временные данные TURN для звонков.
//  Сервер Tinode до входа отдаёт только STUN; TURN (логин/пароль на 12 часов) выдаёт
//  /invite/api/turn по токену вошедшего пользователя. Чужие не могут пользоваться нашим TURN.
//

import Foundation
import Network
import TinodeSDK
import TinodiosDB
import WebRTC

final class Linia2Turn {
    static let shared = Linia2Turn()

    private struct Server: Codable {
        let urls: [String]
        let username: String
        let credential: String
    }

    private let queue = DispatchQueue(label: "info.codix.liniya2.turn")
    private var servers: [Server] = []
    private var validUntil = Date.distantPast
    private var inFlight = false
    private let kCache = "linia2.turn.cache"

    private struct Stored: Codable { let servers: [Server]; let validUntil: Date; var policy: String? }
    /// LINIA2 (next24): сервер просит «только relay» (features.turnTlsOnly, «Всегда маскировать»).
    private var policyRelay = false
    var serverPolicyRelay: Bool { queue.sync { policyRelay } }
    /// Автотест -l2-test-turn-late: «данных TURN нет» до этого момента.
    private var testBlockedUntil: Date?
    private var testBlocked: Bool { (testBlockedUntil.map { $0 > Date() }) ?? false }

    /// Автотест -l2-test-turn-late: начало звонка — TURN «недоступен» 3 с (один раз за запуск).
    func linia2TestBlockForCall() {
        guard Linia2TestHook.turnLate else { return }
        queue.sync { if testBlockedUntil == nil { testBlockedUntil = Date().addingTimeInterval(3) } }
    }

    /// LINIA2 (next24): дождаться действующих данных TURN (не дольше timeout), без блокировки главного потока.
    func whenFresh(timeout: TimeInterval, _ done: @escaping (Bool) -> Void) {
        let deadline = Date().addingTimeInterval(timeout)
        prefetch()
        func check() {
            if hasFresh { done(true); return }
            if Date() >= deadline { done(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { check() }
        }
        DispatchQueue.main.async { check() }
    }

    private init() {
        // LINIA2: кэш на диске (TTL сервера, обычно 12 ч) — при холодном старте от входящего звонка TURN уже есть.
        if let d = UserDefaults.standard.data(forKey: kCache), let st = try? JSONDecoder().decode(Stored.self, from: d),
           st.validUntil.timeIntervalSinceNow > 600 {
            servers = st.servers
            validUntil = st.validUntil
            policyRelay = st.policy == "relay"
        }
    }

    /// LINIA2 (1018): есть действующие данные TURN — соединение можно создать заранее без ожидания сервера.
    var hasFresh: Bool { queue.sync { !testBlocked && validUntil.timeIntervalSinceNow > 60 && !servers.isEmpty } }

    /// Обновляет данные в фоне, если их нет или скоро истекут.
    func prefetch() {
        queue.async { self.fetchIfNeeded(completion: nil) }
    }

    /// Возвращает TURN-серверы для звонка; при необходимости ждёт ответа сервера (не дольше `timeout`).
    /// LINIA2: если в кэше есть действующие — сразу, без ожидания (раньше главный поток ждал до 4 с при каждом
    /// создании соединения — отсюда задержка ответа на offer); ожидание — только когда кэша нет совсем.
    func iceServers(timeout: TimeInterval = 1.5) -> [RTCIceServer] {
        if queue.sync(execute: { testBlocked }) { return [] }
        let cached: [Server] = queue.sync { validUntil.timeIntervalSinceNow > 60 ? servers : [] }
        if !cached.isEmpty {
            if validUntil.timeIntervalSinceNow < 3600 { prefetch() }
            return cached.map { RTCIceServer(urlStrings: Self.withTcpFallback($0.urls), username: $0.username, credential: $0.credential) }
        }
        let sem = DispatchSemaphore(value: 0)
        var result: [Server] = []
        queue.async {
            self.fetchIfNeeded { list in
                result = list
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + timeout)
        return result.map { RTCIceServer(urlStrings: Self.withTcpFallback($0.urls), username: $0.username, credential: $0.credential) }
    }

    /// LINIA2: запасной путь TURN через TCP (сети, где UDP закрыт или рвётся при смене сети): для каждого
    /// `turn:хост:порт` (UDP или без указания транспорта) добавляется `?transport=tcp`, если сервер его не прислал.
    /// `turns:` (TLS) оставляем как есть. Сервер Линии сейчас отдаёт udp и tcp — тогда список не меняется.
    static func withTcpFallback(_ urls: [String]) -> [String] {
        var out = urls
        for u in urls where u.hasPrefix("turn:") {
            let base = u.components(separatedBy: "?").first ?? u
            let query = u.contains("?") ? (u.components(separatedBy: "?").last ?? "") : ""
            guard !query.contains("transport=tcp") else { continue }
            let tcp = base + "?transport=tcp"
            if !out.contains(tcp) { out.append(tcp) }
        }
        return out
    }

    // Вызывается только на `queue`.
    private func fetchIfNeeded(completion: (([Server]) -> Void)?) {
        if !servers.isEmpty && validUntil.timeIntervalSinceNow > 600 {
            completion?(servers)
            return
        }
        guard let token = Cache.tinode.authToken, !token.isEmpty,
              let url = URL(string: Linia2API.base + "turn") else {
            completion?(servers)
            return
        }
        if inFlight && completion == nil { return }
        inFlight = true
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        // LINIA2_NET (1020): HTTP/3 и хост рабочего маршрута, с повторами (обычный HTTPS до основного домена из России
        // режется — звонок 28.11: turn=false, iceServers=1).
        let t0 = Date()
        Linia2API.send(req, retries: 2) { data, resp, err in
            var parsed: [Server] = []
            var ttl: Double = 0
            var policy: String?
            if let data = data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = json["iceServers"] as? [[String: Any]] {
                ttl = json["ttl"] as? Double ?? 0
                policy = json["policy"] as? String
                for item in list {
                    guard let user = item["username"] as? String, let cred = item["credential"] as? String else { continue }
                    let urls = (item["urls"] as? [String]) ?? [(item["urls"] as? String)].compactMap { $0 }
                    if !urls.isEmpty { parsed.append(Server(urls: urls, username: user, credential: cred)) }
                }
            }
            Linia2LaunchLog.shared.step("turn-fetch", ["ok": parsed.isEmpty ? 0 : 1, "ms": Int(Date().timeIntervalSince(t0) * 1000),
                                                     "http": (resp as? HTTPURLResponse)?.statusCode ?? 0,
                                                     "err": (err as NSError?)?.code ?? 0, "host": url.host ?? ""])
            self.queue.async {
                self.inFlight = false
                if !parsed.isEmpty {
                    self.servers = parsed
                    self.validUntil = Date().addingTimeInterval(ttl > 0 ? ttl : 3600)
                    self.policyRelay = policy == "relay"
                    if let d = try? JSONEncoder().encode(Stored(servers: parsed, validUntil: self.validUntil, policy: policy)) {
                        UserDefaults.standard.set(d, forKey: self.kCache)
                    }
                }
                completion?(self.servers)
            }
        }
    }
}


// MARK: - LINIA2 (next24): лестница маскировки звонка (см. Linia2IceLadder в TinodeSDK)
//
// Ступени: 1 напрямую / TURN 3478; 2 TURN UDP 443 (features.turnUdp443, выключена); 3 TURN TLS 443; 4 мост RU-TURN.
// Начало: запомненная для этой сети ступень, иначе первая (мост RU — если сервер прислал его первым);
// «Всегда маскировать» (features.turnTlsOnly / policy=relay с сервера) — сразу ступень 3.
// Сеть — тип интерфейса (NWPath) + /16 публичного адреса из srflx (без SSID и оператора — без разрешений).
enum Linia2CallLadder {
    private static let kStages = "linia2.ice.stages"
    private static let kIP = "linia2.ice.ip."
    private static let monitorQueue = DispatchQueue(label: "info.codix.liniya2.ice-path")
    private static let lock = NSLock()
    private static var ifaceValue = "other"
    private static var monitor: NWPathMonitor?

    /// Следить за типом сети (запуск — при первом звонке).
    static func start() {
        lock.lock(); defer { lock.unlock() }
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { path in
            let t = path.usesInterfaceType(.wifi) ? "wifi" : (path.usesInterfaceType(.cellular) ? "cell" :
                    (path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"))
            Linia2CallLadder.setInterface(t)
        }
        m.start(queue: monitorQueue)
        monitor = m
    }

    private static func setInterface(_ t: String) {
        lock.lock(); ifaceValue = t; lock.unlock()
    }

    /// Тип сети: wifi / cell / wired / other (автотест -l2-test-cellular — «cell»).
    static var interface: String {
        if Linia2TestHook.cellular { return "cell" }
        lock.lock(); defer { lock.unlock() }
        return ifaceValue
    }
    static var isCellular: Bool { interface == "cell" }

    static var udp443Enabled: Bool { Linia2Config.shared.feature("turnUdp443", default: false) }
    static var tlsOnly: Bool { Linia2Config.shared.feature("turnTlsOnly", default: false) || Linia2Turn.shared.serverPolicyRelay }
    static var enabled: Bool { Linia2Config.shared.feature("iceLadder", default: true) }

    /// Наши TURN (не мост): адреса из turns:-URL (и без «turn.»), адреса сервера.
    static func mainHosts(_ servers: [RTCIceServer]) -> Set<String> {
        var h = Set(SharedUtils.linia2Hosts.map { $0.lowercased() })
        for s in servers {
            for u in s.urlStrings {
                guard let p = Linia2IceLadder.parse(u), p.scheme == "turns" else { continue }
                h.insert(p.host)
                if p.host.hasPrefix("turn.") { h.insert(String(p.host.dropFirst(5))) }
            }
        }
        for x in Linia2Config.shared.strings("features", "iceMainHosts") ?? [] { h.insert(x.lowercased()) }
        return h
    }
    static var ruHosts: Set<String> {
        Set((Linia2Config.shared.strings("features", "iceRuHosts") ?? ["91.198.166.27"]).map { $0.lowercased() })
    }

    /// Ступень 2 (UDP 443): URL с сервера (features.turnUdp443Urls) — добавляются к TURN-серверу с паролем.
    static func withUdp443(_ servers: [RTCIceServer]) -> [RTCIceServer] {
        guard udp443Enabled, let extra = Linia2Config.shared.strings("features", "turnUdp443Urls"), !extra.isEmpty,
              let turn = servers.first(where: { $0.username != nil && !($0.username ?? "").isEmpty }) else { return servers }
        let have = Set(servers.flatMap { $0.urlStrings })
        let add = extra.filter { $0.hasPrefix("turn:") && !have.contains($0) }
        guard !add.isEmpty else { return servers }
        return servers + [RTCIceServer(urlStrings: add, username: turn.username, credential: turn.credential)]
    }

    /// План ступеней для этого набора серверов.
    static func plan(_ servers: [RTCIceServer]) -> [Linia2IceStage] {
        guard enabled else { return tlsOnly ? [.tls443] : [.direct] }
        let hosts = mainHosts(servers), ru = ruHosts
        let urls = servers.flatMap { $0.urlStrings }
        var avail = Set<Linia2IceStage>()
        for u in urls { if let st = Linia2IceLadder.stage(of: u, mainHosts: hosts, ruHosts: ru) { avail.insert(st) } }
        let firstTurn = urls.first { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") }
        let ruFirst = firstTurn.map { Linia2IceLadder.stage(of: $0, mainHosts: hosts, ruHosts: ru) == .ru } ?? false
        return Linia2IceLadder.plan(available: avail, order: Linia2Config.shared.strings("features", "iceStages"),
                                    ruFirst: ruFirst, udp443Enabled: udp443Enabled, tlsOnly: tlsOnly)
    }

    /// Серверы и политика для ступени. Для ступени без URL — всё как есть (политика all).
    static func configure(_ cfg: RTCConfiguration, stage: Linia2IceStage, all: [RTCIceServer]) {
        let hosts = mainHosts(all), ru = ruHosts
        var out: [RTCIceServer] = []
        for s in all {
            let urls = Linia2IceLadder.urls(s.urlStrings, for: stage, mainHosts: hosts, ruHosts: ru, udp443Enabled: udp443Enabled)
            guard !urls.isEmpty else { continue }
            if let u = s.username {
                out.append(RTCIceServer(urlStrings: urls, username: u, credential: s.credential))
            } else {
                out.append(RTCIceServer(urlStrings: urls))
            }
        }
        if out.isEmpty {
            cfg.iceServers = all
            cfg.iceTransportPolicy = .all
            return
        }
        cfg.iceServers = out
        cfg.iceTransportPolicy = stage.relayOnly ? .relay : .all
    }

    /// Кратко о URL ступени для диагностики: «turn-udp,turns» и т.п.
    static func urlKinds(_ servers: [RTCIceServer]) -> String {
        var kinds: [String] = []
        for u in servers.flatMap({ $0.urlStrings }) {
            guard let p = Linia2IceLadder.parse(u) else { continue }
            let k = p.scheme + (p.transport.map { "-" + $0 } ?? "") + (p.port.map { ":\($0)" } ?? "")
            if !kinds.contains(k) { kinds.append(k) }
        }
        return kinds.joined(separator: ",")
    }

    // MARK: Запомненная ступень для сети

    static func notePublicIP(_ ip: String) {
        UserDefaults.standard.set(ip, forKey: kIP + interface)
    }
    static var networkKey: String {
        Linia2IceLadder.networkKey(interface: interface, publicIP: UserDefaults.standard.string(forKey: kIP + interface))
    }
    static func remembered() -> Linia2IceStage? {
        guard let d = UserDefaults.standard.dictionary(forKey: kStages), let e = d[networkKey] as? [String: Any],
              let id = e["s"] as? String, let at = e["t"] as? Double,
              Date().timeIntervalSince1970 - at < 7 * 24 * 3600 else { return nil }
        return Linia2IceStage(rawValue: id)
    }
    static func remember(_ stage: Linia2IceStage) {
        guard !Linia2TestHook.enabled || ProcessInfo.processInfo.environment["L2_TEST_REMEMBER"] == "1" else { return }
        var d = UserDefaults.standard.dictionary(forKey: kStages) ?? [:]
        d[networkKey] = ["s": stage.rawValue, "t": Date().timeIntervalSince1970]
        if d.count > 30 { d = d.filter { (($0.value as? [String: Any])?["t"] as? Double ?? 0) > Date().timeIntervalSince1970 - 7 * 24 * 3600 } }
        UserDefaults.standard.set(d, forKey: kStages)
    }
}
