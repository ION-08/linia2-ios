//
//  Linia2Parity.swift
//  Линия 2.0 (сборка 1021): то же, что в вебе (L2_UI1129, L2_SHARE, L2_MEDIA) — один функционал на iPhone/iPad/Mac/веб.
//
//  • «Пульс» вместо системных индикаторов загрузки: UIActivityIndicatorView / UIRefreshControl → Linia2PulseLine.
//  • Вставка из буфера в поле ввода (меню «Вставить», ⌘V, Universal Clipboard с Mac): картинка (HEIC/JPEG/PNG…),
//    видео, файл → предпросмотр с подписью, «Назад» и «Отправить» (те же экраны, что после выбора из галереи).
//  • Меню сообщения с фото/видео/файлом: «Копировать» (картинка в буфер), «Сохранить» (Фото / Файлы), «Переслать»;
//    «Копировать текст» — подпись. Сгорающие сообщения — без «Копировать»/«Сохранить».
//  • «Копировать» долгим нажатием для служебных текстов (профиль, «О звонке», ссылки, коды) — l2MakeCopyable.
//  • «Поделиться» (L2_SHARE): тексты владельца дословно (share-src/l2-share.js, RU/EN), системное меню и свои
//    кнопки WhatsApp, Telegram, Почта, SMS/iMessage, «Копировать». Доступа к контактам нет.
//

import UIKit
import MessageUI
import TinodeSDK
import UniformTypeIdentifiers

// MARK: - «Пульс» вместо системных индикаторов

private let kL2PulseTag = 0x4C50

extension UIActivityIndicatorView {
    /// Системный индикатор остаётся (start/stop/hidesWhenStopped работают как раньше), но не рисуется:
    /// поверх — «пульс», он скрывается вместе с индикатором.
    func l2UsePulse(_ color: UIColor = Linia2LogoPath.pulseColor) {
        guard viewWithTag(kL2PulseTag) == nil else { return }
        self.color = .clear
        let p = Linia2PulseLine.loader(color)
        p.tag = kL2PulseTag
        p.translatesAutoresizingMaskIntoConstraints = false
        addSubview(p)
        NSLayoutConstraint.activate([p.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     p.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
}

extension UIRefreshControl {
    /// Подгрузка истории: вместо системного «колёсика» — «пульс».
    func l2UsePulse(_ color: UIColor = Linia2LogoPath.pulseColor) {
        guard viewWithTag(kL2PulseTag) == nil else { return }
        tintColor = .clear
        let p = Linia2PulseLine.loader(color, width: 34)
        p.tag = kL2PulseTag
        p.translatesAutoresizingMaskIntoConstraints = false
        addSubview(p)
        NSLayoutConstraint.activate([p.centerXAnchor.constraint(equalTo: centerXAnchor),
                                     p.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
}

// MARK: - «Копировать» долгим нажатием

private final class L2CopyMenuDelegate: NSObject, UIContextMenuInteractionDelegate {
    static var key = 0
    let text: () -> String?
    init(_ text: @escaping () -> String?) { self.text = text }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let t = text()?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            let copy = UIAction(title: L2T("l2.menu.copy", "Копировать"), image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = t
                L2.haptic()
                UiUtils.showToast(message: L2T("l2.copied", "Скопировано"), level: .info)
            }
            return UIMenu(title: "", children: [copy])
        }
    }
}

extension UIView {
    /// Долгое нажатие — меню «Копировать» (текст на момент нажатия).
    func l2MakeCopyable(_ text: @escaping () -> String?) {
        guard objc_getAssociatedObject(self, &L2CopyMenuDelegate.key) == nil else { return }
        isUserInteractionEnabled = true
        let d = L2CopyMenuDelegate(text)
        objc_setAssociatedObject(self, &L2CopyMenuDelegate.key, d, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        addInteraction(UIContextMenuInteraction(delegate: d))
    }
}

// MARK: - Вставка из буфера

enum Linia2Paste {
    enum Item {
        case image(UIImage, mime: String, name: String?)
        case video(URL, mime: String, name: String?)
        case file(Data, mime: String, name: String)
    }

    private static func conforms(_ t: String, _ u: UTType) -> Bool { UTType(t)?.conforms(to: u) ?? false }

    /// Тип «файла» в буфере (скопирован в «Файлах» / Finder): данные, не текст и не ссылка.
    private static func fileType(_ pb: UIPasteboard) -> String? {
        guard !pb.hasStrings else { return nil }
        return pb.types.first { (t: String) -> Bool in
            guard let u = UTType(t), !t.hasPrefix("com.apple.") || u.conforms(to: .pdf) else { return false }
            return u.conforms(to: .data) && !u.conforms(to: .text) && !u.conforms(to: .url)
        }
    }

    /// Есть что вставить вложением (проверка без чтения содержимого — без запроса «Разрешить вставку»).
    static var hasMedia: Bool {
        let pb = UIPasteboard.general
        if pb.hasImages { return true }
        if pb.types.contains(where: { conforms($0, .movie) }) { return true }
        return fileType(pb) != nil
    }

    /// Прочитать первое вложение буфера (вызывается по команде «Вставить» — по действию пользователя).
    static func read() -> Item? {
        let pb = UIPasteboard.general
        let suggested = pb.itemProviders.first?.suggestedName
        if let t = pb.types.first(where: { conforms($0, .movie) }), let d = pb.data(forPasteboardType: t) {
            let u = UTType(t)
            let ext = u?.preferredFilenameExtension ?? "mp4"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("l2paste-\(UUID().uuidString).\(ext)")
            do { try d.write(to: url, options: .completeFileProtection) } catch { return nil }
            return .video(url, mime: u?.preferredMIMEType ?? "video/mp4", name: suggested.map { $0 + "." + ext })
        }
        if pb.hasImages {
            var image: UIImage?
            var png = false
            for t in pb.types where conforms(t, .image) {
                if let d = pb.data(forPasteboardType: t), let i = UIImage(data: d) {
                    image = i
                    png = conforms(t, .png)
                    break
                }
            }
            if image == nil { image = pb.image }
            guard let img = image else { return nil }
            let mime = png ? "image/png" : "image/jpeg"
            let name = (suggested ?? "image") + (png ? ".png" : ".jpg")
            return .image(img, mime: mime, name: name)
        }
        if let t = fileType(pb), let d = pb.data(forPasteboardType: t) {
            let u = UTType(t)
            var name = suggested ?? "file"
            if let ext = u?.preferredFilenameExtension, !name.lowercased().hasSuffix("." + ext) { name += "." + ext }
            return .file(d, mime: u?.preferredMIMEType ?? "application/octet-stream", name: name)
        }
        return nil
    }
}

extension MessageViewController {
    /// «Вставить» в поле ввода: вложение из буфера → предпросмотр («Назад» / «Отправить»). false — обычный текст.
    func linia2PasteFromClipboard() -> Bool {
        guard Linia2Config.shared.feature("attachments"), let item = Linia2Paste.read() else { return false }
        let kind: String
        switch item { case .image: kind = "image"; case .video: kind = "video"; case .file: kind = "file" }
        Linia2LaunchLog.shared.step("paste", ["kind": kind])
        switch item {
        case .image(let img, let mime, let name):
            didSelect(media: .image(img, mime, name))
        case .video(let url, let mime, let name):
            didSelect(media: .video(url, mime, name))
        case .file(let data, let mime, let name):
            let maxSize = min(Cache.tinode.getServerLimit(for: Tinode.kMaxFileUploadSize, withDefault: MessageViewController.kMaxAttachmentSize),
                              Linia2Config.shared.maxFileBytes ?? Int64.max)
            guard Int64(data.count) <= maxSize else {
                UiUtils.showToast(message: String(format: NSLocalizedString("The file size exceeds the limit %@", comment: "Error message"), UiUtils.bytesToHumanSize(maxSize)))
                return true
            }
            let content = FilePreviewContent(data: data, refUrl: nil, fileName: name, contentType: mime, size: data.count,
                                             pendingMessagePreview: sendMessageBar.pendingPreviewText)
            performSegue(withIdentifier: "ShowFilePreview", sender: content)
        }
        return true
    }
}

/// «Назад» в предпросмотре вложения перед отправкой (вставка, галерея, камера, файл).
extension UIViewController {
    func l2InstallPreviewBack() {
        let b = UIBarButtonItem(title: L2T("l2.paste.back", "Назад"), style: .plain, target: self, action: #selector(l2PreviewBack))
        b.accessibilityIdentifier = "l2.preview.back"
        navigationItem.hidesBackButton = true
        navigationItem.leftBarButtonItem = b
    }

    @objc func l2PreviewBack() {
        if let nav = navigationController, nav.viewControllers.first !== self { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }
}

// MARK: - Меню фото/видео/файла: «Копировать», «Сохранить»

enum Linia2MediaMenu {
    /// Первое вложение сообщения: картинка, видео или файл (не голосовое, не кружок).
    static func attachment(of msg: Message) -> Entity? {
        guard let ents = msg.content?.entities else { return nil }
        return ents.first { e in
            guard let tp = e.tp, ["IM", "VD", "EX"].contains(tp) else { return false }
            if tp == "VD", e.data?["round"]?.asBool() == true { return false }
            return e.data?["val"] != nil || e.data?["ref"] != nil
        }
    }

    /// Подпись под вложением (текст сообщения без служебного пробела).
    static func caption(of msg: Message) -> String {
        (msg.content?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Данные вложения: из сообщения или загрузкой по ссылке (с заголовками авторизации Tinode).
    static func fetch(_ e: Entity, _ done: @escaping (Data?) -> Void) {
        if let bits = e.data?["val"]?.asData() { done(bits); return }
        guard let ref = e.data?["ref"]?.asString(),
              let url = URL(string: ref, relativeTo: Cache.tinode.baseURL(useWebsocketProtocol: false)) else { done(nil); return }
        var req = URLRequest(url: url.downloadURL, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 60)
        LargeFileHelper.addCommonHeaders(to: &req, using: Cache.tinode)
        URLSession.shared.dataTask(with: req) { d, r, err in
            let ok = err == nil && ((r as? HTTPURLResponse)?.statusCode ?? 200) < 300
            DispatchQueue.main.async { done(ok ? d : nil) }
        }.resume()
    }

    static func fileName(_ e: Entity) -> String {
        if let n = e.data?["name"]?.asString(), !n.isEmpty { return (n as NSString).lastPathComponent }
        return Utils.uniqueFilename(forMime: e.data?["mime"]?.asString())
    }
}

private final class L2PhotoSaver: NSObject {
    static let shared = L2PhotoSaver()
    var onDone: ((Error?) -> Void)?
    @objc func image(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer) {
        DispatchQueue.main.async { self.onDone?(error); self.onDone = nil }
    }
}

extension MessageViewController {
    private func linia2MediaFor(_ sender: UIMenuController) -> Entity? {
        guard let item = sender.menuItems?.first as? MessageMenuItem, item.seqId > 0,
              let i = messageSeqIdIndex[item.seqId], i < messages.count else { return nil }
        return Linia2MediaMenu.attachment(of: messages[i])
    }

    /// «Копировать» у фото: картинка в буфер обмена (в исходном формате).
    @objc func linia2CopyImage(sender: UIMenuController) {
        guard let e = linia2MediaFor(sender), e.tp == "IM" else { return }
        let mime = e.data?["mime"]?.asString() ?? "image/jpeg"
        Linia2MediaMenu.fetch(e) { data in
            guard let data = data, let img = UIImage(data: data) else {
                UiUtils.showToast(message: L2T("l2.media.loadFail", "Не удалось загрузить вложение"))
                return
            }
            let uti = UTType(mimeType: mime)?.identifier ?? UTType.jpeg.identifier
            UIPasteboard.general.setItems([[uti: data]])
            if !UIPasteboard.general.hasImages { UIPasteboard.general.image = img }
            L2.haptic()
            UiUtils.showToast(message: L2T("l2.media.copied", "Изображение скопировано"), level: .info)
        }
    }

    /// «Копировать текст» — подпись к вложению.
    @objc func linia2CopyCaption(sender: UIMenuController) {
        guard let item = sender.menuItems?.first as? MessageMenuItem, let i = messageSeqIdIndex[item.seqId], i < messages.count else { return }
        UIPasteboard.general.string = Linia2MediaMenu.caption(of: messages[i])
        UiUtils.showToast(message: L2T("l2.copied", "Скопировано"), level: .info)
    }

    /// «Сохранить»: фото — в «Фото» (нет доступа — системное меню «Сохранить в Файлы»), видео и файлы — системное меню.
    @objc func linia2SaveMedia(sender: UIMenuController) {
        guard let e = linia2MediaFor(sender) else { return }
        let name = Linia2MediaMenu.fileName(e)
        Linia2MediaMenu.fetch(e) { [weak self] data in
            guard let self = self else { return }
            guard let data = data else {
                UiUtils.showToast(message: L2T("l2.media.loadFail", "Не удалось загрузить вложение"))
                return
            }
            if e.tp == "IM", let img = UIImage(data: data) {
                L2PhotoSaver.shared.onDone = { [weak self] err in
                    if err == nil {
                        UiUtils.showToast(message: L2T("l2.media.saved", "Сохранено в «Фото»"), level: .info)
                    } else {
                        self?.linia2ShareFile(data: data, name: name)
                    }
                }
                UIImageWriteToSavedPhotosAlbum(img, L2PhotoSaver.shared, #selector(L2PhotoSaver.image(_:didFinishSavingWithError:contextInfo:)), nil)
            } else {
                self.linia2ShareFile(data: data, name: name)
            }
        }
    }

    private func linia2ShareFile(data: Data, name: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("l2save-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .completeFileProtection)
        } catch {
            UiUtils.showToast(message: L2T("l2.media.saveFail", "Не удалось сохранить"))
            return
        }
        let a = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        a.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: dir) }
        if let pop = a.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        present(a, animated: true)
    }
}

// MARK: - «Поделиться» (L2_SHARE)

/// Тексты владельца — дословно как в вебе (/opt/linia2/share-src/l2-share.js).
enum Linia2ShareText {
    enum Lang: String { case ru, en }

    static var uiLang: Lang {
        (Locale.preferredLanguages.first ?? "ru").lowercased().hasPrefix("en") ? .en : .ru
    }

    static func clean(_ s: String?, _ dflt: String) -> String {
        let t = (s ?? "").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return t.isEmpty ? dflt : String(t.prefix(60))
    }

    static func call(name: String, url: String, _ lang: Lang) -> String {
        switch lang {
        case .ru:
            return "📞 " + name + " приглашает вас на звонок в «Линия 2.0»\n" +
                "Как подключиться:\n" +
                "1. Нажмите на ссылку: " + url + "\n" +
                "2. Разрешите доступ к микрофону (и камере — для видео)\n" +
                "3. Нажмите «Присоединиться» — и вы в звонке\n" +
                "Ничего устанавливать не нужно — всё работает в браузере.\n" +
                "🔒 Звонок защищён сквозным шифрованием."
        case .en:
            return "📞 " + name + " invites you to a call on “Linia 2.0”\n" +
                "How to join:\n" +
                "1. Tap the link: " + url + "\n" +
                "2. Allow access to your microphone (and camera for video calls)\n" +
                "3. Tap “Join” — and you’re in the call\n" +
                "Nothing to install — everything works in your browser.\n" +
                "🔒 The call is protected by end-to-end encryption."
        }
    }

    static func invite(name: String, getUrl: String, webUrl: String, code: String, date: String?, _ lang: Lang) -> String {
        switch lang {
        case .ru:
            return "✉️ " + name + " приглашает вас в «Линия 2.0» — защищённый мессенджер для звонков и переписки\n" +
                "Как начать:\n" +
                "1. Установите приложение: " + getUrl + "\n" +
                "   (или откройте в браузере: " + webUrl + ")\n" +
                "2. Нажмите «Регистрация» и введите код приглашения: " + code + "\n" +
                "3. Придумайте логин и пароль — готово" +
                (date.map { "\nКод действует до " + $0 + "." } ?? "")
        case .en:
            return "✉️ " + name + " invites you to “Linia 2.0” — a secure messenger for calls and chats\n" +
                "How to get started:\n" +
                "1. Install the app: " + getUrl + "\n" +
                "   (or open it in your browser: " + webUrl + ")\n" +
                "2. Tap “Sign up” and enter the invitation code: " + code + "\n" +
                "3. Choose a username and password — done" +
                (date.map { "\nThe code is valid until " + $0 + "." } ?? "")
        }
    }

    struct UI {
        let title, sys, mail, sms, copy, copied, close, text, hint, subjCall, subjInvite, anon: String
    }
    static func ui(_ lang: Lang) -> UI {
        switch lang {
        case .ru:
            return UI(title: "Поделиться", sys: "Поделиться…", mail: "Почта", sms: "SMS", copy: "Копировать", copied: "Скопировано ✓",
                      close: "Закрыть", text: "Текст сообщения", hint: "Выберите, куда отправить. Текст можно выделить и скопировать.",
                      subjCall: "Приглашение на звонок в «Линия 2.0»", subjInvite: "Приглашение в «Линия 2.0»", anon: "Пользователь")
        case .en:
            return UI(title: "Share", sys: "Share…", mail: "Email", sms: "SMS", copy: "Copy", copied: "Copied ✓",
                      close: "Close", text: "Message text", hint: "Choose where to send it. You can also select and copy the text.",
                      subjCall: "Invitation to a call on “Linia 2.0”", subjInvite: "Invitation to “Linia 2.0”", anon: "A user")
        }
    }

    /// Моё имя для шаблона (как в вебе: пробелы схлопнуты, не длиннее 60 символов).
    static var myName: String? { Cache.tinode.getMeTopic()?.pub?.fn }
}

/// Лист «Поделиться»: текст (выделяется), RU/EN, «Поделиться…» (системное меню) и быстрые кнопки.
final class Linia2ShareViewController: UIViewController, MFMailComposeViewControllerDelegate, MFMessageComposeViewControllerDelegate {
    enum Kind {
        case call(url: String)
        /// Готовый текст без шаблона (нет кода приглашения): link — для Telegram.
        case text(String, link: String)
    }

    private let kind: Kind
    private let subtitle: String?
    private var lang = Linia2ShareText.uiLang
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let textView = UITextView()
    private let langSwitch = UISegmentedControl(items: ["RU", "EN"])
    private let hint = UILabel()
    private var buttons: [String: UIButton] = [:]

    init(kind: Kind, subtitle: String? = nil) {
        self.kind = kind
        self.subtitle = subtitle
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
        }
    }

    required init?(coder: NSCoder) { return nil }

    /// Показать лист поверх `vc` (iPad/Mac — тоже листом).
    static func show(_ kind: Kind, subtitle: String? = nil, from vc: UIViewController) {
        L2.haptic()
        vc.present(Linia2ShareViewController(kind: kind, subtitle: subtitle), animated: true)
    }

    private var ui: Linia2ShareText.UI { Linia2ShareText.ui(lang) }

    private var text: String {
        switch kind {
        case .call(let url):
            return Linia2ShareText.call(name: Linia2ShareText.clean(Linia2ShareText.myName, ui.anon), url: url, lang)
        case .text(let t, _):
            return t
        }
    }
    private var isCustomText: Bool {
        if case .text = kind { return true }
        return false
    }
    private var subject: String { if case .call = kind { return ui.subjCall }; return ui.subjInvite }
    private var link: String {
        switch kind {
        case .call(let url): return url
        case .text(_, let l): return l
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = L2.background
        view.accessibilityIdentifier = "l2.share.sheet"

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = true
        view.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
        ])
        scroll.contentInsetAdjustmentBehavior = .always

        // Заголовок, RU/EN, «Закрыть».
        titleLabel.font = UIFontMetrics(forTextStyle: .title3).scaledFont(for: L2.font(20, .bold))
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = L2.textPrimary
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header
        langSwitch.selectedSegmentIndex = lang == .en ? 1 : 0
        langSwitch.accessibilityIdentifier = "l2.share.lang"
        langSwitch.addTarget(self, action: #selector(langChanged), for: .valueChanged)
        langSwitch.setContentHuggingPriority(.required, for: .horizontal)
        langSwitch.isHidden = isCustomText
        let close = UIButton(type: .system)
        close.setImage(L2.symbol("xmark", 15, .bold), for: .normal)
        close.tintColor = L2.textSecondary
        close.backgroundColor = L2.surface
        close.layer.cornerRadius = 15
        close.accessibilityIdentifier = "l2.share.close"
        close.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([close.widthAnchor.constraint(equalToConstant: 30), close.heightAnchor.constraint(equalToConstant: 30)])
        let head = UIStackView(arrangedSubviews: [titleLabel, langSwitch, close])
        head.spacing = 10
        head.alignment = .center
        stack.addArrangedSubview(head)

        if let s = subtitle, !s.isEmpty {
            let sub = UILabel()
            sub.text = s
            sub.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: L2.font(14))
            sub.adjustsFontForContentSizeCategory = true
            sub.textColor = L2.textSecondary
            sub.numberOfLines = 0
            stack.addArrangedSubview(sub)
        }

        // Текст: выделяется и копируется, ссылки — нажимаются.
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.dataDetectorTypes = [.link]
        textView.backgroundColor = L2.surface
        textView.layer.cornerRadius = 14
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        textView.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: L2.font(15))
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = L2.textPrimary
        textView.accessibilityIdentifier = "l2.share.text"
        stack.addArrangedSubview(textView)

        stack.addArrangedSubview(makeButton(id: "sys", symbol: "square.and.arrow.up", primary: true))
        for id in ["wa", "tg", "ml", "sm", "cp"] { stack.addArrangedSubview(makeButton(id: id, symbol: Self.symbol(id), primary: false)) }

        hint.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: L2.font(13))
        hint.adjustsFontForContentSizeCategory = true
        hint.textColor = L2.textSecondary
        hint.numberOfLines = 0
        stack.addArrangedSubview(hint)
        render()
    }

    private static func symbol(_ id: String) -> String {
        switch id {
        case "wa": return "phone.bubble.left"
        case "tg": return "paperplane"
        case "ml": return "envelope"
        case "sm": return "message"
        default: return "doc.on.doc"
        }
    }

    private func label(_ id: String) -> String {
        switch id {
        case "sys": return ui.sys
        case "wa": return "WhatsApp"
        case "tg": return "Telegram"
        case "ml": return ui.mail
        case "sm": return ui.sms
        default: return ui.copy
        }
    }

    private func makeButton(id: String, symbol: String, primary: Bool) -> UIButton {
        var cfg = primary ? UIButton.Configuration.filled() : UIButton.Configuration.tinted()
        cfg.baseBackgroundColor = primary ? L2.accent : L2.surface
        cfg.baseForegroundColor = primary ? L2.onAccent : L2.textPrimary
        cfg.image = L2.symbol(symbol, 17, .semibold)
        cfg.imagePadding = 10
        cfg.cornerStyle = .large
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 13, leading: 16, bottom: 13, trailing: 16)
        cfg.titleLineBreakMode = .byWordWrapping
        let b = UIButton(configuration: cfg)
        b.contentHorizontalAlignment = primary ? .center : .leading
        b.accessibilityIdentifier = "l2.share." + id
        b.titleLabel?.adjustsFontForContentSizeCategory = true
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        b.addAction(UIAction { [weak self, weak b] _ in self?.tap(id, b) }, for: .touchUpInside)
        buttons[id] = b
        return b
    }

    private func applyTitle(_ b: UIButton, _ t: String, primary: Bool) {
        var c = b.configuration
        var a = AttributedString(t)
        a.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: L2.font(16, .semibold))
        c?.attributedTitle = a
        b.configuration = c
        b.accessibilityLabel = t
    }

    private func render() {
        titleLabel.text = ui.title
        textView.text = text
        textView.accessibilityLabel = ui.text
        hint.text = ui.hint
        for (id, b) in buttons { applyTitle(b, label(id), primary: id == "sys") }
    }

    @objc private func langChanged() {
        lang = langSwitch.selectedSegmentIndex == 1 ? .en : .ru
        render()
    }

    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func open(_ s: String) {
        guard let u = URL(string: s) else { return }
        UIApplication.shared.open(u)
    }

    private func tap(_ id: String, _ b: UIButton?) {
        let text = self.text
        switch id {
        case "sys":
            let a = UIActivityViewController(activityItems: [text], applicationActivities: nil)
            if let pop = a.popoverPresentationController, let b = b { pop.sourceView = b; pop.sourceRect = b.bounds }
            present(a, animated: true)
        case "wa":
            open("https://wa.me/?text=" + Self.enc(text))
        case "tg":
            open("https://t.me/share/url?url=" + Self.enc(link) + "&text=" + Self.enc(text))
        case "ml":
            if MFMailComposeViewController.canSendMail() {
                let m = MFMailComposeViewController()
                m.mailComposeDelegate = self
                m.setSubject(subject)
                m.setMessageBody(text, isHTML: false)
                present(m, animated: true)
            } else {
                open("mailto:?subject=" + Self.enc(subject) + "&body=" + Self.enc(text))
            }
        case "sm":
            if MFMessageComposeViewController.canSendText() {
                let m = MFMessageComposeViewController()
                m.messageComposeDelegate = self
                m.body = text
                present(m, animated: true)
            } else {
                open("sms:&body=" + Self.enc(text))
            }
        default:
            UIPasteboard.general.string = text
            L2.haptic()
            guard let b = b else { return }
            applyTitle(b, ui.copied, primary: false)
            var c = b.configuration
            c?.image = L2.symbol("checkmark", 17, .bold)
            b.configuration = c
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self, weak b] in
                guard let self = self, let b = b else { return }
                self.applyTitle(b, self.ui.copy, primary: false)
                var c = b.configuration
                c?.image = L2.symbol(Self.symbol("cp"), 17, .semibold)
                b.configuration = c
            }
        }
    }

    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        controller.dismiss(animated: true)
    }

    func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {
        controller.dismiss(animated: true)
    }
}
