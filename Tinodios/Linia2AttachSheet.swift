//
//  Linia2AttachSheet.swift
//  Линия 2.0 (L2_ATTACH_SHEET): шторка вложений «как в Telegram» вместо меню «Фото или видео / Файл / Отмена».
//
//  • «+» в поле ввода → снизу выезжает шторка (UISheetPresentationController: половина экрана / весь экран,
//    смахнуть вниз — закрыть). На iPad и Mac — форма по центру.
//  • Сверху «ручка», слева круглая «Закрыть», по центру выбор альбома «Недавние ▾».
//  • Сетка 3+ колонки: первая ячейка — живая камера (нажал — съёмка фото/видео → «Переснять» / «Назад» / «Отправить»),
//    дальше последние фото и видео (PhotoKit, миниатюры PHCachingImageManager). Кружок в углу — отметка с номером.
//  • Внизу плавающая капсула вкладок «Галерея · Файл»; после выбора — поле подписи и «Отправить (N)».
//  • Тап по миниатюре — предпросмотр на весь экран («Назад», отметка, подпись, «Отправить»).
//  • Доступ к фото: системный запрос; «Ограниченный» — плитка «Выбрать ещё»; отказ — плитки «Разрешить доступ
//    в Настройках» и «Выбрать фото» (системный PHPickerViewController без доступа к медиатеке).
//  • Отправка — прежним путём (kNotificationSendAttachment → sendAttachment): фото → JPEG sRGB ≤ 2048 px
//    (HEIC тоже), видео → MP4; несколько — по очереди, с «пульсом» и «Отправка k из N».
//  • Удалённые настройки: features.attachSheet=false — старое меню; attachSheet.maxItems — предел отметок (10).
//

import AVFoundation
import ImageIO
import Photos
import PhotosUI
import TinodeSDK
import UIKit
import UniformTypeIdentifiers

enum Linia2Attach {
    static var enabled: Bool { Linia2Config.shared.feature("attachSheet") }
    static var maxItems: Int {
        let n = Int(Linia2Config.shared.number("attachSheet", "maxItems") ?? 10)
        return min(30, max(1, n))
    }
    static let accent = L2.hex(0x2BE07F)
    static let onAccent = L2.hex(0x0A0E1B)
    static var fakeCamera: Bool {
        Linia2TestHook.enabled && ProcessInfo.processInfo.arguments.contains("-l2-fake-camera")
    }

    static func durationString(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func timestampName(_ ext: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "IMG-\(f.string(from: Date())).\(ext)"
    }
}

// MARK: - Элемент вложения

final class L2AttachItem {
    let id: String
    let asset: PHAsset?
    var image: UIImage?
    var videoURL: URL?
    var name: String?

    init(asset: PHAsset) {
        self.id = asset.localIdentifier
        self.asset = asset
    }

    init(image: UIImage, name: String?) {
        self.id = "local-" + UUID().uuidString
        self.asset = nil
        self.image = image
        self.name = name
    }

    init(videoURL: URL, name: String?) {
        self.id = "local-" + UUID().uuidString
        self.asset = nil
        self.videoURL = videoURL
        self.name = name
    }

    var isVideo: Bool { asset.map { $0.mediaType == .video } ?? (videoURL != nil) }
}

// MARK: - Подготовка и отправка (прежний путь kNotificationSendAttachment)

enum L2AttachSender {
    private static let queue = DispatchQueue(label: "linia2.attach.prepare", qos: .userInitiated)

    /// Снимок → обычный 8-битный sRGB JPEG, ориентация «вверх», длинная сторона ≤ 2048 (как исправление камеры 1020).
    static func normalized(_ img: UIImage) -> UIImage? { ImagePicker.linia2Normalized(img, maxSide: 2048) }

    /// Данные картинки (HEIC/JPEG/PNG…) → уменьшенная копия с учётом ориентации → sRGB.
    static func image(fromData data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data).flatMap(normalized) }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceShouldCacheImmediately: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 2048]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            return normalized(UIImage(cgImage: cg))
        }
        return UIImage(data: data).flatMap(normalized)
    }

    private static func jpegName(_ original: String?) -> String {
        guard let o = original, !o.isEmpty else { return Linia2Attach.timestampName("jpg") }
        return ((o as NSString).deletingPathExtension) + ".jpg"
    }

    private static func mp4Name(_ original: String?) -> String {
        guard let o = original, !o.isEmpty else { return Linia2Attach.timestampName("mp4").replacingOccurrences(of: "IMG-", with: "VID-") }
        return ((o as NSString).deletingPathExtension) + ".mp4"
    }

    /// Видео → MP4 (до 1280×720) во временный файл.
    private static func export(_ session: AVAssetExportSession?, _ done: @escaping (URL?) -> Void) {
        guard let s = session else { done(nil); return }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("l2attach-\(UUID().uuidString).mp4")
        s.outputURL = out
        s.outputFileType = .mp4
        s.shouldOptimizeForNetworkUse = true
        s.exportAsynchronously {
            done(s.status == .completed ? out : nil)
        }
    }

    private static func videoContent(url: URL, name: String, caption: String?) -> VideoPreviewContent {
        let asset = AVURLAsset(url: url)
        var w = 0, h = 0
        if let track = asset.tracks(withMediaType: .video).first {
            let r = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform)
            w = Int(abs(r.width).rounded())
            h = Int(abs(r.height).rounded())
        }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 640, height: 640)
        var poster: UIImage?
        if let cg = try? gen.copyCGImage(at: CMTime(seconds: 0.1, preferredTimescale: 600), actualTime: nil) {
            poster = UIImage(cgImage: cg)
        }
        let seconds = CMTimeGetSeconds(asset.duration)
        return VideoPreviewContent(videoSrc: .local(url, poster),
                                   duration: seconds.isFinite ? Int(seconds * 1000) : 0,
                                   fileName: name, contentType: "video/mp4", size: 0,
                                   width: w, height: h, caption: caption, pendingMessagePreview: nil)
    }

    private static func imageContent(_ img: UIImage, name: String, caption: String?) -> ImagePreviewContent {
        ImagePreviewContent(imgContent: .uiimage(img), caption: caption, fileName: name, contentType: "image/jpeg", size: 0,
                            width: Int(img.size.width * img.scale), height: Int(img.size.height * img.scale),
                            pendingMessagePreview: nil)
    }

    /// Подготовить содержимое для sendAttachment (вызывается не на главном потоке; done — на главном).
    static func prepare(_ item: L2AttachItem, caption: String?, _ done: @escaping (Any?) -> Void) {
        let finish: (Any?) -> Void = { c in DispatchQueue.main.async { done(c) } }
        if let asset = item.asset {
            let original = PHAssetResource.assetResources(for: asset).first?.originalFilename
            if asset.mediaType == .video {
                let o = PHVideoRequestOptions()
                o.isNetworkAccessAllowed = true
                o.deliveryMode = .highQualityFormat
                PHImageManager.default().requestExportSession(forVideo: asset, options: o, exportPreset: AVAssetExportPreset1280x720) { s, _ in
                    export(s) { url in
                        guard let url = url else { finish(nil); return }
                        queue.async { finish(videoContent(url: url, name: mp4Name(original), caption: caption)) }
                    }
                }
            } else {
                let o = PHImageRequestOptions()
                o.isNetworkAccessAllowed = true
                o.deliveryMode = .highQualityFormat
                o.version = .current
                PHImageManager.default().requestImageDataAndOrientation(for: asset, options: o) { data, _, _, _ in
                    queue.async {
                        guard let d = data, let img = image(fromData: d) else { finish(nil); return }
                        finish(imageContent(img, name: jpegName(original), caption: caption))
                    }
                }
            }
            return
        }
        if let url = item.videoURL {
            export(AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPreset1280x720)) { out in
                queue.async {
                    let src = out ?? url
                    finish(videoContent(url: src, name: mp4Name(item.name), caption: caption))
                }
            }
            return
        }
        if let img = item.image {
            queue.async {
                guard let n = normalized(img) else { finish(nil); return }
                finish(imageContent(n, name: jpegName(item.name), caption: caption))
            }
            return
        }
        finish(nil)
    }

    /// По очереди: подготовить → отправить → следующий. progress(k, n) — перед k-м (с 1).
    static func run(_ items: [L2AttachItem], caption: String?, progress: @escaping (Int, Int) -> Void,
                    done: @escaping (_ sent: Int) -> Void) {
        var sent = 0
        func step(_ i: Int) {
            guard i < items.count else { done(sent); return }
            progress(i + 1, items.count)
            let cap = (i == 0 && !(caption ?? "").isEmpty) ? caption : nil
            prepare(items[i], caption: cap) { content in
                if let c = content {
                    NotificationCenter.default.post(name: Notification.Name(MessageViewController.kNotificationSendAttachment), object: c)
                    sent += 1
                }
                Linia2LaunchLog.shared.step("attach-send", ["i": i + 1, "n": items.count, "ok": content == nil ? 0 : 1])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { step(i + 1) }
            }
        }
        step(0)
    }
}

// MARK: - Живая камера в первой ячейке

final class L2LiveCamera {
    static let shared = L2LiveCamera()
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "linia2.attach.camera")
    private var configured = false

    /// Живое изображение — только с уже выданным доступом к камере, при наличии камеры и не во время звонка.
    static var canPreview: Bool {
        AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            && AVCaptureDevice.default(for: .video) != nil
            && Cache.callManager.callInProgress == nil
    }

    func start() {
        guard L2LiveCamera.canPreview else { return }
        queue.async { [self] in
            if !configured {
                configured = true
                session.beginConfiguration()
                session.automaticallyConfiguresApplicationAudioSession = false
                if session.canSetSessionPreset(.medium) { session.sessionPreset = .medium }
                let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) ?? AVCaptureDevice.default(for: .video)
                if let d = dev, let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input) {
                    session.addInput(input)
                }
                session.commitConfiguration()
            }
            if !session.isRunning && !session.inputs.isEmpty { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }
}

// MARK: - Ячейки

/// Кружок отметки: пустой → заполненный с номером. Зона нажатия больше самого кружка.
final class L2AttachCheck: UIButton {
    private let numberLabel = UILabel()
    var number: Int? { didSet { render() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 12
        layer.borderWidth = 1.5
        layer.borderColor = UIColor.white.cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 2
        layer.shadowOffset = .zero
        numberLabel.font = .systemFont(ofSize: 13, weight: .bold)
        numberLabel.textAlignment = .center
        numberLabel.textColor = Linia2Attach.onAccent
        numberLabel.isUserInteractionEnabled = false
        numberLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(numberLabel)
        NSLayoutConstraint.activate([numberLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     numberLabel.centerYAnchor.constraint(equalTo: centerYAnchor)])
        accessibilityLabel = L2T("l2.attach.select", "Выбрать")
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -12, dy: -12).contains(point)
    }

    private func render() {
        if let n = number {
            backgroundColor = Linia2Attach.accent
            layer.borderColor = Linia2Attach.accent.cgColor
            numberLabel.text = String(n)
            accessibilityValue = String(n)
            accessibilityTraits = [.button, .selected]
        } else {
            backgroundColor = UIColor.black.withAlphaComponent(0.18)
            layer.borderColor = UIColor.white.cgColor
            numberLabel.text = nil
            accessibilityValue = ""
            accessibilityTraits = [.button]
        }
    }
}

final class L2AttachMediaCell: UICollectionViewCell {
    static let reuse = "l2.attach.media"
    let imageView = UIImageView()
    let check = L2AttachCheck()
    private let dim = UIView()
    private let durationLabel = UILabel()
    private let shade = CAGradientLayer()
    var representedID: String?
    var requestID: PHImageRequestID?
    var onCheck: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = L2.surface2
        contentView.clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)
        shade.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.45).cgColor]
        contentView.layer.addSublayer(shade)
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.22)
        dim.isHidden = true
        dim.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(dim)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        durationLabel.textColor = .white
        durationLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(durationLabel)
        check.translatesAutoresizingMaskIntoConstraints = false
        check.addTarget(self, action: #selector(checkTapped), for: .touchUpInside)
        contentView.addSubview(check)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            dim.topAnchor.constraint(equalTo: contentView.topAnchor),
            dim.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            durationLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6),
            durationLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
            check.widthAnchor.constraint(equalToConstant: 24),
            check.heightAnchor.constraint(equalToConstant: 24),
            check.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 6),
            check.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = min(28, bounds.height / 3)
        shade.frame = CGRect(x: 0, y: bounds.height - h, width: bounds.width, height: h)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageView.image = nil
        representedID = nil
        onCheck = nil
    }

    func setDuration(_ text: String?) {
        durationLabel.text = text
        durationLabel.isHidden = text == nil
        shade.isHidden = text == nil
    }

    func setSelectedNumber(_ n: Int?) {
        check.number = n
        dim.isHidden = n == nil
    }

    @objc private func checkTapped() { onCheck?() }
}

final class L2AttachCameraCell: UICollectionViewCell {
    static let reuse = "l2.attach.camera"
    private let preview = AVCaptureVideoPreviewLayer(session: L2LiveCamera.shared.session)
    private let icon = UIImageView(image: UIImage(systemName: "camera.fill"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = UIColor(white: 0.12, alpha: 1)
        contentView.clipsToBounds = true
        preview.videoGravity = .resizeAspectFill
        contentView.layer.addSublayer(preview)
        icon.tintColor = .white
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.layer.shadowColor = UIColor.black.cgColor
        icon.layer.shadowOpacity = 0.35
        icon.layer.shadowRadius = 3
        icon.layer.shadowOffset = .zero
        contentView.addSubview(icon)
        NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                                     icon.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
                                     icon.widthAnchor.constraint(equalToConstant: 30),
                                     icon.heightAnchor.constraint(equalToConstant: 26)])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = L2T("l2.attach.camera", "Камера")
        accessibilityIdentifier = "l2.attach.camera"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preview.frame = contentView.bounds
        CATransaction.commit()
        if let c = preview.connection, c.isVideoOrientationSupported,
           let o = window?.windowScene?.interfaceOrientation {
            switch o {
            case .landscapeLeft: c.videoOrientation = .landscapeLeft
            case .landscapeRight: c.videoOrientation = .landscapeRight
            case .portraitUpsideDown: c.videoOrientation = .portraitUpsideDown
            default: c.videoOrientation = .portrait
            }
        }
    }
}

final class L2AttachTileCell: UICollectionViewCell {
    static let reuse = "l2.attach.tile"
    private let icon = UIImageView()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = L2.surface2
        icon.tintColor = Linia2Attach.accent
        icon.contentMode = .scaleAspectFit
        label.font = UIFont.preferredFont(forTextStyle: .caption1)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = L2.textPrimary
        label.textAlignment = .center
        label.numberOfLines = 3
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.7
        let stack = UIStackView(arrangedSubviews: [icon, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            icon.heightAnchor.constraint(equalToConstant: 26),
            icon.widthAnchor.constraint(equalToConstant: 30),
            stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -6),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(symbol: String, text: String, id: String) {
        icon.image = UIImage(systemName: symbol)
        label.text = text
        accessibilityLabel = text
        accessibilityIdentifier = id
    }
}

/// Кнопка плавающей капсулы: иконка над подписью.
final class L2AttachTabButton: UIControl {
    private let icon = UIImageView()
    private let label = UILabel()
    var active = false { didSet { render() } }

    init(symbol: String, title: String, id: String) {
        super.init(frame: .zero)
        icon.image = UIImage(systemName: symbol)
        icon.contentMode = .scaleAspectFit
        label.text = title
        label.font = UIFont.preferredFont(forTextStyle: .caption2)
        label.adjustsFontForContentSizeCategory = true
        let stack = UIStackView(arrangedSubviews: [icon, label])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 2
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.heightAnchor.constraint(equalToConstant: 22),
            icon.widthAnchor.constraint(equalToConstant: 26),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 72),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = title
        accessibilityIdentifier = id
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func render() {
        let c = active ? Linia2Attach.accent : L2.textSecondary
        icon.tintColor = c
        label.textColor = c
        accessibilityTraits = active ? [.button, .selected] : [.button]
    }

    override var isHighlighted: Bool { didSet { alpha = isHighlighted ? 0.6 : 1 } }
}

// MARK: - Шторка

final class L2AttachSheetController: UIViewController {
    private enum Row { case camera, tileSettings, tilePicker, tileMore, local(Int), asset(Int) }

    private weak var chat: MessageViewController?
    private var status: PHAuthorizationStatus = .notDetermined
    private var fetchResult: PHFetchResult<PHAsset>?
    private var albumTitle = L2T("l2.attach.recents", "Недавние")
    private var album: PHAssetCollection?
    private var localItems: [L2AttachItem] = []
    private var itemsByID: [String: L2AttachItem] = [:]
    private(set) var selected: [L2AttachItem] = []
    var captionText = ""
    private var sending = false
    private let imageManager = PHCachingImageManager()
    private var thumbSize = CGSize(width: 200, height: 200)
    private var observing = false
    private let localThumbs = NSCache<NSString, UIImage>()
    private static let thumbQueue = DispatchQueue(label: "linia2.attach.thumbs", qos: .userInitiated)

    private let header = UIView()
    private let closeButton = UIButton(type: .system)
    private let albumButton = UIButton(type: .system)
    private var collection: UICollectionView!
    private let layout = UICollectionViewFlowLayout()
    private let loading = Linia2PulseLine.loader()
    private let tabBar = UIView()
    private let galleryTab = L2AttachTabButton(symbol: "photo.on.rectangle", title: L2T("l2.attach.gallery", "Галерея"), id: "l2.attach.tab.gallery")
    private let fileTab = L2AttachTabButton(symbol: "doc", title: L2T("l2.attach.file", "Файл"), id: "l2.attach.tab.file")
    private let composer = UIView()
    private let composerBackground = UIView()
    private let captionField = UITextField()
    private let sendButton = UIButton(type: .system)
    private let progressView = UIView()
    private let progressLabel = UILabel()

    /// Вызывается после закрытия шторки (смахиванием или кнопкой) — вернуть панель ввода чата.
    var onClose: (() -> Void)?

    init(chat: MessageViewController) {
        self.chat = chat
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    /// Показать шторку из чата.
    static func show(from chat: MessageViewController) {
        guard chat.presentedViewController == nil else { return }
        let vc = L2AttachSheetController(chat: chat)
        let regular = chat.traitCollection.horizontalSizeClass == .regular && chat.traitCollection.verticalSizeClass == .regular
        if UIDevice.current.userInterfaceIdiom == .pad || UIDevice.current.userInterfaceIdiom == .mac || regular {
            vc.modalPresentationStyle = .formSheet
            vc.preferredContentSize = CGSize(width: 560, height: 720)
        } else {
            vc.modalPresentationStyle = .pageSheet
        }
        if let s = vc.sheetPresentationController {
            s.detents = [.medium(), .large()]
            s.prefersGrabberVisible = true
            s.prefersScrollingExpandsWhenScrolledToEdge = true
            s.prefersEdgeAttachedInCompactHeight = true
            s.widthFollowsPreferredContentSizeWhenEdgeAttached = true
            s.preferredCornerRadius = 16
        }
        vc.onClose = { [weak chat] in
            DispatchQueue.main.async {
                guard let chat = chat, chat.presentedViewController == nil, chat.view.window != nil,
                      chat.navigationController.map({ $0.topViewController === chat }) ?? true else { return }
                if !chat.isFirstResponder { _ = chat.becomeFirstResponder() }
            }
        }
        Linia2LaunchLog.shared.step("attach-sheet", [:])
        // Панель ввода чата (inputAccessoryView) иначе висит поверх шторки — вернётся в onClose.
        chat.view.endEditing(true)
        _ = chat.resignFirstResponder()
        chat.present(vc, animated: true)
    }

    // MARK: Жизненный цикл

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = L2.background
        view.accessibilityIdentifier = "l2.attach.sheet"
        buildHeader()
        buildGrid()
        buildTabBar()
        buildComposer()
        buildProgress()
        updateBottom(animated: false)
        startAuthorization()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        L2LiveCamera.shared.start()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        L2LiveCamera.shared.stop()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            onClose?()
            onClose = nil
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = collection.bounds.width
        guard w > 0 else { return }
        let spacing: CGFloat = 2
        let cols = max(3, Int((w / 124).rounded(.down)))
        let side = ((w - spacing * CGFloat(cols - 1)) / CGFloat(cols)).rounded(.down)
        if layout.itemSize.width != side {
            layout.itemSize = CGSize(width: side, height: side)
            layout.minimumInteritemSpacing = spacing
            layout.minimumLineSpacing = spacing
            let scale = view.window?.screen.scale ?? UIScreen.main.scale
            thumbSize = CGSize(width: side * scale, height: side * scale)
            layout.invalidateLayout()
        }
        let barTop = selected.isEmpty ? tabBar.frame.minY : composer.frame.minY
        let inset = max(0, view.bounds.height - barTop) + 8 - view.safeAreaInsets.bottom
        if abs(collection.contentInset.bottom - inset) > 0.5 {
            collection.contentInset.bottom = inset
            collection.verticalScrollIndicatorInsets.bottom = inset
        }
    }

    // MARK: Построение

    private func buildHeader() {
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        closeButton.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .bold)), for: .normal)
        closeButton.tintColor = L2.textPrimary
        closeButton.backgroundColor = L2.surface2
        closeButton.layer.cornerRadius = 16
        closeButton.accessibilityLabel = L2T("l2.attach.close", "Закрыть")
        closeButton.accessibilityIdentifier = "l2.attach.close"
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(closeButton)

        albumButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .headline)
        albumButton.titleLabel?.adjustsFontForContentSizeCategory = true
        albumButton.setTitleColor(L2.textPrimary, for: .normal)
        albumButton.tintColor = L2.textPrimary
        albumButton.semanticContentAttribute = .forceRightToLeft
        albumButton.setImage(UIImage(systemName: "chevron.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)), for: .normal)
        albumButton.imageEdgeInsets = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 0)
        albumButton.accessibilityIdentifier = "l2.attach.album"
        albumButton.showsMenuAsPrimaryAction = true
        albumButton.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(albumButton)
        updateAlbumTitle()

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
            { () -> NSLayoutConstraint in let c = header.heightAnchor.constraint(equalToConstant: 48); c.priority = .defaultLow; return c }(),
            closeButton.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 32),
            closeButton.heightAnchor.constraint(equalToConstant: 32),
            albumButton.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            albumButton.topAnchor.constraint(equalTo: header.topAnchor, constant: 4),
            albumButton.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -4),
            albumButton.leadingAnchor.constraint(greaterThanOrEqualTo: closeButton.trailingAnchor, constant: 8),
        ])
    }

    private func updateAlbumTitle() {
        albumButton.setTitle(albumTitle, for: .normal)
        albumButton.accessibilityLabel = albumTitle
    }

    private func buildGrid() {
        layout.scrollDirection = .vertical
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        layout.itemSize = CGSize(width: 100, height: 100)
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.backgroundColor = .clear
        collection.alwaysBounceVertical = true
        collection.dataSource = self
        collection.delegate = self
        collection.prefetchDataSource = self
        collection.accessibilityIdentifier = "l2.attach.grid"
        collection.register(L2AttachMediaCell.self, forCellWithReuseIdentifier: L2AttachMediaCell.reuse)
        collection.register(L2AttachCameraCell.self, forCellWithReuseIdentifier: L2AttachCameraCell.reuse)
        collection.register(L2AttachTileCell.self, forCellWithReuseIdentifier: L2AttachTileCell.reuse)
        collection.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collection)
        loading.translatesAutoresizingMaskIntoConstraints = false
        loading.isHidden = true
        view.addSubview(loading)
        NSLayoutConstraint.activate([
            collection.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            collection.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collection.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            loading.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loading.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 60),
        ])
    }

    private func buildTabBar() {
        tabBar.backgroundColor = L2.tabBar
        tabBar.layer.cornerRadius = 30
        tabBar.layer.shadowColor = UIColor.black.cgColor
        tabBar.layer.shadowOpacity = 0.22
        tabBar.layer.shadowRadius = 12
        tabBar.layer.shadowOffset = CGSize(width: 0, height: 4)
        tabBar.layer.borderWidth = 0.5
        tabBar.layer.borderColor = L2.separator.cgColor
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        galleryTab.active = true
        galleryTab.addTarget(self, action: #selector(galleryTapped), for: .touchUpInside)
        fileTab.addTarget(self, action: #selector(fileTapped), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [galleryTab, fileTab])
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        tabBar.addSubview(stack)
        view.addSubview(tabBar)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: tabBar.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: tabBar.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: tabBar.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: tabBar.bottomAnchor, constant: -4),
            tabBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 60),
            { () -> NSLayoutConstraint in let c = tabBar.heightAnchor.constraint(equalToConstant: 60); c.priority = .defaultLow; return c }(),
            tabBar.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            { () -> NSLayoutConstraint in let c = tabBar.widthAnchor.constraint(equalToConstant: 200); c.priority = .defaultLow; return c }(),
            tabBar.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -32),
            tabBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            tabBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
        ])
    }

    private func buildComposer() {
        composerBackground.backgroundColor = L2.surface
        composerBackground.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(composerBackground)
        composer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(composer)

        captionField.placeholder = L2T("l2.attach.caption", "Добавить подпись…")
        captionField.font = UIFont.preferredFont(forTextStyle: .body)
        captionField.adjustsFontForContentSizeCategory = true
        captionField.textColor = L2.textPrimary
        captionField.backgroundColor = L2.surface2
        captionField.layer.cornerRadius = 18
        captionField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 10))
        captionField.leftViewMode = .always
        captionField.returnKeyType = .done
        captionField.accessibilityIdentifier = "l2.attach.caption"
        captionField.delegate = self
        captionField.addTarget(self, action: #selector(captionChanged), for: .editingChanged)
        captionField.translatesAutoresizingMaskIntoConstraints = false
        composer.addSubview(captionField)

        sendButton.backgroundColor = Linia2Attach.accent
        sendButton.setTitleColor(Linia2Attach.onAccent, for: .normal)
        sendButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .headline)
        sendButton.titleLabel?.adjustsFontForContentSizeCategory = true
        sendButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        sendButton.layer.cornerRadius = 18
        sendButton.accessibilityIdentifier = "l2.attach.send"
        sendButton.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)
        sendButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        composer.addSubview(sendButton)

        NSLayoutConstraint.activate([
            composer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            composer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            captionField.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 12),
            captionField.topAnchor.constraint(equalTo: composer.topAnchor, constant: 10),
            captionField.bottomAnchor.constraint(equalTo: composer.bottomAnchor, constant: -10),
            captionField.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            sendButton.leadingAnchor.constraint(equalTo: captionField.trailingAnchor, constant: 10),
            sendButton.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -12),
            sendButton.centerYAnchor.constraint(equalTo: captionField.centerYAnchor),
            sendButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            composerBackground.topAnchor.constraint(equalTo: composer.topAnchor),
            composerBackground.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            composerBackground.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            composerBackground.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func buildProgress() {
        progressView.backgroundColor = L2.background.withAlphaComponent(0.92)
        progressView.isHidden = true
        progressView.translatesAutoresizingMaskIntoConstraints = false
        let pulse = Linia2PulseLine.loader(Linia2Attach.accent, width: 56)
        progressLabel.font = UIFont.preferredFont(forTextStyle: .body)
        progressLabel.adjustsFontForContentSizeCategory = true
        progressLabel.textColor = L2.textPrimary
        progressLabel.textAlignment = .center
        progressLabel.numberOfLines = 0
        progressLabel.accessibilityIdentifier = "l2.attach.progress"
        let stack = UIStackView(arrangedSubviews: [pulse, progressLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        progressView.addSubview(stack)
        view.addSubview(progressView)
        NSLayoutConstraint.activate([
            progressView.topAnchor.constraint(equalTo: view.topAnchor),
            progressView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            progressView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.centerXAnchor.constraint(equalTo: progressView.centerXAnchor),
            stack.topAnchor.constraint(equalTo: progressView.topAnchor, constant: 90),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: progressView.leadingAnchor, constant: 16),
        ])
    }

    private func updateBottom(animated: Bool) {
        let has = !selected.isEmpty
        let title = String(format: L2T("l2.attach.sendN", "Отправить (%d)"), selected.count)
        UIView.performWithoutAnimation {
            sendButton.setTitle(title, for: .normal)
            sendButton.layoutIfNeeded()
        }
        sendButton.accessibilityLabel = title
        let apply = {
            self.tabBar.alpha = has ? 0 : 1
            self.composer.alpha = has ? 1 : 0
            self.composerBackground.alpha = has ? 1 : 0
        }
        tabBar.isUserInteractionEnabled = !has
        composer.isUserInteractionEnabled = has
        composer.accessibilityElementsHidden = !has
        tabBar.accessibilityElementsHidden = has
        if animated { UIView.animate(withDuration: 0.2, animations: apply) } else { apply() }
        if !has && captionField.isFirstResponder { captionField.resignFirstResponder() }
        view.setNeedsLayout()
    }

    // MARK: Доступ к фото и выборка

    private func startAuthorization() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            loading.isHidden = false
            // Системное окно разрешения делает приложение неактивным — это не уход из приложения (без PIN).
            Linia2AppLock.shared.expectSystemPrompt(8)
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] st in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.loading.isHidden = true
                    self.status = st
                    Linia2LaunchLog.shared.step("attach-photos-auth", ["st": st.rawValue])
                    self.loadLibrary()
                }
            }
        } else {
            loadLibrary()
        }
    }

    private var hasLibrary: Bool { status == .authorized || status == .limited }

    private func loadLibrary() {
        if hasLibrary {
            if !observing {
                PHPhotoLibrary.shared().register(self)
                observing = true
            }
            refetch()
            loadAlbums()
        } else {
            fetchResult = nil
            collection.reloadData()
        }
    }

    private static func mediaOptions() -> PHFetchOptions {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        o.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        return o
    }

    private func refetch() {
        imageManager.stopCachingImagesForAllAssets()
        if let a = album {
            fetchResult = PHAsset.fetchAssets(in: a, options: L2AttachSheetController.mediaOptions())
        } else {
            fetchResult = PHAsset.fetchAssets(with: L2AttachSheetController.mediaOptions())
        }
        collection.reloadData()
    }

    private func loadAlbums() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var list: [(String, PHAssetCollection)] = []
            let subtypes: [PHAssetCollectionSubtype] = [.smartAlbumFavorites, .smartAlbumVideos, .smartAlbumSelfPortraits,
                                                        .smartAlbumScreenshots, .smartAlbumLivePhotos]
            let countOpts = L2AttachSheetController.mediaOptions()
            countOpts.fetchLimit = 1
            for st in subtypes {
                PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: st, options: nil).enumerateObjects { c, _, _ in
                    if PHAsset.fetchAssets(in: c, options: countOpts).count > 0 { list.append((c.localizedTitle ?? "", c)) }
                }
            }
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in
                if PHAsset.fetchAssets(in: c, options: countOpts).count > 0 { list.append((c.localizedTitle ?? "", c)) }
            }
            DispatchQueue.main.async { self?.applyAlbums(list) }
        }
    }

    private func applyAlbums(_ list: [(String, PHAssetCollection)]) {
        let recents = L2T("l2.attach.recents", "Недавние")
        var actions: [UIAction] = [UIAction(title: recents, image: UIImage(systemName: "clock"),
                                            state: album == nil ? .on : .off) { [weak self] _ in
            self?.selectAlbum(nil, title: recents, all: list)
        }]
        for (title, c) in list where !title.isEmpty {
            actions.append(UIAction(title: title, state: album?.localIdentifier == c.localIdentifier ? .on : .off) { [weak self] _ in
                self?.selectAlbum(c, title: title, all: list)
            })
        }
        albumButton.menu = UIMenu(title: "", children: actions)
    }

    private func selectAlbum(_ c: PHAssetCollection?, title: String, all: [(String, PHAssetCollection)]) {
        album = c
        albumTitle = title
        updateAlbumTitle()
        refetch()
        applyAlbums(all)
        if collection.numberOfItems(inSection: 0) > 0 {
            collection.scrollToItem(at: IndexPath(item: 0, section: 0), at: .top, animated: false)
        }
    }

    // MARK: Строки сетки

    private var tiles: [Row] {
        switch status {
        case .limited: return [.tileMore]
        case .denied, .restricted: return [.tileSettings, .tilePicker]
        default: return []
        }
    }

    private var prefixCount: Int { 1 + tiles.count + localItems.count }

    private func row(at i: Int) -> Row {
        if i == 0 { return .camera }
        let t = tiles
        if i - 1 < t.count { return t[i - 1] }
        let li = i - 1 - t.count
        if li < localItems.count { return .local(li) }
        return .asset(li - localItems.count)
    }

    private func item(at i: Int) -> L2AttachItem? {
        switch row(at: i) {
        case .local(let li): return localItems[li]
        case .asset(let ai):
            guard let fr = fetchResult, ai < fr.count else { return nil }
            let a = fr.object(at: ai)
            if let it = itemsByID[a.localIdentifier] { return it }
            let it = L2AttachItem(asset: a)
            itemsByID[a.localIdentifier] = it
            return it
        default: return nil
        }
    }

    func selectionNumber(of item: L2AttachItem) -> Int? {
        selected.firstIndex { $0.id == item.id }.map { $0 + 1 }
    }

    /// Отметить / снять отметку. false — предел отметок.
    @discardableResult
    func toggle(_ item: L2AttachItem) -> Bool {
        if let i = selected.firstIndex(where: { $0.id == item.id }) {
            selected.remove(at: i)
        } else {
            guard selected.count < Linia2Attach.maxItems else {
                UiUtils.showToast(message: String(format: L2T("l2.attach.limit", "Можно выбрать не больше %d"), Linia2Attach.maxItems), level: .info)
                return false
            }
            selected.append(item)
        }
        L2.haptic()
        refreshChecks()
        updateBottom(animated: true)
        return true
    }

    private func refreshChecks() {
        for ip in collection.indexPathsForVisibleItems {
            guard let cell = collection.cellForItem(at: ip) as? L2AttachMediaCell, let it = item(at: ip.item) else { continue }
            cell.setSelectedNumber(selectionNumber(of: it))
        }
    }

    // MARK: Действия

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func galleryTapped() {
        guard collection.numberOfItems(inSection: 0) > 0 else { return }
        collection.scrollToItem(at: IndexPath(item: 0, section: 0), at: .top, animated: true)
    }

    @objc private func fileTapped() {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        p.allowsMultipleSelection = true
        p.delegate = self
        p.modalPresentationStyle = .formSheet
        present(p, animated: true)
    }

    @objc private func captionChanged() { captionText = captionField.text ?? "" }

    @objc private func sendTapped() { sendSelection() }

    func sendSelection() { send(selected) }

    /// Отправить элементы (по очереди, с «пульсом»), затем закрыть шторку.
    func send(_ items: [L2AttachItem]) {
        guard !items.isEmpty, !sending else { return }
        guard Linia2Config.shared.feature("attachments") else {
            UiUtils.showToast(message: L2T("l2.attach.off", "Вложения временно отключены."), level: .info)
            return
        }
        sending = true
        view.endEditing(true)
        let caption = captionText.trimmingCharacters(in: .whitespacesAndNewlines)
        progressView.isHidden = false
        progressView.alpha = 0
        UIView.animate(withDuration: 0.15) { self.progressView.alpha = 1 }
        L2AttachSender.run(items, caption: caption.isEmpty ? nil : caption, progress: { [weak self] k, n in
            guard let self = self else { return }
            self.progressLabel.text = n > 1 ? String(format: L2T("l2.attach.sendingN", "Отправка %d из %d"), k, n)
                                            : L2T("l2.attach.sending", "Отправка…")
        }, done: { [weak self] sent in
            if sent < items.count {
                UiUtils.showToast(message: L2T("l2.attach.failed", "Не удалось подготовить часть вложений."))
            }
            guard let self = self else { return }
            if let p = self.presentedViewController { p.dismiss(animated: false) }
            self.dismiss(animated: true)
        })
    }

    private func openCamera() {
        L2LiveCamera.shared.stop()
        if !UIImagePickerController.isSourceTypeAvailable(.camera) {
            if Linia2Attach.fakeCamera {
                // Автотесты: в симуляторе камеры нет — «снимок» как с камеры iPhone (повёрнутый, HDR / 16 бит).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self = self, let img = L2AttachSender.normalized(ImagePicker.linia2FakeCameraImage()) else { return }
                    self.showCameraResult(L2AttachItem(image: img, name: Linia2Attach.timestampName("jpg")))
                }
                return
            }
            UiUtils.showToast(message: L2T("l2.attach.noCamera", "Камера недоступна на этом устройстве."), level: .info)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            let a = UIAlertController(title: L2T("l2.attach.cameraDenied", "Нет доступа к камере"),
                                      message: L2T("l2.attach.cameraDeniedText", "Разрешите доступ к камере в Настройках, чтобы снимать фото и видео."),
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: L2T("l2.attach.openSettings", "Открыть Настройки"), style: .default) { _ in
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            })
            a.addAction(UIAlertAction(title: L2T("l2.paste.back", "Назад"), style: .cancel))
            present(a, animated: true)
            return
        case .notDetermined:
            Linia2AppLock.shared.expectSystemPrompt()   // запрос доступа к камере — без PIN
        default:
            break
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        let types = UIImagePickerController.availableMediaTypes(for: .camera) ?? [UTType.image.identifier]
        picker.mediaTypes = types.filter { $0 == UTType.image.identifier || $0 == UTType.movie.identifier }
        picker.videoQuality = .typeHigh
        picker.cameraCaptureMode = .photo
        picker.delegate = self
        picker.modalPresentationStyle = .fullScreen
        present(picker, animated: true)
    }

    fileprivate func showCameraResult(_ item: L2AttachItem) {
        let vc = L2AttachPreviewController(item: item, sheet: self, camera: true)
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: true)
    }

    private func showPreview(_ item: L2AttachItem) {
        let vc = L2AttachPreviewController(item: item, sheet: self, camera: false)
        vc.modalPresentationStyle = .fullScreen
        present(vc, animated: true)
    }

    /// Камера → «Переснять».
    fileprivate func retake() { openCamera() }

    fileprivate func captionFromPreview(_ text: String) {
        captionText = text
        captionField.text = text
    }

    private func openSettings() {
        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
    }

    private func openSystemPicker() {
        var cfg = PHPickerConfiguration()
        cfg.filter = .any(of: [.images, .videos])
        cfg.selectionLimit = max(1, Linia2Attach.maxItems - selected.count)
        let p = PHPickerViewController(configuration: cfg)
        p.delegate = self
        present(p, animated: true)
    }

    fileprivate func addLocal(_ items: [L2AttachItem]) {
        guard !items.isEmpty else { return }
        localItems.insert(contentsOf: items, at: 0)
        for it in items where selected.count < Linia2Attach.maxItems { selected.append(it) }
        collection.reloadData()
        updateBottom(animated: true)
    }

    // MARK: Миниатюры

    private func loadThumb(_ cell: L2AttachMediaCell, _ item: L2AttachItem) {
        cell.representedID = item.id
        if let a = item.asset {
            let o = PHImageRequestOptions()
            o.deliveryMode = .opportunistic
            o.resizeMode = .fast
            o.isNetworkAccessAllowed = true
            cell.requestID = imageManager.requestImage(for: a, targetSize: thumbSize, contentMode: .aspectFill, options: o) { [weak cell] img, _ in
                guard let cell = cell, cell.representedID == item.id, let img = img else { return }
                cell.imageView.image = img
            }
            return
        }
        if let cached = localThumbs.object(forKey: item.id as NSString) {
            cell.imageView.image = cached
            return
        }
        let size = thumbSize
        let src = item.image
        let videoURL = item.videoURL
        L2AttachSheetController.thumbQueue.async { [weak self, weak cell] in
            var thumb: UIImage?
            if let s = src {
                thumb = s.preparingThumbnail(of: L2AttachSheetController.aspectFillSize(s.size, size))
            } else if let u = videoURL {
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: u))
                g.appliesPreferredTrackTransform = true
                g.maximumSize = size
                if let cg = try? g.copyCGImage(at: .zero, actualTime: nil) { thumb = UIImage(cgImage: cg) }
            }
            DispatchQueue.main.async {
                guard let t = thumb else { return }
                self?.localThumbs.setObject(t, forKey: item.id as NSString)
                if let cell = cell, cell.representedID == item.id { cell.imageView.image = t }
            }
        }
    }

    private static func aspectFillSize(_ s: CGSize, _ target: CGSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return target }
        let k = max(target.width / s.width, target.height / s.height)
        return CGSize(width: (s.width * k).rounded(), height: (s.height * k).rounded())
    }
}

extension L2AttachSheetController: UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        prefixCount + (fetchResult?.count ?? 0)
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let r = row(at: indexPath.item)
        switch r {
        case .camera:
            return collectionView.dequeueReusableCell(withReuseIdentifier: L2AttachCameraCell.reuse, for: indexPath)
        case .tileSettings, .tilePicker, .tileMore:
            let c = collectionView.dequeueReusableCell(withReuseIdentifier: L2AttachTileCell.reuse, for: indexPath) as! L2AttachTileCell
            switch r {
            case .tileSettings: c.configure(symbol: "gearshape", text: L2T("l2.attach.allow", "Разрешить доступ в Настройках"), id: "l2.attach.settings")
            case .tilePicker: c.configure(symbol: "photo.on.rectangle.angled", text: L2T("l2.attach.pick", "Выбрать фото"), id: "l2.attach.picker")
            default: c.configure(symbol: "plus.circle", text: L2T("l2.attach.more", "Выбрать ещё"), id: "l2.attach.more")
            }
            return c
        case .local, .asset:
            let c = collectionView.dequeueReusableCell(withReuseIdentifier: L2AttachMediaCell.reuse, for: indexPath) as! L2AttachMediaCell
            guard let it = item(at: indexPath.item) else { return c }
            var idx = 0
            if case .asset(let ai) = r { idx = ai } else if case .local(let li) = r { idx = li }
            let prefix: String = { if case .local = r { return "local" } else { return "" } }()
            c.accessibilityIdentifier = "l2.attach.cell.\(prefix)\(idx)"
            c.check.accessibilityIdentifier = "l2.attach.check.\(prefix)\(idx)"
            c.imageView.isAccessibilityElement = true
            c.imageView.accessibilityTraits = .image
            c.imageView.accessibilityLabel = it.isVideo ? L2T("l2.attach.video", "Видео") : L2T("l2.attach.photo", "Фото")
            c.imageView.accessibilityIdentifier = "l2.attach.thumb.\(prefix)\(idx)"
            if let a = it.asset, a.mediaType == .video {
                c.setDuration(Linia2Attach.durationString(a.duration))
            } else if let u = it.videoURL {
                let d = CMTimeGetSeconds(AVURLAsset(url: u).duration)
                c.setDuration(d.isFinite ? Linia2Attach.durationString(d) : "")
            } else {
                c.setDuration(nil)
            }
            c.setSelectedNumber(selectionNumber(of: it))
            c.onCheck = { [weak self] in self?.toggle(it) }
            loadThumb(c, it)
            return c
        }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let c = cell as? L2AttachMediaCell, let rid = c.requestID {
            imageManager.cancelImageRequest(rid)
            c.requestID = nil
        }
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        switch row(at: indexPath.item) {
        case .camera: openCamera()
        case .tileSettings: openSettings()
        case .tilePicker: openSystemPicker()
        case .tileMore:
            Linia2AppLock.shared.expectSystemPrompt()
            PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: self)
        case .local, .asset:
            if let it = item(at: indexPath.item) { showPreview(it) }
        }
    }

    private func assets(_ ips: [IndexPath]) -> [PHAsset] {
        ips.compactMap { ip in
            if case .asset(let ai) = row(at: ip.item), let fr = fetchResult, ai < fr.count { return fr.object(at: ai) }
            return nil
        }
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let a = assets(indexPaths)
        if !a.isEmpty { imageManager.startCachingImages(for: a, targetSize: thumbSize, contentMode: .aspectFill, options: nil) }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        let a = assets(indexPaths)
        if !a.isEmpty { imageManager.stopCachingImages(for: a, targetSize: thumbSize, contentMode: .aspectFill, options: nil) }
    }
}

extension L2AttachSheetController: PHPhotoLibraryChangeObserver {
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let st = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if st != self.status { self.status = st }
            guard let fr = self.fetchResult, let d = changeInstance.changeDetails(for: fr) else {
                if self.fetchResult == nil && self.hasLibrary { self.refetch() }
                return
            }
            self.fetchResult = d.fetchResultAfterChanges
            // Снятые с доступа (ограниченный доступ) или удалённые — из отметок.
            let alive = Set((0..<d.fetchResultAfterChanges.count).map { d.fetchResultAfterChanges.object(at: $0).localIdentifier })
            if self.album == nil {
                self.selected.removeAll { $0.asset != nil && !alive.contains($0.id) }
            }
            self.collection.reloadData()
            self.updateBottom(animated: false)
        }
    }
}

extension L2AttachSheetController: UITextFieldDelegate {
    func textFieldDidBeginEditing(_ textField: UITextField) {
        if let s = sheetPresentationController {
            s.animateChanges { s.selectedDetentIdentifier = .large }
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}

extension L2AttachSheetController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !urls.isEmpty else { return }
        let chat = self.chat
        dismiss(animated: true) {
            chat?.linia2SendPickedFiles(urls)
        }
    }
}

extension L2AttachSheetController: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        var item: L2AttachItem?
        if let url = info[.mediaURL] as? URL {
            item = L2AttachItem(videoURL: url, name: nil)
        } else if let img = info[.originalImage] as? UIImage, let n = L2AttachSender.normalized(img) {
            item = L2AttachItem(image: n, name: Linia2Attach.timestampName("jpg"))
        }
        Linia2LaunchLog.shared.step("attach-camera", ["ok": item == nil ? 0 : 1, "video": item?.isVideo == true ? 1 : 0])
        picker.dismiss(animated: true) { [weak self] in
            guard let self = self else { return }
            guard let it = item else {
                UiUtils.showToast(message: "Не удалось обработать фото.")
                return
            }
            self.showCameraResult(it)
        }
    }
}

extension L2AttachSheetController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return }
        let group = DispatchGroup()
        var loaded: [Int: L2AttachItem] = [:]
        let lock = NSLock()
        for (i, r) in results.enumerated() {
            let p = r.itemProvider
            let name = p.suggestedName
            if p.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                group.enter()
                p.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                    defer { group.leave() }
                    guard let url = url else { return }
                    let dst = FileManager.default.temporaryDirectory.appendingPathComponent("l2pick-\(UUID().uuidString).\(url.pathExtension.isEmpty ? "mov" : url.pathExtension)")
                    guard (try? FileManager.default.copyItem(at: url, to: dst)) != nil else { return }
                    lock.lock(); loaded[i] = L2AttachItem(videoURL: dst, name: name); lock.unlock()
                }
            } else if p.canLoadObject(ofClass: UIImage.self) {
                group.enter()
                p.loadObject(ofClass: UIImage.self) { obj, _ in
                    defer { group.leave() }
                    guard let img = obj as? UIImage else { return }
                    lock.lock(); loaded[i] = L2AttachItem(image: img, name: name); lock.unlock()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            let items = (0..<results.count).compactMap { loaded[$0] }
            if items.count < results.count { UiUtils.showToast(message: L2T("l2.attach.failed", "Не удалось подготовить часть вложений.")) }
            self?.addLocal(items)
        }
    }
}

// MARK: - Предпросмотр на весь экран (и результат съёмки)

final class L2AttachPreviewController: UIViewController, UIScrollViewDelegate, UITextFieldDelegate {
    private let item: L2AttachItem
    private weak var sheet: L2AttachSheetController?
    private let camera: Bool
    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    private let playerView = L2PlayerView()
    private var player: AVPlayer?
    private let playButton = UIButton(type: .system)
    private let backButton = UIButton(type: .system)
    private let check = L2AttachCheck()
    private let bottom = UIView()
    private let captionField = UITextField()
    private let sendButton = UIButton(type: .system)
    private let retakeButton = UIButton(type: .system)

    init(item: L2AttachItem, sheet: L2AttachSheetController, camera: Bool) {
        self.item = item
        self.sheet = sheet
        self.camera = camera
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        overrideUserInterfaceStyle = .dark
        view.accessibilityIdentifier = "l2.attach.preview"

        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.isAccessibilityElement = true
        imageView.accessibilityIdentifier = "l2.preview.image"
        imageView.accessibilityLabel = item.isVideo ? L2T("l2.attach.video", "Видео") : L2T("l2.attach.photo", "Фото")
        scroll.addSubview(imageView)
        playerView.translatesAutoresizingMaskIntoConstraints = false
        playerView.isHidden = !item.isVideo
        view.addSubview(playerView)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            playerView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            playerView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -72),
            playerView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ])

        buildTop()
        buildBottom()
        loadContent()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        player?.pause()
    }

    private func roundButton(_ b: UIButton) {
        b.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        b.tintColor = .white
        b.setTitleColor(.white, for: .normal)
        b.titleLabel?.font = UIFont.preferredFont(forTextStyle: .body)
        b.titleLabel?.adjustsFontForContentSizeCategory = true
        b.contentEdgeInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 14)
        b.layer.cornerRadius = 18
    }

    private func buildTop() {
        backButton.setTitle(" " + L2T("l2.paste.back", "Назад"), for: .normal)
        backButton.setImage(UIImage(systemName: "chevron.left"), for: .normal)
        roundButton(backButton)
        backButton.accessibilityLabel = L2T("l2.paste.back", "Назад")
        backButton.accessibilityIdentifier = "l2.preview.back"
        backButton.addTarget(self, action: #selector(backTapped), for: .touchUpInside)
        backButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backButton)
        NSLayoutConstraint.activate([
            backButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            backButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            backButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        if !camera {
            check.translatesAutoresizingMaskIntoConstraints = false
            check.accessibilityIdentifier = "l2.preview.check"
            check.layer.cornerRadius = 14
            check.addTarget(self, action: #selector(checkTapped), for: .touchUpInside)
            view.addSubview(check)
            NSLayoutConstraint.activate([
                check.widthAnchor.constraint(equalToConstant: 28),
                check.heightAnchor.constraint(equalToConstant: 28),
                check.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
                check.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            ])
        }
        playButton.setImage(UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 28)), for: .normal)
        playButton.tintColor = .white
        playButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        playButton.layer.cornerRadius = 32
        playButton.accessibilityLabel = L2T("l2.attach.play", "Воспроизвести")
        playButton.accessibilityIdentifier = "l2.preview.play"
        playButton.isHidden = !item.isVideo
        playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)
        playButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playButton)
        NSLayoutConstraint.activate([
            playButton.widthAnchor.constraint(equalToConstant: 64),
            playButton.heightAnchor.constraint(equalToConstant: 64),
            playButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            playButton.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        renderCheck()
    }

    private func buildBottom() {
        bottom.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        bottom.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottom)
        let bg = UIView()
        bg.backgroundColor = bottom.backgroundColor
        bg.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(bg, belowSubview: bottom)

        captionField.attributedPlaceholder = NSAttributedString(string: L2T("l2.attach.caption", "Добавить подпись…"),
                                                                attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.55)])
        captionField.text = sheet?.captionText
        captionField.textColor = .white
        captionField.font = UIFont.preferredFont(forTextStyle: .body)
        captionField.adjustsFontForContentSizeCategory = true
        captionField.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        captionField.layer.cornerRadius = 18
        captionField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 10))
        captionField.leftViewMode = .always
        captionField.returnKeyType = .done
        captionField.delegate = self
        captionField.accessibilityIdentifier = "l2.preview.caption"
        captionField.addTarget(self, action: #selector(captionChanged), for: .editingChanged)
        captionField.translatesAutoresizingMaskIntoConstraints = false

        sendButton.backgroundColor = Linia2Attach.accent
        sendButton.setTitleColor(Linia2Attach.onAccent, for: .normal)
        sendButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .headline)
        sendButton.titleLabel?.adjustsFontForContentSizeCategory = true
        sendButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        sendButton.layer.cornerRadius = 18
        sendButton.accessibilityIdentifier = "l2.preview.send"
        sendButton.addTarget(self, action: #selector(sendTapped), for: .touchUpInside)
        sendButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        sendButton.translatesAutoresizingMaskIntoConstraints = false

        var row: [UIView] = []
        if camera {
            retakeButton.setTitle(L2T("l2.attach.retake", "Переснять"), for: .normal)
            roundButton(retakeButton)
            retakeButton.backgroundColor = UIColor.white.withAlphaComponent(0.12)
            retakeButton.contentEdgeInsets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
            retakeButton.accessibilityIdentifier = "l2.preview.retake"
            retakeButton.addTarget(self, action: #selector(retakeTapped), for: .touchUpInside)
            retakeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            retakeButton.setContentHuggingPriority(.required, for: .horizontal)
            row.append(retakeButton)
        }
        row.append(captionField)
        row.append(sendButton)
        let stack = UIStackView(arrangedSubviews: row)
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        bottom.addSubview(stack)
        NSLayoutConstraint.activate([
            bottom.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            bottom.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            stack.leadingAnchor.constraint(equalTo: bottom.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: bottom.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: bottom.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottom.bottomAnchor, constant: -10),
            captionField.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            sendButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
            bg.topAnchor.constraint(equalTo: bottom.topAnchor),
            bg.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bg.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        renderSend()
    }

    private func renderCheck() {
        guard !camera else { return }
        check.number = sheet?.selectionNumber(of: item)
    }

    private func renderSend() {
        let n = sheet?.selected.count ?? 0
        let selectedHere = sheet?.selectionNumber(of: item) != nil
        let total = camera ? 1 : (selectedHere ? n : n + 1)
        let t = total > 1 ? String(format: L2T("l2.attach.sendN", "Отправить (%d)"), total) : L2T("l2.attach.send", "Отправить")
        UIView.performWithoutAnimation {
            sendButton.setTitle(t, for: .normal)
            sendButton.layoutIfNeeded()
        }
        sendButton.accessibilityLabel = t
    }

    private func loadContent() {
        if let a = item.asset {
            let o = PHImageRequestOptions()
            o.deliveryMode = .opportunistic
            o.isNetworkAccessAllowed = true
            let scale = UIScreen.main.scale
            let target = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
            PHImageManager.default().requestImage(for: a, targetSize: target, contentMode: .aspectFit, options: o) { [weak self] img, _ in
                if let img = img { self?.imageView.image = img }
            }
            if a.mediaType == .video {
                let vo = PHVideoRequestOptions()
                vo.isNetworkAccessAllowed = true
                PHImageManager.default().requestPlayerItem(forVideo: a, options: vo) { [weak self] pi, _ in
                    DispatchQueue.main.async {
                        guard let self = self, let pi = pi else { return }
                        self.setPlayer(AVPlayer(playerItem: pi))
                    }
                }
            }
        } else if let img = item.image {
            imageView.image = img
        } else if let u = item.videoURL {
            setPlayer(AVPlayer(url: u))
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: u))
            g.appliesPreferredTrackTransform = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                if let cg = try? g.copyCGImage(at: .zero, actualTime: nil) {
                    DispatchQueue.main.async { self?.imageView.image = UIImage(cgImage: cg) }
                }
            }
        }
    }

    private func setPlayer(_ p: AVPlayer) {
        player = p
        playerView.playerLayer.player = p
        playerView.playerLayer.videoGravity = .resizeAspect
        NotificationCenter.default.addObserver(self, selector: #selector(playerEnded), name: .AVPlayerItemDidPlayToEndTime, object: p.currentItem)
    }

    @objc private func playerEnded() {
        player?.seek(to: .zero)
        playButton.isHidden = false
    }

    @objc private func playTapped() {
        guard let p = player else { return }
        Linia2Playback.shared.stopAll()
        imageView.isHidden = true
        playButton.isHidden = true
        p.play()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { item.isVideo ? nil : imageView }

    @objc private func captionChanged() { sheet?.captionFromPreview(captionField.text ?? "") }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    @objc private func backTapped() {
        view.endEditing(true)
        dismiss(animated: true)
    }

    @objc private func checkTapped() {
        sheet?.toggle(item)
        renderCheck()
        renderSend()
    }

    @objc private func retakeTapped() {
        let s = sheet
        dismiss(animated: true) { s?.retake() }
    }

    @objc private func sendTapped() {
        guard let s = sheet else { return }
        view.endEditing(true)
        s.captionFromPreview(captionField.text ?? "")
        if camera {
            dismiss(animated: true) { s.send([self.item]) }
            return
        }
        if s.selectionNumber(of: item) == nil { s.toggle(item) }
        dismiss(animated: true) { s.sendSelection() }
    }
}

final class L2PlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

// MARK: - Чат: открыть шторку, выбранные файлы

extension MessageViewController {
    /// «+» в поле ввода: шторка вложений (features.attachSheet=false — прежнее меню).
    func linia2OpenAttachSheet() {
        L2AttachSheetController.show(from: self)
    }

    /// Файлы из вкладки «Файл»: один — предпросмотр («Назад» / «Отправить»), несколько — сразу по очереди.
    func linia2SendPickedFiles(_ urls: [URL]) {
        let maxSize = min(Cache.tinode.getServerLimit(for: Tinode.kMaxFileUploadSize, withDefault: MessageViewController.kMaxAttachmentSize),
                          Linia2Config.shared.maxFileBytes ?? Int64.max)
        var contents: [FilePreviewContent] = []
        var tooBig = 0
        for u in urls {
            guard let bits = try? Data(contentsOf: u, options: .mappedIfSafe) else { continue }
            if Int64(bits.count) > maxSize { tooBig += 1; continue }
            var mime = Utils.mimeForUrl(url: u)
            if mime == "application/json" { mime = "application/octet-stream" }
            contents.append(FilePreviewContent(data: bits, refUrl: u, fileName: u.lastPathComponent, contentType: mime,
                                               size: bits.count, pendingMessagePreview: sendMessageBar.pendingPreviewText))
        }
        if tooBig > 0 {
            UiUtils.showToast(message: String(format: NSLocalizedString("The file size exceeds the limit %@", comment: "Error message"), UiUtils.bytesToHumanSize(maxSize)))
        }
        Linia2LaunchLog.shared.step("attach-files", ["n": urls.count, "ok": contents.count])
        if contents.count == 1 && urls.count == 1 {
            performSegue(withIdentifier: "ShowFilePreview", sender: contents[0])
            return
        }
        for (i, c) in contents.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 * Double(i)) {
                NotificationCenter.default.post(name: Notification.Name(MessageViewController.kNotificationSendAttachment), object: c)
            }
        }
    }
}
