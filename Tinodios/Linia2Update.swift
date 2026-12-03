//
//  Linia2Update.swift
//  Линия 2.0: «Предложение обновиться» (L2_VERUPD). Контракт — /opt/linia2/CONTRACTS.md, раздел «Версии».
//
//  Данные: после входа — POST /invite/api/versions (Bearer токен Tinode, настоящие ссылки), иначе / при ошибке —
//  публичный GET /versions.json?t=<мс> (хост рабочего маршрута, HTTP/3, как остальные запросы Linia2API).
//  Проверка при запуске и при возврате в приложение — не чаще раза в 30 мин. Решение — Linia2Versions (TinodeSDK,
//  юнит-тесты). Во время звонка окно не показывается: ждём конца звонка (опрос раз в 5 с) и показываем после.
//  Вид (03.12): тёмная карточка по центру, ✕ сверху справа (= «Позже», до следующего запуска), иконка, «Доступно
//  обновление», «Что нового» (3 строки + «Подробнее»), ползунок «Смахните, чтобы обновить» (VoiceOver — кнопка
//  «Обновить»), мелкая ссылка «Пропустить эту версию» (UserDefaults). Обязательное (ниже min) — полноэкранно,
//  без ✕ и без «Пропустить».
//  Автотесты: под -l2-uitest сеть не используется; ответ подменяется аргументом `-l2-fake-versions '<json>'`
//  (без него проверка выключена, чтобы окно не мешало другим тестам).
//

import UIKit
import TinodeSDK

final class Linia2Update {
    static let shared = Linia2Update()

    private static let kSkipped = "linia2.update.skipped"
    /// LINIA2 (1028): проверка при каждом возврате в приложение, но не чаще раза в 60 с (было 30 мин —
    /// владелец не увидел окно обновления); тихий push о новом app-config — проверка сразу.
    private static let minInterval: TimeInterval = 60
    /// Тихий push пришёл, когда приложение не активно — проверить при следующем возврате без интервала.
    private var forceOnActive = false

    private var lastCheck = Date.distantPast
    private var inFlight = false
    private var postponedKey: String?          // «Позже» — до следующего запуска
    private var pending: Linia2Versions.Info?  // есть что показать, ждём (звонок / занятый экран)
    private var retry: Timer?
    private weak var shown: Linia2UpdateOfferViewController?
    private var started = false

    private let uiTest = ProcessInfo.processInfo.arguments.contains("-l2-uitest")
    var isUITest: Bool { uiTest }
    private lazy var fakeJSON: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard uiTest, let i = args.firstIndex(of: "-l2-fake-versions"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()

    var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }
    var appBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }

    func start() {
        guard !started else { return }
        started = true
        if uiTest && fakeJSON == nil { return }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            let force = self.forceOnActive
            self.forceOnActive = false
            self.check(force: force)
        }
        // Первая проверка — после заставки и восстановления сессии.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.check(force: true) }
    }

    /// Тихий push «config/versions» (fcm_send_config при публикации app-config) — проверить версии сразу
    /// (или при ближайшем возврате в приложение).
    func checkFromPush() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.started else { return }
            if UIApplication.shared.applicationState == .active {
                self.check(force: true)
            } else {
                self.forceOnActive = true
            }
        }
    }

    private var inCall: Bool {
        CallManager.state.uuid != nil || CallManager.state.inConversation || Linia2CallCenter.shared.active != nil
    }

    // MARK: Загрузка

    private func check(force: Bool) {
        guard UIApplication.shared.applicationState == .active else { return }
        if shown?.mandatory == true { return }
        guard !inFlight, force || Date().timeIntervalSince(lastCheck) >= Self.minInterval else { return }
        lastCheck = Date()
        if let fake = fakeJSON {
            handle(Linia2Versions.Info.parse(Data(fake.utf8)))
            return
        }
        inFlight = true
        if let token = Cache.tinode.authToken, !token.isEmpty, Cache.tinode.myUid != nil {
            Linia2API.post("versions", [:], token: token) { [weak self] status, json in
                guard let self = self else { return }
                if status == 200, let json = json, let info = Linia2Versions.Info.parse(json) {
                    self.inFlight = false
                    self.handle(info)
                } else {
                    self.fetchPublic()
                }
            }
        } else {
            fetchPublic()
        }
    }

    private func fetchPublic() {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        guard let url = URL(string: "https://\(Linia2API.apiHost)/versions.json?t=\(ms)") else { inFlight = false; return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        Linia2API.send(req) { [weak self] data, resp, _ in
            let ok = (resp as? HTTPURLResponse)?.statusCode == 200
            let info = ok ? data.flatMap { Linia2Versions.Info.parse($0) } : nil
            DispatchQueue.main.async {
                self?.inFlight = false
                self?.handle(info)
            }
        }
    }

    // MARK: Решение и показ

    private func handle(_ info: Linia2Versions.Info?) {
        guard let info = info else { return }
        pending = info
        evaluate()
    }

    private func evaluate() {
        guard let info = pending else { stopRetry(); return }
        let d = Linia2Versions.decide(info, appVersion: appVersion, appBuild: appBuild,
                                      skipped: UserDefaults.standard.string(forKey: Self.kSkipped),
                                      postponed: postponedKey == info.skipKey, inCall: inCall)
        switch d {
        case .none:
            pending = nil
            stopRetry()
            if let s = shown, !s.mandatory { s.dismiss(animated: true) }
        case .deferred:
            scheduleRetry()
        case .optional, .mandatory:
            let mandatory = d == .mandatory
            if let s = shown {
                if s.mandatory == mandatory { stopRetry(); return }
                s.dismiss(animated: false)
                shown = nil
            }
            if present(info, mandatory: mandatory) {
                L2Log.event("l2_update_offer", ["v": info.skipKey, "mandatory": mandatory ? 1 : 0])
                stopRetry()
            } else {
                scheduleRetry()
            }
        }
    }

    private func scheduleRetry() {
        guard retry == nil else { return }
        retry = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self = self, UIApplication.shared.applicationState == .active else { return }
            self.evaluate()
        }
    }

    private func stopRetry() { retry?.invalidate(); retry = nil }

    private func topController() -> UIViewController? {
        guard var vc = (UIApplication.shared.delegate as? AppDelegate)?.window?.rootViewController else { return nil }
        while let p = vc.presentedViewController, !p.isBeingDismissed { vc = p }
        if vc.isBeingPresented || vc.isBeingDismissed || vc is UIAlertController { return nil }
        if vc is CallViewController { return nil }
        return vc
    }

    private func present(_ info: Linia2Versions.Info, mandatory: Bool) -> Bool {
        guard let top = topController() else { return false }
        let vc = Linia2UpdateOfferViewController(info: info, mandatory: mandatory)
        vc.onUpdate = { [weak self] in self?.openUpdate(info) }
        vc.onLater = { [weak self, weak vc] in
            self?.postponedKey = info.skipKey
            self?.pending = nil
            vc?.dismiss(animated: true)
        }
        vc.onSkip = { [weak self, weak vc] in
            UserDefaults.standard.set(info.skipKey, forKey: Self.kSkipped)
            self?.pending = nil
            vc?.dismiss(animated: true)
        }
        // Обязательную заглушку сняли (смена корневого экрана после входа и т. п.) — показать снова.
        vc.onGone = { [weak self] in
            guard let self = self, mandatory, self.pending != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.evaluate() }
        }
        shown = vc
        top.present(vc, animated: true)
        return true
    }

    private func openUpdate(_ info: Linia2Versions.Info) {
        L2Log.event("l2_update_swipe", ["v": info.skipKey])
        if uiTest { shown?.markLaunched(); return }   // автотест: только метка, App Store не открываем
        let app = UIApplication.shared
        for u in Linia2Versions.updateURLs(info, host: Linia2API.apiHost) {
            // Схема приложения TestFlight — только если оно установлено (canOpenURL, LSApplicationQueriesSchemes).
            if u.scheme == "itms-beta", !app.canOpenURL(u) { continue }
            L2Log.event("l2_update_open", ["scheme": u.scheme ?? ""])
            app.open(u, options: [:], completionHandler: nil)
            return
        }
    }
}

// MARK: - Окно (дизайн 03.12: тёмная карточка, иконка, ползунок «Смахните, чтобы обновить»)

enum Linia2UpdateText {
    static var en: Bool { (Locale.preferredLanguages.first ?? "ru").lowercased().hasPrefix("en") }
    static var title: String { en ? "Update available" : "Доступно обновление" }
    static var mandatoryTitle: String { en ? "Update required" : "Требуется обновление" }
    static var body: String {
        en ? "Update the app to get new features and fixes." : "Обновите приложение, чтобы получить новые функции и исправления"
    }
    static var mandatoryBody: String {
        en ? "This version is no longer supported. Please install the new version to keep using Linia 2.0."
           : "Эта версия больше не поддерживается. Установите новую версию, чтобы продолжить пользоваться «Линией 2.0»."
    }
    static func version(_ v: String) -> String { en ? "Version \(v)" : "Версия \(v)" }
    static var whatsNew: String { en ? "What's new" : "Что нового" }
    static var more: String { en ? "More" : "Подробнее" }
    static var less: String { en ? "Less" : "Свернуть" }
    static var swipe: String { en ? "Swipe to update" : "Смахните, чтобы обновить" }
    static var update: String { en ? "Update" : "Обновить" }
    static var updateHint: String { en ? "Double-tap to update the app" : "Дважды коснитесь, чтобы обновить приложение" }
    static var later: String { en ? "Later" : "Позже" }
    static var skip: String { en ? "Skip this version" : "Пропустить эту версию" }
    static func build(_ n: Int) -> String { en ? "build \(n)" : "сборка \(n)" }
}

/// Палитра окна: карточка тёмная в обеих темах (как на образце владельца).
private enum UpdPal {
    static let card = L2.hex(0x1B1F27)
    static let title = UIColor.white
    static let text = UIColor.white.withAlphaComponent(0.72)
    static let faint = UIColor.white.withAlphaComponent(0.5)
    static let track = UIColor.white.withAlphaComponent(0.09)
    static let notesBg = UIColor.white.withAlphaComponent(0.06)
    static let closeBg = UIColor.white.withAlphaComponent(0.12)
}

private func scaled(_ style: UIFont.TextStyle, _ font: UIFont) -> UIFont {
    UIFontMetrics(forTextStyle: style).scaledFont(for: font)
}

/// Ползунок «Смахните, чтобы обновить»: капсула, слева круглая ручка со стрелкой ›.
/// Дотянул до конца — `onComplete` + лёгкая вибрация; отпустил раньше — пружиной назад.
/// VoiceOver: одна кнопка «Обновить», двойное касание = обновить.
final class Linia2SwipeToUpdate: UIControl {
    var onComplete: (() -> Void)?

    private let label = UILabel()
    private let fill = UIView()
    private let knob = UIView()
    private let arrow = UIImageView()
    private let inset: CGFloat = 4
    private var progress: CGFloat = 0
    private var dragStartX: CGFloat = 0
    private var completed = false

    init(title: String) {
        super.init(frame: .zero)
        backgroundColor = UpdPal.track
        layer.cornerCurve = .continuous
        clipsToBounds = true

        fill.backgroundColor = L2.accent.withAlphaComponent(0.22)
        fill.isUserInteractionEnabled = false
        addSubview(fill)

        label.text = title
        label.font = scaled(.body, L2.font(16, .semibold))
        label.adjustsFontForContentSizeCategory = true
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.6
        label.textColor = UIColor.white.withAlphaComponent(0.78)
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        knob.backgroundColor = L2.accent
        knob.isUserInteractionEnabled = false
        knob.layer.shadowColor = UIColor.black.cgColor
        knob.layer.shadowOpacity = 0.25
        knob.layer.shadowRadius = 6
        knob.layer.shadowOffset = CGSize(width: 0, height: 2)
        arrow.image = L2.symbol("chevron.right", 18, .bold)
        arrow.tintColor = L2.hex(0x0E1116)
        arrow.contentMode = .center
        knob.addSubview(arrow)
        addSubview(knob)

        let h = heightAnchor.constraint(equalToConstant: 60)
        h.isActive = true
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 66),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
        ])

        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        addGestureRecognizer(pan)

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = Linia2UpdateText.update
        accessibilityHint = Linia2UpdateText.updateHint
        accessibilityIdentifier = "l2.update.update"
    }

    required init?(coder: NSCoder) { return nil }

    private var knobSize: CGFloat { bounds.height - inset * 2 }
    private var travel: CGFloat { max(1, bounds.width - knobSize - inset * 2) }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
        knob.layer.cornerRadius = knobSize / 2
        apply(progress)
    }

    private func apply(_ p: CGFloat) {
        guard bounds.height > 0 else { return }
        let x = inset + travel * p
        knob.frame = CGRect(x: x, y: inset, width: knobSize, height: knobSize)
        arrow.frame = knob.bounds
        fill.frame = CGRect(x: 0, y: 0, width: x + knobSize + inset, height: bounds.height)
        fill.layer.cornerRadius = bounds.height / 2
        label.alpha = max(0, 1 - p * 1.6)
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer else { return super.gestureRecognizerShouldBegin(g) }
        guard !completed else { return false }
        let v = pan.velocity(in: self)
        // Ручку берём с запасом 16 pt; вертикальное движение — прокрутке карточки.
        return knob.frame.insetBy(dx: -16, dy: -16).contains(pan.location(in: self)) && abs(v.x) >= abs(v.y) * 0.6
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            dragStartX = progress * travel
        case .changed:
            progress = min(1, max(0, (dragStartX + g.translation(in: self).x) / travel))
            apply(progress)
        case .ended, .cancelled, .failed:
            if g.state == .ended && progress >= 0.88 { complete() } else { springBack() }
        default: break
        }
    }

    private func springBack() {
        progress = 0
        UIView.animate(withDuration: 0.45, delay: 0, usingSpringWithDamping: 0.62, initialSpringVelocity: 0.8,
                       options: [.allowUserInteraction, .beginFromCurrentState]) { self.apply(0) }
    }

    private func complete() {
        guard !completed else { return }
        completed = true
        progress = 1
        UIView.animate(withDuration: 0.15) { self.apply(1) }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onComplete?()
        // Вернулись из App Store / TestFlight без обновления — можно смахнуть ещё раз.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.completed = false
            self?.springBack()
        }
    }

    override func accessibilityActivate() -> Bool {
        complete()
        return true
    }
}

final class Linia2UpdateOfferViewController: UIViewController {
    let info: Linia2Versions.Info
    let mandatory: Bool
    var onUpdate: (() -> Void)?
    var onLater: (() -> Void)?
    var onSkip: (() -> Void)?
    var onGone: (() -> Void)?

    private let notesLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    private var notesExpanded = false

    init(info: Linia2Versions.Info, mandatory: Bool) {
        self.info = info
        self.mandatory = mandatory
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = mandatory ? .fullScreen : .overFullScreen
        modalTransitionStyle = .crossDissolve
        isModalInPresentation = true
    }

    required init?(coder: NSCoder) { return nil }

    private var versionText: String {
        info.build > 0 ? "\(info.current) (\(Linia2UpdateText.build(info.build)))" : info.current
    }

    private var notesText: String {
        let notes = (Linia2UpdateText.en ? info.notesEn : info.notesRu).trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = (Linia2UpdateText.en ? info.notesRu : info.notesEn).trimmingCharacters(in: .whitespacesAndNewlines)
        return notes.isEmpty ? fallback : notes
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.maximumContentSizeCategory = .accessibilityLarge
        view.accessibilityIdentifier = mandatory ? "l2.update.mandatory" : "l2.update.sheet"
        view.backgroundColor = mandatory ? L2.hex(0x0B0D11) : UIColor.black.withAlphaComponent(0.6)

        let card = UIView()
        card.backgroundColor = UpdPal.card
        card.layer.cornerRadius = L2.r("sheet", 24)
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1 / UIScreen.main.scale
        card.layer.borderColor = UIColor.white.withAlphaComponent(0.08).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        // Иконка приложения.
        let icon = UIImageView(image: UIImage(named: "logo-ios"))
        icon.contentMode = .scaleAspectFill
        icon.clipsToBounds = true
        icon.layer.cornerRadius = 18
        icon.layer.cornerCurve = .continuous
        icon.isAccessibilityElement = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 80), icon.heightAnchor.constraint(equalToConstant: 80)])
        let iconWrap = UIView()
        iconWrap.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: iconWrap.topAnchor), icon.bottomAnchor.constraint(equalTo: iconWrap.bottomAnchor),
            icon.centerXAnchor.constraint(equalTo: iconWrap.centerXAnchor),
        ])

        let title = label(mandatory ? Linia2UpdateText.mandatoryTitle : Linia2UpdateText.title,
                          scaled(.title1, L2.rounded(26, .bold)), UpdPal.title)
        title.accessibilityIdentifier = "l2.update.title"
        title.accessibilityTraits = .header

        let version = label(Linia2UpdateText.version(versionText), scaled(.subheadline, L2.font(14, .medium)), L2.accent)
        version.accessibilityIdentifier = "l2.update.version"

        let body = label(mandatory ? Linia2UpdateText.mandatoryBody : Linia2UpdateText.body,
                         scaled(.body, L2.font(16)), UpdPal.text)
        body.accessibilityIdentifier = "l2.update.body"

        let content = UIStackView(arrangedSubviews: [iconWrap, title, version, body])
        content.axis = .vertical
        content.spacing = 10
        content.setCustomSpacing(18, after: iconWrap)
        content.setCustomSpacing(6, after: title)

        // «Что нового» — до 3 строк, «Подробнее» раскрывает.
        let text = notesText
        if !text.isEmpty {
            let head = UILabel()
            head.text = Linia2UpdateText.whatsNew
            head.font = scaled(.subheadline, L2.font(14, .semibold))
            head.adjustsFontForContentSizeCategory = true
            head.textColor = UpdPal.faint
            notesLabel.text = text
            notesLabel.font = scaled(.subheadline, L2.font(15))
            notesLabel.adjustsFontForContentSizeCategory = true
            notesLabel.textColor = UIColor.white.withAlphaComponent(0.86)
            notesLabel.numberOfLines = 3
            notesLabel.accessibilityIdentifier = "l2.update.notes"
            moreButton.setTitle(Linia2UpdateText.more, for: .normal)
            moreButton.titleLabel?.font = scaled(.subheadline, L2.font(15, .semibold))
            moreButton.titleLabel?.adjustsFontForContentSizeCategory = true
            moreButton.setTitleColor(L2.accent, for: .normal)
            moreButton.contentHorizontalAlignment = .leading
            moreButton.accessibilityIdentifier = "l2.update.more"
            moreButton.isHidden = true
            moreButton.addAction(UIAction { [weak self] _ in self?.toggleNotes() }, for: .touchUpInside)
            let notes = UIStackView(arrangedSubviews: [head, notesLabel, moreButton])
            notes.axis = .vertical
            notes.spacing = 4
            notes.isLayoutMarginsRelativeArrangement = true
            notes.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 14, bottom: 10, trailing: 14)
            let box = UIView()
            box.backgroundColor = UpdPal.notesBg
            box.layer.cornerRadius = 14
            box.layer.cornerCurve = .continuous
            notes.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(notes)
            NSLayoutConstraint.activate([
                notes.topAnchor.constraint(equalTo: box.topAnchor), notes.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                notes.leadingAnchor.constraint(equalTo: box.leadingAnchor), notes.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            ])
            content.addArrangedSubview(box)
            content.setCustomSpacing(18, after: body)
        }

        // Прокрутка — когда при крупном шрифте / раскрытых заметках не помещается.
        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = false
        scroll.showsVerticalScrollIndicator = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(content)
        card.addSubview(scroll)

        let slider = Linia2SwipeToUpdate(title: Linia2UpdateText.swipe)
        slider.onComplete = { [weak self] in self?.onUpdate?() }
        var bottom: [UIView] = [slider]
        if !mandatory {
            let skip = UIButton(type: .system)
            skip.setTitle(Linia2UpdateText.skip, for: .normal)
            skip.titleLabel?.font = scaled(.footnote, L2.font(13, .medium))
            skip.titleLabel?.adjustsFontForContentSizeCategory = true
            skip.titleLabel?.numberOfLines = 0
            skip.titleLabel?.textAlignment = .center
            skip.setTitleColor(UpdPal.faint, for: .normal)
            skip.accessibilityIdentifier = "l2.update.skip"
            skip.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
            skip.addAction(UIAction { [weak self] _ in self?.onSkip?() }, for: .touchUpInside)
            bottom.append(skip)
        }
        let bottomStack = UIStackView(arrangedSubviews: bottom)
        bottomStack.axis = .vertical
        bottomStack.spacing = 6
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(bottomStack)

        let pad: CGFloat = 22
        let g = view.safeAreaLayoutGuide
        let fit = scroll.heightAnchor.constraint(equalTo: content.heightAnchor)
        fit.priority = .defaultHigh
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor),
            fit,
            scroll.topAnchor.constraint(equalTo: card.topAnchor, constant: 34),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: pad),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -pad),
            bottomStack.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 22),
            bottomStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: pad),
            bottomStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -pad),
            bottomStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: mandatory ? -pad : -10),

            card.centerXAnchor.constraint(equalTo: g.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: g.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: g.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(lessThanOrEqualTo: g.trailingAnchor, constant: -16),
            card.topAnchor.constraint(greaterThanOrEqualTo: g.topAnchor, constant: 16),
            card.bottomAnchor.constraint(lessThanOrEqualTo: g.bottomAnchor, constant: -16),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 400),
        ])
        let wide = card.widthAnchor.constraint(equalTo: g.widthAnchor, constant: -32)
        wide.priority = .defaultHigh
        wide.isActive = true

        // ✕ = «Позже» (только у необязательного).
        if !mandatory {
            let close = UIButton(type: .system)
            close.setImage(L2.symbol("xmark", 13, .bold), for: .normal)
            close.tintColor = UIColor.white.withAlphaComponent(0.85)
            close.backgroundColor = UpdPal.closeBg
            close.layer.cornerRadius = 16
            close.accessibilityIdentifier = "l2.update.close"
            close.accessibilityLabel = Linia2UpdateText.later
            close.translatesAutoresizingMaskIntoConstraints = false
            close.addAction(UIAction { [weak self] _ in self?.onLater?() }, for: .touchUpInside)
            card.addSubview(close)
            NSLayoutConstraint.activate([
                close.widthAnchor.constraint(equalToConstant: 32), close.heightAnchor.constraint(equalToConstant: 32),
                close.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
                close.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            ])
        }

        if Linia2Update.shared.isUITest {
            // Метка для автотеста: обновление запущено (настоящий App Store / TestFlight под тестом не открываем).
            let mark = UILabel()
            mark.text = "launched"
            mark.font = .systemFont(ofSize: 2)
            mark.alpha = 0.05
            mark.accessibilityIdentifier = "l2.update.launched"
            mark.isHidden = true
            mark.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(mark)
            NSLayoutConstraint.activate([mark.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                                         mark.topAnchor.constraint(equalTo: view.topAnchor)])
            launchedMark = mark
        }
    }

    private weak var launchedMark: UILabel?
    func markLaunched() { launchedMark?.isHidden = false }

    private func label(_ text: String, _ font: UIFont, _ color: UIColor) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = font
        l.adjustsFontForContentSizeCategory = true
        l.textColor = color
        l.numberOfLines = 0
        l.textAlignment = .center
        return l
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !notesExpanded, notesLabel.text?.isEmpty == false, notesLabel.bounds.width > 0 else { return }
        let full = (notesLabel.text! as NSString).boundingRect(
            with: CGSize(width: notesLabel.bounds.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: notesLabel.font!], context: nil).height
        let truncated = full > notesLabel.font.lineHeight * 3 + 2
        if moreButton.isHidden == truncated { moreButton.isHidden = !truncated }
    }

    private func toggleNotes() {
        notesExpanded.toggle()
        notesLabel.numberOfLines = notesExpanded ? 0 : 3
        moreButton.setTitle(notesExpanded ? Linia2UpdateText.less : Linia2UpdateText.more, for: .normal)
        UIView.animate(withDuration: 0.25) { self.view.layoutIfNeeded() }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        view.setNeedsLayout()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil { onGone?() }
    }
}
