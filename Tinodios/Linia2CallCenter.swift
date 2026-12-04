//
//  Linia2CallCenter.swift
//  Линия 2.0: текущий звонок вне экрана звонка —
//   • Linia2CallCenter: открыть / свернуть / вернуть экран звонка, зелёная плашка «Идёт звонок 01:23»
//     над всеми экранами (id l2.call.banner), принятие входящего на заблокированном экране;
//   • Linia2CallPiP: картинка-в-картинке видеозвонка (AVPictureInPictureController + AVSampleBufferDisplayLayer);
//   • Linia2Voip: регистрация VoIP-токена PushKit на сервере (POST /invite/api/voip-token).
//

import AVFoundation
import AVKit
import TinodeSDK
import TinodiosDB
import UIKit
import WebRTC

// MARK: - Текущий звонок

final class Linia2CallCenter {
    static let shared = Linia2CallCenter()

    /// Экран текущего звонка (держим его, пока звонок идёт, даже если он свёрнут).
    private(set) var active: CallViewController?
    private let banner = Linia2CallBanner()
    private var tick: Timer?
    private var bannerShown = false
    /// Звонок принят, когда приложение было неактивно — показать экран при открытии.
    private var presentWhenActive = false
    /// LINIA2: экран звонка свёрнут пользователем («Чат») — PIN-блокировка больше не откладывается.
    private(set) var minimizedByUser = false

    private init() {
        banner.addTarget(self, action: #selector(bannerTapped), for: .touchUpInside)
    }

    /// Подключены AirPods / Bluetooth / проводные наушники / автомобиль.
    static func hasExternalOutput() -> Bool {
        let s = AVAudioSession.sharedInstance()
        let ext: [AVAudioSession.Port] = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones, .headsetMic, .carAudio, .usbAudio, .airPlay]
        if s.currentRoute.outputs.contains(where: { ext.contains($0.portType) }) { return true }
        return (s.availableInputs ?? []).contains(where: { ext.contains($0.portType) })
    }

    func register(_ vc: CallViewController) {
        if let cur = active, cur !== vc, !cur.closed {
            // Новый экран, а старый звонок ещё идёт — новый сам закроется (CallManager занят).
            return
        }
        active = vc
        startTicking()
    }

    func callDidEnd(_ vc: CallViewController) {
        guard active === vc else { return }
        active = nil
        presentWhenActive = false
        minimizedByUser = false
        DispatchQueue.main.async { Linia2AppLock.shared.callDidEnd() }
        refreshBanner()
        tick?.invalidate()
        tick = nil
    }

    // MARK: LINIA2 (1018): соединение для входящего — заранее, пока звонит

    private var prewarmed: (topic: String, seq: Int, client: WebRTCClient, at: Date)?

    /// Входящий показан (CallKit / алерт): RTCPeerConnection с локальными треками создаётся сразу — сбор кандидатов
    /// и выделение TURN (iceCandidatePoolSize) идут, пока пользователь не нажал «Принять». Камера — после «Принять».
    /// Только когда всё уже есть (вход выполнен, TURN в кэше) — без ожидания сети на главном потоке.
    func prewarmIncoming(topic: String, seq: Int, turnWaited: Bool = false) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.prewarmIncoming(topic: topic, seq: seq, turnWaited: turnWaited) }
            return
        }
        guard seq > 0, !Linia2WebCallEngine.enabled, active == nil || active!.closed,
              Cache.tinode.isConnectionAuthenticated, Cache.tinode.getServerParam(for: "iceServers") != nil else { return }
        // LINIA2 (next24, 1.2): заранее — только с TURN. Данных нет — ждём до 2 с (не блокируя главный поток), затем
        // ещё раз; не пришли — соединение создастся при «Принять» (и добавит TURN позже — WebRTCClient turn-late).
        guard Linia2Turn.shared.hasFresh else {
            guard !turnWaited else {
                CallManager.linia2PendingAudioEvents.append(["type": "turn-missing", "where": "prewarm"])
                return
            }
            Linia2Turn.shared.whenFresh(timeout: 2) { _ in
                guard Cache.callManager.callInProgress?.seq == seq, Cache.callManager.callInProgress?.accepted != true else { return }
                self.prewarmIncoming(topic: topic, seq: seq, turnWaited: true)
            }
            return
        }
        if let p = prewarmed, p.topic == topic, p.seq == seq { return }
        dropPrewarmed()
        let c = WebRTCClient()
        c.setup()
        guard c.createPeerConnection(withDataChannel: false, early: true) else {
            c.disconnect()
            return
        }
        prewarmed = (topic, seq, c, Date())
        // Не приняли за минуту — освободить (TURN-выделения, треки).
        DispatchQueue.main.asyncAfter(deadline: .now() + 70) { [weak self, weak c] in
            guard let self = self, let p = self.prewarmed, p.client === c else { return }
            self.dropPrewarmed()
        }
    }

    /// Экран входящего звонка забирает готовое соединение (тот же топик и seq).
    func takePrewarmed(topic: String, seq: Int) -> (client: WebRTCClient, at: Date)? {
        guard let p = prewarmed else { return nil }
        prewarmed = nil
        guard p.topic == topic, p.seq == seq, p.client.hasPeerConnection else {
            p.client.disconnect()
            return nil
        }
        return (p.client, p.at)
    }

    /// Звонок отклонён / снят / завершён до «Принять».
    func dropPrewarmed() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.dropPrewarmed() }
            return
        }
        guard let p = prewarmed else { return }
        prewarmed = nil
        p.client.disconnect()
    }

    // MARK: Входящий (CallKit «Принять» или алерт в автотестах)

    func openIncoming(_ call: CallManager.Call) {
        DispatchQueue.main.async {
            self.waitForTopic(call.topic, attempts: 50) { topic in
                guard let topic = topic else {
                    Cache.log.error("Linia2CallCenter: topic %@ unavailable, ending call", call.topic)
                    Cache.callManager.completeCallInProgress(reportToSystem: true, reportToPeer: true)
                    UiUtils.showToast(message: "Не удалось подключиться к звонку")
                    return
                }
                let sb = UIStoryboard(name: "Main", bundle: nil)
                guard let vc = sb.instantiateViewController(withIdentifier: "CallViewController") as? CallViewController else { return }
                vc.topic = topic
                vc.callDirection = .incoming
                vc.callSeqId = call.seq
                vc.isAudioOnlyCall = call.audioOnly
                vc.loadViewIfNeeded()
                // Соединяемся сразу — разговор идёт и на заблокированном экране.
                vc.linia2StartIfNeeded()
                if UIApplication.shared.applicationState == .active {
                    // Под экраном звонка — чат с собеседником (как раньше).
                    UiUtils.routeToMessageVC(forTopic: call.topic) { _ in
                        self.present(vc)
                    }
                } else {
                    self.presentWhenActive = true
                }
            }
        }
    }

    private func waitForTopic(_ name: String, attempts: Int, completion: @escaping (DefaultComTopic?) -> Void) {
        let tinode = Cache.tinode
        if tinode.isConnectionAuthenticated, let t = tinode.getTopic(topicName: name) as? DefaultComTopic {
            completion(t)
            return
        }
        guard attempts > 0 else { completion(nil); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            self.waitForTopic(name, attempts: attempts - 1, completion: completion)
        }
    }

    func applicationDidBecomeActive() {
        guard presentWhenActive, let vc = active, !vc.closed else { return }
        presentWhenActive = false
        if let topic = vc.topic?.name {
            UiUtils.routeToMessageVC(forTopic: topic) { _ in self.present(vc) }
        } else {
            present(vc)
        }
    }

    // MARK: Свернуть / вернуть

    private static func topController() -> UIViewController? {
        var top = Linia2Root.window?.rootViewController
        while let p = top?.presentedViewController, !p.isBeingDismissed { top = p }
        return top
    }

    private func present(_ vc: CallViewController) {
        guard !vc.closed, vc.presentingViewController == nil, vc.parent == nil else { return }
        guard let top = Self.topController() else { return }
        if top is UIAlertController {
            top.dismiss(animated: false) { self.present(vc) }
            return
        }
        vc.modalPresentationStyle = .fullScreen
        minimizedByUser = false
        Linia2AppLock.shared.suspendForCall()
        top.present(vc, animated: true)
        refreshBanner()
    }

    /// «Чат» на экране звонка: экран прячется, звонок продолжается, сверху — плашка.
    func minimize() {
        guard let vc = active else { return }
        minimizedByUser = true
        if vc.presentingViewController != nil {
            vc.dismiss(animated: true) { self.refreshBanner() }
        } else {
            vc.navigationController?.popViewController(animated: true)
        }
        refreshBanner()
        Linia2AppLock.shared.callScreenMinimized()
    }

    /// Нажатие на плашку — вернуться к звонку (с любого экрана).
    func showActiveCall() {
        guard let vc = active, !vc.closed else { return }
        present(vc)
    }

    @objc private func bannerTapped() {
        L2.haptic()
        showActiveCall()
    }

    // MARK: Плашка «Идёт звонок»

    private func startTicking() {
        guard tick == nil else { return }
        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refreshBanner() }
    }

    func refreshBanner() {
        guard let window = Linia2Root.window else { return }
        let vc = active
        let show = vc != nil && !(vc!.closed) && vc!.started && vc!.viewIfLoaded?.window == nil
        let root = window.rootViewController
        if show {
            if banner.superview !== window { window.addSubview(banner) }
            window.bringSubviewToFront(banner)
            let top = window.safeAreaInsets.top
            banner.frame = CGRect(x: 0, y: 0, width: window.bounds.width, height: top + Linia2CallBanner.height)
            banner.contentTop = top
            banner.text = vc!.linia2StatusText
            if !bannerShown {
                bannerShown = true
                banner.alpha = 0
                UIView.animate(withDuration: 0.25) { self.banner.alpha = 1 }
            }
            // Экран (вкладки, чат) сдвигается вниз — плашка ничего не закрывает.
            if let root = root, root.additionalSafeAreaInsets.top != Linia2CallBanner.height {
                root.additionalSafeAreaInsets.top = Linia2CallBanner.height
            }
        } else {
            if bannerShown {
                bannerShown = false
                banner.removeFromSuperview()
            }
            if let root = root, root.additionalSafeAreaInsets.top == Linia2CallBanner.height {
                root.additionalSafeAreaInsets.top = 0
            }
        }
    }
}

/// Зелёная плашка «Идёт звонок 01:23» — сверху, над вкладками; нажатие возвращает к звонку.
final class Linia2CallBanner: UIControl {
    static let height: CGFloat = 34
    private let label = UILabel()
    private let icon = UIImageView(image: UIImage(systemName: "phone.fill"))
    private var topConstraint: NSLayoutConstraint!

    var text: String = "" {
        didSet {
            label.text = text
            accessibilityLabel = text + ". Вернуться к звонку"
        }
    }
    var contentTop: CGFloat = 0 {
        didSet { topConstraint.constant = contentTop }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = L2.hex(0x1FA463)
        accessibilityIdentifier = "l2.call.banner"
        isAccessibilityElement = true
        accessibilityTraits = .button
        label.font = L2.font(15, .semibold)
        label.textColor = .white
        label.isUserInteractionEnabled = false
        icon.tintColor = .white
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        icon.isUserInteractionEnabled = false
        let row = UIStackView(arrangedSubviews: [icon, label])
        row.spacing = 8
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        topConstraint = row.topAnchor.constraint(equalTo: topAnchor)
        NSLayoutConstraint.activate([
            topConstraint,
            row.heightAnchor.constraint(equalToConstant: Linia2CallBanner.height),
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.75 : 1 }
    }
}

// MARK: - Картинка-в-картинке (видеозвонок)

@available(iOS 15.0, *)
final class Linia2CallPiP: NSObject, AVPictureInPictureControllerDelegate {
    let renderer = Linia2SampleBufferRenderer()
    private var controller: AVPictureInPictureController?
    private let contentVC = AVPictureInPictureVideoCallViewController()

    init(sourceView: UIView) {
        super.init()
        contentVC.preferredContentSize = CGSize(width: 720, height: 1280)
        let v = renderer.view
        v.frame = contentVC.view.bounds
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentVC.view.addSubview(v)
        contentVC.view.backgroundColor = .black
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: sourceView, contentViewController: contentVC)
        let c = AVPictureInPictureController(contentSource: source)
        c.canStartPictureInPictureAutomaticallyFromInline = true
        c.delegate = self
        controller = c
    }

    func stop() {
        controller?.stopPictureInPicture()
        controller = nil
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        renderer.isPiPActive = true
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        renderer.isPiPActive = false
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Linia2CallCenter.shared.showActiveCall()
        completionHandler(true)
    }
}

/// Слой AVSampleBufferDisplayLayer внутри обычного UIView.
final class Linia2SampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// RTCVideoRenderer → CMSampleBuffer → AVSampleBufferDisplayLayer (для окна PiP).
final class Linia2SampleBufferRenderer: NSObject, RTCVideoRenderer {
    let view: Linia2SampleBufferView = {
        let v = Linia2SampleBufferView()
        v.displayLayer.videoGravity = .resizeAspectFill
        v.backgroundColor = .black
        return v
    }()
    var isPiPActive = false
    private var frameCount = 0
    private var rotation: RTCVideoRotation = ._0

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame = frame else { return }
        frameCount += 1
        // Пока окно PiP не открыто — обновляем слой редко (чтобы в нём была картинка для старта PiP).
        let appActive = Thread.isMainThread ? UIApplication.shared.applicationState == .active : true
        if !isPiPActive && appActive && frameCount % 15 != 0 { return }
        let pixelBuffer: CVPixelBuffer?
        if let b = frame.buffer as? RTCCVPixelBuffer {
            pixelBuffer = b.pixelBuffer
        } else {
            pixelBuffer = Self.nv12(from: frame.buffer.toI420())
        }
        guard let pb = pixelBuffer, let sample = Self.sampleBuffer(pb) else { return }
        let rot = frame.rotation
        DispatchQueue.main.async {
            if rot != self.rotation {
                self.rotation = rot
                let angle: CGFloat
                switch rot {
                case ._90: angle = .pi / 2
                case ._180: angle = .pi
                case ._270: angle = -.pi / 2
                default: angle = 0
                }
                self.view.displayLayer.setAffineTransform(CGAffineTransform(rotationAngle: angle))
            }
            let layer = self.view.displayLayer
            if layer.status == .failed { layer.flush() }
            layer.enqueue(sample)
        }
    }

    private static func sampleBuffer(_ pb: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &format) == noErr,
              let fmt = format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fmt,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let s = sample else { return nil }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return s
    }

    /// I420 (VP8/VP9) → NV12 CVPixelBuffer.
    private static func nv12(from i420: RTCI420BufferProtocol) -> CVPixelBuffer? {
        let w = Int(i420.width), h = Int(i420.height)
        guard w > 0, h > 0 else { return nil }
        var out: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &out) == kCVReturnSuccess,
              let pb = out else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
        let yDst = yBase.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let srcY = i420.dataY, srcU = i420.dataU, srcV = i420.dataV
        let sY = Int(i420.strideY), sU = Int(i420.strideU), sV = Int(i420.strideV)
        for row in 0..<h {
            memcpy(yDst + row * yStride, srcY + row * sY, w)
        }
        let uvDst = uvBase.assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let cw = (w + 1) / 2, ch = (h + 1) / 2
        for row in 0..<ch {
            let d = uvDst + row * uvStride
            let u = srcU + row * sU
            let v = srcV + row * sV
            for col in 0..<cw {
                d[2 * col] = u[col]
                d[2 * col + 1] = v[col]
            }
        }
        return pb
    }
}

// MARK: - VoIP-токен (PushKit) → сервер

/// Сервер (linia2-auth) хранит VoIP-токены устройств пользователя и при приглашении в звонок шлёт
/// VoIP push напрямую в APNs (FCM VoIP не доставляет). Авторизация — токеном Tinode пользователя.
final class Linia2Voip {
    static let shared = Linia2Voip()
    private let kToken = "linia2.voip.token"
    private let kSent = "linia2.voip.sent"   // "uid|token|время"
    private var retries = 0

    private var token: String? {
        get { UserDefaults.standard.string(forKey: kToken) }
        set { UserDefaults.standard.set(newValue, forKey: kToken) }
    }

    private static var env: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    func update(token data: Data) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        guard !hex.isEmpty else { return }
        if hex != token {
            token = hex
            UserDefaults.standard.removeObject(forKey: kSent)
        }
        register()
    }

    /// Отправить токен на сервер (раз в сутки или при смене токена / пользователя).
    func register() {
        DispatchQueue.main.async { self.registerNow() }
    }

    private func registerNow() {
        guard let token = token else { return }
        let tinode = Cache.tinode
        guard let auth = tinode.authToken, !auth.isEmpty, let uid = tinode.myUid else {
            // Ещё не вошли — повторить позже.
            if retries < 8 {
                retries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.registerNow() }
            }
            return
        }
        retries = 0
        let now = Int(Date().timeIntervalSince1970)
        if let sent = UserDefaults.standard.string(forKey: kSent) {
            let p = sent.split(separator: "|")
            if p.count == 3, p[0] == uid, p[1] == token, let t = Int(p[2]), now - t < 86400 { return }
        }
        Linia2API.post("voip-token", ["token": token, "env": Self.env], token: auth) { status, json in
            if status == 200, (json?["ok"] as? Bool) == true {
                UserDefaults.standard.set("\(uid)|\(token)|\(now)", forKey: self.kSent)
                Cache.log.info("Linia2Voip: VoIP token registered")
            } else {
                Cache.log.error("Linia2Voip: register failed, status %d", status)
            }
        }
    }

    /// Выход из аккаунта: сервер больше не шлёт звонки на это устройство.
    func unregister() {
        UserDefaults.standard.removeObject(forKey: kSent)
        guard let token = token, let auth = Cache.tinode.authToken, !auth.isEmpty else { return }
        Linia2API.post("voip-token", ["token": token, "env": Self.env, "remove": true], token: auth) { _, _ in }
    }

    func invalidate() {
        unregister()
        token = nil
    }

    /// LINIA2: идёт ли ещё звонок `seq` в личном чате `topic` (usr…) — по базе сервера.
    /// completion (главный поток): "ringing" | "accepted" | "ended" | "unknown"; nil — нет ответа / не вошли.
    func checkCall(topic: String, seq: Int, completion: @escaping (String?) -> Void) {
        let auth = Cache.tinode.authToken ?? SharedUtils.getAuthToken()
        guard topic.hasPrefix("usr"), seq > 0, let token = auth, !token.isEmpty else { completion(nil); return }
        Linia2API.post("voip-token", ["check_call": ["topic": topic, "seq": seq]], token: token) { status, json in
            completion(status == 200 ? json?["state"] as? String : nil)
        }
    }
}

// MARK: - LINIA2 (next24, 1.3): сигнализация звонка на сотовой сети — lp-h3
//
// Почему (звонок 30.11 23:37, Free, роуминг): сервер Tinode продлевает веб-сокет только по pong на свой ping
// (ping раз в 49,5 с, срок — 55 с; обычные сообщения срок не продлевают — hdl_websock.go readLoop). Pong опоздал —
// сессия закрыта ровно через 55 с после начала (19:37:24 → 19:38:19), а с ней сервер сразу завершил звонок
// (topic.go unregisterSession → terminateCallInProgress: звонок привязан к сессии участника). Сессия long-polling
// от ping/pong не зависит и живёт ~70 с без опроса (sessionstore.go lifeTime = 55+15 с), опрос с тем же sid переживает
// смену сети. Поэтому: на сотовой сети звонок начинается по lp-h3 (до invite / до accept — к этой сессии сервер
// привяжет звонок), на время звонка опрос «липкий» (Linia2LongPoll.linia2StickySeconds), по окончании — как было.
// Выключить: features.callLpOnCellular=false.
enum Linia2CallSignaling {
    private(set) static var switched = false
    /// Идёт плановое переключение (обрыв старого сокета — не обрыв звонка).
    private(set) static var switching = false
    private static var subscribing = false

    static var enabled: Bool { Linia2Config.shared.feature("callLpOnCellular", default: true) }

    /// Нужно ли переключить сигнализацию перед звонком (сотовая сеть, сейчас веб-сокет, lp-h3 есть в маршрутах).
    static func needSwitch() -> Bool {
        guard enabled, Linia2CallLadder.isCellular, Cache.tinode.isConnectionAuthenticated,
              Linia2Transports.shared.routes().contains(where: { $0.kind == .lpH3 }) else { return false }
        return Cache.tinode.linia2RouteStatus?.route.kind == .ws
    }

    private static func note(_ ev: [String: Any]) {
        if let d = Linia2CallCenter.shared.active?.diag { d.add(ev) } else { CallManager.linia2PendingAudioEvents.append(ev) }
    }

    /// Перед invite (исходящий) / accept (входящий). done — на главном потоке; без переключения — сразу.
    static func begin(topic: String, _ done: @escaping () -> Void) {
        assert(Thread.isMainThread)
        if enabled && Linia2CallLadder.isCellular { Tinode.linia2LpStickySeconds = 25 }
        guard needSwitch() else { probeWsIfStuck(); done(); return }
        switched = true
        switching = true
        let t0 = Date()
        note(["type": "signaling", "state": "switch", "to": "lp-h3", "reason": "cellular"])
        L2Log.event("l2_call_sig_lp", ["state": "start"])
        Linia2Transports.shared.setCallPrefer(.lpH3)
        DispatchQueue.global(qos: .userInitiated).async { Cache.tinode.linia2ReturnToFirstRoute() }
        var finished = false
        // Вход должен пройти заново (уже по lp-h3): «вошли» до разрыва старого сокета не считается.
        var sawDown = false
        func finish(_ result: String) {
            guard !finished else { return }
            finished = true
            Linia2CallSignaling.switching = false
            let st = Cache.tinode.linia2RouteStatus
            note(["type": "signaling", "state": result, "ms": Int(Date().timeIntervalSince(t0) * 1000),
                  "tr": st?.route.id ?? "", "proto": st?.netProtocol ?? ""])
            L2Log.event("l2_call_sig_lp", ["state": result])
            done()
        }
        func check() {
            guard !finished else { return }
            let t = Cache.tinode
            if !t.isConnectionAuthenticated { sawDown = true }
            if sawDown, t.isConnectionAuthenticated, t.linia2RouteStatus?.route.kind == .lpH3 {
                if let tp = t.getTopic(topicName: topic) as? DefaultComTopic, !tp.attached {
                    if !Linia2CallSignaling.subscribing {
                        Linia2CallSignaling.subscribing = true
                        tp.subscribe().then(onSuccess: { _ in
                            DispatchQueue.main.async { Linia2CallSignaling.subscribing = false; finish("ready") }
                            return nil
                        }, onFailure: { _ in
                            DispatchQueue.main.async { Linia2CallSignaling.subscribing = false; if tp.attached { finish("ready") } }
                            return nil
                        })
                    }
                } else {
                    finish("ready")
                    return
                }
            }
            if Date().timeIntervalSince(t0) > 8 {
                finish("timeout")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { check() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { check() }
    }

    /// LINIA2 (1025): звонок начинается на LP только потому, что LP запомнен как удачный маршрут, — параллельно (не трогая
    /// живой LP) проверить WebSocket; работает — память маршрута сбросить, после звонка вернуться на WebSocket. Сигналы звонка
    /// в любом случае идут и через call-sig. Выключить: features.callWsProbe=false.
    private(set) static var returnToWsAfterCall = false
    private static var wsProbing = false
    static func probeWsIfStuck() {
        guard Linia2CallFlags.wsProbe, !wsProbing, !(enabled && Linia2CallLadder.isCellular),
              let st = Cache.tinode.linia2RouteStatus, st.connected, st.route.kind != .ws,
              Linia2Transports.shared.isRememberedRoute(st.route),
              let ws = Linia2Transports.shared.firstWsRoute else { return }
        wsProbing = true
        note(["type": "signaling", "state": "ws-probe", "from": st.route.id])
        Linia2RouteProbe.probe(ws, apiKey: SharedUtils.linia2ApiKey, timeout: 5, holdSeconds: 6) { ok, proto in
            DispatchQueue.main.async {
                Linia2CallSignaling.wsProbing = false
                Linia2CallSignaling.note(["type": "signaling", "state": "ws-probe-done", "ok": ok ? 1 : 0, "proto": proto ?? ""])
                L2Log.event("l2_call_ws_probe", ["ok": ok ? 1 : 0])
                guard ok else { return }
                Linia2Transports.shared.forgetRememberedRoute()
                Linia2CallSignaling.returnToWsAfterCall = true
            }
        }
    }

    /// Звонок закончился: липкий опрос выключить, порядок маршрутов — как был (живое соединение не трогаем).
    static func end() {
        if returnToWsAfterCall {
            returnToWsAfterCall = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard Cache.callManager.callInProgress == nil, Linia2CallCenter.shared.active == nil,
                      let st = Cache.tinode.linia2RouteStatus, st.connected, st.route.kind != .ws else { return }
                L2Log.event("l2_call_ws_return")
                DispatchQueue.global(qos: .utility).async { Cache.tinode.linia2ReturnToFirstRoute() }
            }
        }
        Tinode.linia2LpStickySeconds = 0
        guard switched else { return }
        switched = false
        Linia2Transports.shared.setCallPrefer(nil)
        DispatchQueue.global(qos: .utility).async { Cache.tinode.linia2RefreshRoutes() }
    }
}

// MARK: - LINIA2 (1025): сигнализация звонка v2 — резерв через сервер (/invite/api/call-sig)
//
// Контракт — /opt/linia2/CONTRACTS.md «Сигнализация звонка v2 (1025)». Сигналы звонка (offer/answer/кандидаты/accept/
// offer-req/hangup) уходят ОДНОВРЕМЕННО через Tinode и сюда (один id; Tinode-копия — поле l2id), читаются отсюда опросом
// (fetch since=next). Это HTTP с повторами (Linia2API.send: h3 на хост рабочего маршрута, затем основной адрес) —
// сигналы доходят, даже когда long-polling/WebSocket Tinode теряет запросы. Сервер недоступен (404/5xx/сеть) — молча
// только Tinode. Флаги: features.callSigServer (true), features.callSigFetchOnAccept (true).
final class Linia2CallSig {
    static var enabled: Bool {
        !Linia2TestHook.sigOff && Linia2Config.shared.feature("callSigServer", default: true)
    }
    static var fetchOnAccept: Bool { Linia2Config.shared.feature("callSigFetchOnAccept", default: true) }

    let topic: String
    var seq: Int
    /// Пришёл сигнал собеседника (главный поток).
    var onItem: ((Linia2CallSigLogic.Item) -> Void)?
    /// Диагностика (главный поток).
    var onDiag: (([String: Any]) -> Void)?
    private var next = 0
    private var fetching = false
    private var lastFetchAt = Date.distantPast
    private var backoffUntil = Date.distantPast
    /// Сервер ответил 404/401/403 — для этого звонка call-sig выключен.
    private(set) var dead = false
    private var sendFailures = 0
    private var pendingCands: [[String: Any]] = []
    private var candTimerArmed = false
    private(set) var sent = 0
    private(set) var fetched = 0

    init(topic: String, seq: Int) {
        self.topic = topic
        self.seq = seq
    }

    private var token: String? {
        let t = Cache.tinode.authToken ?? SharedUtils.getAuthToken()
        return (t?.isEmpty ?? true) ? nil : t
    }

    /// Отправить сигнал (кандидаты — пачкой раз в 150 мс). Ошибки — не больше 2 повторов (в Linia2API.send).
    func send(kind: String, id: String, payload: [String: Any]) {
        assert(Thread.isMainThread)
        guard !dead, seq > 0 else { return }
        if kind == "cand" {
            pendingCands.append(["kind": kind, "id": id, "payload": payload])
            if !candTimerArmed {
                candTimerArmed = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.flushCands() }
            }
            return
        }
        // Кандидаты, накопленные до offer/answer, — вместе с ним (порядок важен меньше, чем скорость).
        var items: [[String: Any]] = [["kind": kind, "id": id, "payload": payload]]
        if !pendingCands.isEmpty { items += pendingCands; pendingCands = [] }
        post(items)
    }

    private func flushCands() {
        candTimerArmed = false
        guard !pendingCands.isEmpty else { return }
        let batch = Array(pendingCands.prefix(30))
        pendingCands.removeFirst(batch.count)
        post(batch)
        if !pendingCands.isEmpty { flushCands() }
    }

    private func post(_ items: [[String: Any]]) {
        guard let token = token, !dead else { return }
        let body: [String: Any] = items.count == 1
            ? ["topic": topic, "seq": seq, "kind": items[0]["kind"]!, "id": items[0]["id"]!, "payload": items[0]["payload"]!]
            : ["topic": topic, "seq": seq, "items": items]
        sent += items.count
        let kinds = items.map { ($0["kind"] as? String) ?? "" }
        Linia2API.post("call-sig", body, token: token) { [weak self] status, json in
            guard let self = self else { return }
            if status == 404 || status == 401 || status == 403 { self.markDead(status) ; return }
            if status != 200 {
                self.sendFailures += 1
                if self.sendFailures <= 3 { self.onDiag?(["type": "sig-err", "op": "send", "http": status, "kind": kinds.first ?? ""]) }
                if status == 429, let ms = (json?["retry_ms"] as? NSNumber)?.doubleValue {
                    self.backoffUntil = Date().addingTimeInterval(ms / 1000)
                }
            }
        }
    }

    private func markDead(_ status: Int) {
        guard !dead else { return }
        dead = true
        onDiag?(["type": "sig-err", "op": "off", "http": status])
    }

    /// Прочитать сигналы собеседника (не чаще minInterval; один запрос за раз).
    func fetch(minInterval: TimeInterval = 0.8) {
        assert(Thread.isMainThread)
        guard !dead, seq > 0, !fetching, Date() >= backoffUntil,
              Date().timeIntervalSince(lastFetchAt) >= minInterval, let token = token else { return }
        fetching = true
        lastFetchAt = Date()
        let body: [String: Any] = ["action": "fetch", "topic": topic, "seq": seq, "since": next, "wait": 0]
        Linia2API.post("call-sig", body, token: token) { [weak self] status, json in
            guard let self = self else { return }
            self.fetching = false
            if status == 404 || status == 401 || status == 403 { self.markDead(status); return }
            if status == 429 {
                let ms = (json?["retry_ms"] as? NSNumber)?.doubleValue ?? 2000
                self.backoffUntil = Date().addingTimeInterval(ms / 1000)
                return
            }
            guard status == 200 else { return }
            let r = Linia2CallSigLogic.parseFetch(json)
            if let n = r.next, n > self.next { self.next = n }
            self.fetched += r.items.count
            for it in r.items { self.onItem?(it) }
        }
    }
}

/// LINIA2 (1025): флаги звонков из app-config (features.*) — всё новое выключается без сборки.
enum Linia2CallFlags {
    private static func f(_ k: String, _ d: Bool) -> Bool { Linia2Config.shared.feature(k, default: d) }
    private static func n(_ k: String) -> Double? { Linia2Config.shared.number("features", k) }
    /// «Соединено»/таймер — только когда растут аудиобайты в обе стороны; 15 с без этого — «Не удалось соединиться».
    static var timerOnMedia: Bool { f("callTimerOnMedia", true) }
    /// Старое поведение 1024: нет offer 6 с после accept — переподключить сигнализацию (по умолчанию выключено).
    static var noOfferReconnect: Bool { f("callNoOfferReconnect", false) }
    /// next30: без пересогласования посреди разговора — offer-req при stable и идущем медиа / ICE connected не вызывает
    /// ICE restart; повтор того же offer (с точностью до строки o=) — прежний answer. ICE restart — только сторож/переподключение.
    static var noMidCallRenego: Bool { f("callNoMidCallRenego", true) }
    /// next30: встречный вызов (486 у одного из двоих) — входящий от того же собеседника принимается автоматически,
    /// свой исходящий закрывается тихо; без входящего — «Собеседник сейчас занят» и закрытие через 2 с.
    static var glareMerge: Bool { f("callGlareMerge", true) }
    static var audioWatchdog: Bool { f("callAudioWatchdog", true) }
    static var badRttMs: Double { max(100, n("callBadNetRttMs") ?? 400) }
    static var badLossPct: Double { max(1, n("callBadNetLossPct") ?? 5) }
    /// Окно оценки потерь (с); «Плохая связь» — если плохо 2 окна подряд.
    static var badWindowSec: TimeInterval { min(15, max(2, n("callBadNetWindowSec") ?? 5)) }
    /// Секунды от «Принять»/«accepted» до «Не удалось соединиться» (в автотестах — 40, кроме -l2-test-no-media).
    static var connectFailSeconds: TimeInterval {
        if Linia2TestHook.enabled && !Linia2TestHook.noMedia { return 40 }
        return min(60, max(8, n("callConnectFailSec") ?? 15))
    }
    /// Сотовая сеть: нет медиа через N с после ответа — ICE restart только через TURN (relay).
    static var cellRelayRestart: Bool { f("callCellRelayRestart", true) }
    static var cellRelayAfter: TimeInterval { min(10, max(2, n("callCellRelayAfterSec") ?? 3.5)) }
    static var audioAdaptive: Bool { f("callAudioAdaptive", true) }
    static var audioStartKbps: Double { min(40, max(12, n("callAudioStartKbps") ?? 20)) }
    static var videoAdaptive: Bool { f("callVideoAdaptive", true) }
    static var reconnectBeeps: Bool { f("callReconnectBeeps", true) }
    static var peerNetNotice: Bool { f("callPeerNetNotice", true) }
    /// Гудки у звонящего — только после «ringing» (вызов дошёл до собеседника).
    static var ringbackOnDelivery: Bool { f("callRingbackOnDelivery", true) }
    /// Начало звонка на LP по памяти маршрута — параллельно проверить WebSocket (после звонка — вернуться на него).
    static var wsProbe: Bool { f("callWsProbe", true) }
}

// MARK: - Картинка-в-картинке v2 (features.callPipVideo, 1027)
//
// Баг 1026 (скриншот владельца 03.12): при сворачивании видеозвонка окно PiP чёрное. Возможные причины в v1:
//  • рендерер PiP подключался к видеотреку собеседника один раз — если трека ещё не было (поток пришёл без видео)
//    или трек сменился (перенастройка/переподключение), в окно не приходил ни один кадр;
//  • слой AVSampleBufferDisplayLayer после ухода в фон бывает в состоянии failed / requiresFlushToResumeDecoding —
//    кадры уходили в никуда; при старте PiP в слое не было ни одного кадра (обновлялся раз в 15 кадров).
// v2: рендерер сам переподключается к актуальному треку (WebRTCClient.linia2AttachExtraRemote), держит последний
// кадр и сразу кладёт его в слой при старте PiP и возврате, сбрасывает слой при сбое, размер окна — по сторонам
// видео, поворот кадра учтён, маленькое своё видео в углу, счётчики кадров — в диагностику звонка (call_diag).

enum Linia2PiPVideo {
    /// Флаг удалённого конфига: false — PiP и камера в фоне как в 1026.
    static var enabled: Bool { Linia2Config.shared.feature("callPipVideo", default: false) }
}

/// RTCVideoRenderer → AVSampleBufferDisplayLayer. Кадры приходят на потоке WebRTC, в слой — на главном.
final class Linia2PiPFrameRenderer: NSObject, RTCVideoRenderer {
    let view = Linia2PiPVideoView()
    /// Окно PiP открыто — кадр каждый; иначе — каждый 10-й (чтобы в слое была свежая картинка для старта PiP).
    var isActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return active }
        set { lock.lock(); active = newValue; lock.unlock() }
    }
    /// Размер кадра с учётом поворота (главный поток) — для preferredContentSize окна PiP.
    var onSize: ((CGSize) -> Void)?

    private let lock = NSLock()
    private var active = false
    private var total = 0, enqueued = 0, enqueuedActive = 0, failures = 0
    private var lastPB: CVPixelBuffer?
    private var lastRotation: RTCVideoRotation = ._0
    private var lastSize = CGSize.zero
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)

    /// (всего кадров, положено в слой, положено при открытом PiP, сбоев слоя)
    var counters: (total: Int, enqueued: Int, active: Int, failures: Int) {
        lock.lock(); defer { lock.unlock() }
        return (total, enqueued, enqueuedActive, failures)
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame = frame else { return }
        lock.lock()
        total += 1
        let n = total, act = active, hasFrame = lastPB != nil
        lock.unlock()
        if !act && hasFrame && n % 10 != 0 { return }
        let pb: CVPixelBuffer?
        if let b = frame.buffer as? RTCCVPixelBuffer, b.cropX == 0, b.cropY == 0,
           Int(b.width) == CVPixelBufferGetWidth(b.pixelBuffer), Int(b.height) == CVPixelBufferGetHeight(b.pixelBuffer) {
            pb = b.pixelBuffer
        } else {
            pb = nv12(from: frame.buffer.toI420())
        }
        guard let pixel = pb else { return }
        lock.lock()
        lastPB = pixel
        lastRotation = frame.rotation
        lock.unlock()
        let rot = frame.rotation
        DispatchQueue.main.async { self.show(pixel, rotation: rot, counted: true) }
    }

    /// Положить в слой последний кадр ещё раз (старт PiP, возврат из фона, сбой слоя).
    func refresh() {
        lock.lock()
        let pb = lastPB, rot = lastRotation
        lock.unlock()
        let run = {
            self.view.displayLayer.flush()
            if let pb = pb { self.show(pb, rotation: rot, counted: false) }
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    func reset() {
        lock.lock(); lastPB = nil; lock.unlock()
        DispatchQueue.main.async { self.view.displayLayer.flushAndRemoveImage() }
    }

    private func show(_ pb: CVPixelBuffer, rotation: RTCVideoRotation, counted: Bool) {
        let layer = view.displayLayer
        var failed = false
        if layer.status == .failed { failed = true; layer.flush() }
        if layer.requiresFlushToResumeDecoding { failed = true; layer.flush() }
        guard let sample = Self.sampleBuffer(pb) else { return }
        layer.enqueue(sample)
        view.rotation = rotation
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let size = (rotation == ._90 || rotation == ._270) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        if size != lastSize, size.width > 0, size.height > 0 {
            lastSize = size
            view.contentSize = CGSize(width: w, height: h)
            onSize?(size)
        }
        lock.lock()
        if failed { failures += 1 }
        if counted { enqueued += 1; if active { enqueuedActive += 1 } }
        lock.unlock()
    }

    private static func sampleBuffer(_ pb: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &format) == noErr,
              let fmt = format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fmt,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let s = sample else { return nil }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return s
    }

    /// I420 (VP8/VP9, обрезанные кадры) → NV12 CVPixelBuffer (IOSurface, из пула).
    private func nv12(from i420: RTCI420BufferProtocol) -> CVPixelBuffer? {
        let w = Int(i420.width), h = Int(i420.height)
        guard w > 0, h > 0 else { return nil }
        if pool == nil || poolSize != (w, h) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &p)
            pool = p
            poolSize = (w, h)
        }
        var out: CVPixelBuffer?
        guard let pool = pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let pb = out else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
        let yDst = yBase.assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let srcY = i420.dataY, srcU = i420.dataU, srcV = i420.dataV
        let sY = Int(i420.strideY), sU = Int(i420.strideU), sV = Int(i420.strideV)
        for row in 0..<h { memcpy(yDst + row * yStride, srcY + row * sY, w) }
        let uvDst = uvBase.assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let cw = (w + 1) / 2, ch = (h + 1) / 2
        for row in 0..<ch {
            let d = uvDst + row * uvStride, u = srcU + row * sU, v = srcV + row * sV
            for col in 0..<cw {
                d[2 * col] = u[col]
                d[2 * col + 1] = v[col]
            }
        }
        return pb
    }
}

/// Вид со слоем AVSampleBufferDisplayLayer внутри; поворот кадра (RTCVideoRotation) — поворотом внутреннего вида.
final class Linia2PiPVideoView: UIView {
    let inner = Linia2SampleBufferView()
    var displayLayer: AVSampleBufferDisplayLayer { inner.displayLayer }
    var rotation: RTCVideoRotation = ._0 { didSet { if rotation != oldValue { setNeedsLayout() } } }
    var contentSize = CGSize.zero
    var fill = true { didSet { inner.displayLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        inner.displayLayer.videoGravity = .resizeAspectFill
        inner.backgroundColor = .black
        addSubview(inner)
    }

    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        let quarter = rotation == ._90 || rotation == ._270
        inner.transform = .identity
        inner.bounds = CGRect(x: 0, y: 0, width: quarter ? b.height : b.width, height: quarter ? b.width : b.height)
        inner.center = CGPoint(x: b.midX, y: b.midY)
        let angle: CGFloat
        switch rotation {
        case ._90: angle = .pi / 2
        case ._180: angle = .pi
        case ._270: angle = -.pi / 2
        default: angle = 0
        }
        inner.transform = CGAffineTransform(rotationAngle: angle)
    }
}

@available(iOS 15.0, *)
final class Linia2CallPiPVideo: NSObject, AVPictureInPictureControllerDelegate {
    let remote = Linia2PiPFrameRenderer()
    let local = Linia2PiPFrameRenderer()
    private var controller: AVPictureInPictureController?
    private let contentVC = AVPictureInPictureVideoCallViewController()
    private let placeholder = UILabel()
    private var observers: [NSObjectProtocol] = []
    private(set) var isActive = false
    private(set) var starts = 0
    private var startedAt: Date?
    private var framesAtStart = 0
    /// События для диагностики звонка: ["type": "pip", "state": …].
    var onEvent: (([String: Any]) -> Void)?
    /// Окно PiP открылось / закрылось (главный поток).
    var onActiveChanged: ((Bool) -> Void)?

    init(sourceView: UIView, peerName: String?) {
        super.init()
        contentVC.preferredContentSize = CGSize(width: 720, height: 1280)
        let root = contentVC.view!
        root.backgroundColor = .black
        let rv = remote.view
        rv.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(rv)
        placeholder.text = peerName
        placeholder.textColor = .white
        placeholder.font = .systemFont(ofSize: 17, weight: .semibold)
        placeholder.textAlignment = .center
        placeholder.numberOfLines = 2
        placeholder.adjustsFontSizeToFitWidth = true
        placeholder.minimumScaleFactor = 0.6
        placeholder.isHidden = true
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(placeholder)
        let lv = local.view
        lv.fill = true
        lv.layer.cornerRadius = 6
        lv.layer.borderWidth = 1
        lv.layer.borderColor = UIColor.white.withAlphaComponent(0.5).cgColor
        lv.isHidden = true
        lv.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(lv)
        NSLayoutConstraint.activate([
            rv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rv.topAnchor.constraint(equalTo: root.topAnchor),
            rv.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            placeholder.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 8),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -8),
            lv.widthAnchor.constraint(equalTo: root.widthAnchor, multiplier: 0.28),
            lv.heightAnchor.constraint(equalTo: lv.widthAnchor, multiplier: 4.0 / 3.0),
            lv.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            lv.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
        ])
        remote.onSize = { [weak self] size in self?.updateContentSize(size) }
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: sourceView, contentViewController: contentVC)
        let c = AVPictureInPictureController(contentSource: source)
        c.canStartPictureInPictureAutomaticallyFromInline = true
        c.delegate = self
        controller = c
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.remote.refresh()
        })
        observers.append(nc.addObserver(forName: .AVSampleBufferDisplayLayerFailedToDecode, object: remote.view.displayLayer, queue: .main) { [weak self] n in
            let err = (n.userInfo?[AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey] as? NSError).map { "\($0.domain) \($0.code)" } ?? "?"
            self?.onEvent?(["type": "pip", "state": "decode-fail", "err": err])
            self?.remote.refresh()
        })
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    /// Видео собеседника включено/выключено (выключено — имя на чёрном фоне вместо замёрзшего кадра).
    func setRemoteLive(_ live: Bool) {
        placeholder.isHidden = live
        remote.view.isHidden = !live
    }

    /// Своё видео в углу окна PiP — пока камера включена.
    func setLocalVisible(_ on: Bool) {
        guard local.view.isHidden == on else { return }
        local.view.isHidden = !on
        if !on { local.reset() }
    }

    private func updateContentSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        // Окно PiP — по сторонам видео собеседника (в разумных пределах: от 9:16 до 16:9).
        let ratio = min(max(size.width / size.height, 9.0 / 16.0), 16.0 / 9.0)
        let s = ratio >= 1 ? CGSize(width: 1280, height: (1280 / ratio).rounded()) : CGSize(width: (1280 * ratio).rounded(), height: 1280)
        if contentVC.preferredContentSize != s { contentVC.preferredContentSize = s }
    }

    /// Завершение звонка / переход на другой движок: закрыть окно и не дать PiP запуститься снова.
    func stop() {
        if let c = controller {
            c.delegate = nil
            if c.isPictureInPictureActive { c.stopPictureInPicture() }
            c.contentSource = nil
        }
        controller = nil
        remote.isActive = false
        local.isActive = false
        if isActive { isActive = false; onActiveChanged?(false) }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        remote.isActive = true
        local.isActive = true
        remote.refresh()
        local.refresh()
        starts += 1
        startedAt = Date()
        framesAtStart = remote.counters.active
        isActive = true
        onActiveChanged?(true)
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        onEvent?(["type": "pip", "state": "start", "n": starts, "frames": remote.counters.total,
                  "app": UIApplication.shared.applicationState == .active ? "active" : "bg"])
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        remote.isActive = false
        local.isActive = false
        isActive = false
        onActiveChanged?(false)
        let e = error as NSError
        onEvent?(["type": "pip", "state": "fail", "err": "\(e.domain) \(e.code)"])
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        remote.isActive = false
        local.isActive = false
        isActive = false
        onActiveChanged?(false)
        let cnt = remote.counters
        onEvent?(["type": "pip", "state": "stop", "pipFrames": cnt.active - framesAtStart, "layerFails": cnt.failures,
                  "s": Int(Date().timeIntervalSince(startedAt ?? Date()))])
        remote.refresh()
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Linia2CallCenter.shared.showActiveCall()
        completionHandler(true)
    }
}
