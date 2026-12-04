//
//  CallViewController.swift
//  Tinodios
//
//  Copyright © 2022-2025 Tinode LLC. All rights reserved.
//


import AVFoundation
import AVKit
import Foundation
import Network
import TinodeSDK
import UIKit
import WebRTC

@objc
protocol CameraCaptureDelegate: AnyObject {
    func captureVideoOutput(sampleBuffer: CMSampleBuffer)
}

class CameraManager: NSObject {
    var videoCaptureDevice: AVCaptureDevice?
    let captureSession = AVCaptureSession()
    let videoDataOutput = AVCaptureVideoDataOutput()
    let audioDataOutput = AVCaptureAudioDataOutput()
    let dataOutputQueue = DispatchQueue(label: "VideoDataQueue", qos: .userInitiated, attributes: [], autoreleaseFrequency: .workItem)
    weak var delegate: CameraCaptureDelegate?

    var isCapturing = false
    /// LINIA2: движок WKWebView — камерой владеет страница (getUserMedia), здесь только желаемое состояние.
    weak var web: Linia2WebCallEngine?
    /// LINIA2 (диагностика «cam-ready»): первый кадр камеры — один раз, на главном потоке.
    var onFirstFrame: (() -> Void)?
    private var firstFrameSeen = false
    /// LINIA2 (1027, features.callPipVideo): камера продолжает снимать в фоне, пока открыта картинка-в-картинке
    /// (iOS 16+: isMultitaskingCameraAccessEnabled; без entitlement — только iOS 18+ с фоновым режимом voip).
    var multitaskingWanted = false
    private(set) var multitaskingEnabled = false
    /// Время последнего кадра камеры (CACurrentMediaTime) — сторож «камера на паузе» в фоне.
    private let frameLock = NSLock()
    private var lastFrameTime: CFTimeInterval = 0
    var lastFrameAge: CFTimeInterval {
        frameLock.lock(); defer { frameLock.unlock() }
        return lastFrameTime == 0 ? .infinity : CACurrentMediaTime() - lastFrameTime
    }
    /// Камера прервана системой / прерывание закончилось (главный поток; причина — для диагностики).
    var onInterruption: ((Bool, String) -> Void)?
    private var interruptionObservers: [NSObjectProtocol] = []

    deinit { interruptionObservers.forEach { NotificationCenter.default.removeObserver($0) } }

    private func linia2SetupMultitasking() {
        guard multitaskingWanted else { return }
        if #available(iOS 16.0, *), captureSession.isMultitaskingCameraAccessSupported {
            captureSession.isMultitaskingCameraAccessEnabled = true
            multitaskingEnabled = captureSession.isMultitaskingCameraAccessEnabled
        }
        let nc = NotificationCenter.default
        interruptionObservers.append(nc.addObserver(forName: .AVCaptureSessionWasInterrupted, object: captureSession, queue: .main) { [weak self] n in
            var why = "?"
            if let v = n.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int, let r = AVCaptureSession.InterruptionReason(rawValue: v) {
                switch r {
                case .videoDeviceNotAvailableInBackground: why = "background"
                case .audioDeviceInUseByAnotherClient: why = "audio-busy"
                case .videoDeviceInUseByAnotherClient: why = "video-busy"
                case .videoDeviceNotAvailableWithMultipleForegroundApps: why = "multi-apps"
                case .videoDeviceNotAvailableDueToSystemPressure: why = "pressure"
                @unknown default: why = "r\(v)"
                }
            }
            self?.onInterruption?(true, why)
        })
        interruptionObservers.append(nc.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: captureSession, queue: .main) { [weak self] _ in
            self?.onInterruption?(false, "")
        })
    }

    func setupCamera() {
        if web != nil { return }
        // LINIA2 (гудки видеозвонка): камера не трогает аудиосессию приложения. По умолчанию AVCaptureSession
        // пользуется общей AVAudioSession и при startRunning перенастраивает её — у звонящего в видеозвонке
        // обрывались «dialing»/гудки (AVAudioPlayer), в аудиозвонке камеры нет — гудки были. Микрофон берёт
        // WebRTC (RTCAudioSession), не камера; так же делает RTCCameraVideoCapturer (usesApplicationAudioSession = NO).
        captureSession.usesApplicationAudioSession = false
        captureSession.automaticallyConfiguresApplicationAudioSession = false
        linia2SetupMultitasking()
        guard let videoCaptureDevice = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
            let videoInput = try? AVCaptureDeviceInput(device: videoCaptureDevice) else { return }

        self.videoCaptureDevice = videoCaptureDevice

        if captureSession.canAddInput(videoInput) {
            captureSession.addInput(videoInput)
        }

        // Cap video camera resolution (best effort).
        // Otherwise, remote video stream may freeze
        // https://stackoverflow.com/questions/55841076/webrtc-remote-video-freeze-after-few-seconds
        if captureSession.canSetSessionPreset(.iFrame1280x720) {
            captureSession.sessionPreset = .iFrame1280x720
        } else if captureSession.canSetSessionPreset(.iFrame960x540) {
            captureSession.sessionPreset = .iFrame960x540
        } else if captureSession.canSetSessionPreset(.vga640x480) {
            captureSession.sessionPreset = .vga640x480
        } else {
            Cache.log.error("CallVC - Could not scale down video resolution")
        }

        // Add a video data output
        if captureSession.canAddOutput(videoDataOutput) {
            captureSession.addOutput(videoDataOutput)
            videoDataOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
            videoDataOutput.setSampleBufferDelegate(self, queue: dataOutputQueue)
            videoDataOutput.connection(with: .video)?.videoOrientation = .portrait
            videoDataOutput.connection(with: .video)?.automaticallyAdjustsVideoMirroring = false
            videoDataOutput.connection(with: .video)?.isVideoMirrored = true
        } else {
            Cache.log.error("CallVC - Could not add video data output to the session")
            captureSession.commitConfiguration()
        }
    }

    /// LINIA2: переключение фронтальной / основной камеры.
    private(set) var position: AVCaptureDevice.Position = .front
    func switchCamera() {
        let newPos: AVCaptureDevice.Position = position == .front ? .back : .front
        if let w = web {
            position = newPos
            w.call("switchCamera", nil)
            return
        }
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: newPos),
              let input = try? AVCaptureDeviceInput(device: dev) else { return }
        dataOutputQueue.async {
            self.captureSession.beginConfiguration()
            for i in self.captureSession.inputs { self.captureSession.removeInput(i) }
            if self.captureSession.canAddInput(input) {
                self.captureSession.addInput(input)
                self.videoCaptureDevice = dev
                self.position = newPos
            } else if let old = self.videoCaptureDevice, let oldInput = try? AVCaptureDeviceInput(device: old), self.captureSession.canAddInput(oldInput) {
                self.captureSession.addInput(oldInput)
            }
            if let c = self.videoDataOutput.connection(with: .video) {
                c.videoOrientation = .portrait
                c.automaticallyAdjustsVideoMirroring = false
                if c.isVideoMirroringSupported { c.isVideoMirrored = (self.position == .front) }
            }
            self.captureSession.commitConfiguration()
        }
    }

    /// LINIA2: запуск/остановка камеры — по порядку, на своей последовательной очереди с приоритетом
    /// «по действию пользователя». Раньше — глобальная очередь .background: система её притормаживает
    /// (на загруженном устройстве/симуляторе — секундами), кнопка «Камера» всё это время была выключена
    /// и подпись не менялась; два быстрых нажатия могли выполниться не по порядку.
    private let sessionQueue = DispatchQueue(label: "l2.camera.session", qos: .userInitiated)

    /// `isCapturing` (желаемое состояние) меняется сразу, на главном потоке; сама сессия — в sessionQueue.
    func startCapture(completion: (() -> Void)? = nil) {
        Cache.log.info("CallVC - CameraManager: start capture")

        guard !isCapturing else { return }
        isCapturing = true
        if let w = web {
            w.setCamera(true)
            DispatchQueue.main.async { completion?() }
            return
        }

        #if arch(arm64)
        sessionQueue.async {
            if !self.captureSession.isRunning { self.captureSession.startRunning() }
            completion?()
        }
        #else
        completion?()
        #endif
    }
    func stopCapture(completion: (() -> Void)? = nil) {
        Cache.log.info("CallVC - CameraManager: end capture")
        guard isCapturing else { return }
        isCapturing = false
        if let w = web {
            w.setCamera(false)
            DispatchQueue.main.async { completion?() }
            return
        }

        #if arch(arm64)
        sessionQueue.async {
            if self.captureSession.isRunning { self.captureSession.stopRunning() }
            completion?()
        }
        #else
        completion?()
        #endif
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if connection == videoDataOutput.connection(with: .video) {
            if multitaskingWanted {
                frameLock.lock(); lastFrameTime = CACurrentMediaTime(); frameLock.unlock()
            }
            delegate?.captureVideoOutput(sampleBuffer: sampleBuffer)
            if !firstFrameSeen {
                firstFrameSeen = true
                DispatchQueue.main.async { self.onFirstFrame?() }
            }
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    }
}

/// WebRTCClient
/// Methods for dispatching local events to the peer.
protocol WebRTCClientDelegate: AnyObject {
    func handleRemoteStream(_ client: WebRTCClient, receivedStream stream: RTCMediaStream)
    func sendOffer(withDescription sdp: RTCSessionDescription)
    func sendAnswer(withDescription sdp: RTCSessionDescription)
    func sendIceCandidate(_ candidate: RTCIceCandidate)
    func closeCall()
    func canSendOffer() -> Bool
    func markConnectionSetupComplete()
    func enableMediaControls()
    // Toggle remote video.
    func toggleRemoteVideo(remoteLive: Bool)
    // Returns true is the call is originated as audio only.
    var isAudioOnlyCall: Bool { get }
    /// LINIA2: мы звоним (первый offer создаём сами, не дожидаясь negotiationneeded).
    var linia2IsCaller: Bool { get }
    /// LINIA2 (переподключение): состояние ICE — на главном потоке.
    func linia2IceStateChanged(_ state: RTCIceConnectionState)
    /// LINIA2: ответ собеседника на наш offer применён / мы ответили на offer собеседника (в т.ч. ICE restart).
    func linia2NegotiationDone(remoteOffer: Bool)
    /// LINIA2: перенастройка уже соединённого звонка не удалась — звонок не рвём, повторим ICE restart.
    func linia2NegotiationFailed(_ stage: String)
}

/// TinodeVideoCallDelegate
/// Methods for handling remote messages received from the peer.
protocol TinodeVideoCallDelegate: AnyObject {
    func eventMatchesCallInProgress(info: MsgServerInfo) -> Bool
    func handleAcceptedMsg()
    func handleOfferMsg(with payload: JSONValue?)
    func handleAnswerMsg(with payload: JSONValue?)
    func handleIceCandidateMsg(with payload: JSONValue?)
    func handleRemoteHangup()
    func handleRinging()
    /// LINIA2: веб-сокет Tinode закрылся / вход после переподключения выполнен.
    func linia2SignalingDown(reason: String)
    func linia2SignalingLoggedIn(code: Int)
    /// LINIA2 (1025): события звонка linia2-* (offer-req, peer-net, away/back) — сервер пересылает их собеседнику.
    func linia2InfoEvent(_ event: String, payload: JSONValue?)
}

class WebRTCClient: NSObject {
    /// LINIA2: закрытие соединений (pc.close() блокирует на секунды) — не на главном потоке.
    static let closeQueue = DispatchQueue(label: "linia2.webrtc.close", qos: .userInitiated)

    static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let videoEncoderFactory = RTCDefaultVideoEncoderFactory()
        let videoDecoderFactory = RTCDefaultVideoDecoderFactory()
        return RTCPeerConnectionFactory(encoderFactory: videoEncoderFactory, decoderFactory: videoDecoderFactory)
    }()
    private static let kVideoCallMediaConstraints = [kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
                                    kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueTrue]
    private static let kAudioOnlyMediaConstraints = [kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue]
    // Video muted/unmuted events.
    public static let kVideoEventMuted = "video:muted"
    public static let kVideoEventUnmuted = "video:unmuted"

    private var localPeer: RTCPeerConnection?
    private var localDataChannel: RTCDataChannel?
    private var localVideoSource: RTCVideoSource?
    private var localVideoTrack: RTCVideoTrack?
    private var videoCapturer: RTCVideoCapturer?
    private var remoteVideoTrack: RTCVideoTrack?

    private var localAudioTrack: RTCAudioTrack?

    /// LINIA2: первый offer уже создан (звонящий) / ответ собеседника применён — дальше разрешена перенастройка.
    private(set) var initialOfferSent = false
    private var remoteAnswerApplied = false
    /// LINIA2: ICE хотя бы раз соединился — дальше ошибки ICE/SDP не завершают звонок (переподключение, ICE restart).
    private(set) var linia2Established = false
    /// Диагностика звонка (события ICE/соединения/треков) — см. Linia2CallDiag.
    var onDiagEvent: (([String: Any]) -> Void)?

    /// LINIA2 (next24): лестница маскировки — план ступеней, текущая, все ICE-серверы (без фильтра ступени).
    var linia2Plan: [Linia2IceStage] = [.direct]
    var linia2StageIndex = 0
    var linia2AllServers: [RTCIceServer] = []
    /// Ступень, о которой сообщить собеседнику в нашем следующем offer (ICE restart со сменой ступени).
    var linia2StageForOffer: Linia2IceStage?
    var linia2StageSwitchedAt: Date?
    /// Ответ собеседника на наш offer применён (главный поток) — отсчёт «нет медиа N с».
    var linia2AnswerAppliedAt: Date?
    /// Соединение создано без TURN (данных ещё не было) — TURN добавлен позже (setConfiguration).
    var linia2TurnLate = false
    /// Сведения о создании соединения (для события «pc» соединения, созданного заранее).
    var linia2PcInfo: [String: Any] = [:]
    var linia2IceStageNow: Linia2IceStage { linia2Plan.indices.contains(linia2StageIndex) ? linia2Plan[linia2StageIndex] : .direct }

    private var remoteIceCandidatesCacheQueue = DispatchQueue(label: "co.tinode.webrtc.ice-candidates-queue")
    private var remoteIceCandidatesCache: [RTCIceCandidate] = []
    /// LINIA2: буфер удалённых кандидатов уже разгружен (удалённое описание применено) — новые кандидаты сразу в соединение.
    private var remoteCandidatesDrained = false
    /// LINIA2: удалённое описание (offer/answer собеседника) применено — флаг под remoteIceCandidatesCacheQueue.
    /// Раньше вместо него внутри queue.sync на главном потоке читалось localPeer.remoteDescription — это
    /// синхронный вызов в signaling-поток WebRTC, а signaling-поток в это же время (завершение setRemote/
    /// setLocalDescription → drainIceCandidatesCache) ждал ту же очередь: взаимная блокировка, главный поток
    /// зависал навсегда («Соединение…», входящий звонок 27.11 seq 30: после «start» — ни одного события).
    private var remoteDescriptionApplied = false
    /// LINIA2 (диагностика реальной сети): счётчики кандидатов «тип/протокол», напр. "relay/udp".
    private let diagLock = NSLock()
    private var diagLocalCands: [String: Int] = [:]
    /// LINIA2 (1019, только отображение): выбранная пара ICE идёт через TURN (relay) — из отчёта diagReportPair.
    private var linia2RelaySelected: Bool?

    /// LINIA2 (1019): состояние соединения для строки этапа на экране звонка — только чтение, логику не меняет.
    struct Linia2Stage {
        let signaling: RTCSignalingState
        let gathering: RTCIceGatheringState
        let ice: RTCIceConnectionState
        let hasRemote: Bool
        /// Вариантов ретранслятора (URL turn:/turns: в iceServers) — «резервный канал K из N».
        let relayVariants: Int
        /// Найдено своих кандидатов ICE.
        let candidates: Int
        let relaySelected: Bool?
    }
    var linia2Stage: Linia2Stage? {
        guard let pc = localPeer else { return nil }
        let turns = pc.configuration.iceServers.flatMap { $0.urlStrings }.filter { $0.hasPrefix("turn") }.count
        diagLock.lock(); let n = diagLocalCands.values.reduce(0, +); let relay = linia2RelaySelected; diagLock.unlock()
        return Linia2Stage(signaling: pc.signalingState, gathering: pc.iceGatheringState, ice: pc.iceConnectionState,
                           hasRemote: pc.remoteDescription != nil, relayVariants: turns, candidates: n, relaySelected: relay)
    }
    private var diagRemoteCands: [String: Int] = [:]
    /// Отправлено собеседнику локальных кандидатов по типу (host/srflx/relay/prflx) и не отправлено (нет seq/топика).
    private var diagLocalSent: [String: Int] = [:]
    private var diagLocalDropped = 0
    /// Удалённые кандидаты: добавлено в соединение / ошибка addIceCandidate (последняя ошибка — текстом).
    private var diagRemoteAddOk = 0
    private var diagRemoteAddFail = 0
    private var diagLastAddErr = ""
    /// ufrag (4 символа) последнего своего и чужого описания.
    var diagLocalUfrag = "-"
    var diagRemoteUfrag = "-"
    /// LINIA2 (качество звука): моменты для диагностики «сколько до звука» — создание соединения, checking, connected.
    private var qPcAt: Date?
    private var qCheckingAt: Date?
    private var qConnectedAt: Date?
    private var qFirstAudioSent = false
    /// LINIA2 (1018): опрос first-audio запущен (соединение, созданное заранее — во время гудков, — опрашиваем
    /// только после offer/answer, иначе 40 с опроса истекали бы до ответа).
    private var qProbeStarted = false
    /// Первый relay-кандидат («gather-complete»: при gatherContinually состояние complete не наступает).
    private var qRelaySeen = false
    /// Проверка первого кадра видео собеседника («first-video-frame»).
    private var firstFrameProbe: Linia2FirstFrameProbe?
    /// Последний RTT выбранной пары (с) — ptime при пересогласовании и битрейт видео.
    var linia2LastRtt: Double = 0
    private var qVideoCapped = false
    /// LINIA2 (1025): ступень исходящего видео (старт 360p/15), видео выключено из-за сети, потолок аудио (бит/с).
    var l2VideoLevel: Linia2VideoAdapter.Level = .start
    var l2VideoNetOff = false
    var l2AudioMaxBps: Int?
    /// qPcAt для потока signaling (пишется один раз на главном до создания событий ICE).
    private var linia2PcAtSnapshot: Date? { diagLock.lock(); defer { diagLock.unlock() }; return qPcAt }

    func diagNoteLocalSent(_ c: RTCIceCandidate, sent: Bool) {
        let type = Self.candKind(c.sdp).components(separatedBy: "/").first ?? "?"
        diagLock.lock()
        if sent { diagLocalSent[type, default: 0] += 1 } else { diagLocalDropped += 1 }
        diagLock.unlock()
    }

    /// Добавить удалённый кандидат в соединение с учётом результата (счётчики для диагностики).
    private func addRemoteToPeer(_ candidate: RTCIceCandidate) {
        guard let pc = localPeer else {
            diagLock.lock(); diagRemoteAddFail += 1; diagLastAddErr = "no-pc"; diagLock.unlock()
            return
        }
        pc.add(candidate) { [weak self] err in
            guard let self = self else { return }
            self.diagLock.lock()
            if let err = err {
                self.diagRemoteAddFail += 1
                self.diagLastAddErr = String(err.localizedDescription.prefix(80))
            } else {
                self.diagRemoteAddOk += 1
            }
            self.diagLock.unlock()
            if let err = err {
                // LINIA2: кандидат прошлого поколения (после ICE restart) или с уже недоступного адреса — не повод
                // завершать звонок: остальные кандидаты/TURN продолжают работать.
                Cache.log.error("WebRTCClient: could not add ICE candidate: %@", err.localizedDescription)
                self.onDiagEvent?(["type": "error", "where": "addIceCandidate", "err": String(err.localizedDescription.prefix(80)),
                                   "mid": candidate.sdpMid ?? "nil", "idx": Int(candidate.sdpMLineIndex)])
            }
        }
    }

    /// LINIA2: поля для периодических stats (только скаляры — сервер диагностики отбрасывает вложенные объекты).
    /// Сводка по парам кандидатов и STUN-проверкам: если запросы уходят, а ответов нет — видно сразу.
    func diagStatsFields(_ report: RTCStatisticsReport) -> [String: Any] {
        var f: [String: Any] = [:]
        diagLock.lock()
        for (k, v) in diagLocalSent { f["ls_" + k] = v }
        for (k, v) in diagRemoteCands { f["rc_" + k.replacingOccurrences(of: "/", with: "_")] = v }
        f["ls_drop"] = diagLocalDropped
        f["ra_ok"] = diagRemoteAddOk
        f["ra_fail"] = diagRemoteAddFail
        if !diagLastAddErr.isEmpty { f["ra_err"] = diagLastAddErr }
        diagLock.unlock()
        f["lu"] = diagLocalUfrag
        f["ru"] = diagRemoteUfrag
        var reqS = 0, respR = 0, reqR = 0, respS = 0
        var states: [String: Int] = [:]
        var lcTypes: [String: Int] = [:]
        for (_, st) in report.statistics {
            let v = st.values
            func n(_ k: String) -> Int { (v[k] as? NSNumber)?.intValue ?? 0 }
            func d(_ k: String) -> Double { (v[k] as? NSNumber)?.doubleValue ?? 0 }
            if st.type == "inbound-rtp", ((v["kind"] as? String) ?? (v["mediaType"] as? String)) == "audio" {
                // LINIA2 (качество звука): джиттер, средняя задержка буфера, «додуманные» сэмплы (пропуски звука), потери.
                f["a_jit"] = Int(d("jitter") * 1000)
                let emitted = d("jitterBufferEmittedCount")
                if emitted > 0 { f["a_jbd"] = Int(d("jitterBufferDelay") / emitted * 1000) }
                f["a_conc"] = n("concealedSamples")
                f["a_concEv"] = n("concealmentEvents")
                f["a_samples"] = n("totalSamplesReceived")
                f["a_lost"] = n("packetsLost")
                f["a_pkts"] = n("packetsReceived")
                f["a_fec"] = n("fecPacketsReceived")
            }
            if st.type == "candidate-pair" {
                states[(v["state"] as? String) ?? "?", default: 0] += 1
                reqS += n("requestsSent"); respR += n("responsesReceived")
                reqR += n("requestsReceived"); respS += n("responsesSent")
            } else if st.type == "local-candidate" {
                lcTypes[((v["candidateType"] as? String) ?? "?") + "_" + ((v["protocol"] as? String) ?? "?"), default: 0] += 1
            }
        }
        for (k, v) in states { f["p_" + k.replacingOccurrences(of: "-", with: "")] = v }
        for (k, v) in lcTypes { f["lc_" + k] = v }
        f["stun_reqS"] = reqS; f["stun_respR"] = respR; f["stun_reqR"] = reqR; f["stun_respS"] = respS
        return f
    }

    /// "candidate:… 1 udp 2122… 10.0.0.1 5000 typ host …" → "host/udp".
    static func candKind(_ sdp: String) -> String {
        let t = sdp.split(separator: " ").map(String.init)
        let proto = t.count > 2 ? t[2].lowercased() : "?"
        let type = t.firstIndex(of: "typ").flatMap { $0 + 1 < t.count ? t[$0 + 1] : nil } ?? "?"
        return type + "/" + proto
    }

    /// Первые 4 символа a=ice-ufrag (пароль не берём никогда).
    static func ufrag4(_ sdp: String) -> String {
        for line in sdp.components(separatedBy: "\n") where line.hasPrefix("a=ice-ufrag:") {
            return String(line.dropFirst("a=ice-ufrag:".count).trimmingCharacters(in: .whitespacesAndNewlines).prefix(4))
        }
        return "-"
    }

    func diagCountRemote(_ c: RTCIceCandidate) {
        let k = Self.candKind(c.sdp)
        diagLock.lock(); diagRemoteCands[k, default: 0] += 1; diagLock.unlock()
    }

    /// Итог для диагностики: кандидаты и выбранная пара (при connected / failed).
    func diagReportPair(_ reason: String) {
        diagLock.lock(); let lc = diagLocalCands; let rc = diagRemoteCands; diagLock.unlock()
        guard let pc = localPeer else { return }
        pc.statistics { [weak self] report in
            var cands: [String: [String: NSObject]] = [:]
            var pairs: [[String: NSObject]] = []
            for (id, st) in report.statistics {
                if st.type == "local-candidate" || st.type == "remote-candidate" { cands[id] = st.values }
                if st.type == "candidate-pair" { pairs.append(st.values) }
            }
            var states: [String: Int] = [:]
            for p in pairs { states[(p["state"] as? String) ?? "?", default: 0] += 1 }
            // Только скаляры: сервер диагностики отбрасывает вложенные словари.
            func flat(_ d: [String: Int]) -> String { d.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",") }
            var ev: [String: Any] = ["type": "pair", "reason": reason, "lc": flat(lc), "rc": flat(rc), "pairs": flat(states)]
            if let self = self { for (k, v) in self.diagStatsFields(report) { ev[k] = v } }
            let sel = pairs.first { ($0["nominated"] as? NSNumber)?.boolValue == true && ($0["state"] as? String) == "succeeded" }
                ?? pairs.first { ($0["state"] as? String) == "succeeded" }
            if let p = sel {
                let l = cands[(p["localCandidateId"] as? String) ?? ""] ?? [:]
                let r = cands[(p["remoteCandidateId"] as? String) ?? ""] ?? [:]
                if let self = self {
                    let relay = (l["candidateType"] as? String) == "relay" || (r["candidateType"] as? String) == "relay"
                    self.diagLock.lock(); self.linia2RelaySelected = relay; self.diagLock.unlock()
                }
                ev["sel"] = "\((l["candidateType"] as? String) ?? "?")/\((l["protocol"] as? String) ?? "?") -> \((r["candidateType"] as? String) ?? "?")/\((r["protocol"] as? String) ?? "?")"
                if let rtt = (p["currentRoundTripTime"] as? NSNumber)?.doubleValue { ev["rtt"] = Int(rtt * 1000) }
            }
            self?.onDiagEvent?(ev)
        }
    }

    weak var delegate: WebRTCClientDelegate?

    /// LINIA2 (вариант Б): звонковый движок в WKWebView (features.webCallEngine) — см. Linia2WebCallEngine.
    /// Если задан, медиа и RTCPeerConnection — в JS; методы ниже передают ему команды, события приходят обратно
    /// через linia2Web* и становятся теми же вызовами делегата, что и у нативного движка.
    private(set) var web: Linia2WebCallEngine?
    /// Соединение в JS создано (аналог localPeer != nil).
    private var webPC = false
    var isWebEngine: Bool { web != nil }

    /// Включить движок WKWebView для этого звонка (до setup()).
    func linia2EnableWebEngine(audioOnly: Bool, caller: Bool, video: Bool) {
        guard web == nil else { return }
        let w = Linia2WebCallEngine(client: self)
        web = w
        CallManager.linia2WebAudio = true
        // Если CallKit уже включил звук для нативного движка — выключить нативный аудиомодуль (сессию не трогаем).
        let rtc = RTCAudioSession.sharedInstance()
        if rtc.useManualAudio && rtc.isAudioEnabled { rtc.isAudioEnabled = false }
        onDiagEvent?(["type": "engine", "name": "web"])
        w.start(audioOnly: audioOnly, caller: caller, video: video)
    }

    /// LINIA2 (ответ из фона): страница движка для перехода «нативный → WKWebView» посреди звонка. Пока переход не
    /// выполнен (linia2CommitWebSwitch), нативный движок работает как прежде — страница только загружается.
    private var pendingWeb: Linia2WebCallEngine?

    func linia2PrepareWebSwitch() -> Linia2WebCallEngine? {
        guard web == nil else { return nil }
        if let p = pendingWeb { return p }
        let w = Linia2WebCallEngine(client: self)
        pendingWeb = w
        return w
    }

    func linia2CancelWebSwitch() {
        pendingWeb?.close()
        pendingWeb = nil
    }

    /// Закрыть нативное соединение (без hang-up и без событий экрану) и передать звонок странице: медиа —
    /// getUserMedia в JS, новое соединение и offer создаёт экран (createPeerConnection + makeInitialOffer).
    func linia2CommitWebSwitch(audioOnly: Bool, caller: Bool, video: Bool) -> Bool {
        guard web == nil, let w = pendingWeb, w.isReady else { return false }
        pendingWeb = nil
        if let pc = localPeer {
            localPeer = nil
            for sender in pc.senders { sender.track?.isEnabled = false }
            pc.delegate = nil
            WebRTCClient.closeQueue.async { pc.close() }
        }
        localDataChannel?.delegate = nil
        localDataChannel = nil
        localAudioTrack = nil
        localVideoSource = nil
        localVideoTrack = nil
        videoCapturer = nil
        remoteVideoTrack = nil
        remoteIceCandidatesCacheQueue.sync {
            remoteCandidatesDrained = false
            remoteDescriptionApplied = false
            remoteIceCandidatesCache.removeAll()
        }
        initialOfferSent = false
        remoteAnswerApplied = false
        web = w
        webPC = false
        CallManager.linia2WebAudio = true
        // Нативный аудиомодуль — выключить (микрофон берёт WebKit); сессию AVAudioSession не трогаем.
        let rtc = RTCAudioSession.sharedInstance()
        if rtc.useManualAudio && rtc.isAudioEnabled { rtc.isAudioEnabled = false }
        onDiagEvent?(["type": "engine", "name": "web", "switch": 1, "app": Linia2WebCallEngine.appState()])
        w.start(audioOnly: audioOnly, caller: caller, video: video, established: linia2Established)
        return true
    }

    /// LINIA2: страница движка не готова (фон, не загрузилась) — этот звонок на нативном движке. Только до setup().
    func linia2DisableWebEngine(reason: String) {
        guard let w = web else { return }
        web = nil
        webPC = false
        w.close()
        CallManager.linia2WebAudio = false
        // CallKit уже включил звук (пока ждали страницу) — передать сессию нативному WebRTC, как в didActivate.
        if CallManager.linia2AudioActive {
            let rtc = RTCAudioSession.sharedInstance()
            rtc.audioSessionDidActivate(AVAudioSession.sharedInstance())
            rtc.isAudioEnabled = true
        }
        onDiagEvent?(["type": "engine", "name": "native-fallback", "reason": reason])
    }

    func setup() {
        if web != nil { return }   // медиа берёт страница (getUserMedia)
        // LINIA2 (1018): треки уже созданы (соединение заранее, при входящем) — те же треки уже в соединении.
        if localAudioTrack != nil && localVideoTrack != nil { return }
        createMediaSenders()
    }

    func toggleAudio() -> Bool {
        if let w = web { w.setAudio(!w.audioEnabled); return w.audioEnabled }
        guard let track = self.localAudioTrack else { return false }
        track.isEnabled = !track.isEnabled
        return track.isEnabled
    }

    // LINIA2: явные состояния (для CallKit «Выключить звук» и удержания).
    var isAudioEnabled: Bool { web.map { $0.hasAudio && $0.audioEnabled } ?? (localAudioTrack?.isEnabled ?? false) }
    var hasLocalAudioTrack: Bool { web?.hasAudio ?? (localAudioTrack != nil) }
    var iceStateName: String {
        if let w = web { return w.iceState }
        return localPeer.map { WebRTCClient.iceName($0.iceConnectionState) } ?? "none"
    }
    func setAudioEnabled(_ on: Bool) {
        if let w = web { w.setAudio(on); return }
        localAudioTrack?.isEnabled = on
    }
    func setVideoEnabled(_ on: Bool) {
        if let w = web { w.setVideoEnabled(on); return }
        localVideoTrack?.isEnabled = on
    }
    var isVideoTrackEnabled: Bool { web?.videoEnabled ?? (localVideoTrack?.isEnabled ?? false) }

    /// Статистика WebRTC (потери, RTT) — для «Плохая связь».
    func statistics(_ completion: @escaping (RTCStatisticsReport) -> Void) {
        guard web == nil else { return }   // движок WKWebView: статистика — web.lastStats
        guard let peer = localPeer else { return }
        peer.statistics(completionHandler: completion)
    }

    /// Дополнительный получатель удалённого видео (картинка-в-картинке).
    func addRemoteRenderer(_ renderer: RTCVideoRenderer) { remoteVideoTrack?.add(renderer) }
    func removeRemoteRenderer(_ renderer: RTCVideoRenderer) { remoteVideoTrack?.remove(renderer) }

    /// LINIA2 (1027, features.callPipVideo): получатели удалённого видео, которые переезжают на новый трек
    /// собеседника (перенастройка, переподключение) и подключаются, когда трек появится позже (поток без видео).
    private var linia2ExtraRemote: [RTCVideoRenderer] = []
    func linia2AttachExtraRemote(_ r: RTCVideoRenderer) {
        guard !linia2ExtraRemote.contains(where: { $0 === r }) else { return }
        linia2ExtraRemote.append(r)
        remoteVideoTrack?.add(r)
    }
    func linia2DetachExtraRemote(_ r: RTCVideoRenderer) {
        linia2ExtraRemote.removeAll { $0 === r }
        remoteVideoTrack?.remove(r)
    }
    /// Есть ли сейчас трек собеседника (для диагностики PiP).
    var linia2HasRemoteTrack: Bool { remoteVideoTrack != nil }
    func linia2AttachLocal(_ r: RTCVideoRenderer) { localVideoTrack?.add(r) }
    func linia2DetachLocal(_ r: RTCVideoRenderer) { localVideoTrack?.remove(r) }

    func toggleVideo() -> Bool {
        guard let track = self.localVideoTrack else { return false }
        track.isEnabled = !track.isEnabled
        return track.isEnabled
    }

    // Adds remote ICE candidate to either the peer connection when it exists
    // or the cache when the hasn't been created yet.
    func handleRemoteIceCandidate(_ candidate: RTCIceCandidate, saveInCache: Bool) {
        if let w = web {
            // Буфер до удалённого описания — в JS (как веб-CallPanel).
            var c: [String: Any] = ["candidate": candidate.sdp, "sdpMLineIndex": Int(candidate.sdpMLineIndex)]
            if let mid = candidate.sdpMid { c["sdpMid"] = mid }
            w.call("remoteIce", c)
            return
        }
        if !saveInCache {
            addRemoteToPeer(candidate)
        } else {
            // LINIA2: гонка «буфер уже разгружен, а флаг ещё не виден на главном потоке» — кандидат попадал в буфер
            // ПОСЛЕ разгрузки и не применялся никогда (iOS не знал адресов собеседника: ICE «checking» 30+ с,
            // звука нет — реальный звонок 27.11 11:07). Решение под той же очередью, что и разгрузка.
            var addNow = false
            self.remoteIceCandidatesCacheQueue.sync {
                if self.remoteCandidatesDrained || self.remoteDescriptionApplied {
                    addNow = true
                } else {
                    self.remoteIceCandidatesCache.append(candidate)
                }
            }
            if addNow {
                self.handleRemoteIceCandidate(candidate, saveInCache: false)
            }
        }
    }

    // Adds all locally cached remote ICE candidates to the peer connection.
    func drainIceCandidatesCache() {
        if web != nil { return }   // JS разгружает свой буфер сам после setRemoteDescription
        Cache.log.info("Draining iceCandidateCache: %d items", self.remoteIceCandidatesCache.count)
        var pending: [RTCIceCandidate] = []
        self.remoteIceCandidatesCacheQueue.sync {
            self.remoteCandidatesDrained = true
            pending = self.remoteIceCandidatesCache
            self.remoteIceCandidatesCache.removeAll()
        }
        onDiagEvent?(["type": "candidates", "drained": pending.count])
        // LINIA2: результат каждого добавления — в счётчиках ra_ok/ra_fail (раньше флаг success проверялся
        // до асинхронных completion — ошибка не видна никогда).
        pending.forEach { addRemoteToPeer($0) }
    }

    var hasPeerConnection: Bool { web != nil ? webPC : localPeer != nil }

    /// Вызывается из signaling-потока (завершение setRemoteDescription). Внутри очереди — без вызовов WebRTC.
    private func markRemoteDescriptionApplied() {
        remoteIceCandidatesCacheQueue.sync { remoteDescriptionApplied = true }
    }

    /// `early` — заранее (гудки у звонящего / входящий до «Принять»): сбор кандидатов и TURN-выделение идут сразу
    /// (iceCandidatePoolSize), offer/answer — позже; опрос first-audio — с offer/answer (linia2StartFirstAudioProbe).
    func createPeerConnection(withDataChannel dataChannel: Bool, early: Bool = false) -> Bool {
        if let w = web {
            if webPC { return true }
            guard let config = generateRTCConfig() else { return false }
            webPC = true
            w.createPeerConnection(iceServers: config.iceServers, relayOnly: false, dataChannel: dataChannel)
            return true
        }
        // LINIA2: повторный вызов (соединение создано заранее, при «Принять») — используем готовое.
        if localPeer != nil { return true }
        // LINIA2: действительно новое соединение — буфер удалённых кандидатов снова копится до применения удалённого описания.
        remoteIceCandidatesCacheQueue.sync {
            remoteCandidatesDrained = false
            remoteDescriptionApplied = false
            remoteIceCandidatesCache.removeAll()
        }
        diagLock.lock()
        diagLocalCands = [:]; diagRemoteCands = [:]; diagLocalSent = [:]; diagLocalDropped = 0
        linia2RelaySelected = nil
        diagRemoteAddOk = 0; diagRemoteAddFail = 0; diagLastAddErr = ""
        diagLock.unlock()
        // Треки создаются в setup(); после disconnect() их нет — не падаем на force-unwrap.
        guard let audioTrack = self.localAudioTrack, let videoTrack = self.localVideoTrack else {
            Cache.log.error("WebRTCClient - no local tracks (call already closed?)")
            return false
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let config = generateRTCConfig() else {
            Cache.log.info("WebRTCClient - missing configuration. Quitting.")
            return false
        }

        // LINIA2 (next24): лестница маскировки — начальная ступень (запомненная для сети / мост RU / «Всегда маскировать»).
        linia2AllServers = config.iceServers
        linia2Plan = Linia2CallLadder.plan(config.iceServers)
        let remembered = Linia2CallLadder.remembered()
        linia2StageIndex = Linia2IceLadder.startIndex(plan: linia2Plan, remembered: remembered)
        if linia2IceStageNow != .direct || Linia2CallLadder.tlsOnly {
            Linia2CallLadder.configure(config, stage: linia2IceStageNow, all: linia2AllServers)
        }
        let hasTurn = config.iceServers.contains { $0.urlStrings.contains { $0.hasPrefix("turn") } }
        var stageReason = "start"
        if linia2StageIndex > 0 { stageReason = "remembered" } else if Linia2CallLadder.tlsOnly { stageReason = "tls-only" } else if linia2Plan.first == .ru { stageReason = "ru-first" }
        let planStr: String = linia2Plan.map { $0.rawValue }.joined(separator: ",")
        var stageEv: [String: Any] = ["type": "stage", "n": linia2IceStageNow.number, "id": linia2IceStageNow.rawValue, "reason": stageReason]
        stageEv["urls"] = Linia2CallLadder.urlKinds(config.iceServers)
        stageEv["plan"] = planStr
        stageEv["net"] = Linia2CallLadder.networkKey
        onDiagEvent?(stageEv)

        localPeer = WebRTCClient.factory.peerConnection(with: config, constraints: constraints, delegate: self)
        guard localPeer != nil else {
            Cache.log.error("WebRtCClient - failed to create peer connection. Quitting.")
            return false
        }

        // LINIA2: сначала медиа, потом канал данных. Раньше канал создавался первым: negotiationneeded
        // приходил (в потоке signaling), пока поток ещё не добавлен, senders были пусты — и offer не
        // создавался вовсе (веб принимал звонок и ждал offer, звонок обрывался по таймауту).
        // LINIA2: Unified Plan (как в браузерах) — треки через addTrack с общим streamId; addStream есть только в Plan B.
        let aSender = localPeer!.add(audioTrack, streamIds: ["ARDAMS"])
        let vSender = localPeer!.add(videoTrack, streamIds: ["ARDAMS"])
        linia2TuneSenders(audio: aSender, video: vSender)
        diagLock.lock(); qPcAt = Date(); diagLock.unlock()
        qCheckingAt = nil; qConnectedAt = nil; qFirstAudioSent = false; qVideoCapped = false
        qProbeStarted = false; qRelaySeen = false
        if !early { linia2StartFirstAudioProbe() }

        if dataChannel {
            let chanConfig = RTCDataChannelConfiguration()
            chanConfig.isOrdered = true
            self.localDataChannel = localPeer!.dataChannel(forLabel: "events", configuration: chanConfig)
            self.localDataChannel?.delegate = self
        }
        let policyStr = config.iceTransportPolicy == .relay ? "relay" : "all"
        linia2PcInfo = ["iceServers": config.iceServers.count, "turn": hasTurn, "stage": linia2IceStageNow.number, "policy": policyStr]
        var pcEv: [String: Any] = ["type": "pc", "early": early]
        for (k, v) in linia2PcInfo { pcEv[k] = v }
        onDiagEvent?(pcEv)
        // LINIA2 (next24, 1.2): TURN всегда. Данных TURN ещё нет — соединение создано без них; как только придут —
        // добавить (setConfiguration), а экран звонка при необходимости сделает ICE restart (linia2TurnLate).
        if !hasTurn {
            onDiagEvent?(["type": "turn-missing", "early": early])
            let pc = localPeer
            Linia2Turn.shared.whenFresh(timeout: 15) { [weak self] ok in
                guard let self = self, ok, let pc = pc, self.localPeer === pc else { return }
                let fresh = Linia2Turn.shared.iceServers(timeout: 0)
                guard !fresh.isEmpty else { return }
                let freshUrls = Set(fresh.flatMap { $0.urlStrings })
                self.linia2AllServers = self.linia2AllServers.filter { Set($0.urlStrings).isDisjoint(with: freshUrls) } + fresh
                self.linia2Plan = Linia2CallLadder.plan(self.linia2AllServers)
                self.linia2StageIndex = Linia2IceLadder.startIndex(plan: self.linia2Plan, remembered: Linia2CallLadder.remembered())
                let cfg = pc.configuration
                cfg.iceServers = self.linia2AllServers
                cfg.iceTransportPolicy = .all
                if self.linia2IceStageNow != .direct || Linia2CallLadder.tlsOnly {
                    Linia2CallLadder.configure(cfg, stage: self.linia2IceStageNow, all: self.linia2AllServers)
                }
                let ok2 = pc.setConfiguration(cfg)
                self.linia2TurnLate = true
                self.onDiagEvent?(["type": "turn-late", "applied": ok2 ? 1 : 0, "stage": self.linia2IceStageNow.number,
                                   "urls": Linia2CallLadder.urlKinds(cfg.iceServers)])
            }
        }
        return true
    }

    /// LINIA2 (next24): ступень собеседника из его offer (ICE restart со сменой ступени) — та же у нас до ответа.
    func linia2ApplyStage(_ stage: Linia2IceStage, reason: String) {
        guard web == nil, let pc = localPeer, stage != linia2IceStageNow || reason == "force" else { return }
        if let i = linia2Plan.firstIndex(of: stage) {
            linia2StageIndex = i
        } else {
            linia2Plan.append(stage)
            linia2StageIndex = linia2Plan.count - 1
        }
        let cfg = pc.configuration
        let fresh = Linia2Turn.shared.iceServers(timeout: 0)
        if !fresh.isEmpty {
            let freshUrls = Set(fresh.flatMap { $0.urlStrings })
            linia2AllServers = linia2AllServers.filter { Set($0.urlStrings).isDisjoint(with: freshUrls) } + fresh
        }
        cfg.iceServers = linia2AllServers
        cfg.iceTransportPolicy = .all
        Linia2CallLadder.configure(cfg, stage: stage, all: linia2AllServers)
        let ok = pc.setConfiguration(cfg)
        linia2StageSwitchedAt = Date()
        onDiagEvent?(["type": "stage", "n": stage.number, "id": stage.rawValue, "urls": Linia2CallLadder.urlKinds(cfg.iceServers),
                      "reason": reason, "applied": ok ? 1 : 0])
    }

    /// Опрос «first-audio» — один раз на соединение (главный поток).
    func linia2StartFirstAudioProbe() {
        guard web == nil, !qProbeStarted, let pc = localPeer else { return }
        qProbeStarted = true
        linia2ProbeFirstAudio(pc, attempt: 0)
    }

    /// Мс от создания соединения / от ICE connected (для событий диагностики; главный поток).
    func linia2DiagTimes() -> [String: Any] {
        let now = Date()
        func ms(_ d: Date?) -> Int { d.map { Int(now.timeIntervalSince($0) * 1000) } ?? -1 }
        return ["fromPcMs": ms(linia2PcAtSnapshot), "fromCheckingMs": ms(qCheckingAt), "fromConnectedMs": ms(qConnectedAt)]
    }

    /// LINIA2: первый offer звонящего — сразу после создания соединения (не ждём negotiationneeded).
    func makeInitialOffer() {
        if let w = web {
            guard !initialOfferSent, webPC else { return }
            initialOfferSent = true
            w.call("makeOffer", nil)
            return
        }
        guard !initialOfferSent, let pc = localPeer else { return }
        initialOfferSent = true
        linia2StartFirstAudioProbe()
        offer(pc)
    }

    func offer(_ peerConnection: RTCPeerConnection) {
        Cache.log.info("WebRTCClient - creating offer")
        let constraints = self.delegate?.isAudioOnlyCall ?? false ? WebRTCClient.kAudioOnlyMediaConstraints : WebRTCClient.kVideoCallMediaConstraints
        peerConnection.offer(for: RTCMediaConstraints(mandatoryConstraints: constraints, optionalConstraints: nil), completionHandler: { [weak self](sdp, error) in
            guard let self = self else { return }

            guard let sdp = sdp else {
                // Missing SDP.
                if let error = error {
                    Cache.log.error("WebRTCClient - failed to make offer SDP %@", error.localizedDescription)
                }
                self.delegate?.closeCall()
                return
            }

            self.linia2SetLocal(peerConnection, sdp, completion: { (msdp, error) in
                if let error = error {
                    Cache.log.error("WebRTCClient - failed to set local SDP (offer) %@", error.localizedDescription)
                    self.delegate?.closeCall()
                    return
                }
                self.delegate?.sendOffer(withDescription: msdp)
            })
        })
    }

    func answer(_ peerConnection: RTCPeerConnection) {
        Cache.log.info("WebRTCClient - creating answer")
        let constraints = self.delegate?.isAudioOnlyCall ?? false ? WebRTCClient.kAudioOnlyMediaConstraints : WebRTCClient.kVideoCallMediaConstraints
        peerConnection.answer(
            for: RTCMediaConstraints(mandatoryConstraints: constraints, optionalConstraints: nil),
            completionHandler: { [weak self](sdp, error) in
                guard let self = self, let sdp = sdp else {
                    if let error = error {
                        Cache.log.error("WebRTCClient - failed to make answer SDP %@", error.localizedDescription)
                    }
                    if self?.linia2Established ?? false {
                        DispatchQueue.main.async { self?.delegate?.linia2NegotiationFailed("answer") }
                    } else {
                        self?.delegate?.closeCall()
                    }
                    return
                }

                self.linia2SetLocal(peerConnection, sdp, completion: { [weak self](msdp, error) in
                    if let error = error {
                        Cache.log.error("WebRTCClient - failed to set local SDP (answer) %@", error.localizedDescription)
                        if self?.linia2Established ?? false {
                            DispatchQueue.main.async { self?.delegate?.linia2NegotiationFailed("setLocalAnswer") }
                        } else {
                            self?.delegate?.closeCall()
                        }
                        return
                    }
                    self?.delegate?.sendAnswer(withDescription: msdp)
                    self?.delegate?.markConnectionSetupComplete()
                    DispatchQueue.main.async { self?.delegate?.linia2NegotiationDone(remoteOffer: true) }
                })
            })
    }

    var iceIsConnected: Bool {
        if let w = web { return w.iceState == "connected" || w.iceState == "completed" }
        guard let pc = localPeer else { return false }
        return pc.iceConnectionState == .connected || pc.iceConnectionState == .completed
    }
    var signalingIsStable: Bool { web.map { $0.signalingState == "stable" } ?? (localPeer?.signalingState == .stable) }

    /// LINIA2: ICE restart — новый offer с новыми ufrag/pwd (IceRestart), собеседнику через Tinode «offer» с тем же seq.
    /// `relayOnly` — только через TURN (в т.ч. TCP): после неудачных попыток напрямую.
    /// Возвращает false, если сейчас нельзя (нет соединения, ждём ответ собеседника на его offer).
    @discardableResult
    func linia2RestartIce(relayOnly: Bool, stage: Linia2IceStage? = nil, reason: String = "reconnect") -> Bool {
        if let w = web {
            guard webPC, w.signalingState != "have-remote-offer" else { return false }
            var servers = generateRTCConfig()?.iceServers ?? []
            let fresh = Linia2Turn.shared.iceServers(timeout: 0.3)
            if !fresh.isEmpty {
                let freshUrls = Set(fresh.flatMap { $0.urlStrings })
                servers = servers.filter { Set($0.urlStrings).isDisjoint(with: freshUrls) } + fresh
            }
            w.restartIce(iceServers: servers, relayOnly: relayOnly)
            return true
        }
        guard let pc = localPeer else { return false }
        if pc.signalingState == .haveRemoteOffer { return false }
        // Свежие TURN-данные и (при необходимости) только relay.
        let cfg = pc.configuration
        let fresh = Linia2Turn.shared.iceServers(timeout: 0.3)
        if !fresh.isEmpty {
            let freshUrls = Set(fresh.flatMap { $0.urlStrings })
            cfg.iceServers = cfg.iceServers.filter { Set($0.urlStrings).isDisjoint(with: freshUrls) } + fresh
            linia2AllServers = linia2AllServers.filter { Set($0.urlStrings).isDisjoint(with: freshUrls) } + fresh
        }
        if let st = stage {
            // LINIA2 (next24): ступень лестницы — только её URL и (для 2–4) только relay; собеседнику — в offer.
            if let i = linia2Plan.firstIndex(of: st) { linia2StageIndex = i } else { linia2Plan.append(st); linia2StageIndex = linia2Plan.count - 1 }
            cfg.iceServers = linia2AllServers.isEmpty ? cfg.iceServers : linia2AllServers
            cfg.iceTransportPolicy = .all
            Linia2CallLadder.configure(cfg, stage: st, all: cfg.iceServers)
            linia2StageForOffer = st
            linia2StageSwitchedAt = Date()
            onDiagEvent?(["type": "stage", "n": st.number, "id": st.rawValue, "urls": Linia2CallLadder.urlKinds(cfg.iceServers),
                          "reason": reason])
        } else if relayOnly { cfg.iceTransportPolicy = .relay }
        if !pc.setConfiguration(cfg) {
            Cache.log.error("WebRTCClient: setConfiguration before ICE restart failed")
            onDiagEvent?(["type": "error", "where": "setConfiguration"])
        }
        let start: () -> Void = { [weak self] in
            guard let self = self, self.localPeer === pc else { return }
            var c = self.delegate?.isAudioOnlyCall ?? false ? WebRTCClient.kAudioOnlyMediaConstraints : WebRTCClient.kVideoCallMediaConstraints
            c[kRTCMediaConstraintsIceRestart] = kRTCMediaConstraintsValueTrue
            pc.offer(for: RTCMediaConstraints(mandatoryConstraints: c, optionalConstraints: nil), completionHandler: { [weak self] sdp, error in
                guard let self = self else { return }
                guard let sdp = sdp else {
                    Cache.log.error("WebRTCClient - ICE restart offer failed %@", error?.localizedDescription ?? "")
                    DispatchQueue.main.async { self.delegate?.linia2NegotiationFailed("restartOffer") }
                    return
                }
                self.linia2SetLocal(pc, sdp, completion: { [weak self] msdp, error in
                    guard let self = self else { return }
                    if let error = error {
                        Cache.log.error("WebRTCClient - ICE restart setLocalDescription failed %@", error.localizedDescription)
                        DispatchQueue.main.async { self.delegate?.linia2NegotiationFailed("restartSetLocal") }
                        return
                    }
                    self.delegate?.sendOffer(withDescription: msdp)
                })
            })
        }
        onDiagEvent?(["type": "ice-restart", "relay": relayOnly, "signaling": pc.signalingState.rawValue])
        if pc.signalingState == .haveLocalOffer {
            // Прошлый offer остался без ответа (потерялся при обрыве) — откатываем и шлём новый.
            pc.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: ""), completionHandler: { _ in
                DispatchQueue.main.async { start() }
            })
        } else {
            start()
        }
        return true
    }

    /// LINIA2 (автотесты): приостановить/возобновить отправку RTP (encodings.isActive) — эмуляция пропажи медиапути.
    func linia2SetSendingPaused(_ paused: Bool) {
        if let w = web { w.call("setPaused", paused); return }
        guard let pc = localPeer else { return }
        for sender in pc.senders {
            let p = sender.parameters
            guard !p.encodings.isEmpty else { continue }
            for e in p.encodings { e.isActive = !paused }
            sender.parameters = p
        }
        onDiagEvent?(["type": "uitest-media", "paused": paused])
    }

    /// LINIA2: при завершении — сразу перестать передавать звук и видео (до закрытия соединения).
    func linia2MuteAllForClose() {
        web?.call("muteAll", nil)
        localAudioTrack?.isEnabled = false
        localVideoTrack?.isEnabled = false
        localPeer?.senders.forEach { $0.track?.isEnabled = false }
    }

    func sendOverDataChannel(event: String) {
        if let w = web { w.call("sendDC", event); return }
        self.localDataChannel?.sendData(RTCDataBuffer(data: Data(event.utf8), isBinary: false))
    }

    func disconnect() {
        linia2CancelWebSwitch()
        initialOfferSent = false
        remoteAnswerApplied = false
        linia2Established = false
        if let w = web {
            w.close()
            web = nil
            webPC = false
        }
        // LINIA2 (баг «Завершить» срабатывает через ~5 с): RTCPeerConnection.close() синхронный и на iPhone
        // занимает секунды (освобождение TURN-выделений, остановка аудиоблока VPIO, потоки WebRTC) — раньше он
        // шёл на главном потоке ДО закрытия экрана. Теперь: треки выключаются сразу (микрофон/камера не
        // передаются), а close() — в фоновой очереди; события старого соединения экрану больше не приходят.
        if let pc = localPeer {
            localPeer = nil
            for sender in pc.senders { sender.track?.isEnabled = false }
            localAudioTrack?.isEnabled = false
            localVideoTrack?.isEnabled = false
            pc.delegate = nil
            WebRTCClient.closeQueue.async { pc.close() }
        }

        // Clean up audio.
        localAudioTrack = nil

        // ... and video.
        localVideoSource = nil
        localVideoTrack = nil
        videoCapturer = nil
        firstFrameProbe?.cancel()
        firstFrameProbe = nil
        remoteVideoTrack = nil
    }
}

/// LINIA2 (1018): получатель кадров видео собеседника — только чтобы заметить первый кадр (потом снимается).
final class Linia2FirstFrameProbe: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var fired = false
    private let onFirst: () -> Void
    init(_ onFirst: @escaping () -> Void) { self.onFirst = onFirst }
    func cancel() { lock.lock(); fired = true; lock.unlock() }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard frame != nil else { return }
        lock.lock(); let first = !fired; fired = true; lock.unlock()
        if first { onFirst() }
    }
}

extension WebRTCClient: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        debugPrint("channel state \(dataChannel.readyState)")
        switch dataChannel.readyState {
        case .open:
            if !(self.delegate?.isAudioOnlyCall ?? true) {
                sendOverDataChannel(event: WebRTCClient.kVideoEventUnmuted)
            }
        default:
            break
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let event = String(decoding: buffer.data, as: UTF8.self)
        switch event {
        case WebRTCClient.kVideoEventMuted:
            self.delegate?.toggleRemoteVideo(remoteLive: false)
        case WebRTCClient.kVideoEventUnmuted:
            self.delegate?.toggleRemoteVideo(remoteLive: true)
        default:
            break
        }
    }
}

// MARK: LINIA2 — качество звука (Opus, приоритеты, диагностика первого звука)
extension WebRTCClient {
    /// Параметры Opus в локальном offer/answer (их читает кодер собеседника): FEC против потерь, DTX в тишине,
    /// до 32 кбит/с, моно; ptime 20 мс (40 мс — при RTT > 300 мс, только при пересогласовании, когда RTT известен).
    static func linia2MungeOpus(_ sdp: String, rtt: Double) -> String {
        let nl = sdp.contains("\r\n") ? "\r\n" : "\n"
        var lines = sdp.components(separatedBy: nl)
        var pt: String?
        for l in lines where l.hasPrefix("a=rtpmap:") && l.lowercased().contains(" opus/48000") {
            pt = String(l.dropFirst("a=rtpmap:".count).prefix { $0 != " " })
            break
        }
        guard let opus = pt else { return sdp }
        let want: [(String, String)] = [("useinbandfec", "1"), ("usedtx", "1"), ("maxaveragebitrate", "32000"), ("stereo", "0")]
        let ptime = rtt > 0.3 ? 40 : 20
        let fmtpPrefix = "a=fmtp:" + opus + " "
        if let i = lines.firstIndex(where: { $0.hasPrefix(fmtpPrefix) }) {
            var params = String(lines[i].dropFirst(fmtpPrefix.count)).components(separatedBy: ";")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for (k, v) in want {
                if let j = params.firstIndex(where: { $0.lowercased().hasPrefix(k + "=") }) { params[j] = k + "=" + v } else { params.append(k + "=" + v) }
            }
            lines[i] = fmtpPrefix + params.joined(separator: ";")
        } else if let r = lines.firstIndex(where: { $0.hasPrefix("a=rtpmap:" + opus + " ") }) {
            lines.insert(fmtpPrefix + want.map { $0.0 + "=" + $0.1 }.joined(separator: ";"), at: r + 1)
        }
        // a=ptime — в аудио-секции (от m=audio до следующей m=).
        if let m = lines.firstIndex(where: { $0.hasPrefix("m=audio") }) {
            var end = lines.count
            if let n = lines[(m + 1)...].firstIndex(where: { $0.hasPrefix("m=") }) { end = n }
            if let p = lines[m..<end].firstIndex(where: { $0.hasPrefix("a=ptime:") }) {
                lines[p] = "a=ptime:\(ptime)"
            } else {
                // перед завершающей пустой строкой, если секция последняя
                var at = end
                while at > m + 1 && lines[at - 1].isEmpty { at -= 1 }
                lines.insert("a=ptime:\(ptime)", at: at)
            }
        }
        return lines.joined(separator: nl)
    }

    /// setLocalDescription с параметрами Opus; если изменённое описание не принято — исходное (звонок важнее).
    func linia2SetLocal(_ pc: RTCPeerConnection, _ sdp: RTCSessionDescription,
                        completion: @escaping (RTCSessionDescription, Error?) -> Void) {
        let m = linia2Opus(sdp)
        pc.setLocalDescription(m, completionHandler: { [weak self] error in
            guard error != nil, m !== sdp else { completion(m, error); return }
            self?.onDiagEvent?(["type": "error", "where": "opusMunge", "err": String((error?.localizedDescription ?? "").prefix(80))])
            pc.setLocalDescription(sdp, completionHandler: { error2 in completion(sdp, error2) })
        })
    }

    func linia2Opus(_ d: RTCSessionDescription) -> RTCSessionDescription {
        let m = Self.linia2MungeOpus(d.sdp, rtt: linia2LastRtt)
        return m == d.sdp ? d : RTCSessionDescription(type: d.type, sdp: m)
    }

    /// Аудио — высокий сетевой приоритет (DSCP) и доля полосы; видео — держать частоту кадров (снижать разрешение).
    func linia2TuneSenders(audio: RTCRtpSender?, video: RTCRtpSender?) {
        if let a = audio {
            let p = a.parameters
            if !p.encodings.isEmpty {
                for e in p.encodings { e.networkPriority = .high; e.bitratePriority = 4.0 }
                a.parameters = p
            }
        }
        if let v = video {
            let p = v.parameters
            p.degradationPreference = NSNumber(value: RTCDegradationPreference.maintainFramerate.rawValue)
            for e in p.encodings {
                e.networkPriority = .low
                // LINIA2 (1025): видео стартует с 360p/15 (дальше — ступени по качеству связи).
                if Linia2CallFlags.videoAdaptive {
                    e.maxBitrateBps = NSNumber(value: l2VideoLevel == .off ? Linia2VideoAdapter.Level.low.maxBitrate : l2VideoLevel.maxBitrate)
                    e.maxFramerate = NSNumber(value: Int(l2VideoLevel == .off ? 12 : l2VideoLevel.fps))
                    if l2VideoNetOff { e.isActive = false }
                }
            }
            v.parameters = p
            if Linia2CallFlags.videoAdaptive && !l2VideoNetOff {
                localVideoSource?.adaptOutputFormat(toWidth: l2VideoLevel.width, height: l2VideoLevel.height, fps: l2VideoLevel.fps)
            }
        }
        // LINIA2 (1025): стартовый битрейт аудио ~20 кбит/с (Opus FEC/DTX — в SDP), дальше — по качеству связи.
        if let a = audio, Linia2CallFlags.audioAdaptive {
            let p = a.parameters
            if !p.encodings.isEmpty {
                let bps = l2AudioMaxBps ?? Int(Linia2CallFlags.audioStartKbps * 1000)
                for e in p.encodings { e.maxBitrateBps = NSNumber(value: bps) }
                a.parameters = p
                l2AudioMaxBps = bps
            }
        }
    }

    /// Видео при RTT > 400 мс — не больше 300 кбит/с (звук важнее); при RTT < 250 мс — снова без ограничения.
    func linia2AdaptVideo(rtt: Double) {
        guard web == nil, let pc = localPeer, rtt > 0 else { return }
        linia2LastRtt = rtt
        let cap: Bool
        if rtt > 0.4 { cap = true } else if rtt < 0.25 { cap = false } else { return }
        guard cap != qVideoCapped else { return }
        qVideoCapped = cap
        for s in pc.senders where s.track?.kind == "video" {
            let p = s.parameters
            guard !p.encodings.isEmpty else { continue }
            for e in p.encodings { e.maxBitrateBps = cap ? NSNumber(value: 300_000) : nil }
            s.parameters = p
        }
        onDiagEvent?(["type": "video-cap", "on": cap, "rtt": Int(rtt * 1000)])
    }

    /// Время до первого входящего аудиопакета: опрос stats каждые 250 мс (до 40 с) — событие «first-audio»
    /// с отсчётами от создания соединения, ICE checking и connected и выбранной парой.
    func linia2ProbeFirstAudio(_ pc: RTCPeerConnection, attempt: Int) {
        guard localPeer === pc, !qFirstAudioSent, attempt < 160 else { return }
        pc.statistics { [weak self] report in
            guard let self = self else { return }
            var got = false
            var cands: [String: [String: NSObject]] = [:]
            var sel: [String: NSObject]?
            for (id, st) in report.statistics {
                let v = st.values
                if st.type == "inbound-rtp", ((v["kind"] as? String) ?? (v["mediaType"] as? String)) == "audio",
                   ((v["packetsReceived"] as? NSNumber)?.intValue ?? 0) > 0 { got = true }
                if st.type == "local-candidate" || st.type == "remote-candidate" { cands[id] = v }
                if st.type == "candidate-pair", (v["state"] as? String) == "succeeded", (v["nominated"] as? NSNumber)?.boolValue ?? false { sel = v }
            }
            DispatchQueue.main.async {
                guard self.localPeer === pc, !self.qFirstAudioSent else { return }
                guard got else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.linia2ProbeFirstAudio(pc, attempt: attempt + 1) }
                    return
                }
                self.qFirstAudioSent = true
                let now = Date()
                func ms(_ d: Date?) -> Int { d.map { Int(now.timeIntervalSince($0) * 1000) } ?? -1 }
                var ev: [String: Any] = ["type": "first-audio", "fromPcMs": ms(self.qPcAt),
                                         "fromCheckingMs": ms(self.qCheckingAt), "fromConnectedMs": ms(self.qConnectedAt),
                                         "pcToCheckingMs": self.qPcAt.flatMap { a in self.qCheckingAt.map { Int($0.timeIntervalSince(a) * 1000) } } ?? -1,
                                         "checkingToConnectedMs": self.qCheckingAt.flatMap { a in self.qConnectedAt.map { Int($0.timeIntervalSince(a) * 1000) } } ?? -1,
                                         "audioOn": RTCAudioSession.sharedInstance().isAudioEnabled]
                if let p = sel {
                    let l = cands[(p["localCandidateId"] as? String) ?? ""] ?? [:]
                    let r = cands[(p["remoteCandidateId"] as? String) ?? ""] ?? [:]
                    ev["sel"] = "\((l["candidateType"] as? String) ?? "?")->\((r["candidateType"] as? String) ?? "?")"
                }
                self.onDiagEvent?(ev)
            }
        }
    }
}

// MARK: Preparation/setup.
extension WebRTCClient {
    // TODO: ICE/WebRTC config should be obtained from the server.
    func generateRTCConfig() -> RTCConfiguration? {
        let tinode = Cache.tinode
        // LINIA2: без параметра iceServers от сервера (ещё не пришёл {ctrl} после входа) звонок не обрываем —
        // соединяемся через наш TURN (Linia2Turn) и публичный STUN.
        var iceConfig = tinode.getServerParam(for: "iceServers")?.asArray() ?? []
        if iceConfig.isEmpty {
            Cache.log.error("WebRTCClient.generateRTCConfig: Missing/invalid iceServers server parameter — TURN/STUN fallback")
            onDiagEvent?(["type": "error", "where": "iceServersParam"])
            iceConfig = [.dict(["urls": .array([.string("stun:stun.l.google.com:19302")])])]
        }

        let config = RTCConfiguration()
        // LINIA2: Unified Plan — как у веб-клиента и гостевой страницы (Chrome/Safari поддерживают только его).
        // Plan B (было) в WebRTC устарел; SDP Plan B с современным Chrome согласуется непредсказуемо.
        config.sdpSemantics = .unifiedPlan
        // TCP candidates are only useful when connecting to a server that supports
        // ICE-TCP.
        config.tcpCandidatePolicy = .disabled
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherContinually
        // LINIA2 (быстрый старт): сбор кандидатов (host/srflx/relay — TURN в Германии, ~2 RTT) начинается сразу при
        // создании соединения, а не после setLocalDescription. У принимающего соединение создаётся ДО «accept» —
        // к приходу offer кандидаты уже готовы и уходят вместе с answer. Политика — все кандидаты (не только relay).
        config.iceCandidatePoolSize = 1
        config.iceTransportPolicy = .all
        // Звук: после всплеска задержки (TURN, мобильная сеть) буфер джиттера быстрее догоняет «живой» звук.
        config.audioJitterBufferFastAccelerate = true
        // Use ECDSA encryption.
        config.keyType = .ECDSA

        for v in iceConfig {
            guard let vals = v.asDict() else {
                continue
            }
            if let urls = vals["urls"]?.asArray() {
                let iceStrings = urls.compactMap { $0.asString() }
                var ice: RTCIceServer
                if let username = vals["username"]?.asString() {
                    let credential = vals["credential"]?.asString()
                    ice = RTCIceServer(urlStrings: Linia2Turn.withTcpFallback(iceStrings), username: username, credential: credential)
                } else {
                    ice = RTCIceServer(urlStrings: iceStrings)
                }
                config.iceServers.append(ice)
            } else {
                Cache.log.info("Invalid ICE server config: no URLs")
            }
        }
        // LINIA2: TURN с временным паролем, выданным нашим сервером после входа.
        config.iceServers.append(contentsOf: Linia2Turn.shared.iceServers())
        // LINIA2 (next24): ступень 2 лестницы (TURN UDP 443) — URL с сервера, если включена (features.turnUdp443).
        config.iceServers = Linia2CallLadder.withUdp443(config.iceServers)
        return config
    }

    private func createMediaSenders() {
        let constraints = RTCMediaConstraints(mandatoryConstraints: [:], optionalConstraints: nil)
        let audioSource = WebRTCClient.factory.audioSource(with: constraints)
        let audioTrack = WebRTCClient.factory.audioTrack(with: audioSource, trackId: "ARDAMSa0")
        localAudioTrack = audioTrack

        let videoSource = WebRTCClient.factory.videoSource()
        localVideoSource = videoSource
        let videoTrack = WebRTCClient.factory.videoTrack(with: videoSource, trackId: "ARDAMSv0")
        localVideoTrack = videoTrack
        videoCapturer = RTCCameraVideoCapturer(delegate: videoSource)
    }
}

// MARK: UI Handling
extension WebRTCClient {
    func setupLocalRenderer(_ renderer: RTCVideoRenderer) {
        guard let localVideoTrack = localVideoTrack else { return }
        localVideoTrack.add(renderer)
    }

    func setupRemoteRenderer(_ renderer: RTCVideoRenderer, withTrack track: RTCVideoTrack?) {
        // LINIA2: в Unified Plan трек может прийти и через didAdd stream, и через didAdd rtpReceiver — один раз.
        guard let track = track, track !== self.remoteVideoTrack else { return }
        if let old = self.remoteVideoTrack { linia2ExtraRemote.forEach { old.remove($0) } }
        self.remoteVideoTrack = track
        track.add(renderer)
        linia2ExtraRemote.forEach { track.add($0) }
        // LINIA2 (1018): первый кадр видео собеседника — в диагностику и экрану звонка (статус «Соединение…» → таймер).
        if let old = firstFrameProbe { old.cancel() }
        let probe = Linia2FirstFrameProbe { [weak self, weak track] in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let p = self.firstFrameProbe { track?.remove(p) }
                self.firstFrameProbe = nil
                var ev = self.linia2DiagTimes()
                ev["type"] = "first-video-frame"
                self.onDiagEvent?(ev)
            }
        }
        firstFrameProbe = probe
        track.add(probe)
    }

    func didCaptureLocalFrame(_ videoFrame: RTCVideoFrame) {
        guard let videoSource = localVideoSource,
            let videoCapturer = videoCapturer else { return }
        videoSource.capturer(videoCapturer, didCapture: videoFrame)
    }
}

// MARK: Message Handling
extension WebRTCClient {
    // Processes remote offer SDP.
    func handleRemoteOfferDescription(_ desc: RTCSessionDescription) {
        if let w = web { w.call("remoteOffer", ["type": "offer", "sdp": desc.sdp]); return }
        guard let peerConnection = localPeer else { return }
        linia2StartFirstAudioProbe()
        // LINIA2: встречные offer (оба переподключаются одновременно, ICE restart) — «вежливый» (принимающий звонок)
        // откатывает свой offer и отвечает; «невежливый» (звонящий) offer собеседника игнорирует — тот откатит свой.
        if peerConnection.signalingState == .haveLocalOffer {
            if delegate?.linia2IsCaller ?? false {
                Cache.log.info("WebRTCClient: glare — ignoring remote offer (impolite)")
                onDiagEvent?(["type": "glare", "action": "ignore"])
                return
            }
            onDiagEvent?(["type": "glare", "action": "rollback"])
            peerConnection.setLocalDescription(RTCSessionDescription(type: .rollback, sdp: ""), completionHandler: { [weak self] err in
                if let err = err {
                    Cache.log.error("WebRTCClient: rollback failed: %@", err.localizedDescription)
                }
                DispatchQueue.main.async { self?.applyRemoteOffer(desc, peerConnection) }
            })
            return
        }
        applyRemoteOffer(desc, peerConnection)
    }

    private func applyRemoteOffer(_ desc: RTCSessionDescription, _ peerConnection: RTCPeerConnection) {
        peerConnection.setRemoteDescription(desc, completionHandler: { [weak self](error) in
            guard let self = self else { return }
            if let error = error {
                Cache.log.error("WebRTCClient.handleRemoteOfferDescription failure: %@", error.localizedDescription)
                if self.linia2Established {
                    DispatchQueue.main.async { self.delegate?.linia2NegotiationFailed("remoteOffer") }
                } else {
                    self.delegate?.closeCall()
                }
                return
            }
            self.markRemoteDescriptionApplied()
            self.answer(peerConnection)
        })
    }

    // Processes remote answer SDP.
    func handleRemoteAnswerDescription(_ desc: RTCSessionDescription) {
        if let w = web { w.call("remoteAnswer", ["type": "answer", "sdp": desc.sdp]); return }
        // LINIA2: запоздалый/повторный answer (мы уже откатили свой offer) — не ошибка звонка.
        if let pc = localPeer, pc.signalingState != .haveLocalOffer, linia2Established {
            onDiagEvent?(["type": "answer-ignored", "signaling": pc.signalingState.rawValue])
            return
        }
        self.localPeer?.setRemoteDescription(desc, completionHandler: { (error) in
            if let e = error {
                Cache.log.error("WebRTCClient.handleRemoteAnswerDescription failure: %@", e.localizedDescription)
                if self.linia2Established {
                    DispatchQueue.main.async { self.delegate?.linia2NegotiationFailed("remoteAnswer") }
                } else {
                    self.delegate?.closeCall()
                }
                return
            }
            self.remoteAnswerApplied = true
            self.markRemoteDescriptionApplied()
            DispatchQueue.main.async { self.linia2AnswerAppliedAt = Date() }
            self.delegate?.markConnectionSetupComplete()
            DispatchQueue.main.async { self.delegate?.linia2NegotiationDone(remoteOffer: false) }
        })
    }
}

extension WebRTCClient: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        switch stateChanged {
        case .closed:
            self.delegate?.closeCall()
        case .stable:
            self.delegate?.enableMediaControls()
        default:
            break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        Cache.log.info("WebRTCClient: Received remote stream %@", stream)
        onDiagEvent?(["type": "track", "kind": stream.videoTracks.isEmpty ? "audio" : "audio+video",
                      "audio": stream.audioTracks.count, "video": stream.videoTracks.count])
        self.delegate?.handleRemoteStream(self, receivedStream: stream)
    }

    /// LINIA2 (Unified Plan): удалённые треки приходят сюда (didAdd stream — только в Plan B).
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        let kind = rtpReceiver.track?.kind ?? "?"
        onDiagEvent?(["type": "track", "kind": kind, "streams": mediaStreams.count])
        guard let stream = mediaStreams.first else { return }
        // Видео подключаем к экрану, когда пришёл видеотрек; аудио играет само.
        if rtpReceiver.track is RTCVideoTrack {
            self.delegate?.handleRemoteStream(self, receivedStream: stream)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {
        Cache.log.info("WebRTCClient: Removed media stream %@", stream)
    }

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        // LINIA2: решение принимаем на главном потоке (там же создаются соединение и первый offer).
        DispatchQueue.main.async {
            guard self.localPeer === peerConnection, peerConnection.signalingState == .stable,
                  let d = self.delegate, d.canSendOffer(), !peerConnection.senders.isEmpty else { return }
            if d.linia2IsCaller {
                if !self.initialOfferSent {
                    self.makeInitialOffer()
                    return
                }
                // Перенастройка — только после того, как первый обмен offer/answer завершён.
                guard self.remoteAnswerApplied else { return }
            }
            Cache.log.info("WebRTCClient: negotiating connection")
            self.offer(peerConnection)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        var iceEv: [String: Any] = ["type": "ice", "state": Self.iceName(newState)]
        if let t0 = linia2PcAtSnapshot { iceEv["pcMs"] = Int(Date().timeIntervalSince(t0) * 1000) }   // от создания соединения
        onDiagEvent?(iceEv)
        let stAt = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if newState == .checking, self.qCheckingAt == nil { self.qCheckingAt = stAt }
            if (newState == .connected || newState == .completed) && self.qConnectedAt == nil { self.qConnectedAt = stAt }
        }
        if newState == .connected || newState == .completed { linia2Established = true }
        if newState == .connected || newState == .failed {
            let r = newState == .connected ? "connected" : "failed"
            DispatchQueue.main.async { [weak self] in self?.diagReportPair(r) }
            if newState == .connected {
                // Приоритеты отправителей — ещё раз после согласования (до него параметры могли не примениться).
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.localPeer === peerConnection else { return }
                    self.linia2TuneSenders(audio: peerConnection.senders.first { $0.track?.kind == "audio" },
                                           video: peerConnection.senders.first { $0.track?.kind == "video" })
                }
                // Повторная проверка выбранной пары: libwebrtc продолжает проверять все пары и переходит с relay
                // на прямую (srflx/host), если она заработала — видно по «sel» в событиях pair +5 с / +20 с.
                for d in [5.0, 20.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                        guard let self = self, self.localPeer === peerConnection else { return }
                        self.diagReportPair("connected+\(Int(d))s")
                    }
                }
            }
        }
        // LINIA2: состояние — экрану звонка (переподключение при обрыве, ICE restart).
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.localPeer === peerConnection else { return }
            self.delegate?.linia2IceStateChanged(newState)
        }
        linia2HandleIceState(newState)
    }

    /// Общая реакция на состояние ICE (нативный движок и движок WKWebView).
    func linia2HandleIceState(_ newState: RTCIceConnectionState) {
        switch newState {
        case .closed:
            self.delegate?.closeCall()
        case .failed:
            // LINIA2: соединённый звонок при обрыве не завершаем — экран звонка делает ICE restart и ждёт до 30 с.
            // Не соединился ни разу — как раньше, завершаем.
            if !linia2Established { self.delegate?.closeCall() }
        case .connected, .completed:
            // LINIA2: соединение установлено — экран звонка показывает «Идёт звонок» и таймер.
            DispatchQueue.main.async { NotificationCenter.default.post(name: .linia2CallConnected, object: nil) }
        case .disconnected:
            // Связь прервалась (WebRTC пытается восстановить) — «Плохая связь».
            DispatchQueue.main.async { NotificationCenter.default.post(name: .linia2CallUnstable, object: nil) }
        default:
            break
        }
    }

    // MARK: События движка WKWebView (главный поток)

    func linia2WebIceState(_ name: String) {
        let map: [String: RTCIceConnectionState] = ["new": .new, "checking": .checking, "connected": .connected,
                                                    "completed": .completed, "failed": .failed,
                                                    "disconnected": .disconnected, "closed": .closed]
        guard web != nil, let st = map[name] else { return }
        onDiagEvent?(["type": "ice", "state": name, "engine": "web"])
        if st == .connected || st == .completed { linia2Established = true }
        delegate?.linia2IceStateChanged(st)
        linia2HandleIceState(st)
    }

    /// Ответ применён (звонящий) или наш answer отправлен (принимающий).
    func linia2WebSetupComplete(remoteOffer: Bool) {
        guard web != nil else { return }
        if !remoteOffer { remoteAnswerApplied = true }
        delegate?.markConnectionSetupComplete()
        DispatchQueue.main.async { self.delegate?.linia2NegotiationDone(remoteOffer: remoteOffer) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let names: [RTCPeerConnectionState: String] = [.new: "new", .connecting: "connecting", .connected: "connected",
                                                       .disconnected: "disconnected", .failed: "failed", .closed: "closed"]
        onDiagEvent?(["type": "conn", "state": names[newState] ?? "\(newState.rawValue)"])
    }

    static func iceName(_ s: RTCIceConnectionState) -> String {
        switch s {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        default: return "\(s.rawValue)"
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        Cache.log.info("WebRTCClient: ice rtc gathering state - %d", newState.rawValue)
        let names: [RTCIceGatheringState: String] = [.new: "new", .gathering: "gathering", .complete: "complete"]
        onDiagEvent?(["type": "gather", "state": names[newState] ?? "\(newState.rawValue)"])
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Cache.log.info("WebRTCClient: new local ice candidate %@", candidate)
        let k = Self.candKind(candidate.sdp)
        diagLock.lock(); diagLocalCands[k, default: 0] += 1; diagLock.unlock()
        // LINIA2 (next24): публичный адрес (srflx) — ключ сети для запомненной ступени лестницы.
        if k.hasPrefix("srflx") {
            let f = candidate.sdp.split(separator: " ")
            if f.count > 4 { Linia2CallLadder.notePublicIP(String(f[4])) }
        }
        if k.hasPrefix("relay") {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.localPeer === peerConnection, !self.qRelaySeen else { return }
                self.qRelaySeen = true
                // TURN выделен (relay — последний тип кандидата); при пуле (iceCandidatePoolSize) — сразу после setLocal.
                var ev = self.linia2DiagTimes()
                ev["type"] = "gather-complete"
                ev["by"] = "first-relay"
                self.onDiagEvent?(ev)
            }
        }
        self.delegate?.sendIceCandidate(candidate)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {
        Cache.log.info("WebRTCClient: removed ice candidates %@", candidates)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        Cache.log.info("WebRTCClient: opened data channel %@", dataChannel)
        self.localDataChannel = dataChannel
        self.localDataChannel!.delegate = self
    }
}

extension RTCSessionDescription {
    func serialize() -> JSONValue? {
        let typeStr = RTCSessionDescription.string(for: self.type)
        let dict = ["type": JSONValue.string(typeStr),
                    "sdp": JSONValue.string(self.sdp)]
        return .dict(dict)
    }

    static func deserialize(from dict: [String: JSONValue]) -> RTCSessionDescription? {
        guard let type = dict["type"]?.asString(), let sdp = dict["sdp"]?.asString() else {
            return nil
        }
        return RTCSessionDescription(type: RTCSessionDescription.type(for: type), sdp: sdp)
    }
}

extension RTCIceCandidate {
    func serialize() -> JSONValue? {
        var dict = ["type": JSONValue.string("candidate"),
                    "sdpMLineIndex": JSONValue.int(Int(self.sdpMLineIndex)),
                    "candidate": JSONValue.string(self.sdp)
        ]
        if let sdpMid = self.sdpMid {
            dict["sdpMid"] = JSONValue.string(sdpMid)
        }
        return .dict(dict)
    }

    static func deserialize(from dict: [String: JSONValue]) -> RTCIceCandidate? {
        guard let sdp = dict["candidate"]?.asString() else {
            return nil
        }
        let idx = dict["sdpMLineIndex"]?.asInt()
        let sdpMid = dict["sdpMid"]?.asString()
        return RTCIceCandidate(sdp: sdp, sdpMLineIndex: Int32(idx ?? 0), sdpMid: sdpMid)
    }
}


/// CallViewController
/// LINIA2: экран звонка «как на iPhone» в стиле Линии 2.0 (тёмный фон, круглые кнопки с подписями).
/// Показывается модально (fullScreen); «Чат» сворачивает его в зелёную плашку «Идёт звонок» (Linia2CallCenter),
/// звонок при этом продолжается. Звонок завершают только «Завершить», собеседник или сервер.
class CallViewController: UIViewController {
    private enum Constants {
        static let kDialingAnimationDuration: Double = 1.5
        static let kDialingAnimationColor = UIColor(red: 0x7E/255.0, green: 0xE0/255.0, blue: 0xC3/255.0, alpha: 1).cgColor
    }

    enum CallDirection {
        case none
        case outgoing
        case incoming
    }

    @IBOutlet weak var remoteView: UIView!
    @IBOutlet weak var localView: UIView!

    @IBOutlet weak var localViewHeightConstraint: NSLayoutConstraint!
    @IBOutlet weak var localViewWidthConstraint: NSLayoutConstraint!

    @IBOutlet weak var speakerToggleButton: UIButton!
    @IBOutlet weak var micToggleButton: UIButton!
    @IBOutlet weak var videoToggleButton: UIButton!
    @IBOutlet weak var hangUpButton: UIButton!

    @IBOutlet weak var peerNameLabel: PaddedLabel!
    @IBOutlet weak var peerAvatarImageView: RoundImageView!
    @IBOutlet weak var peerNameRemoteVideoLabel: PaddedLabel!

    @IBOutlet weak var dialingAnimationContainer: UIView!

    weak var topic: DefaultComTopic? {
        didSet { if let t = topic { strongTopic = t } }
    }
    /// Звонок может идти при свёрнутом экране — держим топик сами.
    private var strongTopic: DefaultComTopic?
    let cameraManager = CameraManager()
    /// LINIA2 (1018): var — входящий может взять соединение, созданное заранее (до «Принять», Linia2CallCenter.prewarm).
    private(set) var webRTCClient = WebRTCClient()
    // Peer messasges listener.
    var listener: InfoListener!

    var remoteRenderer: RTCVideoRenderer?

    var callDirection: CallDirection = .none
    var callSeqId: Int = -1
    var isAudioOnlyCall: Bool = false
    // If true, the client has received a remote SDP from the peer and has sent a local SDP to the peer.
    var callInitialSetupComplete = false
    // Audio output destination (.none = default).
    var audioOutput: AVAudioSession.PortOverride = .none
    /// LINIA2: датчик приближения должен быть включён (в симуляторе датчика нет — для автотестов).
    var linia2ProximityWanted = false
    // Audio route change notification observer.
    var routeChangeObserver: NSObjectProtocol?
    // For playing sound effects.
    var audioPlayer: AVAudioPlayer?

    // LINIA2: состояние экрана и звонка.
    private(set) var started = false
    private(set) var closed = false
    /// Этот экран владеет звонком в CallManager (иначе закрытие не трогает чужой звонок).
    private var ownsCall = false
    private(set) var connectedAt: Date?
    private(set) var isPoorConnection = false
    private var unstableUntil: Date?
    private(set) var isHeld = false
    private var isMuted = false
    private var heldRestore: (audio: Bool, video: Bool)?
    private var remoteVideoLive = false
    private var observers: [NSObjectProtocol] = []
    private var uiTimer: Timer?
    private var lastStats: (lost: Double, received: Double)?
    private var lastStatsPoor = false
    private var micDenied = false
    private var linia2MicObserver = false
    private var cameraDenied = false
    let stateLabel = UILabel()
    let flipButton = UIButton(type: .system)
    let backButton = UIButton(type: .system)
    private var captions: [UIButton: UILabel] = [:]
    private var routePicker: UIView?
    private var pip: AnyObject?
    /// LINIA2 (1027): картинка-в-картинке v2 + камера в фоне (features.callPipVideo; false — как в 1026).
    private var l2PipV2 = false
    /// Собеседнику отправлено «video:muted» из-за фона (камера на паузе) — снять при возобновлении кадров/возврате.
    private var l2BgCamPaused = false
    private var l2BgCamTimer: Timer?
    /// Тестовый крючок PiP (только -l2-uitest): l2.call.pip, значение «pipok=… pips=… pipf=…».
    private var l2PipProbe: UIView?
    private var l2PipStartsTotal = 0
    /// Только -l2-uitest и устройство без PiP: счётчик кадров собеседника.
    private var l2TestFrameCounter: Linia2TestFrameCounter?
    /// LINIA2: диагностика звонка на сервер (/invite/api/call-diag).
    private(set) var diag: Linia2CallDiag?
    /// LINIA2 (1018): собеседник ответил (звонящий) — до этого «Вызов…» и гудки, offer не отправляется.
    private var linia2Accepted = false
    /// Пришло «ringing» (у собеседника звонит) — гудки должны звучать до ответа.
    private var linia2Ringing = false
    private var linia2RingbackRestarts = 0
    /// LINIA2_RINGBACK (1020): гудки у звонящего — с начала вызова до «accepted»/отмены (не только после «ringing»).
    private var linia2RingbackWanted = false
    private var linia2RingbackStarted: Date?
    /// Пошли медиаданные (первый звук / первый кадр видео собеседника) — с этого момента таймер.
    private var linia2MediaAt: Date?
    /// LINIA2 (1019): начало этапа «Соединение…» (после ответа) — для строки этапа и «резервный канал K из N».
    var linia2StageSince: Date?

    // LINIA2: переподключение при смене сети / обрыве (как в Telegram/WhatsApp): звонок держится до kReconnectGrace с,
    // на экране «Переподключение…»; не восстановилось — «Связь потеряна».
    static let kReconnectGrace: TimeInterval = 30
    /// Начало текущего переподключения (nil — связь в порядке).
    private(set) var reconnectingSince: Date?
    /// Нет связи с сервером Tinode (веб-сокет закрыт или топик ещё не подписан заново).
    private var wsDown = false
    /// Медиапуть потерян (ICE disconnected/failed, сменилась сеть) — до успешного ICE restart.
    private var iceDown = false
    /// Нужно сделать ICE restart, как только будет связь с сервером.
    private var needIceRestart = false
    /// Наш ICE restart offer отправлен, ждём answer.
    private var iceRestartPending = false
    private var lastIceRestartAt: Date?
    private var iceRestartAttempts = 0
    private var iceDisconnectedAt: Date?
    private var reconnectTimer: Timer?
    private var reconnectTicks = 0
    private var resubscribing = false
    private(set) var connectionLost = false
    private var pathMonitor: NWPathMonitor?
    private var lastPathKey: String?
    /// LINIA2_AUDIO (next24): сторож звука — перезапусков звука за звонок (не больше 2) и поколение проверок.
    var linia2AudioWatchRestarts = 0
    var linia2AudioWatchGen = 0
    /// LINIA2_SIG (next24): пинг сигнализации во время звонка (каждые 10 с) — подряд без ответа.
    var linia2SigPingFails = 0
    var linia2SigPingAt: Date?
    var linia2SigPingBusy = false
    // LINIA2 (1025): сигнализация v2 (call-sig), таймер по медиа, «не удалось соединиться», качество связи.
    var l2sigClient: Linia2CallSig?
    let l2seen = Linia2SeenIds()
    /// Сигнал сейчас разбирается из call-sig (а не из Tinode) — для диагностики «via».
    var l2ViaSrv = false
    var l2LastOffer: [String: Any]?
    var l2LastAnswer: [String: Any]?
    var l2LastRemoteOfferSdp: String?
    var l2LastRemoteAnswerSdp: String?
    var l2RemoteUfrag: String?
    var l2OldRemoteUfrags = Set<String>()
    /// Начало установки соединения: «Принять» (принимающий) / «accepted» (звонящий).
    var l2ConnectStart: Date?
    var l2OfferReqs = 0
    /// LINIA2 (next30): offer собеседника получен (Tinode или call-sig) — offer-req больше не отправляется в этом звонке.
    /// Раньше проверялось diag.has("offer"), но события диагностики уходят на сервер пачками и удаляются из памяти —
    /// через ~5 с «offer» пропадал, и принимающий слал offer-req посреди разговора (call_diag 04.12, сборка 1029).
    var l2OfferReceived = false
    /// next30 (callGlareMerge): приглашение не принято сервером (486 и др.) — надпись вместо «Соединение с сервером…».
    var l2InviteFailText: String?
    var l2LastOfferResend = Date.distantPast
    var l2SrvAcceptSeen = false
    var l2MediaFlow = Linia2MediaFlow()
    var l2MediaOK = false
    var l2ConnectFailed = false
    var l2PeerNoMedia = false
    var l2PeerBadUntil: Date?
    var l2LossWin = Linia2LossWindow()
    var l2PoorUntil: Date?
    var l2BadSince: Date?
    var l2SelPair = ""
    var l2PairChangedAt: Date?
    var l2Video = Linia2VideoAdapter()
    var l2GoodSince: Date?
    var l2BeepAt = Date.distantPast
    var l2BeepPlayer: AVAudioPlayer?
    var l2RetryButton: UIButton?
    var l2SigStats: [String: Int] = [:]
    var l2DroppedTinodeOffer = false
    var l2CellRelayTried = false
    var l2PeerNetSent = false

    class InfoListener: TinodeEventListener {
        private weak var delegate: TinodeVideoCallDelegate?
        init(delegateEventsTo callDelegate: TinodeVideoCallDelegate) {
            self.delegate = callDelegate
        }

        func onInfoMessage(info: MsgServerInfo?) {
            guard let info = info, self.delegate?.eventMatchesCallInProgress(info: info) ?? false else { return }
            switch info.event {
            case "accept":
                DispatchQueue.main.async { self.delegate?.handleAcceptedMsg() }
            case "offer":
                DispatchQueue.main.async { self.delegate?.handleOfferMsg(with: info.payload) }
            case "answer":
                DispatchQueue.main.async { self.delegate?.handleAnswerMsg(with: info.payload) }
            case "ice-candidate":
                DispatchQueue.main.async { self.delegate?.handleIceCandidateMsg(with: info.payload) }
            case "hang-up":
                DispatchQueue.main.async { self.delegate?.handleRemoteHangup() }
            case "ringing":
                DispatchQueue.main.async { self.delegate?.handleRinging() }
            case let ev? where ev.hasPrefix("linia2-"):
                DispatchQueue.main.async { self.delegate?.linia2InfoEvent(ev, payload: info.payload) }
            default:
                debugPrint(info)
            }
        }

        // LINIA2: обрыв и восстановление связи с сервером — звонок не завершаем (см. «Переподключение»).
        func onDisconnect(byServer: Bool, code: URLSessionWebSocketTask.CloseCode, reason: String) {
            DispatchQueue.main.async { self.delegate?.linia2SignalingDown(reason: reason) }
        }

        func onLogin(code: Int, text: String) {
            DispatchQueue.main.async { self.delegate?.linia2SignalingLoggedIn(code: code) }
        }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        self.audioOutput = self.isAudioOnlyCall ? .none : .speaker
        self.listener = InfoListener(delegateEventsTo: self)
        if callDirection == .incoming { ownsCall = true }
        Linia2CallCenter.shared.register(self)
        linia2BuildLayout()
        linia2SetupCallStatus()

        if let topic = topic {
            peerNameLabel.text = topic.pub?.fn ?? "Собеседник"
            peerNameRemoteVideoLabel.text = peerNameLabel.text
            peerAvatarImageView.set(pub: topic.pub, id: topic.name, deleted: false)
            // Гостевой звонок по ссылке — имя гостя и название ссылки.
            if Linia2GuestLinks.isGuest(topic.name), let g = Linia2GuestLinks.cachedInfo(seq: callSeqId) {
                peerNameLabel.text = g.name
                peerNameLabel.accessibilityValue = g.link.isEmpty ? "по ссылке" : "по ссылке «\(g.link)»"
            }
        }
        linia2UpdateButtons()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        linia2StartIfNeeded()
        if let w = webRTCClient.web, !closed {
            w.attach(to: view, below: remoteView)
            linia2UpdateWebLayout()
        }
        linia2UpdateRoute()
        linia2UpdateProximity()
        Linia2CallCenter.shared.refreshBanner()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        linia2UpdateWebLayout()
    }

    /// Движок WKWebView: положение своего видео — по окну localView.
    func linia2UpdateWebLayout() {
        guard let w = webRTCClient.web, !closed, let wv = w.webView, wv.superview === view else { return }
        w.setLocalRect(localView.isHidden ? nil : localView.convert(localView.bounds, to: wv))
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Свёрнут — страница движка WKWebView уходит в окно приложения (вне окна WebKit останавливает медиа).
        if !closed { webRTCClient.web?.park() }
        linia2UpdateProximity()   // свёрнут — экран не гасить
        // Свёрнут — показать плашку «Идёт звонок».
        Linia2CallCenter.shared.refreshBanner()
        // Экран звонка закрыт — нижнее меню снова видно (под модальным окном оно прячется).
        DispatchQueue.main.async { Linia2TabBarController.current?.updateBarVisibility(animated: true) }
    }

    /// Запуск звонка — один раз (экран может быть свёрнут и открыт снова).
    /// Вызывается и без показа экрана: звонок, принятый на заблокированном экране.
    func linia2StartIfNeeded() {
        guard !started, !closed else { return }
        started = true
        loadViewIfNeeded()
        // LINIA2 (1018): входящий — соединение уже поднято при показе звонка (сбор кандидатов, TURN идут с тех пор).
        var prewarmedAt: Date?
        if callDirection == .incoming, !Linia2WebCallEngine.enabled,
           let p = Linia2CallCenter.shared.takePrewarmed(topic: topic?.name ?? "", seq: callSeqId) {
            webRTCClient = p.client
            prewarmedAt = p.at
        }
        let d = Linia2CallDiag(topic: topic?.name ?? "", seq: { [weak self] in self?.callSeqId ?? 0 }, client: webRTCClient)
        diag = d
        webRTCClient.onDiagEvent = { [weak d, weak self] ev in
            d?.add(ev)
            let t = ev["type"] as? String
            if t == "first-audio" || t == "first-video-frame" {
                DispatchQueue.main.async { self?.linia2MediaArrived() }
            }
        }
        cameraManager.onFirstFrame = { [weak d] in d?.add(["type": "cam-ready"]) }
        d.stateProvider = { [weak self] in
            guard let self = self else { return [:] }
            return ["rc": self.reconnectingSince != nil ? 1 : 0, "wsDown": self.wsDown ? 1 : 0, "iceDown": self.iceDown ? 1 : 0]
        }
        let st = UIApplication.shared.applicationState
        d.start(["dir": callDirection == .outgoing ? "out" : "in", "audioOnly": isAudioOnlyCall,
                 "app": st == .active ? "active" : (st == .background ? "background" : "inactive"),
                 "mic": AVAudioSession.sharedInstance().recordPermission == .granted ? "granted" : "no",
                 "connected": Cache.tinode.isConnected, "attached": topic?.attached ?? false,
                 "rtcAudio": RTCAudioSession.sharedInstance().isAudioEnabled,
                 "ua": "iOS " + UIDevice.current.systemVersion])
        if let at = prewarmedAt {
            var ev: [String: Any] = ["type": "pc", "early": true, "prewarmAgoMs": Int(Date().timeIntervalSince(at) * 1000)]
            for (k, v) in webRTCClient.linia2PcInfo { ev[k] = v }
            d.add(ev)
        }
        // LINIA2_AUDIO (next24): события звука до появления экрана (didActivate, зависший звук) — в диагностику.
        for ev in CallManager.linia2PendingAudioEvents { d.add(ev) }
        CallManager.linia2PendingAudioEvents = []
        if CallManager.linia2AudioActive, let at = CallManager.linia2AudioActivatedAt, !d.has("audio") {
            d.add(["type": "audio", "state": "activated", "src": "callkit-early", "agoMs": Int(Date().timeIntervalSince(at) * 1000)])
        }
        // Автотест «звук не включился» (-l2-test-audio-stuck): аудиомодуль WebRTC выключен до соединения — сторож должен включить.
        if Linia2TestHook.audioStuck && !Linia2WebCallEngine.enabled {
            let rtc = RTCAudioSession.sharedInstance()
            rtc.useManualAudio = true
            rtc.isAudioEnabled = false
            d.add(["type": "uitest-audio-stuck"])
        }
        self.permissionsCheck { result in
            DispatchQueue.main.async {
                switch result {
                case .ok:
                    break
                case .micUndetermined, .micDenied:
                    // Звонок не обрываем: можно слушать; собеседник вас не слышит, пока не разрешите микрофон.
                    Cache.log.error("No permission to access microphone")
                    self.micDenied = true
                    self.linia2ShowMicCard(denied: result == .micDenied)
                case .cameraDenied:
                    // Видео без своей камеры: собеседника видно, вас — нет.
                    Cache.log.error("No permission to access camera")
                    self.cameraDenied = true
                    self.linia2PermissionHint("Нет доступа к камере — собеседник вас не видит. Разрешите доступ в Настройках iPhone.")
                }
                self.setupCaptureSessionAndStartCall()
            }
        }
    }

    /// Подсказка о доступе (звонок продолжается) с кнопкой «Настройки».
    private func linia2PermissionHint(_ text: String) {
        let hint = UIButton(type: .system)
        hint.setTitle(text + " Открыть Настройки", for: .normal)
        hint.titleLabel?.numberOfLines = 0
        hint.titleLabel?.textAlignment = .center
        hint.titleLabel?.font = L2.font(14, .medium)
        hint.setTitleColor(.white, for: .normal)
        hint.backgroundColor = L2.hex(0xB5462F, 0.92)
        hint.layer.cornerRadius = 14
        hint.contentEdgeInsets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        hint.accessibilityIdentifier = "l2.call.permissionHint"
        hint.translatesAutoresizingMaskIntoConstraints = false
        hint.addAction(UIAction { _ in
            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
        }, for: .touchUpInside)
        view.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.topAnchor.constraint(equalTo: stateLabel.bottomAnchor, constant: 14),
            hint.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            hint.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
        ])
    }

    // MARK: Кнопки

    @IBAction func didToggleSpeaker(_ sender: Any) {
        let newOutput: AVAudioSession.PortOverride = self.audioOutput == .speaker ? .none : .speaker
        Cache.log.info("User requested overridde audio output port to %d", newOutput.rawValue)
        // Выбор запоминаем сразу: если сессия ещё не активна (дозвон, CallKit), он применится в didActivate.
        self.audioOutput = newOutput
        CallManager.setOutputPort(newOutput)
        linia2UpdateRoute()
        linia2UpdateProximity()
    }

    /// Датчик приближения (у уха экран гаснет): только аудиозвонок, разговорный динамик, без камеры и наушников,
    /// экран звонка на виду. Иначе — выключен (громкая связь, видео, свёрнутый звонок, завершение).
    func linia2UpdateProximity() {
        let on = isAudioOnlyCall && started && !closed && audioOutput != .speaker && !cameraManager.isCapturing
            && isViewLoaded && view.window != nil && !Linia2CallCenter.hasExternalOutput()
        if UIDevice.current.isProximityMonitoringEnabled != on { UIDevice.current.isProximityMonitoringEnabled = on }
        linia2ProximityWanted = on
        linia2UpdateRoute()
    }

    @IBAction func didToggleMic(_ sender: Any) {
        setMuted(!isMuted)
        Cache.callManager.setMutedInSystem(isMuted)
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        // Сначала кнопка (вид и подпись), потом трек: включение/выключение трека WebRTC синхронно ждёт
        // свой поток и не должно задерживать отклик кнопки.
        linia2UpdateButtons()
        if !isHeld { webRTCClient.setAudioEnabled(!muted) } else { heldRestore?.audio = !muted }
    }

    /// «Камера»: состояние, вид и подпись кнопки меняются сразу по нажатию; запуск/остановка сессии камеры —
    /// в фоне по порядку (CameraManager.sessionQueue). Раньше кнопка выключалась до завершения startRunning/
    /// stopRunning в фоновой очереди .background — это занимало секунды, нажатие «не срабатывало».
    @IBAction func didToggleCamera(_ sender: Any) {
        if cameraManager.isCapturing {
            cameraManager.stopCapture()
            localView.isHidden = true
            webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventMuted)
        } else {
            localView.isHidden = false
            cameraManager.startCapture { [weak self] in
                // Собеседнику «видео есть» — когда камера действительно запущена (и её не выключили снова).
                DispatchQueue.main.async {
                    guard let self = self, !self.closed, self.cameraManager.isCapturing, !self.isHeld else { return }
                    self.webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventUnmuted)
                }
            }
        }
        linia2UpdateButtons()
        linia2UpdateProximity()
        linia2UpdateWebLayout()
    }

    @objc func didTapFlip() {
        cameraManager.switchCamera()
        UIView.transition(with: localView, duration: 0.3, options: .transitionFlipFromLeft, animations: nil)
    }

    /// «Чат»: свернуть экран звонка, звонок продолжается (сверху — плашка «Идёт звонок»).
    @objc func didTapBack() {
        Linia2CallCenter.shared.minimize()
    }

    @IBAction func didTapHangUp(_ sender: Any) {
        self.handleCallClose()
    }

    // MARK: Запуск

    private func setupCaptureSessionAndStartCall() {
        // LINIA2 (вариант Б): звонковый движок WKWebView — по флагу удалённого конфига features.webCallEngine.
        // Выбор движка — ДО accept/offer (сигнализация ещё не началась, переключать нечего).
        if Linia2WebCallEngine.enabled && !linia2EngineChosen {
            linia2ChooseEngine { [weak self] in self?.setupCaptureSessionAndStartCall() }
            return
        }
        cameraManager.web = webRTCClient.web
        Linia2TestProbe.callEngine = webRTCClient.isWebEngine ? 2 : 1
        l2PipV2 = Linia2PiPVideo.enabled && !webRTCClient.isWebEngine
        if l2PipV2 && !isAudioOnlyCall {
            cameraManager.multitaskingWanted = true
            cameraManager.onInterruption = { [weak self] on, why in self?.l2CameraInterruption(on, why) }
        }
        cameraManager.setupCamera()
        if cameraManager.multitaskingWanted {
            diag?.add(["type": "cam-bg", "multitasking": cameraManager.multitaskingEnabled ? 1 : 0])
        }
        if !self.isAudioOnlyCall && !cameraDenied {
            cameraManager.startCapture()
        }
        setupViews()

        routeChangeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil, using: handleRouteChange)

        webRTCClient.delegate = self
        cameraManager.delegate = self
        Cache.tinode.addListener(self.listener)
        linia2StartPathMonitor()
        // Prevent screen from dimming/going to sleep.
        UIApplication.shared.isIdleTimerDisabled = true
        // LINIA2: аудиозвонок у уха — экран гаснет (датчик приближения).
        linia2UpdateProximity()

        if let topic = self.topic {
            if !topic.attached {
                topic.subscribe().then(
                    onSuccess: { [weak self] msg in
                        if let ctrl = msg?.ctrl, ctrl.code < 300 {
                            self?.handleCallInvite()
                        } else {
                            self?.handleCallClose()
                        }
                        return nil
                    },
                    onFailure: { [weak self] err in
                        self?.handleCallClose()
                        return nil
                    })
            } else {
                self.handleCallInvite()
            }
        } else {
            self.handleCallClose()
        }
    }

    private func checkMicPermissions(completion: @escaping ((Bool) -> Void)) {
        // Системный запрос доступа делает приложение неактивным — без этого экран PIN закрывал звонок.
        if AVAudioSession.sharedInstance().recordPermission == .undetermined { Linia2AppLock.shared.expectSystemPrompt(8) }
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            completion(granted)
        }
    }

    private func checkCameraPermissions(completion: @escaping ((Bool) -> Void)) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            completion(true)  // success
        case .notDetermined:
            Linia2AppLock.shared.expectSystemPrompt(8)
            AVCaptureDevice.requestAccess(for: .video) { granted in
                completion(granted)
            }
        case .denied, .restricted:
            fallthrough
        @unknown default:
            completion(false)  // failure
        }
    }

    private enum PermissionsCheckResult {
        case ok
        case micUndetermined
        case micDenied
        case cameraDenied
    }

    private func permissionsCheck(completion: @escaping (PermissionsCheckResult) -> Void) {
        // LINIA2: разрешение уже есть — не спрашиваем; не спрашивали — свой экран «Разрешить микрофон»;
        // запрещено — инструкция «Настройки → Линия 2.0 → Микрофон».
        let mic = AVAudioSession.sharedInstance().recordPermission
        let micResult: PermissionsCheckResult = mic == .granted ? .ok : (mic == .undetermined ? .micUndetermined : .micDenied)
        if self.isAudioOnlyCall {
            completion(micResult)
            return
        }
        self.checkCameraPermissions { success in
            if micResult != .ok {
                if !success { self.cameraDenied = true }
                completion(micResult)
            } else {
                completion(success ? .ok : .cameraDenied)
            }
        }
    }

    // MARK: LINIA2: доступ к микрофону во время звонка

    private static let kMicCardTag = 0x4C324D43
    private static let kMicPillTag = 0x4C324D50

    /// Карточка: «Разрешить микрофон» (не спрашивали) или «Открыть настройки» / «Проверить снова» (запрещено).
    func linia2ShowMicCard(denied: Bool) {
        view.viewWithTag(Self.kMicCardTag)?.removeFromSuperview()
        linia2ShowMicPill()
        let card = UIView()
        card.tag = Self.kMicCardTag
        card.backgroundColor = L2.hex(0x1B2133, 0.97)
        card.layer.cornerRadius = 20
        card.accessibilityIdentifier = "l2.call.micCard"
        let icon = UIImageView(image: L2.symbol(denied ? "mic.slash.fill" : "mic.fill", 30, .semibold))
        icon.tintColor = denied ? L2.danger : L2.accent
        icon.contentMode = .center
        let title = UILabel()
        title.numberOfLines = 0
        title.textAlignment = .center
        title.font = L2.font(17, .semibold)
        title.textColor = .white
        title.text = denied ? L2T("l2.call.micDeniedTitle", "Доступ к микрофону запрещён")
                            : L2T("l2.call.micAsk", "Разрешите доступ к микрофону, чтобы собеседник вас слышал")
        let text = UILabel()
        text.numberOfLines = 0
        text.textAlignment = .center
        text.font = L2.font(15)
        text.textColor = UIColor.white.withAlphaComponent(0.75)
        text.text = denied ? L2T("l2.call.micDeniedText", "Откройте Настройки → Линия 2.0 → Микрофон и включите доступ.") : nil
        text.isHidden = !denied
        var buttons: [UIView] = []
        if denied {
            let open = L2Button(L2T("l2.call.openSettings", "Открыть настройки"))
            open.accessibilityIdentifier = "l2.call.micSettings"
            open.addAction(UIAction { _ in
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }, for: .touchUpInside)
            let check = L2Button(L2T("l2.call.checkAgain", "Проверить снова"), kind: .secondary)
            check.accessibilityIdentifier = "l2.call.micCheck"
            check.addAction(UIAction { [weak self] _ in self?.linia2RecheckMic(toast: true) }, for: .touchUpInside)
            buttons = [open, check]
        } else {
            let allow = L2Button(L2T("l2.call.micAllow", "Разрешить микрофон"), symbol: "mic.fill")
            allow.accessibilityIdentifier = "l2.call.micAllow"
            allow.addAction(UIAction { [weak self] _ in
                Linia2AppLock.shared.expectSystemPrompt(8)
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        if granted { self?.linia2MicGranted() } else { self?.linia2ShowMicCard(denied: true) }
                    }
                }
            }, for: .touchUpInside)
            buttons = [allow]
        }
        let listen = UIButton(type: .system)
        listen.setTitle(L2T("l2.call.listenOnly", "Только слушать"), for: .normal)
        listen.setTitleColor(UIColor.white.withAlphaComponent(0.8), for: .normal)
        listen.titleLabel?.font = L2.font(15, .medium)
        listen.accessibilityIdentifier = "l2.call.micListen"
        listen.addAction(UIAction { [weak card] _ in card?.removeFromSuperview() }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [icon, title, text] + buttons + [listen])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -20),
            card.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
        ])
        if denied && !linia2MicObserver {
            linia2MicObserver = true
            observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.linia2RecheckMic(toast: false)
            })
        }
    }

    /// Плашка «Вас не слышно — разрешите микрофон» (нажатие — снова карточка).
    private func linia2ShowMicPill() {
        guard view.viewWithTag(Self.kMicPillTag) == nil else { return }
        let pill = UIButton(type: .system)
        pill.tag = Self.kMicPillTag
        pill.setTitle("🎙 " + L2T("l2.call.micPill", "Вас не слышно — разрешите микрофон"), for: .normal)
        pill.titleLabel?.numberOfLines = 0
        pill.titleLabel?.textAlignment = .center
        pill.titleLabel?.font = L2.font(14, .medium)
        pill.setTitleColor(.white, for: .normal)
        pill.backgroundColor = L2.hex(0xB5462F, 0.92)
        pill.layer.cornerRadius = 14
        pill.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        pill.accessibilityIdentifier = "l2.call.micPill"
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addAction(UIAction { [weak self] _ in
            self?.linia2ShowMicCard(denied: AVAudioSession.sharedInstance().recordPermission == .denied)
        }, for: .touchUpInside)
        view.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: stateLabel.bottomAnchor, constant: 14),
            pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pill.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
        ])
    }

    private func linia2RecheckMic(toast: Bool) {
        guard micDenied, !closed else { return }
        if AVAudioSession.sharedInstance().recordPermission == .granted {
            linia2MicGranted()
        } else if toast {
            UiUtils.showToast(message: L2T("l2.call.micStillDenied", "Доступа к микрофону всё ещё нет"), level: .info)
        }
    }

    /// Разрешили посреди звонка: включить запись звука.
    private func linia2MicGranted() {
        micDenied = false
        view.viewWithTag(Self.kMicCardTag)?.removeFromSuperview()
        view.viewWithTag(Self.kMicPillTag)?.removeFromSuperview()
        if CallManager.linia2WebAudio {
            try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
            CallManager.setOutputPort(self.audioOutput)
            webRTCClient.web?.call("audioResume", ["reason": "mic-granted"])
        } else { CallManager.audioSessionChange { s in
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
            if s.useManualAudio && s.isAudioEnabled {
                s.isAudioEnabled = false   // перезапуск аудиомодуля WebRTC — теперь с микрофоном
                s.isAudioEnabled = true
            }
            try? s.overrideOutputAudioPort(self.audioOutput)
        } }
        if !isHeld { webRTCClient.setAudioEnabled(!isMuted) }
        linia2UpdateButtons()
    }

    @objc func handleRouteChange(notification: Notification) {
        guard let info = notification.userInfo,
            let value = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
            let reason = AVAudioSession.RouteChangeReason(rawValue: value) else { return }

        switch reason {
        case .categoryChange, .oldDeviceUnavailable:
            // Наушники отключили / категория сменилась — вернуть выбранный выход (динамик или трубка).
            if !Linia2CallCenter.hasExternalOutput() {
                Cache.log.info("Audio route change: restoring audio output to %d", self.audioOutput.rawValue)
                CallManager.setOutputPort(self.audioOutput)
            }
        case .newDeviceAvailable:
            // Подключили AirPods / гарнитуру — звук идёт в них (как на iPhone), динамик выключается.
            self.audioOutput = .none
        default:
            Cache.log.debug("CallVC - audio route change: other - %@, reason: %d", value.description, reason.rawValue)
        }
        DispatchQueue.main.async {
            self.linia2UpdateRoute()
            self.linia2UpdateProximity()
        }
    }

    func setupViews() {
        #if arch(arm64)
            // Using metal (arm64 only)
            let localRenderer = RTCMTLVideoView(frame: self.localView.frame)
            let remoteRenderer = RTCMTLVideoView(frame: self.remoteView.frame)
            localRenderer.videoContentMode = .scaleAspectFill
            remoteRenderer.videoContentMode = .scaleAspectFill
        #else
            // Using OpenGLES for the rest
            let localRenderer = RTCEAGLVideoView(frame: self.localView.frame)
            let remoteRenderer = RTCEAGLVideoView(frame: self.remoteView.frame)
        #endif

        webRTCClient.setup()
        webRTCClient.setupLocalRenderer(localRenderer)
        if let w = webRTCClient.web {
            // Видео собеседника и своё окошко рисует страница (под затемнением и кнопками); нативные окна — пустые.
            localView.backgroundColor = .clear
            w.attach(to: view, below: remoteView)
            linia2UpdateWebLayout()
        }

        self.embedView(localRenderer, into: localView)
        self.embedView(remoteRenderer, into: remoteView)

        self.remoteRenderer = remoteRenderer
        if self.isAudioOnlyCall {
            remoteView.isHidden = true
            peerNameRemoteVideoLabel.isHidden = true
        localView.isHidden = isAudioOnlyCall
            localView.isHidden = true
        }
    }

    func stopMedia() {
        // Allow screen dimming/going to sleep.
        UIApplication.shared.isIdleTimerDisabled = false
        UIDevice.current.isProximityMonitoringEnabled = false
        linia2ProximityWanted = false

        if #available(iOS 15.0, *), let pip = self.pip as? Linia2CallPiP {
            webRTCClient.removeRemoteRenderer(pip.renderer)
            pip.stop()
        }
        l2StopPipV2()
        l2BgCamTimer?.invalidate()
        l2BgCamTimer = nil
        self.pip = nil
        self.webRTCClient.disconnect()
        cameraManager.stopCapture()
        if let observer = self.routeChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            self.routeChangeObserver = nil
        }
    }

    /// Завершить звонок и закрыть экран (в том числе свёрнутый). Повторные вызовы игнорируются.
    /// LINIA2: всё локально и мгновенно — сигнал «hang-up» серверу уходит первым (без ожидания ответа),
    /// экран закрывается без анимации, звук выключается, CallKit завершается, pc.close() — в фоне.
    /// `remoteEnded` — завершила другая сторона: серверу ничего не шлём, CallKit — reportCall(.remoteEnded).
    func handleCallClose(remoteEnded: Bool = false) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.handleCallClose(remoteEnded: remoteEnded) }
            return
        }
        guard !closed else { return }
        closed = true
        let closeStarted = Date()
        // 1. Сигнал собеседнику — сразу (note по веб-сокету, ответа не ждём).
        if ownsCall && !remoteEnded && self.callSeqId > 0 {
            self.topic?.videoCall(event: "hang-up", seq: self.callSeqId)
            if !l2ConnectFailed {
                // Через call-sig — после закрытия экрана (Tinode hang-up уже ушёл; закрытие не ждёт JSON/URLSession).
                let seqNow = self.callSeqId
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, let c = self.l2sigClient, seqNow > 0 else { return }
                    c.seq = seqNow
                    c.send(kind: "hangup", id: Linia2CallSigLogic.newId("hangup"), payload: ["reason": "local"])
                }
            }
        }
        l2SigSummary()
        // 2. Микрофон/камера — выключить сейчас же.
        webRTCClient.linia2MuteAllForClose()
        let rtc = RTCAudioSession.sharedInstance()
        if !CallManager.linia2WebAudio && rtc.useManualAudio && rtc.isAudioEnabled { rtc.isAudioEnabled = false }
        // 3. Экран — закрыть немедленно (без анимации).
        Linia2CallCenter.shared.callDidEnd(self)
        if let presenter = self.presentingViewController {
            // Через presenter — закрывается и экран звонка, и то, что поверх него (алерт, меню выхода звука).
            presenter.dismiss(animated: false)
        } else if let nav = self.navigationController {
            nav.popViewController(animated: false)
        }
        Linia2TestProbe.lastHangupCloseMs = Int(Date().timeIntervalSince(closeStarted) * 1000)
        diag?.add(["type": "close", "ms": Linia2TestProbe.lastHangupCloseMs, "remote": remoteEnded ? 1 : 0])
        diag?.end(connectionLost ? "connection-lost" : (connectedAt != nil ? "connected" : "not-connected"))
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        playSoundEffect(nil)
        uiTimer?.invalidate()
        uiTimer = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()

        if ownsCall {
            // 4. CallKit: наш отбой — CXEndCallAction (fulfill сразу); отбой собеседника — reportCall(.remoteEnded).
            if remoteEnded, let name = self.topic?.name {
                Cache.callManager.endCallInProgressRemotely(topic: name, why: "vc-remote")
            }
            // Запасной путь (или наш отбой): звонок не должен остаться «идущим».
            Cache.callManager.completeCallInProgress(reportToSystem: true, reportToPeer: false)
        }
        self.callSeqId = -1
        Cache.tinode.removeListener(self.listener)
        // 5. Медиа: остановка захвата, pc.close() — в фоне (WebRTCClient.disconnect).
        stopMedia()
    }

    func handleCallInvite() {
        switch self.callDirection {
        case .outgoing:
            guard Cache.callManager.registerOutgoingCall(onTopic: self.topic!.name, isAudioOnly: self.isAudioOnlyCall, peerName: self.topic?.pub?.fn) else {
                UiUtils.showToast(message: "Уже идёт другой звонок")
                self.handleCallClose()
                return
            }
            ownsCall = true
            // LINIA2 (1025): гудки — по «ringing» (вызов дошёл до собеседника), не сразу.
            if !Linia2CallFlags.ringbackOnDelivery { linia2StartRingback() }
            // LINIA2 (1018): соединение — сразу, во время гудков: сбор кандидатов и выделение TURN (iceCandidatePoolSize)
            // идут до ответа; по «accepted» — только offer (раньше pc и TURN создавались после ответа, +0,5–1,5 с).
            // offer до ответа не уходит (canSendOffer). Не вышло — создастся по «accepted», как раньше.
            if !self.webRTCClient.isWebEngine && !self.webRTCClient.createPeerConnection(withDataChannel: true, early: true) {
                Cache.log.error("CallVC.handleCallInvite - early createPeerConnection (outgoing) failed, will retry on accept")
            }
            // LINIA2 (next24, 1.3): на сотовой сети сигнализация звонка — через lp-h3 (сервер привязывает звонок к сессии,
            // с которой ушёл invite); без переключения — сразу, как раньше.
            Linia2CallSignaling.begin(topic: self.topic?.name ?? "") { [weak self] in
                guard let self = self, !self.closed else { return }
                self.linia2SendInvite()
            }
        case .incoming:
            linia2HandleIncomingInvite()
        case .none:
            Cache.log.error("CallVC - Invalid call direction in handleCallInvite()")
        }
    }

    /// Приглашение собеседнику (исходящий звонок).
    private func linia2SendInvite() {
            // Автотест next30: «486 busy here» на приглашение (встречного входящего нет) — экран не должен висеть.
            if Linia2TestHook.inviteBusy {
                // 6 с — чтобы автотест успел увидеть экран звонка (разрешение микрофона и т. п.) до «занят».
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.l2InviteFailed(code: 486, err: nil) }
                return
            }
            // next30 (callGlareMerge): сервер не ответил на приглашение за 20 с (публикация «повисла») — не держать
            // «Соединение с сервером…» бесконечно: понятный текст и закрытие экрана.
            if Linia2CallFlags.glareMerge {
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                    guard let self = self, !self.closed, self.callSeqId <= 0, self.l2InviteFailText == nil else { return }
                    self.diag?.add(["type": "invite-timeout", "auth": Cache.tinode.isConnectionAuthenticated ? 1 : 0])
                    L2Log.event("l2_call_invite_failed", ["code": -1])
                    self.l2ShowInviteFailed("Не удалось позвонить: сервер не ответил")
                }
            }
            // Send out a call invitation to the peer.
            self.topic?.publish(content: Drafty.videoCall(),
                                withExtraHeaders:["webrtc": .string(MsgServerData.WebRTC.kStarted.rawValue),
                                                  "aonly": .bool(self.isAudioOnlyCall)]).then(onSuccess: { msg in
                guard let ctrl = msg?.ctrl else { return nil }
                if ctrl.code < 300, let seq = ctrl.getIntParam(for: "seq"), seq > 0 {
                    // next30 (callGlareMerge): ответ сервера пришёл после того, как экран уже закрыт (ожидание
                    // приглашения истекло) — звонок на сервере есть, а нас нет: сразу отбой, чтобы у собеседника не звонило.
                    if Linia2CallFlags.glareMerge && self.closed {
                        self.topic?.videoCall(event: "hang-up", seq: seq)
                        return nil
                    }
                    // All good. Register the call.
                    self.callSeqId = seq
                    Cache.callManager.updateOutgoingCall(withNewSeqId: seq)
                    DispatchQueue.main.async { self.diag?.add(["type": "invite-acked", "seq": seq]); self.stateLabel.text = self.linia2ScreenStatusText }
                    return nil
                }
                if Linia2CallFlags.glareMerge, let code = msg?.ctrl?.code {
                    DispatchQueue.main.async { self.l2InviteFailed(code: code, err: nil) }
                    return nil
                }
                self.handleCallClose()
                return nil
            },
            onFailure: { [weak self] err in
                // next30 (callGlareMerge): «Ошибка выполнения: busy here (486)» и вечное «Соединение с сервером…» — больше нет.
                guard Linia2CallFlags.glareMerge, let self = self else { return UiUtils.ToastFailureHandler(err: err) }
                var code = 0
                if case TinodeError.serverResponseError(let c, _, _) = err { code = c }
                DispatchQueue.main.async { self.l2InviteFailed(code: code, err: err) }
                return nil
            })
    }

    /// Ответ на входящий: соединение заранее, затем accept.
    private func linia2HandleIncomingInvite() {
            // LINIA2: соединение (ICE-серверы, микрофон) готовим ДО «accept» — offer собеседника приходит
            // через доли секунды и обрабатывается сразу (раньше pc и TURN создавались только по приходу offer).
            if !self.webRTCClient.createPeerConnection(withDataChannel: false) {
                Cache.log.error("CallVC.handleCallInvite - early createPeerConnection failed, will retry on offer")
            }
            // The callee (we) has accepted the call. Notify the caller.
            diag?.add(["type": "accept-sent"])
            self.topic?.videoCall(event: "accept", seq: self.callSeqId)
            // LINIA2 (1025): accept — и через call-sig; offer сразу читаем с сервера (вдруг он уже там).
            l2ConnectStart = Date()
            l2SendSig(kind: "accept", id: Linia2CallSigLogic.newId("accept"), payload: .dict(["sess": .string(diag?.sid ?? "")]), remember: false)
            if Linia2CallSig.fetchOnAccept { l2sig?.fetch(minInterval: 0) }
            // LINIA2_AUDIO (next24): через 2 с после ответа — есть ли звук (сессия CallKit, аудиомодуль WebRTC).
            linia2ArmAudioWatchdog(after: 2, trigger: "answer")
            if !self.isAudioOnlyCall {
                DispatchQueue.main.async {
                    self.linia2SetAvatarVisible(false)
                }
            }
    }

    private func playSoundEffect(_ effect: String?, loop: Bool = false) {
        audioPlayer?.stop()

        guard let effect = effect else {
            return
        }

        guard let path = Bundle.main.path(forResource: "\(effect).m4a", ofType: nil) else { return }
        let url = URL(fileURLWithPath: path)

        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.numberOfLoops = loop ? -1 : 0
            audioPlayer?.volume = 1
            audioPlayer?.prepareToPlay()
            audioPlayer?.play()
        } catch {
            Cache.log.error("CallVC - Unable to play sound effect '%@': %@", effect, error.localizedDescription)
        }
    }

    private func dialingAnimation(on: Bool) {
        if on {
            self.addDialingRipple(offset: 10, opacity: 0.4)
            self.addDialingRipple(offset: 30, opacity: 0.2)
            self.addDialingRipple(offset: 60, opacity: 0.1)
        } else {
            self.dialingAnimationContainer.layer.sublayers = nil
        }
    }

    private func addDialingRipple(offset: CGFloat, opacity: Float) {
        let diameter: CGFloat = dialingAnimationContainer.bounds.width
        guard diameter > 0 else { return }

        let layerRipple = CAShapeLayer()
        layerRipple.frame = dialingAnimationContainer.bounds
        layerRipple.path = UIBezierPath(ovalIn: CGRect(origin: .zero, size: dialingAnimationContainer.frame.size)).cgPath
        layerRipple.fillColor = Constants.kDialingAnimationColor
        layerRipple.opacity = opacity

        dialingAnimationContainer.layer.addSublayer(layerRipple)

        let animation = CABasicAnimation(keyPath: "transform.scale")
        animation.duration = Constants.kDialingAnimationDuration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.repeatCount = .infinity
        animation.fromValue = 1.0
        animation.toValue = (diameter + offset) / diameter

        layerRipple.add(animation, forKey: nil)
    }
}

extension CallViewController {
    func embedView(_ addingView: UIView, into containerView: UIView) {
        addingView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addingView.frame = containerView.bounds
        containerView.addSubview(addingView)
        containerView.layoutIfNeeded()
    }
}

extension CallViewController: CameraCaptureDelegate {
    func captureVideoOutput(sampleBuffer: CMSampleBuffer) {
        if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            let rtcpixelBuffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
            let timeStampNs: Int64 = Int64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * 1000000000)
            let videoFrame = RTCVideoFrame(buffer: rtcpixelBuffer, rotation: RTCVideoRotation._0, timeStampNs: timeStampNs)

            webRTCClient.didCaptureLocalFrame(videoFrame)
        }
    }
}

extension CallViewController: WebRTCClientDelegate {
    func sendOffer(withDescription sdp: RTCSessionDescription) {
        if l2MediaOK { Linia2TestProbe.callRenegoAfterMedia += 1 }
        webRTCClient.diagLocalUfrag = WebRTCClient.ufrag4(sdp.sdp)
        diag?.add(["type": "offer-sent", "seq": self.callSeqId, "ufrag": WebRTCClient.ufrag4(sdp.sdp)])
        var payload = sdp.serialize()
        // LINIA2 (next24): ICE restart со сменой ступени лестницы — собеседнику (iOS) та же ступень (веб поле игнорирует).
        if let st = webRTCClient.linia2StageForOffer, case .dict(var d)? = payload {
            d["l2stage"] = .string(st.rawValue)
            payload = .dict(d)
            webRTCClient.linia2StageForOffer = nil
        }
        // LINIA2 (1025): один id для Tinode-копии (l2id) и call-sig.
        let id = Linia2CallSigLogic.newId("offer")
        if case .dict(var d)? = payload { d["l2id"] = .string(id); payload = .dict(d) }
        if Linia2TestHook.dropTinodeOffer && !l2DroppedTinodeOffer {
            // Автотест «offer потерялся в Tinode»: первый offer — только через call-sig.
            l2DroppedTinodeOffer = true
            diag?.add(["type": "uitest-drop-offer", "dir": "out"])
        } else {
            self.topic?.videoCall(event: "offer", seq: self.callSeqId, payload: payload)
        }
        l2SendSig(kind: "offer", id: id, payload: payload, remember: true)
    }

    func sendAnswer(withDescription sdp: RTCSessionDescription) {
        webRTCClient.diagLocalUfrag = WebRTCClient.ufrag4(sdp.sdp)
        diag?.add(["type": "answer-sent", "seq": self.callSeqId, "ufrag": WebRTCClient.ufrag4(sdp.sdp)])
        var payload = sdp.serialize()
        let id = Linia2CallSigLogic.newId("answer")
        if case .dict(var d)? = payload { d["l2id"] = .string(id); payload = .dict(d) }
        self.topic?.videoCall(event: "answer", seq: self.callSeqId, payload: payload)
        l2SendSig(kind: "answer", id: id, payload: payload, remember: true)
    }

    func sendIceCandidate(_ candidate: RTCIceCandidate) {
        webRTCClient.diagNoteLocalSent(candidate, sent: self.topic != nil && self.callSeqId > 0)
        var payload = candidate.serialize()
        let id = Linia2CallSigLogic.newId("cand")
        if case .dict(var d)? = payload { d["l2id"] = .string(id); payload = .dict(d) }
        self.topic?.videoCall(event: "ice-candidate", seq: self.callSeqId, payload: payload)
        l2SendSig(kind: "cand", id: id, payload: payload, remember: false)
    }

    func closeCall() {
        self.handleCallClose()
    }

    func handleRemoteStream(_ client: WebRTCClient, receivedStream stream: RTCMediaStream) {
        DispatchQueue.main.async {
            guard let renderer = self.remoteRenderer, !self.closed else { return }
            client.setupRemoteRenderer(renderer, withTrack: stream.videoTracks.first)
            if !self.isAudioOnlyCall {
                self.linia2SetupPiP()
            }
        }
    }

    func canSendOffer() -> Bool {
        // LINIA2 (1018): соединение звонящего создаётся во время гудков — offer только после ответа.
        if self.callDirection == .outgoing { return self.linia2Accepted }
        return self.callDirection != .incoming || self.callInitialSetupComplete
    }

    var linia2IsCaller: Bool { callDirection == .outgoing }

    func enableMediaControls() {
        DispatchQueue.main.async {
            self.micToggleButton.isEnabled = true
            self.videoToggleButton.isEnabled = true
            self.speakerToggleButton.isEnabled = true
            self.linia2UpdateButtons()
        }
    }

    func markConnectionSetupComplete() {
        // LINIA2: вызывается из signaling-потока WebRTC — флаг экрана меняем только на главном.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.markConnectionSetupComplete() }
            return
        }
        self.callInitialSetupComplete = true
        self.webRTCClient.drainIceCandidatesCache()
    }

    func toggleRemoteVideo(remoteLive: Bool) {
        DispatchQueue.main.async {
            self.remoteVideoLive = remoteLive
            if let w = self.webRTCClient.web {
                w.call("setRemoteVisible", remoteLive)
                self.remoteView.isHidden = true
                self.linia2SetAvatarVisible(!remoteLive)
                return
            }
            self.remoteView.isHidden = !remoteLive
            self.linia2SetAvatarVisible(!remoteLive)
            if #available(iOS 15.0, *), let p = self.pip as? Linia2CallPiPVideo { p.setRemoteLive(remoteLive) }
        }
    }

    func linia2IceStateChanged(_ state: RTCIceConnectionState) {
        guard started, !closed, !connectionLost else { return }
        switch state {
        case .connected, .completed:
            iceDisconnectedAt = nil
            linia2NoteWebSwitchConnected()
            if iceDown { linia2CheckIceRecovered(reason: "ice-connected") }
        case .disconnected:
            guard linia2WasConnected else { return }
            // WebRTC часто сам восстанавливается за 1–2 с; дольше — «Переподключение…» и ICE restart.
            iceDisconnectedAt = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self = self, !self.closed, let d = self.iceDisconnectedAt, Date().timeIntervalSince(d) >= 1.9 else { return }
                self.needIceRestart = true
                self.linia2SetLinkState(ice: true, reason: "ice-disconnected")
                self.linia2MaybeRestartIce()
            }
        case .failed:
            guard linia2WasConnected else { return }
            needIceRestart = true
            iceRestartPending = false
            linia2SetLinkState(ice: true, reason: "ice-failed")
            linia2MaybeRestartIce()
        default:
            break
        }
    }

    func linia2NegotiationDone(remoteOffer: Bool) {
        guard !closed else { return }
        if remoteOffer {
            // Собеседник сам сделал ICE restart — наш больше не нужен.
            needIceRestart = false
        }
        if iceRestartPending || remoteOffer { diag?.add(["type": "ice-restart", "state": remoteOffer ? "answered" : "answer-applied"]) }
        iceRestartPending = false
        // Проверить чуть позже: после смены ufrag ICE может на мгновение уйти в checking.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.linia2CheckIceRecovered(reason: "ice-restarted") }
    }

    func linia2NegotiationFailed(_ stage: String) {
        guard !closed, !connectionLost else { return }
        diag?.add(["type": "error", "where": stage])
        iceRestartPending = false
        needIceRestart = true
        if reconnectingSince == nil { linia2SetLinkState(ice: true, reason: "negotiation-failed") }
    }
}

extension CallViewController: TinodeVideoCallDelegate {
    func eventMatchesCallInProgress(info: MsgServerInfo) -> Bool {
        // Make sure it's a "call" info message on the topic & seq of the present call.
        return info.what == "call" && info.topic == self.topic?.name && info.seq == self.callSeqId
    }

    func handleAcceptedMsg() {
        assert(Thread.isMainThread)
        // LINIA2 (1025): вызов уже принят (accept пришёл раньше через call-sig) — это копия того же accept.
        // Повторный accept собеседника (после переподключения) приходит только через call-sig — см. l2HandleSrv.
        if linia2Accepted { return }
        if l2ConnectStart == nil { l2ConnectStart = Date() }
        if linia2RingbackWanted, let t0 = linia2RingbackStarted {
            diag?.add(["type": "ringback", "state": "stop", "ms": Int(Date().timeIntervalSince(t0) * 1000),
                       "played": Int((audioPlayer?.currentTime ?? 0) * 1000), "audio": CallManager.linia2AudioActive ? 1 : 0])
        }
        linia2RingbackWanted = false
        self.playSoundEffect(nil)

        // Stop animation, hide peer name & avatar.
        self.dialingAnimation(on: false)
        if !self.isAudioOnlyCall {
            self.linia2SetAvatarVisible(false)
        }
        guard !closed else { return }
        linia2Accepted = true
        linia2Ringing = false
        diag?.add(["type": "accepted"])
        // LINIA2_AUDIO (next24): через 2 с после «accepted» — есть ли звук.
        linia2ArmAudioWatchdog(after: 2, trigger: "accepted")
        stateLabel.text = linia2ScreenStatusText
        // The callee has informed us (the caller) of the call acceptance.
        guard self.webRTCClient.createPeerConnection(withDataChannel: true) else {
            Cache.log.error("CallVC.handleAcceptedMsg - createPeerConnection failed")
            diag?.add(["type": "error", "where": "createPeerConnection"])
            self.handleCallClose()
            return
        }
        // LINIA2: offer — сразу, не полагаясь на negotiationneeded (см. WebRTCClient.createPeerConnection).
        self.webRTCClient.makeInitialOffer()
    }

    func handleOfferMsg(with payload: JSONValue?) {
        assert(Thread.isMainThread)
        guard case let .dict(offer) = payload, let desc = RTCSessionDescription.deserialize(from: offer) else {
            Cache.log.error("CallVC.handleOfferMsg - invalid offer payload")
            self.handleCallClose()
            return
        }
        guard !closed, !l2ConnectFailed else { return }
        guard l2Gate("offer", payload) else { return }
        l2OfferReceived = true
        // LINIA2 (1025): тот же offer (тот же sdp), уже применённый, — просто переслать прежний answer.
        // next30 (callNoMidCallRenego): «тот же» — и без учёта строки o= (версия сессии), ICE restart не делаем.
        if desc.sdp == l2LastRemoteOfferSdp
            || (Linia2CallFlags.noMidCallRenego && l2LastRemoteOfferSdp.map { Linia2CallSigLogic.sameOffer($0, desc.sdp) } == true) {
            diag?.add(["type": "offer-dup", "ufrag": WebRTCClient.ufrag4(desc.sdp)])
            l2ResendAnswer()
            return
        }
        if l2MediaOK { Linia2TestProbe.callRenegoAfterMedia += 1 }
        l2LastRemoteOfferSdp = desc.sdp
        l2NoteRemoteUfrag(desc.sdp)
        webRTCClient.diagRemoteUfrag = WebRTCClient.ufrag4(desc.sdp)
        diag?.add(["type": "offer", "ufrag": WebRTCClient.ufrag4(desc.sdp), "via": l2ViaSrv ? "srv" : "tinode"])
        let peerStage = offer["l2stage"]?.asString().flatMap { Linia2IceStage(rawValue: $0) }
        // Data channel should be created by the peer. Not creating one.
        // LINIA2: обычно соединение уже создано при «Принять» (handleCallInvite) — тогда ответ мгновенный.
        guard self.webRTCClient.createPeerConnection(withDataChannel: false) else {
            Cache.log.error("CallVC.handleOfferMsg - createPeerConnection failed")
            self.handleCallClose()
            return
        }
        // LINIA2 (next24): собеседник перешёл на другую ступень лестницы — та же у нас до ответа (обе стороны через неё).
        if let st = peerStage { self.webRTCClient.linia2ApplyStage(st, reason: "peer") }
        self.webRTCClient.handleRemoteOfferDescription(desc)
    }

    func handleAnswerMsg(with payload: JSONValue?) {
        assert(Thread.isMainThread)
        guard case let .dict(answer) = payload, let desc = RTCSessionDescription.deserialize(from: answer) else {
            Cache.log.error("CallVC.handleAnswerMsg - invalid answer payload")
            self.handleCallClose()
            return
        }
        guard !closed, !l2ConnectFailed, l2Gate("answer", payload) else { return }
        // LINIA2 (1025): тот же answer повторно (собеседник переслал его на наш повторный offer) — уже применён.
        if desc.sdp == l2LastRemoteAnswerSdp { return }
        l2LastRemoteAnswerSdp = desc.sdp
        l2NoteRemoteUfrag(desc.sdp)
        webRTCClient.diagRemoteUfrag = WebRTCClient.ufrag4(desc.sdp)
        diag?.add(["type": "answer", "ufrag": WebRTCClient.ufrag4(desc.sdp), "via": l2ViaSrv ? "srv" : "tinode"])
        self.webRTCClient.handleRemoteAnswerDescription(desc)
    }

    func handleIceCandidateMsg(with payload: JSONValue?) {
        assert(Thread.isMainThread)
        guard case let .dict(iceDict) = payload, let candidate = RTCIceCandidate.deserialize(from: iceDict) else {
            Cache.log.error("CallVC.handleIceCandidateMsg - invalid ICE candidate payload")
            self.handleCallClose()
            return
        }
        guard !closed, !l2ConnectFailed, l2Gate("cand", payload) else { return }
        // LINIA2 (1025): кандидат прошлого ICE (ufrag прежнего описания собеседника) — отбросить.
        if Linia2CallSigLogic.isStaleCandidate(ufrag: Linia2CallSigLogic.candidateUfrag(iceDict), current: l2RemoteUfrag,
                                               previous: l2OldRemoteUfrags) {
            l2SigStats["cand_stale", default: 0] += 1
            return
        }
        self.webRTCClient.diagCountRemote(candidate)
        self.webRTCClient.handleRemoteIceCandidate(candidate, saveInCache: !self.callInitialSetupComplete)
    }

    func handleRemoteHangup() {
        assert(Thread.isMainThread)
        guard !closed else { return }
        if l2ConnectFailed { return }   // экран «Не удалось соединиться» уже показан — закроет пользователь
        // LINIA2 (1025): собеседник не дождался медиа (hangup no-media / его 15 с истекли) — то же «Не удалось соединиться».
        if Linia2CallFlags.timerOnMedia, !l2MediaOK, let st = l2ConnectStart,
           l2PeerNoMedia || Date().timeIntervalSince(st) >= Linia2CallFlags.connectFailSeconds - 4 {
            l2ConnectFail(remote: true)
            return
        }
        self.playSoundEffect("call-end")
        self.handleCallClose(remoteEnded: true)
    }

    func handleRinging() {
        assert(Thread.isMainThread)
        guard !closed, !linia2Accepted else { return }
        let first = !linia2Ringing
        linia2Ringing = true
        if first { diag?.add(["type": "ringing", "video": !isAudioOnlyCall]) }
        // LINIA2 (1025): гудки — только когда вызов дошёл до собеседника (ringing).
        if first && Linia2CallFlags.ringbackOnDelivery && linia2RingbackStarted == nil {
            stateLabel.text = linia2ScreenStatusText
            linia2StartRingback()
        }
        self.dialingAnimation(on: true)
        // LINIA2_RINGBACK: гудки уже идут с начала вызова — не перезапускать (был слышен обрыв гудка).
        linia2RingbackWanted = true
        if audioPlayer?.isPlaying != true { self.playSoundEffect("call-out", loop: true) }
    }

    /// LINIA2_RINGBACK (1020): гудки у звонящего сразу при вызове (аудио и видео) до ответа или отмены.
    /// Причина тишины в 1019 (звонок 28.11, iOS 27.0, call-diag): CallKit не активировал аудиосессию для исходящего
    /// (нет события audio/activated до самого соединения; звук включил запасной ensureAudioEnabled через 2 с после
    /// connected) — AVAudioPlayer «играл» (isPlaying = true, перезапусков не было) в неактивную сессию, гудков не
    /// было слышно. Гудки ждали ещё и «ringing» от собеседника. Теперь: гудки с начала вызова; если CallKit не включил
    /// звук за 0,8 с — сессию для гудков включаем сами (WebRTC-аудио не трогаем); включил — перезапуск гудков.
    private func linia2StartRingback() {
        linia2RingbackWanted = true
        linia2RingbackStarted = Date()
        playSoundEffect("call-out", loop: true)
        diag?.add(["type": "ringback", "state": "start", "audio": CallManager.linia2AudioActive ? 1 : 0,
                   "playing": audioPlayer?.isPlaying == true ? 1 : 0, "video": !isAudioOnlyCall])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self, self.linia2RingbackWanted, !self.linia2Accepted, !self.closed else { return }
            guard !CallManager.linia2AudioActive else { return }
            let ok = CallManager.linia2ActivateForRingback(speaker: !self.isAudioOnlyCall || self.audioOutput == .speaker)
            self.diag?.add(["type": "ringback", "state": "manual-session", "ok": ok ? 1 : 0,
                            "route": AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "none"])
            self.playSoundEffect("call-out", loop: true)
        }
    }


    func linia2SignalingDown(reason: String) {
        guard started, !closed, !connectionLost else { return }
        // LINIA2 (next24): плановое переключение сигнализации на lp-h3 до invite — не обрыв (подписку вернёт Linia2CallSignaling).
        if Linia2CallSignaling.switching {
            diag?.add(["type": "signaling", "state": "down-planned", "reason": reason])
            return
        }
        diag?.add(["type": "signaling", "state": "down", "reason": reason])
        // Звонок продолжается (медиа может идти напрямую); hang-up не отправляем — сервер ждёт переподключения.
        linia2SetLinkState(ws: true, reason: "ws-closed")
    }

    func linia2SignalingLoggedIn(code: Int) {
        // LINIA2 (1025): переподключились во время установки (новая сессия — Tinode её сигналы звонка не перешлёт) —
        // повторить accept через call-sig и снова читать offer с сервера.
        if started, !closed, code < 300, callDirection == .incoming, l2ConnectStart != nil, !l2MediaOK, !l2ConnectFailed {
            l2SendSig(kind: "accept", id: Linia2CallSigLogic.newId("accept"), payload: .dict(["sess": .string("re")]), remember: false)
            l2sig?.fetch(minInterval: 0)
        }
        guard started, !closed, !connectionLost, wsDown, code < 300 else { return }
        linia2Resubscribe()
    }
}


// MARK: - LINIA2: переподключение звонка (смена сети Wi‑Fi ↔ LTE/5G, смена IP, кратковременный обрыв)
//
// Звонок не завершается при потере связи: экран показывает «Переподключение…», CallKit-звонок и аудиосессия
// не трогаются. Восстановление:
//  • веб-сокет Tinode закрылся → переподключение без экспоненциальной паузы (каждые 2 с), вход (autoLogin),
//    повторная подписка на топик; звонок продолжается с тем же seq (hang-up не отправляется);
//  • медиапуть потерян (ICE disconnected > 2 с / failed, сменилась сеть — NWPathMonitor) → ICE restart:
//    offer с новыми ufrag/pwd через Tinode «offer» (тот же seq), собеседник отвечает «answer»; со 2-й попытки —
//    только через TURN (relay, в т.ч. TURN/TCP);
//  • не восстановилось за kReconnectGrace (30 с) → «Связь потеряна», CallKit reportCall(endedAt:reason: .failed).
extension CallViewController {
    var linia2StatusColor: UIColor {
        if connectionLost { return L2.hex(0xFF6B5E) }
        return reconnectingSince != nil || isPoorConnection || isHeld ? L2.hex(0xFFB547) : L2.hex(0xC9D1DE)
    }

    /// Звонок уже соединялся (иначе — обычные правила: не соединился — завершаем).
    private var linia2WasConnected: Bool { connectedAt != nil || webRTCClient.linia2Established }

    /// Обновить «упало/восстановилось»; начать или закончить переподключение.
    func linia2SetLinkState(ws: Bool? = nil, ice: Bool? = nil, reason: String) {
        guard started, !closed, !connectionLost else { return }
        if let w = ws { wsDown = w }
        if let i = ice { iceDown = i }
        if wsDown || iceDown {
            if reconnectingSince == nil {
                reconnectingSince = Date()
                reconnectTicks = 0
                iceRestartAttempts = 0
                Cache.log.info("CallVC: reconnecting (%@)", reason)
                diag?.add(["type": "reconnect", "state": "start", "reason": reason, "ws": wsDown, "ice": iceDown])
                reconnectTimer?.invalidate()
                reconnectTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.linia2ReconnectStep() }
                l2NotifyPeerNet(bad: true)
            } else {
                diag?.add(["type": "reconnect", "state": "update", "reason": reason, "ws": wsDown, "ice": iceDown])
            }
        } else if let since = reconnectingSince {
            reconnectingSince = nil
            reconnectTimer?.invalidate()
            reconnectTimer = nil
            iceRestartAttempts = 0
            Cache.log.info("CallVC: reconnected (%@)", reason)
            diag?.add(["type": "reconnect", "state": "done", "reason": reason, "ms": Int(Date().timeIntervalSince(since) * 1000)])
            l2NotifyPeerNet(bad: false)
        }
        stateLabel.text = linia2ScreenStatusText
        stateLabel.textColor = linia2StatusColor
        Linia2CallCenter.shared.refreshBanner()
    }

    /// Раз в секунду, пока идёт переподключение.
    private func linia2ReconnectStep() {
        guard let since = reconnectingSince, !closed, !connectionLost else {
            reconnectTimer?.invalidate()
            reconnectTimer = nil
            return
        }
        if Date().timeIntervalSince(since) >= Self.kReconnectGrace {
            linia2ConnectionLost()
            return
        }
        reconnectTicks += 1
        let tinode = Cache.tinode
        if !tinode.isConnected {
            wsDown = true
            // Без экспоненциальной паузы SDK (после 15 с обрыва она уже 8–16 с): пробуем каждые 2 с.
            // interactively: false — не перебивает уже идущую попытку подключения.
            if reconnectTicks % 2 == 0 {
                DispatchQueue.global(qos: .userInitiated).async { _ = tinode.reconnectNow(interactively: false, reset: false) }
            }
        } else if wsDown, tinode.isConnectionAuthenticated {
            linia2Resubscribe()
        }
        if !wsDown {
            linia2MaybeRestartIce()
            linia2CheckIceRecovered(reason: "ice-restarted")
        }
    }

    /// Сервер снова доступен: подписка на топик (сообщения звонка приходят только подписчикам), затем — ICE restart.
    private func linia2Resubscribe() {
        guard wsDown, !closed, !connectionLost, !resubscribing, let topic = topic else { return }
        if topic.attached {
            linia2SignalingRestored()
            return
        }
        resubscribing = true
        diag?.add(["type": "resubscribe"])
        topic.subscribe().then(
            onSuccess: { [weak self] _ in
                DispatchQueue.main.async {
                    self?.resubscribing = false
                    self?.linia2SignalingRestored()
                }
                return nil
            },
            onFailure: { [weak self, weak topic] err in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.resubscribing = false
                    // Уже подписан другим экраном (чат) — тоже годится; иначе повторим на следующем шаге.
                    if topic?.attached ?? false {
                        self.linia2SignalingRestored()
                    } else {
                        self.diag?.add(["type": "error", "where": "resubscribe", "err": err.localizedDescription])
                    }
                }
                return nil
            })
    }

    private func linia2SignalingRestored() {
        guard wsDown else { return }
        diag?.add(["type": "signaling", "state": "restored", "seq": callSeqId])
        linia2SetLinkState(ws: false, reason: "ws-restored")
        linia2MaybeRestartIce()
    }

    /// ICE restart, если он нужен и есть связь с сервером (offer/answer идут через Tinode).
    private func linia2MaybeRestartIce() {
        guard !closed, !connectionLost, !wsDown, linia2WasConnected, callSeqId > 0,
              Cache.tinode.isConnected, topic?.attached ?? false else { return }
        let sinceLast = lastIceRestartAt.map { Date().timeIntervalSince($0) } ?? .infinity
        if iceRestartPending {
            // Ответ на наш restart не пришёл (потерялся при обрыве) — повторяем через 6 с.
            guard sinceLast > 6 else { return }
        } else if !needIceRestart {
            // Restart прошёл, но ICE ещё не соединился — даём 6 с, затем следующая попытка (уже через TURN).
            guard iceDown, sinceLast > 6 else { return }
        }
        if sinceLast < 2 { return }
        // LINIA2 (next24, 1.2): уже при первом restart — путь через сервер (relay): ступень лестницы с ретранслятором
        // (текущая, если она уже relay; иначе первая relay-ступень плана); 2-я попытка — следующая relay-ступень;
        // 3-я и далее — все кандидаты (вдруг недоступен именно ретранслятор).
        let st = linia2RestartStage(attempt: iceRestartAttempts)
        let relay = st?.relayOnly ?? (iceRestartAttempts >= 1)
        guard webRTCClient.linia2RestartIce(relayOnly: relay, stage: st, reason: "reconnect-\(iceRestartAttempts + 1)") else { return }
        iceRestartAttempts += 1
        lastIceRestartAt = Date()
        iceRestartPending = true
        needIceRestart = false
        Cache.log.info("CallVC: ICE restart #%d (relay: %@)", iceRestartAttempts, relay ? "yes" : "no")
    }

    /// После ICE restart: соединение есть и переговоры закончены — медиапуть восстановлен.
    private func linia2CheckIceRecovered(reason: String) {
        guard iceDown, !needIceRestart, !iceRestartPending, webRTCClient.signalingIsStable, webRTCClient.iceIsConnected else { return }
        iceDisconnectedAt = nil
        linia2SetLinkState(ice: false, reason: reason)
    }

    /// Не восстановилось за 30 с: «Связь потеряна» на экране ~3 с, затем экран закрывается.
    private func linia2ConnectionLost() {
        guard !closed, !connectionLost else { return }
        let since = reconnectingSince ?? Date()
        connectionLost = true
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        Cache.log.info("CallVC: connection lost — ending call")
        diag?.add(["type": "reconnect", "state": "lost", "ms": Int(Date().timeIntervalSince(since) * 1000), "ws": wsDown, "ice": iceDown])
        stateLabel.text = linia2ScreenStatusText
        stateLabel.textColor = linia2StatusColor
        Linia2CallCenter.shared.refreshBanner()
        if ownsCall { Cache.callManager.failCallInProgress() }
        playSoundEffect("call-end")
        UIAccessibility.post(notification: .announcement, argument: "Связь потеряна")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, !self.closed else { return }
            let shown = self.viewIfLoaded?.window != nil
            self.handleCallClose()
            if !shown { UiUtils.showToast(message: "Звонок завершён: связь потеряна") }
        }
    }

    // MARK: Смена сети (NWPathMonitor)

    func linia2StartPathMonitor() {
        guard pathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            let key = (ok ? "ok|" : "none|") + (path.availableInterfaces.first?.name ?? "")
            let ifType: String = path.usesInterfaceType(.wifi) ? "wifi" : (path.usesInterfaceType(.cellular) ? "cellular" :
                                 (path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"))
            DispatchQueue.main.async { self?.linia2PathChanged(key: key, satisfied: ok, type: ifType) }
        }
        m.start(queue: DispatchQueue(label: "info.codix.liniya2.call-path"))
        pathMonitor = m
    }

    private func linia2PathChanged(key: String, satisfied: Bool, type: String) {
        guard !closed, !connectionLost else { return }
        guard let prev = lastPathKey else { lastPathKey = key; return }   // первое значение — текущая сеть
        guard prev != key else { return }
        lastPathKey = key
        diag?.add(["type": "net", "status": satisfied ? "ok" : "none", "if": type, "key": key])
        guard linia2WasConnected else { return }
        // Сеть сменилась: старые пути ICE и TCP-сокет сервера, скорее всего, мертвы. Звонок НЕ завершаем,
        // CallKit/аудиосессию не трогаем: «Переподключение…», новый сокет к серверу и ICE restart.
        needIceRestart = true
        linia2SetLinkState(ice: true, reason: satisfied ? "path-change" : "path-lost")
        guard satisfied else { return }
        DispatchQueue.global(qos: .userInitiated).async { _ = Cache.tinode.reconnectNow(interactively: true, reset: true) }
    }

    // MARK: Автотесты: эмуляция обрыва сети (-l2-uitest)

    /// Симулятор нельзя отключить от сети с хоста. Кнопки (только под -l2-uitest) эмулируют обрыв на N секунд:
    ///  1) веб-сокет Tinode закрывается и переподключение запрещено N с (настоящий обрыв сигнализации — сервер
    ///     видит отключение участника);
    ///  2) отправка RTP останавливается (encodings.isActive = false) — исходящий звук пропадает; приём от собеседника
    ///     при этом идёт (входящий UDP с хоста не перекрыть);
    ///  3) медиапуть считается потерянным, как при смене сети (NWPathMonitor): «Переподключение…» и ICE restart
    ///     через Tinode offer/answer, как только сервер снова доступен.
    func linia2AddUITestHooks() {
        guard ProcessInfo.processInfo.arguments.contains("-l2-uitest") else { return }
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        for sec in [5, 15, 35] {
            let b = UIButton(type: .custom)
            b.tag = sec
            b.backgroundColor = UIColor.white.withAlphaComponent(0.03)
            b.accessibilityIdentifier = "l2.call.uitest.drop\(sec)"
            b.accessibilityLabel = "Тест: обрыв связи \(sec) с"
            b.addTarget(self, action: #selector(linia2UITestDrop(_:)), for: .touchUpInside)
            b.widthAnchor.constraint(equalToConstant: 44).isActive = true
            b.heightAnchor.constraint(equalToConstant: 44).isActive = true
            stack.addArrangedSubview(b)
        }
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 2),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 120),
        ])
    }

    @objc func linia2UITestDrop(_ sender: UIButton) {
        linia2SimulateOutage(seconds: TimeInterval(sender.tag))
    }

    func linia2SimulateOutage(seconds: TimeInterval) {
        guard started, !closed else { return }
        diag?.add(["type": "uitest-outage", "s": Int(seconds)])
        webRTCClient.linia2SetSendingPaused(true)
        needIceRestart = true
        linia2SetLinkState(ice: true, reason: "uitest-outage")
        Cache.tinode.linia2SimulateOutage(seconds: seconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, !self.closed else { return }
            self.webRTCClient.linia2SetSendingPaused(false)
        }
    }
}


// MARK: - LINIA2: оформление, состояние звонка, удержание, качество связи, PiP

extension Notification.Name {
    static let linia2CallConnected = Notification.Name("Linia2CallConnected")
    static let linia2CallUnstable = Notification.Name("Linia2CallUnstable")
}

extension CallViewController {
    static let background = L2.hex(0x0A0E1B)
    static let mint = L2.hex(0x7EE0C3)
    static let red = L2.hex(0xFF3B30)

    /// Текст состояния: «Соединение…», «Идёт звонок мм:сс», «Плохая связь · мм:сс», «На удержании».
    /// LINIA2 (1018): текст на экране звонка. Звонящий до ответа — «Вызов…» (и гудки); после ответа — «Соединение…
    /// это может занять до 20 секунд», пока не пошли звук или видео (first-audio / первый кадр; без них — 5 с после
    /// ICE connected); затем таймер — от начала медиа. Плашка «Идёт звонок» — короткий linia2StatusText.
    var linia2ScreenStatusText: String {
        if let t = l2InviteFailText { return t }
        if Linia2CallFlags.timerOnMedia { return l2StatusText }
        // LINIA2_NET (1020): «Переподключение…» — только если связь не вернулась за 3 с (короткие обрывы канала
        // сигналинга, смена маршрута LP — без мигания надписи); отображение, логика переподключения прежняя.
        if connectionLost || isHeld || (reconnectingSince.map { Date().timeIntervalSince($0) > 3 } ?? false) { return linia2StatusText }
        if callDirection == .outgoing && !linia2Accepted { return "Вызов…" }
        let connecting = "Соединение… это может занять до 20 секунд"
        guard let c = connectedAt else { return linia2StageText(connected: false) ?? connecting }
        let start = linia2MediaAt ?? c.addingTimeInterval(Self.kMediaGrace)
        if start > Date() { return linia2StageText(connected: true) ?? connecting }
        let sec = Int(Date().timeIntervalSince(start))
        let time = String(format: "%02d:%02d", sec / 60, sec % 60)
        return isPoorConnection ? "Плохая связь · \(time)" : "Идёт звонок \(time)"
    }
    static let kMediaGrace: TimeInterval = 5

    /// LINIA2 (1025, callTimerOnMedia): «Вызов…» → «Соединение…» → «Обмен ключами шифрования…» → «Разговор 00:01»;
    /// переподключение — «Плохая связь. Переподключение…»; 15 с без медиа — «Не удалось соединиться: нет связи».
    var l2StatusText: String {
        if let t = l2InviteFailText { return t }
        if l2ConnectFailed { return "Не удалось соединиться: нет связи" }
        if connectionLost { return "Связь потеряна" }
        if isHeld { return "На удержании" }
        if callDirection == .outgoing && !linia2Accepted {
            // Вызов ещё не дошёл до сервера/собеседника — без гудков и с честной надписью.
            if !Cache.tinode.isConnectionAuthenticated { return "Нет связи с сервером, ждём…" }
            if callSeqId <= 0 { return "Соединение с сервером…" }
            return "Вызов…"
        }
        if let r = reconnectingSince, Date().timeIntervalSince(r) > 3 || l2MediaOK { return "Плохая связь. Переподключение…" }
        guard l2MediaOK, let start = linia2MediaAt else {
            if let st = webRTCClient.linia2Stage, st.hasRemote, st.signaling == .stable { return "Обмен ключами шифрования…" }
            if webRTCClient.isWebEngine, callInitialSetupComplete { return "Обмен ключами шифрования…" }
            return "Соединение…"
        }
        if let u = l2PeerBadUntil, u > Date() { return "У собеседника плохая связь…" }
        let sec = Int(Date().timeIntervalSince(start))
        let time = String(format: "%02d:%02d", sec / 60, sec % 60)
        return isPoorConnection ? "Плохая связь · \(time)" : "Разговор \(time)"
    }

    /// LINIA2 (1019): строка этапа вместо долгого «Соединение…» — по реальным состояниям RTCPeerConnection
    /// (только отображение): «Ответил» → «Обмен ключами шифрования…» → «Поиск пути соединения…» →
    /// «Плохое соединение — пробуем резервный канал K из N…» (каждые 5 с, N — варианты TURN) →
    /// «Подключение через ретранслятор…» / «Соединено…» → таймер. nil — прежний текст (движок WKWebView и т.п.).
    func linia2StageText(connected: Bool) -> String? {
        guard let st = webRTCClient.linia2Stage else { return nil }
        if linia2StageSince == nil { linia2StageSince = Date() }
        let el = Date().timeIntervalSince(linia2StageSince ?? Date())
        if connected || st.ice == .connected || st.ice == .completed {
            return st.relaySelected == true ? "Подключение через ретранслятор…" : "Соединено…"
        }
        if callDirection == .outgoing && el < 1.5 { return "Ответил" }
        if !st.hasRemote || st.signaling != .stable { return "Обмен ключами шифрования…" }
        switch st.ice {
        case .new:
            return "Обмен ключами шифрования…"
        case .checking:
            if el >= 5 && st.relayVariants > 1 {
                let k = min(st.relayVariants, 2 + Int((el - 5) / 5))
                return "Плохое соединение — пробуем резервный канал \(k) из \(st.relayVariants)…"
            }
            return st.candidates > 0 ? "Поиск пути соединения… (вариантов: \(st.candidates))" : "Поиск пути соединения…"
        default:
            return nil
        }
    }

    /// Первый звук или первый кадр собеседника.
    func linia2MediaArrived(force: Bool = false) {
        // LINIA2 (1025): с callTimerOnMedia таймер — только по росту аудиобайт в обе стороны (l2MediaSample).
        if Linia2CallFlags.timerOnMedia && !force { return }
        guard linia2MediaAt == nil, !closed else { return }
        linia2MediaAt = Date()
        // LINIA2 (next24): ступень, на которой пошло медиа, — запомнить для этой сети (следующий звонок начнётся с неё).
        if !webRTCClient.isWebEngine {
            let st = webRTCClient.linia2IceStageNow
            Linia2CallLadder.remember(st)
            diag?.add(["type": "stage-ok", "n": st.number, "id": st.rawValue, "net": Linia2CallLadder.networkKey])
        }
        stateLabel.text = linia2ScreenStatusText
    }

    var linia2StatusText: String {
        if l2ConnectFailed { return "Не удалось соединиться" }
        if connectionLost { return "Связь потеряна" }
        if reconnectingSince != nil { return "Переподключение…" }
        if isHeld { return "На удержании" }
        guard let s = connectedAt else {
            return callDirection == .outgoing && !linia2Accepted ? "Вызов…" : "Соединение…"
        }
        let sec = Int(Date().timeIntervalSince(s))
        let time = String(format: "%02d:%02d", sec / 60, sec % 60)
        return isPoorConnection ? "Плохая связь · \(time)" : "Идёт звонок \(time)"
    }

    /// Строит экран поверх элементов из Main.storyboard (outlets и действия кнопок сохраняются).
    func linia2BuildLayout() {
        view.backgroundColor = Self.background
        let stack = micToggleButton.superview as? UIStackView
        let mine: [UIView?] = [remoteView, localView, peerNameLabel, peerAvatarImageView, peerNameRemoteVideoLabel, dialingAnimationContainer, stack]
        let mineSet = Set(mine.compactMap { $0 }.map { ObjectIdentifier($0) })
        NSLayoutConstraint.deactivate(view.constraints.filter { c in
            if let a = c.firstItem as? UIView, mineSet.contains(ObjectIdentifier(a)) { return true }
            if let b = c.secondItem as? UIView, mineSet.contains(ObjectIdentifier(b)) { return true }
            return false
        })
        stack?.isHidden = true

        // Видео собеседника — на весь экран, своё — маленькое окно справа сверху.
        remoteView.backgroundColor = .clear
        remoteView.isHidden = isAudioOnlyCall
        localView.layer.cornerRadius = 16
        localView.layer.cornerCurve = .continuous
        localView.clipsToBounds = true
        localView.backgroundColor = L2.hex(0x161D2E)
        // Узкие экраны (SE): окно поменьше, чтобы не касаться аватара по центру.
        let narrow = UIScreen.main.bounds.width < 390
        localViewWidthConstraint.constant = narrow ? 92 : 108
        localViewHeightConstraint.constant = narrow ? 132 : 156
        peerNameRemoteVideoLabel.isHidden = true

        // Затемнение под кнопками (читаемость поверх видео).
        let scrim = L2GradientView(colors: [Self.background.withAlphaComponent(0), Self.background.withAlphaComponent(0.85)])
        scrim.translatesAutoresizingMaskIntoConstraints = false
        scrim.isUserInteractionEnabled = false
        view.insertSubview(scrim, aboveSubview: remoteView)
        let topScrim = L2GradientView(colors: [Self.background.withAlphaComponent(0.7), Self.background.withAlphaComponent(0)])
        topScrim.translatesAutoresizingMaskIntoConstraints = false
        topScrim.isUserInteractionEnabled = false
        view.insertSubview(topScrim, aboveSubview: remoteView)

        peerNameLabel.backgroundColor = .clear
        peerNameLabel.textColor = .white
        peerNameLabel.font = L2.font(30, .semibold)
        peerNameLabel.textAlignment = .center
        peerNameLabel.numberOfLines = 1
        peerNameLabel.adjustsFontSizeToFitWidth = true
        peerNameLabel.minimumScaleFactor = 0.6
        peerNameLabel.accessibilityIdentifier = "l2.call.name"
        peerNameLabel.layer.shadowColor = UIColor.black.cgColor
        peerNameLabel.layer.shadowOpacity = 0.4
        peerNameLabel.layer.shadowRadius = 4
        peerNameLabel.layer.shadowOffset = .zero

        stateLabel.translatesAutoresizingMaskIntoConstraints = false
        stateLabel.font = L2.font(17, .regular)
        stateLabel.textColor = L2.hex(0xC9D1DE)
        stateLabel.textAlignment = .center
        stateLabel.accessibilityIdentifier = "l2.call.state"
        stateLabel.text = "Соединение…"
        view.addSubview(stateLabel)

        // Кнопки: ряд 1 — Микрофон · Камера · Динамик; ряд 2 — Повернуть · Завершить · Чат.
        flipButton.setImage(L2.symbol("arrow.triangle.2.circlepath.camera.fill", 24, .regular), for: .normal)
        flipButton.accessibilityIdentifier = "l2.call.flip"
        flipButton.accessibilityLabel = "Повернуть камеру"
        flipButton.addTarget(self, action: #selector(didTapFlip), for: .touchUpInside)
        backButton.setImage(L2.symbol("bubble.left.fill", 24, .regular), for: .normal)
        backButton.accessibilityIdentifier = "l2.call.back"
        backButton.accessibilityLabel = "Вернуться в чат"
        backButton.addTarget(self, action: #selector(didTapBack), for: .touchUpInside)

        let row1 = UIStackView(arrangedSubviews: [
            linia2Item(micToggleButton, "Микрофон"),
            linia2Item(videoToggleButton, "Камера"),
            linia2Item(speakerToggleButton, "Динамик"),
        ])
        let row2 = UIStackView(arrangedSubviews: [
            linia2Item(flipButton, "Повернуть"),
            linia2Item(hangUpButton, "Завершить"),
            linia2Item(backButton, "Чат"),
        ])
        for r in [row1, row2] {
            r.axis = .horizontal
            r.distribution = .equalSpacing
            r.alignment = .top
        }
        let grid = UIStackView(arrangedSubviews: [row1, row2])
        grid.axis = .vertical
        grid.spacing = 22
        grid.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(grid)

        // Маршрут звука (AirPods / Bluetooth / наушники): системный выбор поверх кнопки «Динамик».
        let picker = AVRoutePickerView()
        picker.translatesAutoresizingMaskIntoConstraints = false
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.prioritizesVideoDevices = false
        picker.accessibilityIdentifier = "l2.call.route"
        picker.accessibilityLabel = "Аудиовыход"
        picker.isHidden = true
        speakerToggleButton.superview?.addSubview(picker)
        NSLayoutConstraint.activate([
            picker.leadingAnchor.constraint(equalTo: speakerToggleButton.leadingAnchor),
            picker.trailingAnchor.constraint(equalTo: speakerToggleButton.trailingAnchor),
            picker.topAnchor.constraint(equalTo: speakerToggleButton.topAnchor),
            picker.bottomAnchor.constraint(equalTo: speakerToggleButton.bottomAnchor),
        ])
        routePicker = picker

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            remoteView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            remoteView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            remoteView.topAnchor.constraint(equalTo: view.topAnchor),
            remoteView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            topScrim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            topScrim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            topScrim.topAnchor.constraint(equalTo: view.topAnchor),
            topScrim.bottomAnchor.constraint(equalTo: stateLabel.bottomAnchor, constant: 30),

            scrim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrim.topAnchor.constraint(equalTo: grid.topAnchor, constant: -60),

            peerAvatarImageView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            peerAvatarImageView.topAnchor.constraint(equalTo: safe.topAnchor, constant: 56),
            dialingAnimationContainer.centerXAnchor.constraint(equalTo: peerAvatarImageView.centerXAnchor),
            dialingAnimationContainer.centerYAnchor.constraint(equalTo: peerAvatarImageView.centerYAnchor),

            peerNameLabel.topAnchor.constraint(equalTo: peerAvatarImageView.bottomAnchor, constant: 20),
            peerNameLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            peerNameLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            peerNameLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            stateLabel.topAnchor.constraint(equalTo: peerNameLabel.bottomAnchor, constant: 6),
            stateLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),

            localView.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            // Вёрстка: своё видео — справа сверху (как FaceTime/Telegram); внизу оно перекрывало имя собеседника на SE.
            localView.topAnchor.constraint(equalTo: safe.topAnchor, constant: 16),

            grid.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 36),
            grid.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -36),
            grid.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -20),
        ])
        // Порядок слоёв: видео собеседника → затемнение → имя/состояние → своё видео → кнопки.
        for v in [topScrim, scrim, peerNameLabel, stateLabel, localView, grid] as [UIView] { view.bringSubviewToFront(v) }
        hangUpButton.accessibilityIdentifier = "l2.call.hangup"
        hangUpButton.accessibilityLabel = "Завершить"
        micToggleButton.accessibilityIdentifier = "l2.call.mic"
        videoToggleButton.accessibilityIdentifier = "l2.call.video"
        speakerToggleButton.accessibilityIdentifier = "l2.call.speaker"
        // «Динамик» доступен сразу (и во время дозвона): переключение выхода не зависит от соединения.
        speakerToggleButton.isEnabled = true
        linia2AddEncryptedBadge()   // L2_CALLENC
        linia2AddUITestHooks()
    }

    /// Круглая кнопка 72 pt с подписью.
    private func linia2Item(_ button: UIButton, _ caption: String) -> UIView {
        button.removeFromSuperview()
        NSLayoutConstraint.deactivate(button.constraints.filter { ($0.firstItem as? UIView) === button && $0.secondItem == nil })
        for sub in button.subviews where sub is UIVisualEffectView { sub.removeFromSuperview() }
        button.translatesAutoresizingMaskIntoConstraints = false
        button.layer.cornerRadius = 36
        button.layer.masksToBounds = true
        button.imageEdgeInsets = .zero
        button.contentEdgeInsets = .zero
        let label = UILabel()
        label.text = caption
        label.font = L2.font(13, .regular)
        label.textColor = L2.hex(0xE6EAF2)
        label.textAlignment = .center
        label.isAccessibilityElement = false
        captions[button] = label
        if button.accessibilityLabel == nil { button.accessibilityLabel = caption }
        let box = UIView()
        box.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(button)
        box.addSubview(label)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 72),
            button.heightAnchor.constraint(equalToConstant: 72),
            button.topAnchor.constraint(equalTo: box.topAnchor),
            button.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            label.topAnchor.constraint(equalTo: button.bottomAnchor, constant: 8),
            label.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            box.widthAnchor.constraint(equalToConstant: 84),
        ])
        return box
    }

    private func linia2Style(_ b: UIButton, symbol: String, on: Bool, enabled: Bool = true) {
        // Как на iPhone: обычная кнопка — полупрозрачный круг, включённая (без звука, динамик) — белая.
        b.setImage(L2.symbol(symbol, 26, .regular)?.withRenderingMode(.alwaysTemplate), for: .normal)
        b.backgroundColor = on ? .white : UIColor.white.withAlphaComponent(0.16)
        b.tintColor = on ? Self.background : .white
        b.alpha = enabled ? 1 : 0.45
    }

    func linia2UpdateButtons() {
        guard isViewLoaded else { return }
        linia2Style(micToggleButton, symbol: isMuted ? "mic.slash.fill" : "mic.fill", on: isMuted, enabled: micToggleButton.isEnabled)
        micToggleButton.accessibilityLabel = isMuted ? "Включить микрофон" : "Выключить микрофон"
        micToggleButton.accessibilityValue = isMuted ? "выключен" : "включён"
        let camOn = cameraManager.isCapturing
        linia2Style(videoToggleButton, symbol: camOn ? "video.fill" : "video.slash.fill", on: !camOn, enabled: videoToggleButton.isEnabled)
        videoToggleButton.accessibilityLabel = camOn ? "Выключить камеру" : "Включить камеру"
        linia2Style(flipButton, symbol: "arrow.triangle.2.circlepath.camera.fill", on: false, enabled: camOn)
        flipButton.isEnabled = camOn
        linia2Style(backButton, symbol: "bubble.left.fill", on: false)
        hangUpButton.setImage(L2.symbol("phone.down.fill", 30, .regular)?.withRenderingMode(.alwaysTemplate), for: .normal)
        hangUpButton.backgroundColor = Self.red
        hangUpButton.tintColor = .white
        linia2UpdateRoute()
    }

    /// Громкий динамик? В симуляторе маршрут всегда «Speaker» — там верим выбранному выходу.
    private func linia2BuiltInSpeakerOn(_ outputs: [AVAudioSession.Port]) -> Bool {
        #if targetEnvironment(simulator)
        return audioOutput == .speaker
        #else
        return outputs.contains(.builtInSpeaker) || (outputs.isEmpty && audioOutput == .speaker)
        #endif
    }

    /// Кнопка «Динамик»: при подключённых AirPods / Bluetooth / наушниках — системный выбор выхода.
    func linia2UpdateRoute() {
        guard isViewLoaded else { return }
        let external = Linia2CallCenter.hasExternalOutput()
        routePicker?.isHidden = !external
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType }
        let symbol: String
        let caption: String
        var on = false
        let bluetooth: [AVAudioSession.Port] = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
        if outputs.contains(where: { bluetooth.contains($0) }) {
            symbol = "airpodspro"; caption = "Аудио"
        } else if outputs.contains(.headphones) || outputs.contains(.usbAudio) {
            symbol = "headphones"; caption = "Аудио"
        } else if outputs.contains(.carAudio) {
            symbol = "car.fill"; caption = "Аудио"
        } else if linia2BuiltInSpeakerOn(outputs) {
            symbol = "speaker.wave.3.fill"; caption = external ? "Аудио" : "Динамик"; on = !external
        } else {
            symbol = "speaker.wave.1.fill"; caption = external ? "Аудио" : "Динамик"
        }
        linia2Style(speakerToggleButton, symbol: UIImage(systemName: symbol) != nil ? symbol : "speaker.wave.2.fill", on: on, enabled: speakerToggleButton.isEnabled)
        speakerToggleButton.accessibilityValue = (on ? "включён" : "выключен") + (linia2ProximityWanted ? " · датчик приближения" : "")
        captions[speakerToggleButton]?.text = caption
    }

    func linia2SetAvatarVisible(_ visible: Bool) {
        peerAvatarImageView.alpha = visible ? 1 : 0
        dialingAnimationContainer.alpha = visible ? 1 : 0
    }

    func linia2SetupCallStatus() {
        stateLabel.numberOfLines = 2
        stateLabel.lineBreakMode = .byWordWrapping
        stateLabel.text = linia2ScreenStatusText
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .linia2CallConnected, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, !self.closed else { return }
            self.unstableUntil = nil
            if self.connectedAt == nil {
                self.connectedAt = Date()
                Cache.callManager.reportConnected()
                // LINIA2_AUDIO (next24): вместо ensureAudioEnabled — сторож звука (нет сессии / 0 байт аудио → перезапуск).
                self.linia2ArmAudioWatchdog(after: 2, trigger: "connected")
                // Автотест «нет медиа» (-l2-test-no-media): исходящий RTP стоит — через 15 с «Не удалось соединиться».
                if Linia2TestHook.noMedia { self.webRTCClient.linia2SetSendingPaused(true) }
            }
            self.linia2Tick()
        })
        observers.append(nc.addObserver(forName: .linia2CallUnstable, object: nil, queue: .main) { [weak self] _ in
            self?.unstableUntil = Date().addingTimeInterval(4)
            self?.linia2Tick()
        })
        observers.append(nc.addObserver(forName: .linia2CallEnded, object: nil, queue: .main) { [weak self] n in
            guard let self = self, self.ownsCall else { return }
            // Звонок завершён системой (экран блокировки, CallKit, другой звонок) — закрыть экран.
            if let topic = n.userInfo?["topic"] as? String, topic != self.topic?.name { return }
            // Завершение прошлого звонка в том же чате (другой seq) не должно гасить текущий (ошибка веба №1).
            if let seq = n.userInfo?["seq"] as? Int, seq > 0, seq != self.callSeqId { return }
            self.handleCallClose(remoteEnded: (n.userInfo?["remote"] as? Bool) ?? false)
        })
        observers.append(nc.addObserver(forName: .linia2CallHeld, object: nil, queue: .main) { [weak self] n in
            self?.setHeld((n.userInfo?["held"] as? Bool) ?? false)
        })
        observers.append(nc.addObserver(forName: .linia2CallMuted, object: nil, queue: .main) { [weak self] n in
            self?.setMuted((n.userInfo?["muted"] as? Bool) ?? false)
        })
        observers.append(nc.addObserver(forName: .linia2CallAudioActivated, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            CallManager.setOutputPort(self.audioOutput)
            // LINIA2_RINGBACK: CallKit включил звук (активация прерывает плеер) — гудки заново, если ещё не ответили.
            if self.linia2RingbackWanted, !self.linia2Accepted, !self.closed, self.callDirection == .outgoing {
                self.playSoundEffect("call-out", loop: true)
            }
            // Вариант Б: CallKit включил звук — странице: play() звука собеседника, проверить/перезапросить микрофон.
            self.webRTCClient.web?.linia2AudioActivated()
            self.linia2UpdateRoute()
        })
        // Свернули приложение: своё видео на паузе (камера в фоне недоступна), вернулись — продолжить.
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.cameraManager.isCapturing else { return }
            if self.l2PipV2 { self.l2BackgroundCamera(); return }
            self.webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventMuted)
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if self.l2PipV2 { self.l2ForegroundCamera() }
            guard self.cameraManager.isCapturing, !self.isHeld else { return }
            self.webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventUnmuted)
        })
        uiTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.linia2Tick() }
    }

    private func linia2Tick() {
        // LINIA2 (1018): гудки до ответа не должны пропадать (перенастройка аудиосессии CallKit/камерой
        // останавливала AVAudioPlayer) — проверяем раз в секунду и запускаем снова.
        if linia2Ringing || linia2RingbackWanted, !linia2Accepted, !closed, callDirection == .outgoing, audioPlayer?.isPlaying != true {
            linia2RingbackRestarts += 1
            if linia2RingbackRestarts <= 3 { diag?.add(["type": "ringback", "state": "restart", "n": linia2RingbackRestarts]) }
            playSoundEffect("call-out", loop: true)
        }
        if let u = unstableUntil, u < Date() { unstableUntil = nil }
        isPoorConnection = unstableUntil != nil || (connectedAt != nil && lastStatsPoor) || (l2PoorUntil.map { $0 > Date() } ?? false)
        stateLabel.text = linia2ScreenStatusText
        stateLabel.textColor = linia2StatusColor
        if let c = connectedAt, Date().timeIntervalSince(c) < 10 || Int(Date().timeIntervalSince1970) % 2 == 0 { linia2CheckQuality() }
        linia2LadderTick()
        linia2SignalingTick()
        l2Tick()
        l2PipTick()
    }

    /// «Плохая связь»: потери входящих пакетов > 10% или RTT > 800 мс (статистика WebRTC, каждые 2 с).
    private func linia2CheckQuality() {
        if let w = webRTCClient.web {
            // Движок WKWebView: байты аудио — из статистики страницы (для автотестов, как у нативного).
            let s = w.lastStats
            stateLabel.accessibilityValue = "arx=\((s["aIn"] as? NSNumber)?.intValue ?? 0) atx=\((s["aOut"] as? NSNumber)?.intValue ?? 0)"
            l2MediaSample(rx: (s["aIn"] as? NSNumber)?.doubleValue ?? 0, tx: (s["aOut"] as? NSNumber)?.doubleValue ?? 0)
            return
        }
        webRTCClient.statistics { [weak self] report in
            var rtt: Double = 0
            var lost: Double = 0, received: Double = 0
            var fraction: Double = 0
            var audioRx: Double = 0, audioTx: Double = 0
            var aLost: Double = 0, aRecv: Double = 0
            var selPair = ""
            for (sid, st) in report.statistics {
                let v = st.values
                let kind = (v["kind"] as? String) ?? (v["mediaType"] as? String) ?? ""
                if st.type == "inbound-rtp", kind == "audio" { audioRx += (v["bytesReceived"] as? NSNumber)?.doubleValue ?? 0 }
                if st.type == "outbound-rtp", kind == "audio" { audioTx += (v["bytesSent"] as? NSNumber)?.doubleValue ?? 0 }
                if st.type == "inbound-rtp", kind == "audio" {
                    aLost += (v["packetsLost"] as? NSNumber)?.doubleValue ?? 0
                    aRecv += (v["packetsReceived"] as? NSNumber)?.doubleValue ?? 0
                }
                switch st.type {
                case "candidate-pair":
                    if (v["state"] as? String) == "succeeded", (v["nominated"] as? NSNumber)?.boolValue ?? true,
                       let r = (v["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                        rtt = max(rtt, r)
                        if (v["nominated"] as? NSNumber)?.boolValue == true { selPair = sid }
                    }
                case "inbound-rtp":
                    lost += (v["packetsLost"] as? NSNumber)?.doubleValue ?? 0
                    received += (v["packetsReceived"] as? NSNumber)?.doubleValue ?? 0
                case "remote-inbound-rtp":
                    fraction = max(fraction, (v["fractionLost"] as? NSNumber)?.doubleValue ?? 0)
                    if let r = (v["roundTripTime"] as? NSNumber)?.doubleValue { rtt = max(rtt, r) }
                default:
                    break
                }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                var loss = fraction
                if let prev = self.lastStats {
                    let dl = lost - prev.lost, dr = received - prev.received
                    if dl + dr > 0 { loss = max(loss, dl / (dl + dr)) }
                }
                self.lastStats = (lost, received)
                // Автотесты: байты аудио в обе стороны (звук идёт и к нам, и от нас).
                self.stateLabel.accessibilityValue = "arx=\(Int(audioRx)) atx=\(Int(audioTx))"
                self.l2MediaSample(rx: audioRx, tx: audioTx)
                var poor = loss > 0.10 || rtt > 0.8
                if Linia2CallFlags.timerOnMedia || Linia2CallFlags.videoAdaptive {
                    // LINIA2 (1025): «Плохая связь» — RTT > callBadNetRttMs (400) или потери входящего аудио > 5 % за 5 с.
                    // LINIA2 (1025, диагностика владельца 01.12 14:07): потери 18 % только в первые 5 с — при смене пары
                    // host→relay (connected+5 с), RTT 33–65 мс. Поэтому: первые 8 с после connected и 3 с после смены
                    // выбранной пары не оцениваем (и окно потерь начинаем заново); «плохо» — только если держится 2 окна подряд (≥ 5 с между первым и текущим плохим замером).
                    let now = Date()
                    if !selPair.isEmpty && selPair != self.l2SelPair {
                        if !self.l2SelPair.isEmpty { self.l2PairChangedAt = now; self.diag?.add(["type": "pair-change"]) }
                        self.l2SelPair = selPair
                        self.l2LossWin = Linia2LossWindow()
                    }
                    let aLoss = self.l2LossWin.add(lost: aLost, received: aRecv)
                    let settling = (self.connectedAt.map { now.timeIntervalSince($0) < 8 } ?? true)
                        || (self.l2PairChangedAt.map { now.timeIntervalSince($0) < 3 } ?? false)
                    let badNow = !settling && Linia2NetQuality.isBad(rttMs: rtt * 1000, loss: aLoss, rttLimitMs: Linia2CallFlags.badRttMs,
                                                                     lossLimit: Linia2CallFlags.badLossPct / 100)
                    if badNow { if self.l2BadSince == nil { self.l2BadSince = now } } else { self.l2BadSince = nil }
                    poor = self.l2BadSince.map { now.timeIntervalSince($0) >= Linia2CallFlags.badWindowSec } ?? false
                    if poor { self.l2PoorUntil = now.addingTimeInterval(3) }
                    if !settling { self.l2AdaptMedia(rttMs: rtt * 1000, loss: aLoss) }
                    if !Linia2CallFlags.videoAdaptive { self.webRTCClient.linia2AdaptVideo(rtt: rtt) } else if rtt > 0 { self.webRTCClient.linia2LastRtt = rtt }
                } else {
                    self.webRTCClient.linia2AdaptVideo(rtt: rtt)
                }
                self.lastStatsPoor = poor
                self.isPoorConnection = poor || self.unstableUntil != nil || (self.l2PoorUntil.map { $0 > Date() } ?? false)
                self.stateLabel.text = self.linia2ScreenStatusText
                self.stateLabel.textColor = self.linia2StatusColor
            }
        }
    }

    /// Удержание (входящий GSM-звонок, «Удержать» в системном экране): не отправляем звук и видео.
    func setHeld(_ held: Bool) {
        guard held != isHeld else { return }
        isHeld = held
        if held {
            heldRestore = (audio: !isMuted, video: webRTCClient.isVideoTrackEnabled)
            webRTCClient.setAudioEnabled(false)
            webRTCClient.setVideoEnabled(false)
            if cameraManager.isCapturing { webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventMuted) }
        } else {
            let r = heldRestore ?? (audio: !isMuted, video: true)
            webRTCClient.setAudioEnabled(r.audio && !isMuted)
            webRTCClient.setVideoEnabled(r.video)
            if cameraManager.isCapturing { webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventUnmuted) }
            heldRestore = nil
        }
        linia2Tick()
    }

    /// Картинка-в-картинке для видеозвонка (iOS 15+): при сворачивании приложения видео собеседника — в окне PiP.
    func linia2SetupPiP() {
        guard pip == nil else { return }
        if l2PipV2 {
            l2SetupPipV2()
            return
        }
        if #available(iOS 15.0, *), AVPictureInPictureController.isPictureInPictureSupported() {
            let p = Linia2CallPiP(sourceView: remoteView)
            webRTCClient.addRemoteRenderer(p.renderer)
            pip = p
        }
    }
}

/// Вертикальный градиент (затемнение под кнопками звонка).
final class L2GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    init(colors: [UIColor]) {
        super.init(frame: .zero)
        (layer as? CAGradientLayer)?.colors = colors.map { $0.cgColor }
    }
    required init?(coder: NSCoder) { return nil }
}


// MARK: - LINIA2 (вариант Б): выбор движка звонка
//
// WKWebView в фоне (звонок принят из CallKit на заблокированном экране, приложение не активно) не даёт
// getUserMedia: звонок 27.11 16:09 (id 596) — ни одного события JS; 27.11 18:51 (id 760) — ждали didBecomeActive,
// accept не ушёл, гость слышал гудки и сбросил. Поэтому:
//  • приложение не активно — СРАЗУ нативный движок (engine=native-bg), accept/offer без ожидания;
//    приложение потом стало активным, а нативный за kWebSwitchAfter с так и не соединился (ICE) — бесшовный
//    переход на WKWebView (switch-to-web): hang-up не шлём, в JS новое соединение, offer/answer заново по той же
//    сигнализации (тот же seq, новые ufrag/pwd и DTLS — как ICE restart), удалённые кандидаты — в новое соединение;
//    выключается флагом features.webCallSwitch=false (без сборки);
//  • приложение активно — страница запускается, ждём от неё «ready» до kWebWaitReady с; нет — нативный движок.
private var linia2EngineChosenKey: UInt8 = 0
private var linia2SwitchKey: UInt8 = 0

/// Состояние перехода «нативный → WKWebView» (на экран звонка).
private final class L2WebSwitchState {
    var nativeBgAt: Date?
    var activeAt: Date?
    var timer: Timer?
    var switching = false
    var startedAt: Date?
    var why = ""
}

extension CallViewController {
    static let kWebWaitReady: TimeInterval = 6
    /// Нативный движок (ответ из фона) не соединился за столько секунд — переход на WKWebView, когда приложение активно.
    static let kWebSwitchAfter: TimeInterval = 8
    /// Дольше этого после ответа переход не делаем (звонок уже идёт или завершится сам).
    static let kWebSwitchWindow: TimeInterval = 60
    /// После перехода ICE нового соединения не connected за столько секунд — ICE restart (если звонок соединялся).
    static let kWebSwitchConnectTimeout: TimeInterval = 15

    var linia2EngineChosen: Bool {
        get { (objc_getAssociatedObject(self, &linia2EngineChosenKey) as? Bool) ?? false }
        set { objc_setAssociatedObject(self, &linia2EngineChosenKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }

    private var l2Switch: L2WebSwitchState {
        if let s = objc_getAssociatedObject(self, &linia2SwitchKey) as? L2WebSwitchState { return s }
        let s = L2WebSwitchState()
        objc_setAssociatedObject(self, &linia2SwitchKey, s, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return s
    }

    static func appStateName() -> String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .background: return "background"
        default: return "inactive"
        }
    }

    /// Автотест (-l2-uitest, L2_FORCE_WEB_SWITCH=1): переход на WKWebView через 2 с после выхода на экран, даже если
    /// нативный движок соединился — проверка самого перехода против настоящего собеседника.
    private static var forceWebSwitch: Bool {
        ProcessInfo.processInfo.arguments.contains("-l2-uitest") && ProcessInfo.processInfo.environment["L2_FORCE_WEB_SWITCH"] == "1"
    }

    func linia2ChooseEngine(then proceed: @escaping () -> Void) {
        var done = false
        let finish: (Bool, String) -> Void = { [weak self] useWeb, reason in
            guard let self = self, !done else { return }
            done = true
            self.linia2EngineChosen = true
            if !useWeb { self.webRTCClient.linia2DisableWebEngine(reason: reason) }
            guard !self.closed else { return }
            proceed()
        }
        guard UIApplication.shared.applicationState == .active else {
            // Не ждём выхода на экран: accept уходит сразу, разговор — на нативном движке.
            done = true
            linia2EngineChosen = true
            diag?.add(["type": "engine", "name": "native-bg", "app": Self.appStateName()])
            Linia2TestProbe.nativeBg += 1
            guard !closed else { return }
            proceed()
            linia2ArmWebSwitch()
            return
        }
        diag?.add(["type": "web-load-start", "app": Self.appStateName()])
        webRTCClient.linia2EnableWebEngine(audioOnly: isAudioOnlyCall, caller: callDirection == .outgoing,
                                           video: !isAudioOnlyCall && !cameraDenied)
        guard let w = webRTCClient.web else { finish(false, "no-engine"); return }
        if w.isReady { finish(true, ""); return }
        w.onReady = { finish(true, "") }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.kWebWaitReady) {
            finish(false, "not-ready app=" + Self.appStateName())
        }
    }

    // MARK: Переход «нативный → WKWebView» (ответ из фона)

    func linia2ArmWebSwitch() {
        guard Linia2WebCallEngine.enabled else { return }
        guard Linia2Config.shared.feature("webCallSwitch", default: true) else {
            diag?.add(["type": "switch-to-web", "state": "off"])
            return
        }
        let st = l2Switch
        st.nativeBgAt = Date()
        st.timer?.invalidate()
        st.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            self.linia2CheckWebSwitch(t)
        }
    }

    private func linia2CheckWebSwitch(_ t: Timer) {
        let st = l2Switch
        guard let since = st.nativeBgAt, !closed, !connectionLost, !webRTCClient.isWebEngine else { t.invalidate(); return }
        let forced = Self.forceWebSwitch
        let elapsed = Date().timeIntervalSince(since)
        if elapsed > Self.kWebSwitchWindow {
            diag?.add(["type": "switch-to-web", "state": "skip", "why": "window", "ms": Int(elapsed * 1000)])
            t.invalidate()
            return
        }
        if webRTCClient.linia2Established && !forced {
            diag?.add(["type": "switch-to-web", "state": "skip", "why": "native-connected", "ms": Int(elapsed * 1000)])
            t.invalidate()
            return
        }
        guard UIApplication.shared.applicationState == .active else { st.activeAt = nil; return }
        if st.activeAt == nil {
            st.activeAt = Date()
            diag?.add(["type": "switch-to-web", "state": "app-active", "ms": Int(elapsed * 1000), "ice": webRTCClient.iceStateName])
        }
        // Первый обмен offer/answer нативного движка завершён, сигнализация на связи.
        guard !st.switching, callInitialSetupComplete, !wsDown, callSeqId > 0, let activeAt = st.activeAt else { return }
        if forced {
            guard Date().timeIntervalSince(activeAt) >= 2 else { return }
        } else {
            guard Date().timeIntervalSince(activeAt) >= 0.5, elapsed >= Self.kWebSwitchAfter else { return }
        }
        t.invalidate()
        linia2SwitchToWeb(why: forced ? "forced-test" : "native-not-connected")
    }

    /// Переход посреди звонка: страница движка грузится, пока работает нативный; готова — нативное соединение
    /// закрывается (без hang-up), в JS — новое соединение и offer по той же сигнализации.
    func linia2SwitchToWeb(why: String) {
        let st = l2Switch
        guard !st.switching, !closed, !webRTCClient.isWebEngine else { return }
        st.switching = true
        let t0 = Date()
        let sinceBg = st.nativeBgAt.map { Int(t0.timeIntervalSince($0) * 1000) } ?? -1
        diag?.add(["type": "switch-to-web", "state": "start", "why": why, "ms": sinceBg, "ice": webRTCClient.iceStateName])
        guard let w = webRTCClient.linia2PrepareWebSwitch() else {
            diag?.add(["type": "switch-to-web", "state": "fail", "why": "no-engine"])
            st.switching = false
            return
        }
        var done = false
        let commit: () -> Void = { [weak self] in
            guard let self = self, !done else { return }
            done = true
            self.linia2CommitWebSwitch(why: why, t0: t0)
        }
        if w.isReady { commit(); return }
        w.onReady = commit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.kWebWaitReady) { [weak self] in
            guard let self = self, !done else { return }
            done = true
            self.webRTCClient.linia2CancelWebSwitch()
            self.l2Switch.switching = false
            self.diag?.add(["type": "switch-to-web", "state": "fail", "why": "not-ready", "ms": Int(Date().timeIntervalSince(t0) * 1000)])
        }
    }

    private func linia2CommitWebSwitch(why: String, t0: Date) {
        let st = l2Switch
        guard !closed else { webRTCClient.linia2CancelWebSwitch(); return }
        let wasVideo = !isAudioOnlyCall && !cameraDenied && cameraManager.isCapturing
        // Нативные камера, картинка-в-картинке и окна видео — выключить: дальше всё рисует и снимает страница.
        if cameraManager.isCapturing { cameraManager.stopCapture() }
        if #available(iOS 15.0, *), let p = self.pip as? Linia2CallPiP {
            webRTCClient.removeRemoteRenderer(p.renderer)
            p.stop()
        }
        l2StopPipV2()
        l2PipV2 = false   // дальше камерой и фоном владеет страница — как в 1026
        l2BgCamTimer?.invalidate()
        l2BgCamTimer = nil
        pip = nil
        guard webRTCClient.linia2CommitWebSwitch(audioOnly: isAudioOnlyCall, caller: callDirection == .outgoing, video: wasVideo) else {
            st.switching = false
            diag?.add(["type": "switch-to-web", "state": "fail", "why": "commit"])
            return
        }
        cameraManager.web = webRTCClient.web
        cameraManager.isCapturing = wasVideo
        for container in [localView, remoteView] {
            guard let c = container else { continue }
            for sv in c.subviews where sv is RTCVideoRenderer { sv.removeFromSuperview() }
        }
        remoteRenderer = nil
        localView.backgroundColor = .clear
        if let nw = webRTCClient.web {
            nw.attach(to: view, below: remoteView)
            linia2UpdateWebLayout()
            if remoteVideoLive {
                nw.call("setRemoteVisible", true)
                remoteView.isHidden = true
            }
        }
        webRTCClient.setAudioEnabled(!isMuted && !isHeld)
        guard webRTCClient.createPeerConnection(withDataChannel: true) else {
            diag?.add(["type": "switch-to-web", "state": "fail", "why": "createPC"])
            return
        }
        // Тот же порядок m= (audio, video, application), что у собеседника; новые ufrag/pwd и DTLS — как ICE restart.
        webRTCClient.makeInitialOffer()
        st.startedAt = t0
        st.why = why
        Linia2TestProbe.callEngine = 2
        Linia2TestProbe.webSwitches += 1
        diag?.add(["type": "switch-to-web", "state": "offer", "why": why, "ms": Int(Date().timeIntervalSince(t0) * 1000)])
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.kWebSwitchConnectTimeout) { [weak self] in
            guard let self = self, !self.closed, let s = self.l2Switch.startedAt, s == t0 else { return }
            self.diag?.add(["type": "switch-to-web", "state": "timeout", "why": why, "ice": self.webRTCClient.iceStateName])
            if self.webRTCClient.linia2Established {
                self.needIceRestart = true
                self.linia2SetLinkState(ice: true, reason: "switch-timeout")
                self.linia2MaybeRestartIce()
            }
        }
    }

    /// ICE соединения WKWebView после перехода — connected: в диагностику (сколько заняло).
    func linia2NoteWebSwitchConnected() {
        let st = l2Switch
        guard let t0 = st.startedAt, webRTCClient.isWebEngine else { return }
        st.startedAt = nil
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        Linia2TestProbe.webSwitchIceMs = ms
        diag?.add(["type": "switch-to-web", "state": "connected", "why": st.why, "ms": ms])
    }
}


// MARK: - LINIA2_AUDIO (next24): сторож звука
//
// Через 2 с после ответа / «accepted» / соединения: нет активной аудиосессии (CallKit didActivate не пришёл) или
// аудиомодуль WebRTC выключен, или при ICE connected — 0 отправленных байт аудио (outbound-rtp bytesSent = 0) /
// пакеты собеседника приходят, а воспроизведения нет (totalSamplesReceived = 0) → перезапуск звука
// (CallManager.linia2RestartAudio: своя активация сессии + перезапуск isAudioEnabled), до 2 раз за звонок.
// Каждое срабатывание — событие «audio-watchdog» с причиной в call_diag. Звонок на WKWebView не трогаем
// (звук ведёт WebKit — иначе тишина в обе стороны, как 27.11).
extension CallViewController {
    func linia2ArmAudioWatchdog(after seconds: TimeInterval, trigger: String) {
        guard Linia2CallFlags.audioWatchdog else { return }
        linia2AudioWatchGen += 1
        let gen = linia2AudioWatchGen
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self = self, self.linia2AudioWatchGen == gen else { return }
            self.linia2AudioWatchdogCheck(trigger: trigger)
        }
    }

    private func linia2AudioWatchdogCheck(trigger: String) {
        guard !closed, !connectionLost, webRTCClient.web == nil, !CallManager.linia2WebAudio else { return }
        let rtc = RTCAudioSession.sharedInstance()
        let sessionOK = !CallManager.useCallKit || CallManager.linia2AudioActive || CallManager.linia2SelfActivated
        let moduleOK = !rtc.useManualAudio || rtc.isAudioEnabled
        if !sessionOK || !moduleOK {
            linia2AudioWatchdogFire(reason: !sessionOK ? "no-session" : "audio-disabled", trigger: trigger, extra: [:])
            return
        }
        guard webRTCClient.iceIsConnected else { return }   // байты — только при соединении
        webRTCClient.statistics { [weak self] report in
            var sent: Double = -1, rxPkts: Double = 0, samples: Double = 0
            for (_, st) in report.statistics {
                let v = st.values
                let kind = (v["kind"] as? String) ?? (v["mediaType"] as? String) ?? ""
                guard kind == "audio" else { continue }
                if st.type == "outbound-rtp" { sent = max(sent, 0) + ((v["bytesSent"] as? NSNumber)?.doubleValue ?? 0) }
                if st.type == "inbound-rtp" {
                    rxPkts += (v["packetsReceived"] as? NSNumber)?.doubleValue ?? 0
                    samples += (v["totalSamplesReceived"] as? NSNumber)?.doubleValue ?? 0
                }
            }
            DispatchQueue.main.async {
                guard let self = self, !self.closed else { return }
                let sendingExpected = !self.isMuted && !self.isHeld && !self.micDenied
                let extra: [String: Any] = ["bytesSent": Int(max(sent, 0)), "rxPkts": Int(rxPkts), "samples": Int(samples)]
                if sendingExpected && sent == 0 {
                    self.linia2AudioWatchdogFire(reason: "no-bytes-sent", trigger: trigger, extra: extra)
                } else if rxPkts > 50 && samples == 0 && !self.isHeld {
                    self.linia2AudioWatchdogFire(reason: "no-playout", trigger: trigger, extra: extra)
                } else if self.linia2AudioWatchRestarts > 0 {
                    var ev: [String: Any] = ["type": "audio-watchdog", "state": "ok", "trigger": trigger]
                    for (k, v) in extra { ev[k] = v }
                    self.diag?.add(ev)
                }
            }
        }
    }

    private func linia2AudioWatchdogFire(reason: String, trigger: String, extra: [String: Any]) {
        var ev: [String: Any] = ["type": "audio-watchdog", "reason": reason, "trigger": trigger,
                                 "callkit": CallManager.linia2AudioActive ? 1 : 0, "self": CallManager.linia2SelfActivated ? 1 : 0,
                                 "rtcAudio": RTCAudioSession.sharedInstance().isAudioEnabled ? 1 : 0,
                                 "app": UIApplication.shared.applicationState == .active ? "active" : "bg"]
        for (k, v) in extra { ev[k] = v }
        guard linia2AudioWatchRestarts < 2 else {
            ev["state"] = "gave-up"
            if !(diag?.has("audio-watchdog-gave-up") ?? true) { diag?.add(["type": "audio-watchdog-gave-up", "reason": reason]) }
            diag?.add(ev)
            return
        }
        linia2AudioWatchRestarts += 1
        let r = CallManager.linia2RestartAudio(audioOnly: isAudioOnlyCall, attempt: linia2AudioWatchRestarts)
        for (k, v) in r { ev[k] = v }
        ev["state"] = "restart"
        diag?.add(ev)
        diag?.add(["type": "audio-activate", "src": "watchdog", "reason": reason, "ok": (r["activate"] as? String) != "err" ? 1 : 0])
        L2Log.event("l2_audio_watchdog", ["reason": reason, "trigger": trigger, "n": linia2AudioWatchRestarts])
        CallManager.setOutputPort(audioOutput)
        // Проверить снова через 2,5 с (до 2 перезапусков).
        linia2ArmAudioWatchdog(after: 2.5, trigger: "recheck")
    }
}


// MARK: - LINIA2 (next24): лестница маскировки — переход на следующую ступень, пока звонок не соединился
//
// Звонящий: ответ собеседника применён, а медиа нет (нет first-audio/кадра) и ICE не connected 5 с (на следующих
// ступенях — 6 с) — ICE restart со следующей ступенью (relay + только её URL); ступень уходит собеседнику в offer
// (поле l2stage), iOS-собеседник переходит на неё же. Принимающий сам не переключает (без встречных offer).
// Соединение без TURN (данных не было) и TURN пришёл позже — тоже ICE restart (на текущей ступени).
extension CallViewController {
    static let kStageFirstWait: TimeInterval = 5
    static let kStageNextWait: TimeInterval = 6

    func linia2LadderTick() {
        guard !closed, !connectionLost, started, callDirection == .outgoing, !webRTCClient.isWebEngine,
              connectedAt == nil, linia2MediaAt == nil, !webRTCClient.linia2Established, callSeqId > 0,
              let answered = webRTCClient.linia2AnswerAppliedAt, !webRTCClient.iceIsConnected,
              webRTCClient.signalingIsStable, Cache.tinode.isConnected else { return }
        let since = webRTCClient.linia2StageSwitchedAt.map { max($0, answered) } ?? answered
        // LINIA2 (1025): сотовая сеть — нет медиа через ~3,5 с после ответа: ICE restart только через TURN (все relay-URL).
        if Linia2CallFlags.cellRelayRestart, Linia2CallLadder.isCellular, !l2CellRelayTried, webRTCClient.linia2StageSwitchedAt == nil,
           !webRTCClient.linia2IceStageNow.relayOnly, Date().timeIntervalSince(answered) >= Linia2CallFlags.cellRelayAfter {
            l2CellRelayTried = true
            if webRTCClient.linia2RestartIce(relayOnly: true, stage: nil, reason: "cell-relay") {
                webRTCClient.linia2StageSwitchedAt = Date()
                diag?.add(["type": "stage", "id": "cell-relay", "reason": "no-media-cellular"])
            }
            return
        }
        let wait = webRTCClient.linia2StageSwitchedAt == nil ? Self.kStageFirstWait : Self.kStageNextWait
        guard Date().timeIntervalSince(since) >= wait else { return }
        let plan = webRTCClient.linia2Plan
        let next = webRTCClient.linia2StageIndex + 1
        if next < plan.count {
            _ = webRTCClient.linia2RestartIce(relayOnly: plan[next].relayOnly, stage: plan[next], reason: "no-media")
        } else if webRTCClient.linia2TurnLate {
            webRTCClient.linia2TurnLate = false
            _ = webRTCClient.linia2RestartIce(relayOnly: false, stage: webRTCClient.linia2IceStageNow, reason: "turn-late")
        } else {
            // Ступени кончились — дальше обычные правила (таймаут соединения).
            webRTCClient.linia2StageSwitchedAt = .distantFuture
        }
    }

    /// Ступень для ICE restart при переподключении (attempt — номер попытки с 0).
    func linia2RestartStage(attempt: Int) -> Linia2IceStage? {
        guard !webRTCClient.isWebEngine else { return nil }
        let plan = webRTCClient.linia2Plan
        let relays = plan.filter { $0.relayOnly }
        guard !relays.isEmpty else { return nil }
        let cur = webRTCClient.linia2IceStageNow
        var first = cur.relayOnly ? cur : relays[0]
        if attempt == 0 { return first }
        if attempt == 1, let i = relays.firstIndex(of: first) {
            first = relays[(i + 1) % relays.count]
            return first
        }
        return .direct
    }
}

// MARK: - LINIA2 (next24, 1.3): сигнализация звонка — пинг каждые 10 с
//
// Сервер Tinode держит веб-сокет, только пока клиент отвечает pong на его ping (раз в 49,5 с, ожидание — до 55 с от
// прошлого pong; обычные сообщения срок НЕ продлевают). На сотовой сети (Free, роуминг) pong опаздывал — сервер
// закрыл сессию ровно через 55 с после её начала (19:37:24 → 19:38:19) и сразу завершил звонок («terminating call»).
// Во время звонка: каждые 10 с — пинг; два подряд без ответа — переподключение сигнализации (раньше узнаём об
// обрыве); на сотовой сети звонок идёт через lp-h3 (Linia2CallSignaling), где этой проблемы нет.
extension CallViewController {
    func linia2SignalingTick() {
        guard started, !closed, !connectionLost, !wsDown, !linia2SigPingBusy, !Linia2CallSignaling.switching else { return }
        if let at = linia2SigPingAt, Date().timeIntervalSince(at) < 10 { return }
        linia2SigPingAt = Date()
        linia2SigPingBusy = true
        let t0 = Date()
        Cache.tinode.linia2PingSignaling(timeout: 8) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.linia2SigPingBusy = false
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if ok {
                    if self.linia2SigPingFails > 0 || ms > 3000 {
                        self.diag?.add(["type": "sig-ping", "ok": 1, "ms": ms, "fails": self.linia2SigPingFails])
                    }
                    self.linia2SigPingFails = 0
                    return
                }
                self.linia2SigPingFails += 1
                self.diag?.add(["type": "sig-ping", "ok": 0, "ms": ms, "fails": self.linia2SigPingFails,
                                "tr": Cache.tinode.linia2RouteStatus?.netProtocol ?? ""])
                if self.linia2SigPingFails >= 2, !self.closed {
                    self.linia2SigPingFails = 0
                    self.diag?.add(["type": "sig-reconnect", "reason": "ping"])
                    DispatchQueue.global(qos: .userInitiated).async { _ = Cache.tinode.reconnectNow(interactively: true, reset: true) }
                }
            }
        }
    }
}

// MARK: - LINIA2 (1025): сигнализация v2 (call-sig), «Соединено» по медиа, «Не удалось соединиться», качество связи
//
// Провал 1024 (01.12 10:51): offer звонящего не дошёл до принимающего через Tinode; принимающий переподключил сигнализацию
// и повторил accept — Tinode повторный accept не пересылает (участников уже 2), звонящий offer не повторил: 30 с «Обмен
// ключами», 0 байт. Теперь: каждый сигнал — через Tinode И call-sig (один id, дубли отбрасываются); принимающий читает offer
// с сервера сразу при «Принять» и раз в 1 с; нет offer 3 с — offer-req (call-sig + Tinode linia2-offer-req), звонящий
// повторяет offer; сигнализацию во время установки не рвём (features.callNoOfferReconnect=false). Таймер — только когда
// ICE connected и растут входящие И исходящие аудиобайты; 15 с без этого — «Не удалось соединиться: нет связи» и
// «Перезвонить» у обоих (hangup reason no-media). Флаги — Linia2CallFlags.
extension CallViewController {
    var l2sig: Linia2CallSig? {
        guard Linia2CallSig.enabled, callSeqId > 0, let name = topic?.name else { return nil }
        if let c = l2sigClient {
            if c.seq != callSeqId { c.seq = callSeqId }
            return c
        }
        let c = Linia2CallSig(topic: name, seq: callSeqId)
        c.onItem = { [weak self] it in self?.l2HandleSrv(it) }
        c.onDiag = { [weak self] ev in self?.diag?.add(ev) }
        l2sigClient = c
        return c
    }

    /// Отправить сигнал через call-sig (с любого потока). remember — запомнить наш последний offer/answer для повтора.
    func l2SendSig(kind: String, id: String, payload: JSONValue?, remember: Bool) {
        let run = { [weak self] in
            guard let self = self else { return }
            var d = (payload.map { Linia2CallSigLogic.any($0) } as? [String: Any]) ?? [:]
            d.removeValue(forKey: "l2id")
            if remember && kind == "offer" { self.l2LastOffer = d }
            if remember && kind == "answer" { self.l2LastAnswer = d }
            self.l2SigStats["sent_" + kind, default: 0] += 1
            self.l2sig?.send(kind: kind, id: id, payload: d)
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    /// Дубль по id (Tinode-копия и call-sig) — false. Диагностика «sig» (без SDP/кандидатов).
    func l2Gate(_ kind: String, _ payload: JSONValue?) -> Bool {
        let via = l2ViaSrv ? "srv" : "tinode"
        var id: String?
        if case .dict(let d)? = payload, case .string(let s)? = d["l2id"] { id = s }
        if let id = id, !l2seen.firstTime(id) {
            l2SigStats["dup_" + kind, default: 0] += 1
            if kind != "cand" { diag?.add(["type": "sig", "via": via, "kind": kind, "dup": 1]) }
            return false
        }
        // Автотест «offer потерялся в Tinode» у принимающего: первый offer из Tinode не применяется.
        if kind == "offer", via == "tinode", Linia2TestHook.dropTinodeOffer, !l2DroppedTinodeOffer, callDirection == .incoming {
            l2DroppedTinodeOffer = true
            diag?.add(["type": "uitest-drop-offer", "dir": "in"])
            return false
        }
        l2SigStats[via + "_" + kind, default: 0] += 1
        if kind != "cand" { diag?.add(["type": "sig", "via": via, "kind": kind, "dup": 0]) }
        return true
    }

    func l2NoteRemoteUfrag(_ sdp: String) {
        guard let u = Linia2CallSigLogic.sdpUfrag(sdp) else { return }
        if let old = l2RemoteUfrag, old != u { l2OldRemoteUfrags.insert(old) }
        l2RemoteUfrag = u
    }

    /// Сигнал собеседника из call-sig.
    func l2HandleSrv(_ it: Linia2CallSigLogic.Item) {
        guard !closed, started else { return }
        var p = it.payload
        p["l2id"] = .string(it.id)
        let payload: JSONValue = .dict(p)
        l2ViaSrv = true
        defer { l2ViaSrv = false }
        switch it.kind {
        case "offer":
            guard callDirection == .incoming || linia2Accepted else { return }
            handleOfferMsg(with: payload)
        case "answer":
            handleAnswerMsg(with: payload)
        case "cand":
            handleIceCandidateMsg(with: payload)
        case "accept":
            guard callDirection == .outgoing, l2Gate("accept", payload) else { return }
            if !linia2Accepted {
                l2SrvAcceptSeen = true
                handleAcceptedMsg()
            } else if !l2SrvAcceptSeen {
                l2SrvAcceptSeen = true   // копия того же accept, что пришёл через Tinode
            } else {
                l2ResendOffer(reason: "re-accept")
            }
        case "offer-req":
            guard callDirection == .outgoing, l2Gate("offer-req", payload) else { return }
            l2ResendOffer(reason: "offer-req")
        case "hangup":
            guard l2Gate("hangup", payload) else { return }
            if case .string(let r)? = it.payload["reason"], r == "no-media" { l2PeerNoMedia = true }
            handleRemoteHangup()
        default:
            break
        }
    }

    /// Звонящий: собеседник просит offer (offer-req / повторный accept). Локальный offer без ответа — переслать его
    /// (новый id); уже stable, а медиа нет — ICE restart.
    func l2ResendOffer(reason: String) {
        guard callDirection == .outgoing, linia2Accepted, !closed, !l2ConnectFailed, !connectionLost,
              Date().timeIntervalSince(l2LastOfferResend) > 1.5 else { return }
        l2LastOfferResend = Date()
        // LINIA2 (next30, features.callNoMidCallRenego): offer уже принят (stable), а медиа идёт / ICE соединён /
        // переподключение уже ведёт сторож — ICE restart по offer-req не делаем (провалы звука и смена пары посреди разговора).
        if Linia2CallFlags.noMidCallRenego, webRTCClient.signalingIsStable,
           l2MediaOK || webRTCClient.iceIsConnected || reconnectingSince != nil || iceRestartPending {
            diag?.add(["type": "offer-req-skip", "reason": reason, "media": l2MediaOK ? 1 : 0,
                       "ice": webRTCClient.iceIsConnected ? 1 : 0, "rc": reconnectingSince != nil ? 1 : 0])
            return
        }
        if !webRTCClient.signalingIsStable, let last = l2LastOffer, let v = Linia2CallSigLogic.jsonValue(last) {
            let id = Linia2CallSigLogic.newId("offer")
            var pv = v
            if case .dict(var d) = v { d["l2id"] = .string(id); pv = .dict(d) }
            diag?.add(["type": "offer-resent", "reason": reason])
            topic?.videoCall(event: "offer", seq: callSeqId, payload: pv)
            l2SendSig(kind: "offer", id: id, payload: pv, remember: false)
        } else if !l2MediaOK, webRTCClient.hasPeerConnection {
            diag?.add(["type": "offer-resent", "reason": reason, "restart": 1])
            _ = webRTCClient.linia2RestartIce(relayOnly: false, stage: webRTCClient.isWebEngine ? nil : webRTCClient.linia2IceStageNow,
                                              reason: reason)
        }
    }

    /// Принимающий: тот же offer пришёл снова — переслать прежний answer (новый id).
    func l2ResendAnswer() {
        guard let last = l2LastAnswer, let v = Linia2CallSigLogic.jsonValue(last) else { return }
        let id = Linia2CallSigLogic.newId("answer")
        var pv = v
        if case .dict(var d) = v { d["l2id"] = .string(id); pv = .dict(d) }
        diag?.add(["type": "answer-resent"])
        topic?.videoCall(event: "answer", seq: callSeqId, payload: pv)
        l2SendSig(kind: "answer", id: id, payload: pv, remember: false)
    }

    /// Раз в секунду (linia2Tick): опрос call-sig, offer-req, «Не удалось соединиться», «пик-пик» при переподключении.
    func l2Tick() {
        guard started, !closed, !l2ConnectFailed else { return }
        // Опрос call-sig.
        if let sig = l2sig {
            if callDirection == .outgoing && !linia2Accepted {
                sig.fetch(minInterval: 1.9)           // ждём accept (Tinode мог его потерять)
            } else if !l2MediaOK || reconnectingSince != nil || iceRestartPending {
                sig.fetch(minInterval: 0.9)           // установка / переподключение
            } else {
                sig.fetch(minInterval: 4.9)           // разговор идёт: редкая проверка
            }
        }
        // Принимающий: offer не пришёл 3 с после «Принять» — offer-req (до 4 раз, каждые 3 с). Только пока offer не получен
        // и соединения нет; после этого — больше никогда в этом звонке (next30: раньше diag.has("offer") «забывал» offer).
        if callDirection == .incoming, l2OfferReqs < 4,
           l2OfferReceived || l2MediaOK || webRTCClient.iceIsConnected || linia2WasConnected {
            l2OfferReqs = 4
        }
        if callDirection == .incoming, let st = l2ConnectStart, !l2OfferReceived, l2OfferReqs < 4,
           Date().timeIntervalSince(st) >= Double(3 * (l2OfferReqs + 1)) {
            l2OfferReqs += 1
            diag?.add(["type": "offer-req", "n": l2OfferReqs])
            topic?.videoCall(event: "linia2-offer-req", seq: callSeqId, payload: nil)
            l2SendSig(kind: "offer-req", id: Linia2CallSigLogic.newId("offer-req"), payload: .dict([:]), remember: false)
        }
        // 15 с от «Принять»/«accepted» без медиа — «Не удалось соединиться: нет связи».
        if Linia2CallFlags.timerOnMedia, !l2MediaOK, !connectionLost, let st = l2ConnectStart,
           Date().timeIntervalSince(st) >= Linia2CallFlags.connectFailSeconds {
            l2ConnectFail(remote: false)
            return
        }
        // «Пик-пик» каждые ~2 с, пока идёт переподключение.
        if let since = reconnectingSince, Linia2CallFlags.reconnectBeeps, !isHeld,
           Date().timeIntervalSince(since) > 1.5, Date().timeIntervalSince(l2BeepAt) >= 2 {
            l2BeepAt = Date()
            l2PlayBeep()
        }
    }

    /// next30 (callGlareMerge): приглашение отклонено сервером. 486 — собеседник занят или встречный вызов: ждём его входящий
    /// до ~3,5 с (CallManager примет его автоматически и закроет этот экран); нет — «Собеседник сейчас занят», закрыть через 2 с.
    /// Другие ошибки — понятный текст и закрытие через 2 с (экран не висит на «Соединение с сервером…»).
    func l2InviteFailed(code: Int, err: Error?) {
        guard !closed, callSeqId <= 0 else { return }
        diag?.add(["type": "invite-failed", "code": code])
        L2Log.event("l2_call_invite_failed", ["code": code])
        if code == 486, let name = topic?.name {
            Linia2TestProbe.inviteBusy += 1
            if Cache.callManager.linia2OutgoingBusy(topic: name) { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                guard let self = self, !self.closed, self.callSeqId <= 0 else { return }
                Cache.callManager.linia2GlareGiveUp(topic: name)
                self.l2ShowInviteFailed("Собеседник сейчас занят")
            }
            return
        }
        if let e = err as? TinodeError, case .notConnected = e {
            l2ShowInviteFailed("Нет связи с сервером")
        } else {
            l2ShowInviteFailed(code > 0 ? "Не удалось позвонить (\(code))" : "Не удалось позвонить")
        }
    }

    func l2ShowInviteFailed(_ text: String) {
        guard !closed else { return }
        l2InviteFailText = text
        linia2RingbackWanted = false
        playSoundEffect(nil)
        stateLabel.text = text
        UIAccessibility.post(notification: .announcement, argument: text)
        if viewIfLoaded?.window == nil { UiUtils.showToast(message: text) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self = self, !self.closed, self.callSeqId <= 0 else { return }
            self.handleCallClose()
        }
    }

    /// «Не удалось соединиться: нет связи» + «Перезвонить». Собеседнику — hangup с причиной no-media (Tinode + call-sig).
    func l2ConnectFail(remote: Bool) {
        guard !closed, !l2ConnectFailed else { return }
        l2ConnectFailed = true
        connectionLost = true   // остановить переподключение, лестницу, сторожей
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        diag?.add(["type": "connect-fail", "remote": remote ? 1 : 0,
                   "ms": l2ConnectStart.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1])
        L2Log.event("l2_call_connect_fail", ["remote": remote ? 1 : 0, "dir": callDirection == .outgoing ? "out" : "in"])
        if !remote && callSeqId > 0 {
            topic?.videoCall(event: "linia2-noconnect", seq: callSeqId, payload: nil)
            l2SendSig(kind: "hangup", id: Linia2CallSigLogic.newId("hangup"), payload: .dict(["reason": .string("no-media")]), remember: false)
            if ownsCall { topic?.videoCall(event: "hang-up", seq: callSeqId) }
        }
        playSoundEffect("call-end")
        webRTCClient.linia2MuteAllForClose()
        if ownsCall { Cache.callManager.failCallInProgress() }
        stateLabel.text = linia2ScreenStatusText
        stateLabel.textColor = linia2StatusColor
        Linia2CallCenter.shared.refreshBanner()
        UIAccessibility.post(notification: .announcement, argument: "Не удалось соединиться: нет связи")
        l2ShowRetry()
        // Экран сам закрывается через 30 с.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self = self, !self.closed else { return }
            self.handleCallClose(remoteEnded: true)
        }
        if viewIfLoaded?.window == nil { UiUtils.showToast(message: "Не удалось соединиться: нет связи") }
    }

    private func l2ShowRetry() {
        guard l2RetryButton == nil, isViewLoaded else { return }
        let b = UIButton(type: .system)
        b.setTitle("Перезвонить", for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        b.setTitleColor(Self.background, for: .normal)
        b.backgroundColor = Self.mint
        b.layer.cornerRadius = 24
        b.accessibilityIdentifier = "l2.call.retry"
        b.translatesAutoresizingMaskIntoConstraints = false
        b.addTarget(self, action: #selector(l2RetryTapped), for: .touchUpInside)
        view.addSubview(b)
        NSLayoutConstraint.activate([
            b.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            b.topAnchor.constraint(equalTo: stateLabel.bottomAnchor, constant: 20),
            b.widthAnchor.constraint(equalToConstant: 200),
            b.heightAnchor.constraint(equalToConstant: 48),
        ])
        l2RetryButton = b
    }

    @objc func l2RetryTapped() {
        guard let name = topic?.name else { return }
        let kind: Linia2Root.CallKind = isAudioOnlyCall ? .audio : .video
        diag?.add(["type": "retry"])
        handleCallClose(remoteEnded: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Linia2Root.openChat(name, call: kind) }
    }

    /// События linia2-* от собеседника (через Tinode).
    func linia2InfoEvent(_ event: String, payload: JSONValue?) {
        guard started, !closed else { return }
        switch event {
        case "linia2-offer-req":
            diag?.add(["type": "sig", "via": "tinode", "kind": "offer-req", "dup": 0])
            if callDirection == .outgoing { l2ResendOffer(reason: "offer-req") }
        case "linia2-noconnect":
            l2PeerNoMedia = true
        case "linia2-peer-net":
            var bad = false
            if case .dict(let d)? = payload, let b = d["bad"] {
                switch b {
                case .int(let v): bad = v != 0
                case .int64(let v): bad = v != 0
                case .double(let v): bad = v != 0
                case .bool(let v): bad = v
                default: break
                }
            }
            l2PeerBadUntil = bad ? Date().addingTimeInterval(35) : nil
            stateLabel.text = linia2ScreenStatusText
        case "linia2-away":
            l2PeerBadUntil = Date().addingTimeInterval(35)
            stateLabel.text = linia2ScreenStatusText
        case "linia2-back":
            l2PeerBadUntil = nil
        default:
            break
        }
    }

    /// Сообщить собеседнику «у меня плохая связь / связь вернулась» (Tinode linia2-peer-net).
    func l2NotifyPeerNet(bad: Bool) {
        guard Linia2CallFlags.peerNetNotice, callSeqId > 0, bad != l2PeerNetSent else { return }
        l2PeerNetSent = bad
        topic?.videoCall(event: "linia2-peer-net", seq: callSeqId, payload: .dict(["bad": .int(bad ? 1 : 0)]))
    }

    /// Итог сигнализации — одним событием в диагностику.
    func l2SigSummary() {
        guard !l2SigStats.isEmpty || l2sigClient != nil else { return }
        var ev: [String: Any] = ["type": "sig-sum"]
        for (k, v) in l2SigStats { ev[k] = v }
        if let c = l2sigClient { ev["srv_sent"] = c.sent; ev["srv_got"] = c.fetched; ev["srv_dead"] = c.dead ? 1 : 0 }
        diag?.add(ev)
    }

    /// Статистика (раз в 1–2 с после ICE connected): «медиа идёт» по росту аудиобайт в обе стороны.
    func l2MediaSample(rx: Double, tx: Double) {
        guard !l2MediaOK, !closed, !l2ConnectFailed else { return }
        let txExpected = !isMuted && !isHeld && !micDenied
        if l2MediaFlow.sample(rx: rx, tx: tx, iceConnected: webRTCClient.iceIsConnected, txExpected: txExpected) {
            l2MediaOK = true
            Linia2TestProbe.callRenegoAfterMedia = 0
            diag?.add(["type": "media-ok", "rx": Int(rx), "tx": Int(tx),
                       "ms": l2ConnectStart.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1])
            linia2MediaArrived(force: true)
        }
    }

    /// «Пик-пик» (два коротких сигнала 880 Гц) — на время переподключения.
    func l2PlayBeep() {
        if l2BeepPlayer == nil, let d = Self.l2BeepWav { l2BeepPlayer = try? AVAudioPlayer(data: d) }
        l2BeepPlayer?.volume = 0.35
        l2BeepPlayer?.currentTime = 0
        l2BeepPlayer?.play()
    }

    static let l2BeepWav: Data? = {
        let rate = 16000
        var pcm: [Int16] = []
        func tone(_ ms: Int) { for i in 0..<(rate * ms / 1000) { pcm.append(Int16(sin(Double(i) * 2 * .pi * 880 / Double(rate)) * 9000)) } }
        func gap(_ ms: Int) { pcm += [Int16](repeating: 0, count: rate * ms / 1000) }
        tone(110); gap(90); tone(110)
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(pcm.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        pcm.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }()

    /// Качество (адаптация видео и звука) по замеру: bad/veryBad — пороги callBadNetRttMs / 5 %.
    func l2AdaptMedia(rttMs: Double, loss: Double) {
        guard !webRTCClient.isWebEngine, !closed else { return }
        let lim = Linia2CallFlags.badRttMs, lossLim = Linia2CallFlags.badLossPct / 100
        let bad = Linia2NetQuality.isBad(rttMs: rttMs, loss: loss, rttLimitMs: lim, lossLimit: lossLim)
        let veryBad = Linia2NetQuality.isVeryBad(rttMs: rttMs, loss: loss, rttLimitMs: lim, lossLimit: lossLim)
        // Звук: старт ~20 кбит/с; хорошая связь 10 с — до 32; плохая — 16.
        if Linia2CallFlags.audioAdaptive {
            if bad { l2GoodSince = nil } else if l2GoodSince == nil { l2GoodSince = Date() }
            let start = Int(Linia2CallFlags.audioStartKbps * 1000)
            let want = bad ? min(start, 16000) : ((l2GoodSince.map { Date().timeIntervalSince($0) >= 10 } ?? false) ? 32000 : start)
            webRTCClient.linia2SetAudioMaxBitrate(want)
        }
        // Видео: ступени; при сильной деградации — выключить (звук важнее) с уведомлением.
        guard Linia2CallFlags.videoAdaptive, !isAudioOnlyCall, cameraManager.isCapturing, !isHeld else { return }
        guard let lvl = l2Video.update(bad: bad, veryBad: veryBad) else { return }
        let wasOff = webRTCClient.l2VideoNetOff
        webRTCClient.linia2ApplyVideoLevel(lvl)
        diag?.add(["type": "video-level", "level": lvl.rawValue, "rtt": Int(rttMs), "loss": Int(loss * 100)])
        if lvl == .off && !wasOff {
            webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventMuted)
            UiUtils.showToast(message: "Плохая связь — видео выключено, звук важнее")
        } else if lvl != .off && wasOff {
            webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventUnmuted)
            UiUtils.showToast(message: "Связь улучшилась — видео снова включено")
        }
    }
}

// MARK: - LINIA2 (1025): исходящее видео (ступени) и потолок аудио
extension WebRTCClient {
    /// Ступень видео: формат камеры (adaptOutputFormat) + потолок битрейта/частоты кадров; .off — отправка видео остановлена.
    func linia2ApplyVideoLevel(_ lvl: Linia2VideoAdapter.Level) {
        guard web == nil else { return }
        l2VideoLevel = lvl
        l2VideoNetOff = lvl == .off
        if lvl != .off { localVideoSource?.adaptOutputFormat(toWidth: lvl.width, height: lvl.height, fps: lvl.fps) }
        guard let pc = localPeer else { return }
        for s in pc.senders where s.track?.kind == "video" {
            let p = s.parameters
            guard !p.encodings.isEmpty else { continue }
            for e in p.encodings {
                e.isActive = lvl != .off
                e.maxBitrateBps = NSNumber(value: lvl == .off ? Linia2VideoAdapter.Level.low.maxBitrate : lvl.maxBitrate)
                e.maxFramerate = NSNumber(value: lvl == .off ? 12 : Int(lvl.fps))
            }
            s.parameters = p
        }
    }

    /// Потолок битрейта аудио (бит/с) — RTCRtpSender parameters.
    func linia2SetAudioMaxBitrate(_ bps: Int) {
        guard web == nil, l2AudioMaxBps != bps, let pc = localPeer else { return }
        l2AudioMaxBps = bps
        for s in pc.senders where s.track?.kind == "audio" {
            let p = s.parameters
            guard !p.encodings.isEmpty else { continue }
            for e in p.encodings { e.maxBitrateBps = NSNumber(value: bps) }
            s.parameters = p
        }
        onDiagEvent?(["type": "audio-cap", "bps": bps])
    }
}

// MARK: - LINIA2 (1027): картинка-в-картинке v2 и камера в фоне (features.callPipVideo)

extension CallViewController {
    /// Окно PiP: видео собеседника (переезжает на новый трек сам), своё видео в углу, события — в call_diag.
    fileprivate func l2SetupPipV2() {
        guard #available(iOS 15.0, *) else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            diag?.add(["type": "pip", "state": "unsupported"])
            // Автотест (симулятор без PiP): счётчик кадров собеседника для крючка l2.call.pip (rvf).
            if Linia2TestHook.enabled, l2TestFrameCounter == nil {
                let c = Linia2TestFrameCounter()
                webRTCClient.linia2AttachExtraRemote(c)
                l2TestFrameCounter = c
            }
            return
        }
        let p = Linia2CallPiPVideo(sourceView: view, peerName: peerNameLabel.text)
        p.onEvent = { [weak self] ev in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if (ev["state"] as? String) == "start" { self.l2PipStartsTotal += 1 }
                self.diag?.add(ev)
            }
        }
        p.onActiveChanged = { [weak self] _ in self?.l2PipTick() }
        webRTCClient.linia2AttachExtraRemote(p.remote)
        webRTCClient.linia2AttachLocal(p.local)
        p.setRemoteLive(!remoteView.isHidden)
        p.setLocalVisible(cameraManager.isCapturing && !isHeld)
        pip = p
        diag?.add(["type": "pip", "state": "ready", "track": webRTCClient.linia2HasRemoteTrack ? 1 : 0])
    }

    fileprivate func l2StopPipV2() {
        if let c = l2TestFrameCounter { webRTCClient.linia2DetachExtraRemote(c); l2TestFrameCounter = nil }
        guard #available(iOS 15.0, *), let p = pip as? Linia2CallPiPVideo else { return }
        webRTCClient.linia2DetachExtraRemote(p.remote)
        webRTCClient.linia2DetachLocal(p.local)
        p.stop()
    }

    /// Ушли в фон во время видеозвонка: камера продолжает снимать, пока это позволяет система (окно PiP).
    /// Нет кадров камеры > 1,5 с или камера прервана — собеседнику «камера на паузе» (video:muted), а не замёрзший кадр;
    /// кадры пошли снова — video:unmuted. Камера в фоне недоступна совсем (iOS 16–17 без entitlement) — пауза сразу.
    fileprivate func l2BackgroundCamera() {
        l2BgCamTimer?.invalidate()
        l2BgCamTimer = nil
        guard !isHeld else { return }
        if !cameraManager.multitaskingEnabled {
            webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventMuted)
            l2BgCamPaused = true
            diag?.add(["type": "cam-bg", "state": "pause", "why": "no-multitasking"])
            return
        }
        l2BgCamTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.l2BgCamCheck() }
    }

    fileprivate func l2ForegroundCamera() {
        l2BgCamTimer?.invalidate()
        l2BgCamTimer = nil
        if l2BgCamPaused { diag?.add(["type": "cam-bg", "state": "foreground"]) }
        l2BgCamPaused = false   // video:unmuted отправит общий обработчик возврата (как в 1026)
    }

    private func l2BgCamCheck(interrupted: Bool = false, why: String = "stall") {
        guard !closed, UIApplication.shared.applicationState != .active else { return }
        guard cameraManager.isCapturing, !isHeld else { l2BgCamPaused = false; return }
        let stalled = interrupted || cameraManager.lastFrameAge > 1.5
        if stalled && !l2BgCamPaused {
            l2BgCamPaused = true
            webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventMuted)
            diag?.add(["type": "cam-bg", "state": "pause", "why": why])
        } else if !stalled && l2BgCamPaused {
            l2BgCamPaused = false
            webRTCClient.sendOverDataChannel(event: WebRTCClient.kVideoEventUnmuted)
            diag?.add(["type": "cam-bg", "state": "resume"])
        }
    }

    /// Система прервала камеру (PiP спрятан, камеру взяло другое приложение…) / прерывание закончилось.
    fileprivate func l2CameraInterruption(_ on: Bool, _ why: String) {
        diag?.add(["type": "cam-interrupt", "state": on ? "start" : "end", "why": why])
        if on {
            if UIApplication.shared.applicationState != .active { l2BgCamCheck(interrupted: true, why: why) }
        } else {
            // Кадры пойдут снова — сторож снимет паузу по первому кадру.
        }
    }

    /// Раз в секунду: своё видео в окне PiP — пока камера включена; тестовый крючок l2.call.pip.
    fileprivate func l2PipTick() {
        guard l2PipV2 else { return }
        var probe: [(String, Int)] = [("v2", 1), ("mt", cameraManager.multitaskingEnabled ? 1 : 0), ("camp", l2BgCamPaused ? 1 : 0),
                                      ("pips", l2PipStartsTotal), ("trk", webRTCClient.linia2HasRemoteTrack ? 1 : 0)]
        if #available(iOS 15.0, *) {
            probe.append(("ok", AVPictureInPictureController.isPictureInPictureSupported() ? 1 : 0))
            if let p = pip as? Linia2CallPiPVideo {
                p.setLocalVisible(cameraManager.isCapturing && !isHeld)
                let r = p.remote.counters, l = p.local.counters
                probe += [("n", 1), ("act", p.isActive ? 1 : 0), ("pipf", r.active), ("rvf", r.total), ("renq", r.enqueued),
                          ("lfails", r.failures), ("lvf", l.total)]
            } else {
                probe.append(("n", 0))
                if let c = l2TestFrameCounter { probe.append(("rvf", c.count)) }
            }
        }
        guard Linia2TestHook.enabled else { return }
        if l2PipProbe == nil {
            let v = UIView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            v.isAccessibilityElement = true
            v.accessibilityIdentifier = "l2.call.pip"
            v.accessibilityLabel = "pip-state"
            v.backgroundColor = .clear
            v.isUserInteractionEnabled = false
            view.addSubview(v)
            l2PipProbe = v
        }
        l2PipProbe?.accessibilityValue = probe.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
    }
}

/// Автотест: считает кадры видео собеседника (симулятор без PiP).
final class Linia2TestFrameCounter: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard frame != nil else { return }
        lock.lock(); n += 1; lock.unlock()
    }
}
