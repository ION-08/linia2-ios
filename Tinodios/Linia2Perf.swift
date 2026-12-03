//
//  Linia2Perf.swift
//  LINIA2 (1027, п. 5.6 владельца): скорость и плавность — замеры в приложении.
//
//  Флаг app-config: features.perfMetrics (по умолчанию включён). Выключен — ничего не замеряется и не отправляется.
//  Звонки не затрагиваются: таймер кадров (CADisplayLink) работает только пока пользователь прокручивает ленту/список
//  и один-два кадра после запуска / открытия чата.
//
//  Журнал запуска (call-diag, sid «launch-<lid>», см. Linia2LaunchLog) — шаги:
//    • first-frame   {v: мс от старта процесса до первого кадра, pw: предзапуск iOS (отсчёт от didFinishLaunching), dev, lock};
//    • chatlist-ms   {v: мс от старта процесса до отрисованного списка (≥ 1 чат), n};
//    • chat-open-ms  {v: мс от нажатия на чат до кадра с сообщениями, n: сообщений, conn} — не больше 30 за сеанс;
//    • perf-session  {feed_ms, feed_s, feed_r, list_ms, list_s, list_r, co_n, co_med, mem} — итог сеанса при уходе в фон
//      (hitch: *_ms — сумма опозданий кадров, *_s — секунды прокрутки, *_r — мс/с; mem — пик phys_footprint, МБ).
//  MetricKit MXMetricPayload (раз в сутки) → call-diag sid «perf-ios-<id>», topic «perf», событие type «mx-perf»
//  (контракт «Скорость» в /opt/linia2/CONTRACTS.md). Админка → «Скорость» (auth/admin_perf.py).
//  os_signpost (Instruments, XCTOSSignpostMetric): подсистема info.codix.liniya2, категория perf —
//  интервалы launch, chatlist, chat-open, scroll-feed, scroll-list. MetricKit: mxSignpost «chat-open» (signpostMetrics → so_chat_*),
//  extendLaunchMeasurement «chatlist» (iOS 16+, launch_ext_*). Рекомендации — /opt/linia2/docs/perf-research.md, раздел 4.
//

import Darwin
import Foundation
import MetricKit
import os
import UIKit

enum Linia2Perf {
    static var enabled: Bool { Linia2Config.shared.feature("perfMetrics") }
    static let signposter = OSSignposter(subsystem: "info.codix.liniya2", category: "perf")

    // MARK: Начало отсчёта

    /// Время старта процесса (sysctl, p_starttime); nil — не удалось.
    static let processStart: Date? = {
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &kinfo, &size, nil, 0) == 0 else { return nil }
        let t = kinfo.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000)
    }()

    private static var origin = Date()
    private static var prewarmed = false
    private static var coldForeground = false
    private static var launchState: OSSignpostIntervalState?
    private static var listState: OSSignpostIntervalState?
    private static var listLogged = false
    private static var extended = false
    /// MetricKit: свои интервалы (signpostMetrics в MXMetricPayload) — «chat-open».
    private static let mxLog = MXMetricManager.makeLogHandle(category: "perf")
    private static var mxOpenID: OSSignpostID?

    /// Тестовый крючок (-l2-uitest): ff — первый кадр, co — последнее открытие чата (мс).
    static var ffMs = -1
    static var lastChatOpenMs = -1

    static var deviceModel: String = {
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in String(decoding: raw.prefix { b in b != 0 }, as: UTF8.self) }
    }()

    /// didFinishLaunching (после удалённых настроек).
    static func launchBegan() {
        guard enabled else { return }
        // Предзапуск iOS (ActivePrewarm) или процесс давно создан — отсчёт от didFinishLaunching.
        let env = ProcessInfo.processInfo.environment["ActivePrewarm"] == "1"
        if let ps = processStart, !env, AppDelegate.launchedAt.timeIntervalSince(ps) < 10 {
            origin = ps
        } else {
            origin = AppDelegate.launchedAt
            prewarmed = true
        }
        // Запуск в фоне (push, VoIP) — время запуска не меряем.
        coldForeground = UIApplication.shared.applicationState != .background
        guard coldForeground else { return }
        launchState = signposter.beginInterval("launch")
        listState = signposter.beginInterval("chatlist")
        // MetricKit: «расширенный запуск» до отрисованного списка (iOS 16+, histogrammedExtendedLaunch).
        if #available(iOS 16.0, *) { extended = (try? MXMetricManager.extendLaunchMeasurement(forTaskID: MXLaunchTaskID("chatlist"))) != nil }
        // Второй тик таймера кадров — первый кадр уже на экране (запас ~1 кадр).
        Linia2OneFrame.after(ticks: 2) {
            let ms = Int(Date().timeIntervalSince(origin) * 1000)
            ffMs = ms
            if let s = launchState { signposter.endInterval("launch", s); launchState = nil }
            Linia2LaunchLog.shared.step("first-frame", ["v": ms, "pw": prewarmed ? 1 : 0, "dev": deviceModel,
                                                        "lock": Linia2AppLock.shared.isLocked ? 1 : 0])
        }
    }

    /// Список чатов показан (первый раз за процесс, ≥ 1 чат).
    static func chatListShown(_ n: Int) {
        guard !listLogged, n > 0 else { return }
        listLogged = true
        guard enabled, coldForeground else { return }
        Linia2OneFrame.after(ticks: 1) {
            let ms = Int(Date().timeIntervalSince(origin) * 1000)
            if let s = listState { signposter.endInterval("chatlist", s); listState = nil }
            if #available(iOS 16.0, *), extended {
                extended = false
                try? MXMetricManager.finishExtendedLaunchMeasurement(forTaskID: MXLaunchTaskID("chatlist"))
            }
            // Больше 60 с — список показан не при запуске (например, после входа) — не в статистику запуска.
            guard ms < 60_000 else { return }
            Linia2LaunchLog.shared.step("chatlist-ms", ["v": ms, "n": n, "pw": prewarmed ? 1 : 0])
        }
    }

    // MARK: Открытие чата

    private static var openT0: Date?
    private static var openState: OSSignpostIntervalState?
    private static var openCount = 0
    private static var openValues: [Int] = []

    /// Нажали на чат в списке.
    static func chatOpenBegin() {
        guard enabled else { return }
        if let s = openState { signposter.endInterval("chat-open", s) }
        if let id = mxOpenID { mxSignpost(.end, log: mxLog, name: "chat-open", signpostID: id) }
        openT0 = Date()
        openState = signposter.beginInterval("chat-open")
        let id = OSSignpostID(log: mxLog)
        mxOpenID = id
        mxSignpost(.begin, log: mxLog, name: "chat-open", signpostID: id)
    }

    /// Лента показала сообщения (displayChatMessages, ≥ 1 сообщение).
    static func chatMessagesShown(_ n: Int) {
        guard let t0 = openT0 else { return }
        openT0 = nil
        let st = openState
        openState = nil
        let mxID = mxOpenID
        mxOpenID = nil
        // Сообщения не пришли за 20 с (нет сети) — не замер открытия.
        guard Date().timeIntervalSince(t0) < 20 else {
            if let s = st { signposter.endInterval("chat-open", s) }
            if let id = mxID { mxSignpost(.end, log: mxLog, name: "chat-open", signpostID: id) }
            return
        }
        Linia2OneFrame.after(ticks: 1) {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            if let s = st { signposter.endInterval("chat-open", s) }
            if let id = mxID { mxSignpost(.end, log: mxLog, name: "chat-open", signpostID: id) }
            lastChatOpenMs = ms
            if openValues.count < 200 { openValues.append(ms) }
            Linia2ScrollHitch.shared.sampleMemory()
            guard openCount < 30 else { return }
            openCount += 1
            Linia2LaunchLog.shared.step("chat-open-ms", ["v": ms, "n": n, "conn": Cache.tinode.isConnectionAuthenticated ? 1 : 0])
        }
    }

    // MARK: Итог сеанса

    /// Уход в фон / завершение: итог сеанса в журнал (сервер берёт последний perf-session запуска).
    static func flushSession() {
        // Список так и не показан (не вошли) — закрыть «расширенный запуск» MetricKit.
        if #available(iOS 16.0, *), extended {
            extended = false
            try? MXMetricManager.finishExtendedLaunchMeasurement(forTaskID: MXLaunchTaskID("chatlist"))
        }
        guard enabled else { return }
        let h = Linia2ScrollHitch.shared
        h.sampleMemory()
        let f = h.acc["feed"] ?? .init(), l = h.acc["list"] ?? .init()
        guard f.seconds > 0 || l.seconds > 0 || !openValues.isEmpty else { return }
        var e: [String: Any] = ["mem": h.peakMB]
        func put(_ k: String, _ a: Linia2ScrollHitch.Acc) {
            guard a.seconds > 0 else { return }
            e[k + "_ms"] = Int(a.hitchMs.rounded())
            e[k + "_s"] = (a.seconds * 100).rounded() / 100
            e[k + "_r"] = (a.ratio * 100).rounded() / 100
        }
        put("feed", f)
        put("list", l)
        if !openValues.isEmpty {
            let s = openValues.sorted()
            e["co_n"] = s.count
            e["co_med"] = s[s.count / 2]
        }
        Linia2LaunchLog.shared.step("perf-session", e)
    }

    /// Для тестового крючка: «ff=… co=… hf=… hfs=… hl=… hls=… mem=…» (hitch — мс/с × 100, прокрутка — мс).
    static func probe() -> [(String, Int)] {
        let h = Linia2ScrollHitch.shared
        let f = h.acc["feed"] ?? .init(), l = h.acc["list"] ?? .init()
        return [("ff", ffMs), ("co", lastChatOpenMs), ("hf", Int(f.ratio * 100)), ("hfs", Int(f.seconds * 1000)),
                ("hl", Int(l.ratio * 100)), ("hls", Int(l.seconds * 1000)), ("mem", h.peakMB)]
    }

    // MARK: MetricKit (MXMetricPayload, раз в сутки)

    static func didReceive(_ payloads: [MXMetricPayload]) {
        guard !payloads.isEmpty else { return }
        let events = payloads.map { event($0) }
        // Удалённые настройки читаются на главном потоке.
        DispatchQueue.main.async {
            guard enabled else { return }
            Linia2LaunchLog.shared.uploadPerf(events)
        }
    }

    private static func ms(_ m: Measurement<UnitDuration>) -> Double { m.converted(to: .milliseconds).value }

    /// Гистограмма MetricKit → (n, p50, p90, среднее) в мс (середина корзины).
    private static func hist(_ h: MXHistogram<UnitDuration>) -> (Int, Int, Int, Int)? {
        var buckets: [(Double, Int)] = []
        let en = h.bucketEnumerator
        while let b = en.nextObject() as? MXHistogramBucket<UnitDuration> {
            buckets.append(((ms(b.bucketStart) + ms(b.bucketEnd)) / 2, b.bucketCount))
        }
        let n = buckets.reduce(0) { $0 + $1.1 }
        guard n > 0 else { return nil }
        buckets.sort { $0.0 < $1.0 }
        func pct(_ q: Double) -> Int {
            let need = Double(n) * q
            var acc = 0
            for (v, c) in buckets { acc += c; if Double(acc) >= need { return Int(v) } }
            return Int(buckets.last?.0 ?? 0)
        }
        let avg = buckets.reduce(0.0) { $0 + $1.0 * Double($1.1) } / Double(n)
        return (n, pct(0.5), pct(0.9), Int(avg))
    }

    static func event(_ p: MXMetricPayload) -> [String: Any] {
        var e: [String: Any] = ["type": "mx-perf", "from": Int(p.timeStampBegin.timeIntervalSince1970),
                                "to": Int(p.timeStampEnd.timeIntervalSince1970), "dev": deviceModel]
        if let m = p.metaData {
            e["build"] = m.applicationBuildVersion
            e["os"] = m.osVersion
            e["device"] = m.deviceType
        }
        if p.includesMultipleApplicationVersions { e["multi"] = 1 }
        func put(_ k: String, _ h: MXHistogram<UnitDuration>?) {
            guard let h = h, let r = hist(h) else { return }
            e[k + "_n"] = r.0; e[k + "_p50"] = r.1; e[k + "_p90"] = r.2; e[k + "_avg"] = r.3
        }
        if let l = p.applicationLaunchMetrics {
            put("launch", l.histogrammedTimeToFirstDraw)
            put("resume", l.histogrammedApplicationResumeTime)
            if #available(iOS 15.2, *) { put("launch_opt", l.histogrammedOptimizedTimeToFirstDraw) }
            if #available(iOS 16.0, *) { put("launch_ext", l.histogrammedExtendedLaunch) }
        }
        if let a = p.animationMetrics {
            e["hitch"] = (a.scrollHitchTimeRatio.value * 100).rounded() / 100
            e["hitch_unit"] = a.scrollHitchTimeRatio.unit.symbol
        }
        put("hang", p.applicationResponsivenessMetrics?.histogrammedApplicationHangTime)
        if let m = p.memoryMetrics {
            e["mem_peak"] = Int(m.peakMemoryUsage.converted(to: .megabytes).value.rounded())
            e["mem_susp"] = Int(m.averageSuspendedMemory.averageMeasurement.converted(to: .megabytes).value.rounded())
        }
        if let x = p.applicationExitMetrics {
            let fg = x.foregroundExitData
            e["fg_oom"] = fg.cumulativeMemoryResourceLimitExitCount
            e["fg_watchdog"] = fg.cumulativeAppWatchdogExitCount
            e["fg_crash"] = fg.cumulativeBadAccessExitCount + fg.cumulativeIllegalInstructionExitCount + fg.cumulativeAbnormalExitCount
            e["fg_normal"] = fg.cumulativeNormalAppExitCount
            let bg = x.backgroundExitData
            e["bg_oom"] = bg.cumulativeMemoryResourceLimitExitCount + bg.cumulativeMemoryPressureExitCount
            e["bg_locked"] = bg.cumulativeSuspendedWithLockedFileExitCount
            e["bg_watchdog"] = bg.cumulativeAppWatchdogExitCount
        }
        // Свой интервал «chat-open» (mxSignpost) — гистограмма длительностей.
        for m in p.signpostMetrics ?? [] where m.signpostName == "chat-open" {
            put("so_chat", m.signpostIntervalData?.histogrammedSignpostDuration)
        }
        return e
    }
}

/// Один вызов через N кадров (CADisplayLink держит цель до invalidate).
private final class Linia2OneFrame: NSObject {
    private var left: Int
    private let done: () -> Void

    private init(_ ticks: Int, _ done: @escaping () -> Void) {
        left = ticks
        self.done = done
    }

    static func after(ticks: Int, _ done: @escaping () -> Void) {
        let run = {
            let o = Linia2OneFrame(ticks, done)
            CADisplayLink(target: o, selector: #selector(Linia2OneFrame.tick(_:))).add(to: .main, forMode: .common)
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    @objc private func tick(_ link: CADisplayLink) {
        left -= 1
        guard left <= 0 else { return }
        link.invalidate()
        done()
    }
}

/// Hitch прокрутки: таймер кадров работает, только пока пользователь прокручивает (палец или инерция) ленту/список.
/// Кадр пришёл позже ожидаемого больше чем в 1,5 раза — опоздание (dt − ожидаемое) в сумму hitch.
final class Linia2ScrollHitch: NSObject {
    static let shared = Linia2ScrollHitch()

    struct Acc {
        var hitchMs: Double = 0
        var seconds: Double = 0
        var frames = 0
        var hitches = 0
        var ratio: Double { seconds > 0.05 ? hitchMs / seconds : 0 }
    }

    private(set) var acc: [String: Acc] = [:]
    private(set) var peakMB = -1
    private var link: CADisplayLink?
    private var kind = ""
    private var lastTs: CFTimeInterval = 0
    private var lastActive: CFTimeInterval = 0
    private var interval: OSSignpostIntervalState?
    private static var obsKey = 0

    /// Следить за прокруткой (наблюдение живёт, пока жив scroll view).
    func track(_ sv: UIScrollView, _ kind: String) {
        guard Linia2Perf.enabled, objc_getAssociatedObject(sv, &Self.obsKey) == nil else { return }
        let o = sv.observe(\.contentOffset, options: []) { [weak self] sv, _ in
            guard sv.isTracking || sv.isDecelerating else { return }   // только прокрутка пользователем
            self?.active(kind)
        }
        objc_setAssociatedObject(sv, &Self.obsKey, o, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private func active(_ k: String) {
        lastActive = CACurrentMediaTime()
        if link != nil && kind == k { return }
        stop()
        kind = k
        lastTs = 0
        interval = k == "feed" ? Linia2Perf.signposter.beginInterval("scroll-feed") : Linia2Perf.signposter.beginInterval("scroll-list")
        let l = CADisplayLink(target: self, selector: #selector(Linia2ScrollHitch.tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick(_ l: CADisplayLink) {
        let ts = l.timestamp
        if lastTs > 0 {
            let dt = ts - lastTs
            let expected = max(l.targetTimestamp - l.timestamp, 1.0 / 120)
            if dt < 5 {
                var a = acc[kind] ?? Acc()
                a.seconds += dt
                a.frames += 1
                if dt > expected * 1.5 {
                    a.hitchMs += (dt - expected) * 1000
                    a.hitches += 1
                }
                acc[kind] = a
            }
        }
        lastTs = ts
        // 250 мс без движения — прокрутка закончилась.
        if CACurrentMediaTime() - lastActive > 0.25 { stop() }
    }

    private func stop() {
        guard let l = link else { return }
        l.invalidate()
        link = nil
        if let s = interval {
            if kind == "feed" { Linia2Perf.signposter.endInterval("scroll-feed", s) } else { Linia2Perf.signposter.endInterval("scroll-list", s) }
            interval = nil
        }
        sampleMemory()
    }

    /// Пик памяти процесса (phys_footprint, МБ) — замеряется в моменты прокрутки, открытия чата, ухода в фон.
    func sampleMemory() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return }
        peakMB = max(peakMB, Int(info.phys_footprint / 1_048_576))
    }
}
