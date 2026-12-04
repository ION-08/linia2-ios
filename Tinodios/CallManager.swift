//
//  CallManager.swift
//  Tinodios
//
//  Copyright © 2022 Tinode LLC. All rights reserved.
//
//  LINIA2: звонки через CallKit — входящие (в т.ч. по VoIP push при закрытом приложении и на
//  заблокированном экране) и исходящие (CXStartCallAction: зелёный индикатор, фоновое аудио,
//  удержание при звонке GSM). Аудиосессию активирует CallKit (RTCAudioSession.useManualAudio).
//  Под -l2-uitest (симулятор) CallKit не используется: входящий — алертом приложения.
//

import Foundation
import TinodeSDK
import TinodiosDB
import UIKit
import CallKit
import WebRTC

class CallManager {
    /// LINIA2: звонок, для которого после переподключения нужно повторить accept (см. watchForOffer).
    fileprivate var acceptResendFor: UUID?
    private static let kCallTimeout = 30

    public struct Call {
        var uuid: UUID
        var topic: String
        var from: String
        var seq: Int
        var audioOnly: Bool
        /// Принят на этом устройстве (идёт разговор) — «принят на другом устройстве» его не снимает.
        var accepted = false
    }

    enum CallError: Error {
        case busy(String)
        /// Звонок уже завершён (известен как завершённый или устарел) — не показывать.
        case ended
    }

    /// CallKit выключен в автотестах (симулятор): там входящий показывается алертом приложения.
    static var useCallKit: Bool { !ProcessInfo.processInfo.arguments.contains("-l2-uitest") }

    var callDelegate: CallProviderDelegate!
    var callController: CXCallController!
    var callInProgress: Call? {
        didSet {
            // LINIA2: сторож главного потока и PIN-блокировка следят за наличием звонка.
            let now = callInProgress
            CallManager.state.set(uuid: CallManager.useCallKit ? now?.uuid : nil,
                                  inConversation: now.map { $0.accepted || Cache.tinode.isMe(uid: $0.from) } ?? false)
            if now != nil { Linia2MainHangWatchdog.shared.start() }
            if oldValue != nil && now == nil {
                connectTimer?.invalidate()
                connectTimer = nil
                // LINIA2 (next24): сигнализация звонка (lp-h3 на сотовой) — снова как обычно.
                DispatchQueue.main.async { Linia2CallSignaling.end() }
                DispatchQueue.main.async { Linia2AppLock.shared.callDidEnd() }
            }
        }
    }
    // Dismisses call UI after timeout.
    var timer: Timer?
    /// LINIA2: принятый звонок не соединился за kConnectTimeout с — завершить (CallKit .failed), не висеть на «Соединение…».
    private var connectTimer: Timer?
    /// В автотестах (симулятор, медленный CI) — 90 с, как ожидание соединения в самих тестах.
    private static let kConnectTimeout: TimeInterval = ProcessInfo.processInfo.arguments.contains("-l2-uitest") ? 90 : 30
    /// Потокобезопасный снимок текущего звонка (читается сторожем главного потока и при выгрузке приложения).
    static let state = CallState()

    final class CallState {
        private let lock = NSLock()
        private var _uuid: UUID?
        private var _inConversation = false
        /// Сторож главного потока уже завершил звонок в CallKit (главный поток завис).
        private var _endedByWatchdog: UUID?

        func set(uuid: UUID?, inConversation: Bool) {
            lock.lock(); defer { lock.unlock() }
            _uuid = uuid
            _inConversation = inConversation
        }
        var uuid: UUID? { lock.lock(); defer { lock.unlock() }; return _uuid }
        /// Идёт разговор (входящий принят или исходящий) — экран звонка важнее PIN.
        var inConversation: Bool { lock.lock(); defer { lock.unlock() }; return _inConversation }
        /// Забрать UUID для аварийного завершения (один раз).
        func takeForWatchdog() -> UUID? {
            lock.lock(); defer { lock.unlock() }
            guard let u = _uuid, _endedByWatchdog != u else { return nil }
            _endedByWatchdog = u
            return u
        }
        func endedByWatchdog(_ u: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return _endedByWatchdog == u }
    }
    /// Входящий в автотестах (без CallKit) — алертом; закрывается при завершении звонка.
    private weak var testIncomingAlert: UIAlertController?
    /// next30 (callGlareMerge): отложенный встречный входящий и время 486 по нашему приглашению (главный поток).
    private var glareIncoming: (topic: String, from: String, seq: Int, audioOnly: Bool, callerName: String?, at: Date)?
    private var glareBusy: (topic: String, at: Date)?

    // Returns true if the user originated the call.
    var currentCallIsOutgoing: Bool {
        guard let call = self.callInProgress else { return false }
        let tinode = Cache.tinode
        return tinode.isMe(uid: call.from)
    }

    init() {
        callDelegate = CallProviderDelegate(callManager: self)
        callController = CXCallController()
        // LINIA2: соединение установлено — сторож соединения больше не нужен.
        NotificationCenter.default.addObserver(forName: .linia2CallConnected, object: nil, queue: .main) { [weak self] _ in
            self?.connectTimer?.invalidate()
            self?.connectTimer = nil
        }
        Linia2CallEndedByPush.observe()
        if CallManager.useCallKit {
            // Звук включает CallKit (provider didActivate) — иначе на заблокированном экране нет звука.
            let rtc = RTCAudioSession.sharedInstance()
            rtc.useManualAudio = true
            rtc.isAudioEnabled = false
        }
    }

    private func makeCallTimeoutTimer(withDeadline deadline: TimeInterval) -> Timer {
        return Timer.scheduledTimer(withTimeInterval: deadline, repeats: false) { timer in
            timer.invalidate()
            self.timer = nil
            if let call = self.callInProgress {
                self.dismissIncomingCall(onTopic: call.topic, withSeqId: call.seq, reason: .unanswered)
            }
        }
    }

    /// LINIA2 (вариант Б): звонок идёт на движке WKWebView — звуком (захват и вывод) управляет WebKit.
    /// Нативная RTCAudioSession в это время не трогается совсем: ни isAudioEnabled, ни audioSessionDidActivate,
    /// ни setActive/overrideOutputAudioPort через неё (она перехватывала AVAudioSession — у WebKit тишина в обе
    /// стороны, звонок 27.11 16:20, id 601/602). useManualAudio=true и isAudioEnabled=false остаются: нативный
    /// аудиомодуль WebRTC так и не запускается.
    static var linia2WebAudio = false
    /// CallKit активировал AVAudioSession (didActivate без didDeactivate) — для перехода на нативный движок.
    static var linia2AudioActive = false

    /// Выход звука (трубка/динамик): в режиме WKWebView — напрямую через AVAudioSession.
    public static func setOutputPort(_ port: AVAudioSession.PortOverride) {
        if linia2WebAudio {
            do { try AVAudioSession.sharedInstance().overrideOutputAudioPort(port) } catch {
                Cache.log.error("CallManager: overrideOutputAudioPort failed: %@", error.localizedDescription)
            }
            return
        }
        audioSessionChange { s in try s.overrideOutputAudioPort(port) }
    }

    // Utility function to configure RTCAudioSession.
    public static func audioSessionChange(action: ((RTCAudioSession) throws -> Void)) {
        let audioSession = RTCAudioSession.sharedInstance()
        audioSession.lockForConfiguration()
        do {
            try action(audioSession)
        } catch {
            Cache.log.error("WebRTCClient: error changing AVAudioSession: %@", error.localizedDescription)
        }
        audioSession.unlockForConfiguration()
    }

    public static func activateAudioSession(withSpeaker speaker: Bool) {
        if linia2WebAudio {
            let s = AVAudioSession.sharedInstance()
            try? s.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
            if !CallManager.useCallKit { try? s.setActive(true) }
            try? s.overrideOutputAudioPort(speaker ? .speaker : .none)
            return
        }
        self.audioSessionChange { audioSession in
            // Bluetooth (AirPods, гарнитуры, автомобиль) — разрешён; выбор выхода — AVRoutePickerView на экране звонка.
            // LINIA2_AUDIO (next24): режим — как в didActivate (аудио — .voiceChat, видео — .videoChat).
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: CallManager.linia2Mode(audioOnly: !speaker),
                                                            options: [.allowBluetooth, .allowBluetoothA2DP])
            if !CallManager.useCallKit {
                try audioSession.setActive(true)
                CallManager.linia2SelfActivated = true
            }
            try? audioSession.overrideOutputAudioPort(speaker ? .speaker : .none)
        }
    }

    public static func deactivateAudioSession() {
        // С CallKit сессию выключает система (provider didDeactivate). LINIA2_AUDIO (next24): кроме сессии, включённой
        // самим приложением (гудки без CallKit, сторож звука) — её CallKit не выключит, и следующий звонок остаётся без
        // didActivate (звонок 30.11 23:37: rtcActive=1 до ответа, звука нет).
        guard !CallManager.useCallKit else {
            if linia2SelfActivated {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { CallManager.linia2ReleaseSelfActivated(reason: "call-end") }
            }
            return
        }
        linia2SelfActivated = false
        if linia2WebAudio { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation); return }
        self.audioSessionChange { audioSession in
            try audioSession.setActive(false)
        }
    }

    /// LINIA2_RINGBACK (1020): CallKit не активировал аудиосессию исходящего звонка (iOS 27.0) — включить её для
    /// гудков (AVAudioPlayer). Аудиомодуль WebRTC не включается (isAudioEnabled — как было; его включит CallKit
    /// didActivate или ensureAudioEnabled после соединения). Звонок на WKWebView — не трогаем.
    @discardableResult
    public static func linia2ActivateForRingback(speaker: Bool) -> Bool {
        guard !linia2WebAudio, !linia2AudioActive else { return false }
        var ok = true
        audioSessionChange { s in
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
            do { try s.setActive(true) } catch { ok = false; throw error }
            if !Linia2CallCenter.hasExternalOutput() { try? s.overrideOutputAudioPort(speaker ? .speaker : .none) }
        }
        if ok { linia2SelfActivated = true }
        return ok
    }

    /// Запасной путь: CallKit не активировал звук (сбой) — включаем сами.
    public static func ensureAudioEnabled() {
        if linia2WebAudio { return }   // WebKit управляет звуком сам (CallKit активировал AVAudioSession)
        let rtc = RTCAudioSession.sharedInstance()
        guard rtc.useManualAudio, !rtc.isAudioEnabled else { return }
        Cache.log.info("CallManager: CallKit did not activate audio, enabling manually")
        audioSessionChange { s in try s.setActive(true) }
        rtc.isAudioEnabled = true
        if !linia2AudioActive { linia2SelfActivated = true }
    }

    // Registers an outgoing call that's just been started.
    func registerOutgoingCall(onTopic topicName: String, isAudioOnly: Bool, peerName: String? = nil) -> Bool {
        guard self.callInProgress == nil else {
            // Another call is in progress. Quit.
            return false
        }
        let tinode = Cache.tinode
        let call = Call(uuid: UUID(), topic: topicName, from: tinode.myUid!, seq: -1, audioOnly: isAudioOnly)
        // LINIA2_AUDIO (next24): «зависший» звук / звонок CallKit прошлого раза — снять до нового (иначе нет didActivate).
        linia2PrepareAudioForNewCall(keep: nil, reason: "outgoing")
        Linia2Turn.shared.linia2TestBlockForCall()
        self.callInProgress = call
        CallManager.activateAudioSession(withSpeaker: !isAudioOnly)
        Cache.log.info("Starting outgoing call (uuid: %@) on topic: %@", call.uuid.uuidString, topicName)
        L2Log.event("l2_call_start", ["dir": "out", "kind": isAudioOnly ? "audio" : "video", "chat": L2Log.topicKind(topicName)])
        if CallManager.useCallKit {
            let action = CXStartCallAction(call: call.uuid, handle: CXHandle(type: .generic, value: topicName))
            action.isVideo = !isAudioOnly
            action.contactIdentifier = peerName
            callController.request(CXTransaction(action: action)) { error in
                if let error = error {
                    Cache.log.error("CallManager - StartCallAction failed: %@", error.localizedDescription)
                    DispatchQueue.main.async { CallManager.ensureAudioEnabled() }
                    return
                }
                self.callDelegate.updateCall(uuid: call.uuid, name: peerName, video: !isAudioOnly)
            }
        }
        return true
    }

    /// LINIA2: в этом топике идёт звонок (исходящий/входящий, в т.ч. ещё дозвон или свёрнутый экран звонка).
    /// Пока он идёт, из топика уходить нельзя: сервер Tinode завершает звонок, как только сессия участника
    /// отписывается от топика (topic.go unregisterSession → terminateCallInProgress) — собеседник получает «hang-up».
    func isCallActive(onTopic topicName: String?) -> Bool {
        guard let name = topicName, !name.isEmpty else { return false }
        if let call = callInProgress, call.topic == name { return true }
        if let vc = Linia2CallCenter.shared.active, !vc.closed, vc.topic?.name == name { return true }
        return false
    }

    // Sets seq id on the current call.
    func updateOutgoingCall(withNewSeqId seq: Int) {
        self.callInProgress?.seq = seq
    }

    /// Соединение установлено — для CallKit (время в «Недавних», индикатор).
    func reportConnected() {
        guard let call = callInProgress, CallManager.useCallKit else { return }
        if currentCallIsOutgoing {
            callDelegate.reportOutgoingConnected(uuid: call.uuid)
        }
    }

    /// Синхронизировать «Выключить микрофон» с системным экраном звонка.
    func setMutedInSystem(_ muted: Bool) {
        guard let call = callInProgress, CallManager.useCallKit else { return }
        callController.request(CXTransaction(action: CXSetMutedCallAction(call: call.uuid, muted: muted))) { _ in }
    }

    // Report incoming call to the operating system (which displays incoming call UI).
    func displayIncomingCall(uuid: UUID, onTopic topicName: String, originatingFrom fromUid: String, withSeqId seq: Int, audioOnly: Bool,
                             callerName: String? = nil, guest: (name: String, link: String)? = nil, alreadyReported: Bool = false,
                             completion: ((Error?) -> Void)?) {
        guard self.callInProgress == nil else {
            if seq == self.callInProgress!.seq && self.callInProgress!.topic == topicName {
                // Дубликат (VoIP push + сообщение по websocket): звонок уже показан.
                completion?(nil)
                return
            }
            if linia2StashGlare(topic: topicName, from: fromUid, seq: seq, audioOnly: audioOnly, callerName: callerName) {
                completion?(CallError.busy("Glare: incoming kept for auto-answer"))
                return
            }
            Cache.log.info("Hanging up: another call in progress")
            let tinode = Cache.tinode
            tinode.videoCall(topic: topicName, seq: seq, event: "hang-up")
            Linia2EndedCalls.mark(topicName, seq)
            completion?(CallError.busy("Busy. Another call in progress"))
            return
        }
        // LINIA2: звонок уже завершён (этим устройством, по «отбою» или проверкой) — не поднимать заново.
        if Linia2EndedCalls.contains(topicName, seq) {
            Cache.log.info("CallManager: call %@:%d already ended — not showing", topicName, seq)
            completion?(CallError.ended)
            return
        }

        if !alreadyReported { linia2PrepareAudioForNewCall(keep: nil, reason: "incoming") }
        self.callInProgress = Call(uuid: uuid, topic: topicName, from: fromUid, seq: seq, audioOnly: audioOnly)
        // LINIA2: TURN заранее — к моменту «Принять» данные уже в кэше, ответ на offer без ожидания.
        Linia2Turn.shared.linia2TestBlockForCall()
        Linia2Turn.shared.prefetch()
        let tinode = Cache.tinode
        let user: DefaultUser? = tinode.getUser(with: fromUid)
        var senderName = user?.pub?.fn ?? callerName ?? NSLocalizedString("Unknown", comment: "Placeholder for missing user name")
        // LINIA2: гостевой звонок по ссылке — «<имя> (по ссылке «<название>»)».
        let guestInfo = guest ?? Linia2GuestLinks.cachedInfo(seq: seq)
        let isGuestCall = guest != nil || Linia2GuestLinks.isGuest(fromUid) || Linia2GuestLinks.isGuest(topicName)
        if isGuestCall, let g = guestInfo { senderName = Linia2GuestLinks.callKitName(g) }
        let needGuestInfo = isGuestCall && guestInfo == nil
        // LINIA2_E2E: в автотестах (симулятор) входящий звонок — своим окном вместо CallKit.
        if !CallManager.useCallKit {
            tinode.videoCall(topic: topicName, seq: seq, event: "ringing")
            Linia2CallCenter.shared.prewarmIncoming(topic: topicName, seq: seq)
            let timeout = (tinode.getServerParam(for: "callTimeout")?.asInt() ?? CallManager.kCallTimeout) + 5
            self.timer = self.makeCallTimeoutTimer(withDeadline: TimeInterval(timeout))
            DispatchQueue.main.async {
                // Автотест «ответ из фона» (L2_TEST_BG_ANSWER): приложение не активно — принять сразу, как CallKit.
                if Linia2TestHook.bgAnswer && UIApplication.shared.applicationState != .active {
                    Linia2TestProbe.incomingShown += 1
                    Linia2TestProbe.bgAnswers += 1
                    CallManager.activateAudioSession(withSpeaker: !audioOnly)
                    Linia2CallSignaling.begin(topic: topicName) { _ = self.acceptPendingCall() }
                    return
                }
                let alert = UIAlertController(title: "Входящий звонок",
                                              message: isGuestCall && guestInfo != nil ? Linia2GuestLinks.incomingText(guestInfo!) : senderName,
                                              preferredStyle: .alert)
                if needGuestInfo {
                    Linia2GuestLinks.callInfo(seq: seq) { [weak alert] i in
                        if let i = i { alert?.message = Linia2GuestLinks.incomingText(i) }
                    }
                }
                alert.view.accessibilityIdentifier = "l2.call.incoming"
                self.testIncomingAlert = alert
                Linia2TestProbe.incomingShown += 1
                alert.addAction(UIAlertAction(title: "Отклонить", style: .destructive) { _ in
                    self.completeCallInProgress(reportToSystem: false, reportToPeer: true)
                })
                alert.addAction(UIAlertAction(title: "Принять", style: .default) { _ in
                    CallManager.activateAudioSession(withSpeaker: !audioOnly)
                    // LINIA2 (next24, 1.3): сотовая сеть — accept по lp-h3 (без переключения — сразу).
                    Linia2CallSignaling.begin(topic: topicName) { _ = self.acceptPendingCall() }
                })
                var top = Linia2Root.window?.rootViewController
                while let p = top?.presentedViewController { top = p }
                top?.present(alert, animated: true)
            }
            completion?(nil)
            return
        }
        let onReported: (Error?) -> Void = { err in
            if err == nil {
                Cache.log.info("Reporting incoming call (uuid: %@) on topic: %@, seq: %d", self.callInProgress?.uuid.uuidString ?? "missing", topicName, seq)
                L2Log.event("l2_call_start", ["dir": "in", "kind": audioOnly ? "audio" : "video", "chat": L2Log.topicKind(topicName)])
                if needGuestInfo {
                    DispatchQueue.main.async {
                        Linia2GuestLinks.callInfo(seq: seq) { i in
                            guard let i = i, let cur = self.callInProgress, cur.uuid == uuid else { return }
                            self.callDelegate.updateCall(uuid: uuid, name: Linia2GuestLinks.callKitName(i), video: !audioOnly)
                        }
                    }
                }
                CallManager.activateAudioSession(withSpeaker: !audioOnly)
                tinode.videoCall(topic: topicName, seq: seq, event: "ringing")
                // LINIA2 (1018): соединение заранее, пока звонит (до «Принять»): сбор кандидатов и TURN.
                Linia2CallCenter.shared.prewarmIncoming(topic: topicName, seq: seq)
                // Без ответа — снять (reportCall .unanswered): таймаут сервера + 5 с, не дольше 45 с.
                let timeout = min((tinode.getServerParam(for: "callTimeout")?.asInt() ?? CallManager.kCallTimeout) + 5, 45)
                self.timer = self.makeCallTimeoutTimer(withDeadline: TimeInterval(timeout))
                // Звонящий мог сбросить (VoIP «hang-up» сервер не шлёт, info по сокету может не дойти) — опрос сервера.
                self.verifyStillRinging(uuid: uuid, topic: topicName, seq: seq, attempt: 0)
            } else {
                Cache.log.error("Incoming call (topic: %@, seq: %d) error: %@", topicName, seq, err!.localizedDescription)
                self.callInProgress = nil
            }
            completion?(err)
        }
        if alreadyReported {
            // LINIA2: VoIP push — звонок уже показан CallKit (с именем из push); уточнить имя из базы.
            callDelegate.updateCall(uuid: uuid, name: senderName, video: !audioOnly)
            onReported(nil)
        } else {
            callDelegate.reportIncomingCall(uuid: uuid, topic: topicName, handle: senderName, audioOnly: audioOnly, completion: onReported)
        }
    }

    /// VoIP push (PushKit). iOS требует СРАЗУ сообщить CallKit о звонке — иначе приложение будет закрыто
    /// и система перестанет доставлять VoIP push. Поэтому на каждый push есть reportNewIncomingCall.
    /// LINIA2 (баг 1006 «фантомный повторный звонок»): ID звонка = topic+seq. Повторный push по тому же
    /// звонку — без нового показа; push по завершённому (известному как завершённый, устаревшему по `sentAt`
    /// или — после показа — по ответу сервера «звонка нет») — reportNewIncomingCall + сразу reportCall(ended).
    func handleVoipPush(event: String, topic: String, from: String?, seq: Int, audioOnly: Bool, callerName: String?,
                        sentAt: Date? = nil, completion: @escaping () -> Void) {
        let name = callerName ?? "Линия 2.0"
        Linia2TestProbe.voipPushes += 1
        if event == MsgServerData.WebRTC.kStarted.rawValue, seq > 0 {
            if let cur = callInProgress, cur.topic == topic, cur.seq == seq {
                // Уже показан (пришёл по websocket или повторный push) — повторный отчёт с тем же UUID безвреден.
                Linia2TestProbe.voipDuplicates += 1
                reportToSystem(uuid: cur.uuid, topic: topic, handle: name, audioOnly: audioOnly) { _ in completion() }
                return
            }
            // LINIA2 (правило Apple PushKit): reportNewIncomingCall — ПЕРВЫМ, в том же цикле, до любых проверок
            // (база, Tinode, Keychain, список завершённых). Проверки — после отчёта; не прошли — reportCall(ended).
            // (Снятие «зависшего» звука прошлого звонка — в reportIncomingCall, без сети и базы.)
            let uuid = UUID()
            reportToSystem(uuid: uuid, topic: topic, handle: name, audioOnly: audioOnly) { err in
                let next = {
                    if err != nil {
                        Cache.log.error("CallManager: VoIP push %@:%d — CallKit refused report", topic, seq)
                        L2Log.event("l2_voip_ignored", ["why": "report-error"])
                        completion()
                        return
                    }
                    self.voipCallReported(uuid: uuid, topic: topic, from: from, seq: seq, audioOnly: audioOnly,
                                          callerName: callerName, sentAt: sentAt, completion: completion)
                }
                if Thread.isMainThread { next() } else { DispatchQueue.main.async(execute: next) }
            }
            return
        }
        // «Отбой» (hang-up / missed / declined …): снять звонок, если он ещё звонит.
        if let cur = callInProgress, cur.topic == topic, cur.seq == seq || seq <= 0 {
            Linia2EndedCalls.mark(topic, cur.seq)
            reportToSystem(uuid: cur.uuid, topic: topic, handle: name, audioOnly: cur.audioOnly) { _ in
                if cur.accepted || self.currentCallIsOutgoing {
                    // LINIA2: «отбой» по уже принятому / исходящему звонку — завершить и его (раньше только неотвеченный).
                    self.endCallInProgressRemotely(topic: cur.topic, seq: cur.seq, why: "voip-" + (event.isEmpty ? "end" : event))
                } else {
                    self.dismissIncomingCall(onTopic: cur.topic, withSeqId: cur.seq)
                }
                completion()
            }
            return
        }
        endImmediately(topic: topic, handle: name, why: event.isEmpty ? "no-event" : event, completion: completion)
        if seq > 0 { Linia2EndedCalls.mark(topic, seq) }
    }

    /// VoIP push «started» уже показан в CallKit (uuid). Теперь — проверки; звонок не нужен — reportCall(ended).
    private func voipCallReported(uuid: UUID, topic: String, from: String?, seq: Int, audioOnly: Bool, callerName: String?,
                                  sentAt: Date?, completion: @escaping () -> Void) {
        func drop(_ why: String, reason: CXCallEndedReason = .remoteEnded) {
            Cache.log.info("CallManager: VoIP push for %@ (%@) — reported and ended", topic, why)
            L2Log.event("l2_voip_ignored", ["why": why])
            Linia2TestProbe.voipIgnored += 1
            if CallManager.useCallKit { callDelegate.reportEnded(uuid: uuid, reason: reason) }
            completion()
        }
        if let cur = callInProgress {
            if cur.topic == topic && cur.seq == seq {
                // Пока шёл отчёт, тот же звонок пришёл по websocket и показан со своим UUID — наш снять.
                Linia2TestProbe.voipDuplicates += 1
                drop("dup")
            } else if let from = from, linia2StashGlare(topic: topic, from: from, seq: seq, audioOnly: audioOnly, callerName: callerName) {
                drop("glare")   // встречный вызов: примем его после 486 по нашему (новым показом)
            } else {
                // Заняты другим звонком: собеседнику — «занято».
                Cache.tinode.videoCall(topic: topic, seq: seq, event: "hang-up")
                Linia2EndedCalls.mark(topic, seq)
                drop("busy", reason: .unanswered)
            }
            return
        }
        guard let from = from, !from.isEmpty else { drop("no-from"); return }
        if Cache.tinode.isMe(uid: from) { drop("self"); return }
        if Linia2EndedCalls.contains(topic, seq) { drop("ended"); return }
        if CallManager.isStale(sentAt: sentAt) {
            Linia2EndedCalls.mark(topic, seq)
            drop("stale")
            return
        }
        displayIncomingCall(uuid: uuid, onTopic: topic, originatingFrom: from, withSeqId: seq, audioOnly: audioOnly,
                            callerName: callerName, alreadyReported: true) { err in
            if err != nil {
                drop("error")
            } else {
                completion()
            }
        }
    }

    /// Push / сообщение отправлены сервером давно (дольше таймаута звонка) — звонок уже не идёт.
    /// Время — по часам сервера (timeAdjustment Tinode: разница часов телефона и сервера).
    static func isStale(sentAt: Date?) -> Bool {
        guard let t = sentAt else { return false }
        let tinode = Cache.tinode
        let timeout = TimeInterval(tinode.getServerParam(for: "callTimeout")?.asInt() ?? kCallTimeout)
        let serverNow = Date().addingTimeInterval(-tinode.timeAdjustment)
        return serverNow.timeIntervalSince(t) > timeout + 20
    }

    /// Сообщение отправлено сервером больше `seconds` с назад (по часам сервера).
    static func isOlderThan(sentAt: Date?, seconds: TimeInterval) -> Bool {
        guard let t = sentAt else { return false }
        return Date().addingTimeInterval(-Cache.tinode.timeAdjustment).timeIntervalSince(t) > seconds
    }

    /// Обязательный отчёт CallKit и немедленное завершение (без экрана звонка). Без CallKit (автотесты) — только счётчик.
    private func endImmediately(topic: String, handle: String, why: String, completion: @escaping () -> Void) {
        Cache.log.info("CallManager: VoIP push for %@ (%@) — reported and ended immediately", topic, why)
        L2Log.event("l2_voip_ignored", ["why": why])
        Linia2TestProbe.voipIgnored += 1
        guard CallManager.useCallKit else { completion(); return }
        callDelegate.reportAndEndImmediately(topic: topic, handle: handle, completion: completion)
    }

    private func reportToSystem(uuid: UUID, topic: String, handle: String, audioOnly: Bool, completion: @escaping (Error?) -> Void) {
        guard CallManager.useCallKit else { completion(nil); return }
        callDelegate.reportIncomingCall(uuid: uuid, topic: topic, handle: handle, audioOnly: audioOnly, completion: completion)
    }

    /// Проверка у сервера, что показанный по VoIP push звонок ещё идёт (через 1,5 и 6 с после показа).
    /// «Звонка нет» (завершён / принят на другом устройстве) — снять как завершённый собеседником.
    /// LINIA2: сервер больше не шлёт VoIP push «hang-up» — пока звонок звонит, спрашиваем сервер каждые 3 с
    /// (первый раз через 1,5 с), до ~60 с (дальше снимает таймаут звонка).
    private func verifyStillRinging(uuid: UUID, topic: String, seq: Int, attempt: Int) {
        guard attempt < 20 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 1.5 : 3)) {
            guard let cur = self.callInProgress, cur.uuid == uuid, !cur.accepted else { return }
            // Локально уже известно, что звонок закончился (сообщение звонка заменено).
            if let t = Cache.tinode.getTopic(topicName: topic),
               let msg = t.getMessage(byEffectiveSeq: seq) as? StoredMessage,
               let st = msg.webrtcCallState, st != .kStarted, st != .kAccepted {
                self.endRemotely(topic: topic, seq: seq, why: "local-" + st.rawValue)
                return
            }
            Linia2Voip.shared.checkCall(topic: topic, seq: seq) { state in
                guard let cur = self.callInProgress, cur.uuid == uuid, !cur.accepted else { return }
                if state == "ended" || state == "accepted" {
                    self.endRemotely(topic: topic, seq: seq, why: "server-" + (state ?? ""),
                                     reason: state == "accepted" ? .answeredElsewhere : .remoteEnded)
                } else {
                    self.verifyStillRinging(uuid: uuid, topic: topic, seq: seq, attempt: attempt + 1)
                }
            }
        }
    }

    /// Входящий (ещё не принятый) звонок завершён другой стороной / сервером: CallKit — reportCall(.remoteEnded).
    func endRemotely(topic: String, seq: Int, why: String, reason: CXCallEndedReason = .remoteEnded) {
        guard let call = callInProgress, call.topic == topic, call.seq == seq, !call.accepted else { return }
        Cache.log.info("CallManager: call %@:%d ended remotely (%@)", topic, seq, why)
        L2Log.event("l2_call_remote_end", ["why": why])
        callInProgress = nil
        timer?.invalidate()
        timer = nil
        Linia2EndedCalls.mark(call.topic, call.seq)
        CallManager.deactivateAudioSession()
        dismissTestAlert()
        if CallManager.useCallKit {
            callDelegate.reportEnded(uuid: call.uuid, reason: reason)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .linia2CallEnded, object: nil, userInfo: ["topic": call.topic, "seq": call.seq])
        }
    }

    /// LINIA2: звонок (в т.ч. уже принятый / исходящий) завершён другой стороной — «hang-up» или сообщение
    /// звонка в топике (finished / disconnected / missed / declined / busy). Сразу: CallKit reportCall(.remoteEnded),
    /// звук выключен, экран звонка закрывается (.linia2CallEnded с remote=true). Повторный вызов — без действий.
    func endCallInProgressRemotely(topic: String, seq: Int = 0, why: String, reason: CXCallEndedReason = .remoteEnded) {
        guard let call = callInProgress, call.topic == topic, seq <= 0 || call.seq <= 0 || call.seq == seq else { return }
        Cache.log.info("CallManager: call %@:%d ended by peer (%@)", topic, call.seq, why)
        L2Log.event("l2_call_remote_end", ["why": why, "accepted": call.accepted ? 1 : 0])
        Linia2TestProbe.remoteEnds += 1
        callInProgress = nil
        timer?.invalidate()
        timer = nil
        if call.seq > 0 { Linia2EndedCalls.mark(call.topic, call.seq) }
        CallManager.deactivateAudioSession()
        dismissTestAlert()
        if CallManager.useCallKit {
            callDelegate.reportEnded(uuid: call.uuid, reason: reason)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .linia2CallEnded, object: nil,
                                            userInfo: ["topic": call.topic, "seq": call.seq, "remote": true])
        }
    }

    /// Сторож соединения: с момента «Принять» (входящий) или ответа собеседника (исходящий) — kConnectTimeout с
    /// до соединения WebRTC (.linia2CallConnected). Не соединилось — звонок завершается (CallKit .failed), экран закрывается.
    func startConnectWatchdog() {
        let run = {
            guard let call = self.callInProgress else { return }
            self.connectTimer?.invalidate()
            let uuid = call.uuid
            self.connectTimer = Timer.scheduledTimer(withTimeInterval: CallManager.kConnectTimeout, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.connectTimer = nil
                guard let cur = self.callInProgress, cur.uuid == uuid else { return }
                if let vc = Linia2CallCenter.shared.active, !vc.closed, vc.connectedAt != nil { return }
                self.failConnecting(cur)
            }
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    /// Соединение не установилось: собеседнику — «hang-up», CallKit — reportCall(.failed), экран звонка закрывается.
    private func failConnecting(_ call: Call) {
        Cache.log.info("CallManager: call %@:%d did not connect in %d s — ending", call.topic, call.seq, Int(CallManager.kConnectTimeout))
        L2Log.event("l2_call_connect_timeout", ["kind": call.audioOnly ? "audio" : "video",
                                                "dir": Cache.tinode.isMe(uid: call.from) ? "out" : "in"])
        if call.seq > 0 { Cache.tinode.videoCall(topic: call.topic, seq: call.seq, event: "hang-up") }
        failCallInProgress()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .linia2CallEnded, object: nil, userInfo: ["topic": call.topic, "seq": call.seq])
            UiUtils.showToast(message: "Не удалось соединиться — звонок завершён")
        }
    }

    /// Приложение выгружается (applicationWillTerminate): звонок не должен остаться «идущим» в CallKit.
    /// Синхронно и быстро: собеседнику — «hang-up» (без ожидания), CallKit — reportCall(ended).
    func endForTermination() {
        guard let call = callInProgress else { return }
        Cache.log.info("CallManager: app terminating — ending call %@:%d", call.topic, call.seq)
        L2Log.event("l2_call_end_terminate", ["accepted": call.accepted ? 1 : 0])
        if call.seq > 0 {
            Cache.tinode.videoCall(topic: call.topic, seq: call.seq, event: "hang-up")
            Linia2EndedCalls.mark(call.topic, call.seq)
        }
        timer?.invalidate()
        timer = nil
        callInProgress = nil
        if CallManager.useCallKit {
            callDelegate.reportEnded(uuid: call.uuid, reason: .failed)
        }
    }

    /// Главный поток завис дольше порога (см. Linia2MainHangWatchdog) — вызывается НЕ на главном потоке.
    /// CXProvider потокобезопасен: системный экран звонка закрывается даже при зависшем интерфейсе.
    func endFromHangWatchdog() {
        guard let uuid = CallManager.state.takeForWatchdog() else { return }
        Cache.log.error("CallManager: main thread is hung — ending call %@ in CallKit", uuid.uuidString)
        L2Log.event("l2_call_main_hang_end")
        callDelegate.reportEnded(uuid: uuid, reason: .failed)
    }

    /// Главный поток ожил после аварийного завершения сторожем — довести завершение до конца (экран, собеседник).
    func finishAfterHang() {
        guard let call = callInProgress, CallManager.state.endedByWatchdog(call.uuid) else { return }
        if call.seq > 0 { Cache.tinode.videoCall(topic: call.topic, seq: call.seq, event: "hang-up") }
        failCallInProgress()   // CallKit уже закрыт — повторный reportCall безвреден
        NotificationCenter.default.post(name: .linia2CallEnded, object: nil, userInfo: ["topic": call.topic, "seq": call.seq])
    }

    private func remember(_ topic: String, _ seq: Int) {
        Linia2EndedCalls.mark(topic, seq)
    }

    // MARK: next30 — встречный вызов (glare)

    /// Входящий при нашем исходящем к тому же собеседнику, ещё не принятом сервером: не «занято», а отложить —
    /// после 486 по нашему приглашению он будет принят автоматически. true — отложен.
    func linia2StashGlare(topic: String, from: String, seq: Int, audioOnly: Bool, callerName: String?) -> Bool {
        guard Linia2CallFlags.glareMerge, seq > 0, let cur = callInProgress,
              Linia2GlareLogic.isGlare(outTopic: cur.topic, outFrom: cur.from, outSeq: cur.seq, myUid: Cache.tinode.myUid,
                                       inTopic: topic, inFrom: from) else { return false }
        Cache.log.info("CallManager: glare — incoming %@:%d kept while our invite is pending", topic, seq)
        L2Log.event("l2_call_glare", ["step": "incoming"])
        let run = {
            self.glareIncoming = (topic, from, seq, audioOnly, callerName, Date())
            Linia2CallCenter.shared.active?.diag?.add(["type": "glare-incoming", "seq": seq])
            if Linia2GlareLogic.mergeOnBusy(busyAt: self.glareBusy?.at, topic: topic, busyTopic: self.glareBusy?.topic) {
                self.linia2MergeGlare()
            }
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
        return true
    }

    /// Наше приглашение получило 486. true — встречный входящий уже есть, принимаем его (экран исходящего закроется).
    func linia2OutgoingBusy(topic: String) -> Bool {
        glareBusy = (topic, Date())
        L2Log.event("l2_call_glare", ["step": "busy", "have_in": glareIncoming != nil ? 1 : 0])
        if let g = glareIncoming, g.topic == topic, Linia2GlareLogic.usable(stashedAt: g.at) {
            linia2MergeGlare()
            return true
        }
        return false
    }

    /// Встречного не дождались — забыть.
    func linia2GlareGiveUp(topic: String) {
        if glareBusy?.topic == topic { glareBusy = nil }
        if glareIncoming?.topic == topic { glareIncoming = nil }
    }

    /// Закрыть свой исходящий тихо и принять встречный входящий автоматически.
    private func linia2MergeGlare() {
        guard let g = glareIncoming else { return }
        glareIncoming = nil
        glareBusy = nil
        Cache.log.info("CallManager: glare — auto-answering incoming %@:%d", g.topic, g.seq)
        L2Log.event("l2_call_glare", ["step": "merge"])
        if let vc = Linia2CallCenter.shared.active, !vc.closed, vc.callDirection == .outgoing, vc.topic?.name == g.topic {
            vc.diag?.add(["type": "glare-merge", "seq": g.seq])
            vc.handleCallClose()
        }
        if let cur = callInProgress, cur.topic == g.topic, cur.from == Cache.tinode.myUid {
            completeCallInProgress(reportToSystem: true, reportToPeer: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard self.callInProgress == nil, !Linia2EndedCalls.contains(g.topic, g.seq) else { return }
            self.displayIncomingCall(uuid: UUID(), onTopic: g.topic, originatingFrom: g.from, withSeqId: g.seq,
                                     audioOnly: g.audioOnly, callerName: g.callerName) { err in
                guard err == nil else { return }
                DispatchQueue.main.async { self.linia2AutoAnswer(topic: g.topic, seq: g.seq) }
            }
        }
    }

    private func linia2AutoAnswer(topic: String, seq: Int) {
        guard let call = callInProgress, call.topic == topic, call.seq == seq, !call.accepted else { return }
        Linia2TestProbe.glareMerges += 1
        if CallManager.useCallKit {
            callController.request(CXTransaction(action: CXAnswerCallAction(call: call.uuid))) { error in
                guard error != nil else { return }
                Cache.log.error("CallManager: glare auto-answer via CallKit failed: %@", error!.localizedDescription)
                DispatchQueue.main.async {
                    CallManager.activateAudioSession(withSpeaker: !call.audioOnly)
                    _ = self.acceptPendingCall()
                }
            }
        } else {
            dismissTestAlert()
            CallManager.activateAudioSession(withSpeaker: !call.audioOnly)
            Linia2CallSignaling.begin(topic: topic) { _ = self.acceptPendingCall() }
        }
    }

    private func dismissTestAlert() {
        DispatchQueue.main.async {
            guard let a = self.testIncomingAlert, a.presentingViewController != nil else { return }
            a.dismiss(animated: false)
        }
    }

    // Dismisses incoming call UI without displaying.
    func dismissIncomingCall(onTopic topic: String, withSeqId seq: Int, reason: CXCallEndedReason = .remoteEnded) {
        guard let call = self.callInProgress, call.topic == topic, call.seq == seq, !call.accepted else {
            return
        }
        Linia2CallCenter.shared.dropPrewarmed()
        // LINIA2: входящий снят другой стороной — для CallKit это «завершён собеседником», а не наш отбой.
        if !currentCallIsOutgoing {
            endRemotely(topic: topic, seq: seq, why: "dismiss", reason: reason)
            return
        }
        self.completeCallInProgress(reportToSystem: true, reportToPeer: false)
    }
}

/// LINIA2: сторож главного потока на время звонка. Раз в 2 с с фонового потока «пингует» главный;
/// нет ответа 6 тактов подряд (~12 с работы процесса; приостановка приложения тактов не добавляет) —
/// звонок завершается в CallKit с фонового потока (иначе после зависания на iPhone оставался «идущий звонок»
/// с бегущими секундами), событие — в аналитику. Главный поток ожил — завершение доводится до конца.
final class Linia2MainHangWatchdog {
    static let shared = Linia2MainHangWatchdog()
    private let queue = DispatchQueue(label: "info.codix.liniya2.hang-watchdog", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var pending = false
    private var misses = 0
    private var reported = false
    private static let kMaxMisses = 6

    func start() {
        queue.async {
            guard self.timer == nil else { return }
            self.pending = false
            self.misses = 0
            self.reported = false
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(300))
            t.setEventHandler { [weak self] in self?.tick() }
            self.timer = t
            t.resume()
        }
    }

    private func stop() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard CallManager.state.uuid != nil else { stop(); return }
        if pending {
            misses += 1
            if misses >= Self.kMaxMisses && !reported {
                reported = true
                L2Log.event("l2_main_hang", ["s": misses * 2, "call": 1])
                Cache.callManager.endFromHangWatchdog()
            }
            return
        }
        pending = true
        DispatchQueue.main.async {
            let wasHung = self.queue.sync { () -> Bool in
                let r = self.reported
                self.pending = false
                self.misses = 0
                self.reported = false
                return r
            }
            if wasHung { Cache.callManager.finishAfterHang() }
        }
    }
}

/// LINIA2: завершённые звонки (topic:seq) — на диске, чтобы и после перезапуска приложения (холодный старт по
/// VoIP push) повторный push по тому же звонку не поднимал его заново. Хранятся сутки, не больше 200.
enum Linia2EndedCalls {
    private static let kKey = "linia2.calls.ended"
    private static let lock = NSLock()
    private static var cache: [String: Double]?

    private static func key(_ topic: String, _ seq: Int) -> String { "\(topic):\(seq)" }

    private static func load() -> [String: Double] {
        if let c = cache { return c }
        let c = (UserDefaults.standard.dictionary(forKey: kKey) as? [String: Double]) ?? [:]
        cache = c
        return c
    }

    static func mark(_ topic: String, _ seq: Int) {
        guard !topic.isEmpty, seq > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        var d = load()
        let now = Date().timeIntervalSince1970
        d[key(topic, seq)] = now
        d = d.filter { now - $0.value < 86400 }
        if d.count > 200 {
            for (k, _) in d.sorted(by: { $0.value < $1.value }).prefix(d.count - 200) { d.removeValue(forKey: k) }
        }
        cache = d
        UserDefaults.standard.set(d, forKey: kKey)
    }

    static func contains(_ topic: String, _ seq: Int) -> Bool {
        guard seq > 0 else { return false }
        lock.lock(); defer { lock.unlock() }
        return load()[key(topic, seq)] != nil
    }

    /// Стирание данных (код паники) — забыть.
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        cache = [:]
        UserDefaults.standard.removeObject(forKey: kKey)
    }
}

extension CallManager: CallManagerImpl {
    func acceptPendingCall() -> Bool {
        guard let call = self.callInProgress else { return false }

        Cache.log.info("Accepting call: topic=%@, seq=%d", call.topic, call.seq)
        L2Log.event("l2_call_answer", ["kind": call.audioOnly ? "audio" : "video"])
        self.timer?.invalidate()
        self.timer = nil
        self.callInProgress?.accepted = true
        startConnectWatchdog()
        // LINIA2: звонок, принятый через CallKit, не ждёт PIN-кода: экран звонка — поверх блокировки приложения
        // (PIN — для остального интерфейса: при сворачивании экрана звонка и после завершения).
        DispatchQueue.main.async { Linia2AppLock.shared.suspendForCall() }
        // LINIA2: экран звонка создаётся сразу (даже на заблокированном экране / в фоне) — звонок
        // соединяется без открытия приложения; экран виден, когда пользователь его откроет.
        Linia2CallCenter.shared.openIncoming(call)
        // LINIA2 (1025): переподключение сигнализации при «нет offer» — только по флагу (во время установки звонка сокет
        // не рвём: новая сессия теряет сигналы звонка в Tinode; offer дочитывается из call-sig, offer-req — экраном).
        if Linia2CallFlags.noOfferReconnect { watchForOffer(call.uuid, attempt: 0) }
        return true
    }

    /// LINIA2 («ответил, а у звонящего „Вызов…“»): accept отправлен, а offer собеседника не пришёл — accept,
    /// вероятно, ушёл в «мёртвый» сокет (приложение разбужено push-ем). Переподключить сокет; после входа и
    /// подписки — повторить accept (один раз на переподключение, пока не придёт offer).
    private func watchForOffer(_ uuid: UUID, attempt: Int) {
        guard attempt < 3 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard let cur = self.callInProgress, cur.uuid == uuid, cur.accepted,
                  let vc = Linia2CallCenter.shared.active, !vc.closed, vc.connectedAt == nil,
                  let diag = vc.diag, diag.has("accept-sent"), !vc.l2OfferReceived else { return }
            Cache.log.info("CallManager: no offer %d s after accept — reconnecting signaling", 6 * (attempt + 1))
            L2Log.event("l2_call_no_offer", ["attempt": attempt])
            diag.add(["type": "no-offer", "attempt": attempt])
            self.acceptResendFor = uuid
            let tinode = Cache.tinode
            DispatchQueue.global(qos: .userInitiated).async { _ = tinode.reconnectNow(interactively: true, reset: true) }
            self.watchForOffer(uuid, attempt: attempt + 1)
        }
    }

    /// Вход после переподключения (CallEventListener.onLogin): повторить accept, если ждём offer.
    func linia2SignalingLoggedIn() {
        DispatchQueue.main.async {
            guard let uuid = self.acceptResendFor else { return }
            self.acceptResendFor = nil
            self.resendAccept(uuid, attempts: 25)
        }
    }

    private func resendAccept(_ uuid: UUID, attempts: Int) {
        guard let cur = callInProgress, cur.uuid == uuid, cur.accepted,
              let vc = Linia2CallCenter.shared.active, !vc.closed, vc.connectedAt == nil,
              let diag = vc.diag, !vc.l2OfferReceived else { return }
        // Подписка на топик восстанавливается экраном звонка — note без подписки сервер не примет.
        guard let t = Cache.tinode.getTopic(topicName: cur.topic) as? DefaultComTopic, t.attached, Cache.tinode.isConnectionAuthenticated else {
            if attempts > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.resendAccept(uuid, attempts: attempts - 1) }
            }
            return
        }
        diag.add(["type": "accept-resent"])
        Cache.tinode.videoCall(topic: cur.topic, seq: cur.seq, event: "accept")
    }

    func completeCallInProgress(reportToSystem: Bool, reportToPeer: Bool) {
        guard let call = self.callInProgress else { return }
        Linia2CallCenter.shared.dropPrewarmed()
        Cache.log.info("Completing call: topic=%@, seq=%d", call.topic, call.seq)
        L2Log.event("l2_call_end", ["kind": call.audioOnly ? "audio" : "video", "accepted": call.accepted ? 1 : 0,
                                    "dir": call.from == Cache.tinode.myUid ? "out" : "in", "by_me": reportToPeer ? 1 : 0])
        if reportToPeer {
            // Tell the peer the call is over/declined. LINIA2: первым делом, ответа сервера не ждём.
            Cache.tinode.videoCall(topic: call.topic, seq: call.seq, event: "hang-up")
        }
        self.callInProgress = nil
        self.timer?.invalidate()
        self.timer = nil
        if call.seq > 0 { remember(call.topic, call.seq) }
        // LINIA2: микрофон выключается сразу (не дожидаясь, пока CallKit деактивирует аудиосессию).
        let rtc = RTCAudioSession.sharedInstance()
        if !CallManager.linia2WebAudio && rtc.useManualAudio && rtc.isAudioEnabled { rtc.isAudioEnabled = false }
        CallManager.deactivateAudioSession()
        dismissTestAlert()
        if reportToSystem && CallManager.useCallKit {
            // Tell the OS that the call is over/declined.
            let endCallAction = CXEndCallAction(call: call.uuid)
            let transaction = CXTransaction(action: endCallAction)

            Cache.log.info("Ending call (uuid: %@) on topic: %@, seq: %d", call.uuid.uuidString, call.topic, call.seq)
            self.callController.request(transaction) { error in
                if let error = error {
                    Cache.log.error("CallManager - EndCallAction transaction request failed: %@", error.localizedDescription)
                    // LINIA2: запасной путь — системный экран звонка не должен остаться «идущим».
                    self.callDelegate.reportEnded(uuid: call.uuid, reason: .failed)
                    return
                }
            }
        }
        // Экран звонка (если открыт или свёрнут) закрывается.
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .linia2CallEnded, object: nil, userInfo: ["topic": call.topic, "seq": call.seq])
        }
    }

    /// LINIA2: связь потеряна (переподключение не удалось за 30 с) — звонок завершается как «не удался»:
    /// CallKit reportCall(endedAt:reason: .failed). Экран звонка закрывается сам (показав «Связь потеряна»),
    /// поэтому .linia2CallEnded здесь не отправляем.
    func failCallInProgress() {
        guard let call = self.callInProgress else { return }
        Cache.log.info("Call failed (connection lost): topic=%@, seq=%d", call.topic, call.seq)
        L2Log.event("l2_call_lost", ["kind": call.audioOnly ? "audio" : "video",
                                     "dir": call.from == Cache.tinode.myUid ? "out" : "in"])
        self.callInProgress = nil
        self.timer?.invalidate()
        self.timer = nil
        if call.seq > 0 { remember(call.topic, call.seq) }
        CallManager.deactivateAudioSession()
        if CallManager.useCallKit {
            callDelegate.reportEnded(uuid: call.uuid, reason: .failed)
        }
    }

    func setHeld(_ held: Bool) {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .linia2CallHeld, object: nil, userInfo: ["held": held]) }
    }

    func setMuted(_ muted: Bool) {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .linia2CallMuted, object: nil, userInfo: ["muted": muted]) }
    }
}

/// LINIA2: замер зависаний главного потока всегда (не только в звонке): раз в 1 с с фонового потока —
/// сколько главный поток не отвечал. Пауза ≥ 2 с (приложение на экране) — событие l2_main_stall:
/// длительность, этап (секунды от запуска), вошли ли, сколько входящих сообщений ждёт разбора.
final class Linia2MainStallMonitor {
    static let shared = Linia2MainStallMonitor()
    private let queue = DispatchQueue(label: "info.codix.liniya2.stall-monitor", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var sentAt: Date?
    private var reports = 0

    func start() {
        queue.async {
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.tick() }
            self.timer = t
            t.resume()
        }
    }

    private var blockedMarks = 0
    private func tick() {
        if let s = sentAt {
            // Главный поток всё ещё занят: отметка в «чёрный ящик» сразу (с фонового потока — переживёт
            // убийство приложения сторожем iOS) на 3, 6, 12, 24, 48 с.
            let waited = Date().timeIntervalSince(s)
            let marks: [TimeInterval] = [3, 6, 12, 24, 48]
            if blockedMarks < marks.count, waited >= marks[blockedMarks] {
                blockedMarks += 1
                Linia2LaunchLog.shared.step("main-blocked", ["s": Int(waited)])
            }
            return
        }
        blockedMarks = 0
        let sent = Date()
        sentAt = sent
        DispatchQueue.main.async {
            let lag = Date().timeIntervalSince(sent)
            let active = UIApplication.shared.applicationState == .active
            let tinode = Cache.tinode
            let authed = tinode.isConnectionAuthenticated
            let backlog = tinode.connection?.incomingBacklog ?? 0
            self.queue.async {
                self.sentAt = nil
                guard lag >= 2, active, self.reports < 20 else { return }
                self.reports += 1
                Linia2LaunchLog.shared.step("main-stall", ["dur": Int(lag * 1000), "authed": authed ? 1 : 0, "backlog": backlog])
                L2Log.event("l2_main_stall", ["ms": Int(lag * 1000), "since_launch": Int(Date().timeIntervalSince(AppDelegate.launchedAt)),
                                              "authed": authed ? 1 : 0, "backlog": backlog, "call": CallManager.state.uuid != nil ? 1 : 0])
            }
        }
    }
}


/// LINIA2: обычный push о пропущенном / отклонённом / завершённом звонке (webrtc = missed | declined | finished …)
/// видит расширение уведомлений: оно пишет topic:seq в общие настройки App Group и шлёт Darwin-уведомление —
/// приложение (разбуженное VoIP push, ещё без сокета) снимает звонящий CallKit-звонок.
enum Linia2CallEndedByPush {
    static let kKey = "linia2.calls.endedByPush"
    static let kDarwinName = "info.codix.liniya2.call-ended" as CFString

    private final class Token {}
    private static let token = Token()

    static func observe() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = UnsafeRawPointer(Unmanaged.passUnretained(token).toOpaque())
        CFNotificationCenterAddObserver(center, observer, { _, _, _, _, _ in
            DispatchQueue.main.async { Linia2CallEndedByPush.check() }
        }, kDarwinName, nil, .deliverImmediately)
    }

    /// Проверить запись расширения (и при возврате приложения на экран).
    static func check() {
        guard let d = UserDefaults(suiteName: BaseDb.kAppGroupId), let items = d.array(forKey: kKey) as? [[String: Any]] else { return }
        let now = Date().timeIntervalSince1970
        let fresh = items.filter { now - (($0["t"] as? Double) ?? 0) < 120 }
        let cm = Cache.callManager
        for it in fresh {
            guard let topic = it["topic"] as? String else { continue }
            let seq = (it["seq"] as? Int) ?? 0
            if seq > 0 { Linia2EndedCalls.mark(topic, seq) }
            if let cur = cm.callInProgress, cur.topic == topic, !cur.accepted, !cm.currentCallIsOutgoing,
               seq <= 0 || cur.seq == seq {
                cm.endRemotely(topic: topic, seq: cur.seq, why: "push-" + ((it["state"] as? String) ?? "end"))
            }
        }
        d.set(fresh.isEmpty ? nil : fresh, forKey: kKey)
    }
}


// MARK: - LINIA2_AUDIO (next24): звук звонка (CallKit didActivate, «зависшая» сессия, сторож звука)
//
// Разбор звонка 30.11 23:37 (call_diag 3268, iOS 27.3, принимающий): события audio/activated нет, rtcActive=1 ещё
// до ответа (сессию за 7 минут до этого включили сами — гудки «manual-session» в звонке 3265, — и её никто не выключил:
// deactivateAudioSession() под CallKit ничего не делал), ensureAudioEnabled через 2 с после connected поставил
// isAudioEnabled=true, но аудиомодуль не заработал: a_samples=0, atx=0 весь звонок. Теперь:
//  • сессию, включённую самим приложением, выключаем в конце звонка и перед новым звонком CallKit;
//  • зависшие звонки CallKit (не завершённые в системе) — завершаем перед новым;
//  • сторож звука на экране звонка (CallViewController.linia2AudioWatchdog) перезапускает звук.
extension CallManager {
    /// Аудиосессию включило само приложение (гудки без CallKit, запасной путь, сторож) — CallKit её не выключит.
    static var linia2SelfActivated = false
    /// Когда CallKit включил звук (didActivate) — для сторожа и диагностики.
    static var linia2AudioActivatedAt: Date?
    /// События звука до появления экрана звонка (диагностики ещё нет) — экран добавит их при старте.
    static var linia2PendingAudioEvents: [[String: Any]] = []

    /// Режим аудиосессии звонка: аудио — .voiceChat, видео — .videoChat.
    static func linia2Mode(audioOnly: Bool) -> AVAudioSession.Mode { audioOnly ? .voiceChat : .videoChat }

    /// Выключить сессию, которую включило приложение (не CallKit). WebRTC — audioSessionDidDeactivate (парно к didActivate).
    static func linia2ReleaseSelfActivated(reason: String) {
        guard linia2SelfActivated, !linia2WebAudio, !linia2AudioActive else { return }
        // Новый звонок уже идёт — не трогаем (его звук включит CallKit или сторож).
        if Cache.callManager.callInProgress != nil && reason == "call-end" { return }
        linia2SelfActivated = false
        linia2ForceDeactivate(reason: reason)
    }

    /// Выключить AVAudioSession приложения (ошибки — только в журнал): перед новым звонком CallKit.
    static func linia2ForceDeactivate(reason: String) {
        let rtc = RTCAudioSession.sharedInstance()
        let wasActive = rtc.isActive
        if rtc.useManualAudio && rtc.isAudioEnabled { rtc.isAudioEnabled = false }
        var err = 0
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            err = (error as NSError).code
        }
        if wasActive { rtc.audioSessionDidDeactivate(AVAudioSession.sharedInstance()) }
        L2Log.event("l2_audio_release", ["why": reason, "rtcActive": wasActive ? 1 : 0, "err": err])
        Cache.log.info("CallManager: audio session released (%@), rtcActive=%d err=%d", reason, wasActive ? 1 : 0, err)
    }

    /// Перед новым звонком CallKit (входящий/исходящий): снять зависший звук и зависшие звонки CallKit.
    func linia2PrepareAudioForNewCall(keep: UUID?, reason: String) {
        guard CallManager.useCallKit else { return }
        CallManager.linia2PendingAudioEvents = []
        var stale = 0
        for c in callController.callObserver.calls where !c.hasEnded && c.uuid != keep && c.uuid != callInProgress?.uuid {
            stale += 1
            callDelegate.reportEnded(uuid: c.uuid, reason: .failed)
        }
        if stale > 0 {
            L2Log.event("l2_call_stale_callkit", ["n": stale, "why": reason])
            CallManager.linia2PendingAudioEvents.append(["type": "audio-watchdog", "reason": "stale-callkit-call", "n": stale])
        }
        // CallKit сам ведёт звук другого (настоящего) звонка — не трогаем.
        guard !CallManager.linia2WebAudio, !CallManager.linia2AudioActive else { return }
        let rtc = RTCAudioSession.sharedInstance()
        if CallManager.linia2SelfActivated || rtc.isActive || stale > 0 {
            CallManager.linia2PendingAudioEvents.append(["type": "audio-watchdog", "reason": "stale-session",
                                                         "self": CallManager.linia2SelfActivated ? 1 : 0, "rtcActive": rtc.isActive ? 1 : 0])
            CallManager.linia2SelfActivated = false
            CallManager.linia2ForceDeactivate(reason: "before-" + reason)
        }
    }

    /// Сторож звука: включить звук самим (CallKit didActivate не пришёл) или перезапустить аудиомодуль WebRTC.
    /// Возвращает описание действия для диагностики. Звонок на WKWebView — не трогаем (звук ведёт WebKit).
    static func linia2RestartAudio(audioOnly: Bool, attempt: Int) -> [String: Any] {
        guard !linia2WebAudio else { return ["action": "skip-web"] }
        let rtc = RTCAudioSession.sharedInstance()
        var out: [String: Any] = ["attempt": attempt, "callkit": linia2AudioActive ? 1 : 0]
        if !linia2AudioActive || attempt >= 2 {
            // Сессию включаем сами (как CallKit): категория/режим, setActive, затем — WebRTC audioSessionDidActivate.
            let s = AVAudioSession.sharedInstance()
            var err = 0
            do {
                try s.setCategory(.playAndRecord, mode: linia2Mode(audioOnly: audioOnly), options: [.allowBluetooth, .allowBluetoothA2DP])
                try s.setActive(true)
            } catch {
                err = (error as NSError).code
            }
            out["activate"] = err == 0 ? "ok" : "err"
            if err != 0 { out["err"] = err }
            if err == 0 && !linia2AudioActive {
                linia2SelfActivated = true
                if !rtc.isActive { rtc.audioSessionDidActivate(s) }
            }
        }
        // Перезапуск аудиомодуля WebRTC (захват и воспроизведение).
        rtc.useManualAudio = true
        rtc.isAudioEnabled = false
        rtc.isAudioEnabled = true
        out["rtcActive"] = rtc.isActive ? 1 : 0
        out["route"] = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "none"
        return out
    }
}
