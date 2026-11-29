//
//  Linia2Update.swift
//  Линия 2.0: «Предложение обновиться» (L2_VERUPD). Контракт — /opt/linia2/CONTRACTS.md, раздел «Версии».
//
//  Данные: после входа — POST /invite/api/versions (Bearer токен Tinode, настоящие ссылки), иначе / при ошибке —
//  публичный GET /versions.json?t=<мс> (хост рабочего маршрута, HTTP/3, как остальные запросы Linia2API).
//  Проверка при запуске и при возврате в приложение — не чаще раза в 30 мин. Решение — Linia2Versions (TinodeSDK,
//  юнит-тесты). Во время звонка окно не показывается: ждём конца звонка (опрос раз в 5 с) и показываем после.
//  «Позже» — до следующего запуска; «Пропустить эту версию» — запомнить (UserDefaults); обязательное (ниже min) —
//  полноэкранная заглушка только с «Обновить».
//  Автотесты: под -l2-uitest сеть не используется; ответ подменяется аргументом `-l2-fake-versions '<json>'`
//  (без него проверка выключена, чтобы окно не мешало другим тестам).
//

import UIKit
import TinodeSDK

final class Linia2Update {
    static let shared = Linia2Update()

    private static let kSkipped = "linia2.update.skipped"
    private static let minInterval: TimeInterval = 30 * 60

    private var lastCheck = Date.distantPast
    private var inFlight = false
    private var postponedKey: String?          // «Позже» — до следующего запуска
    private var pending: Linia2Versions.Info?  // есть что показать, ждём (звонок / занятый экран)
    private var retry: Timer?
    private weak var shown: Linia2UpdateOfferViewController?
    private var started = false

    private let uiTest = ProcessInfo.processInfo.arguments.contains("-l2-uitest")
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
            self?.check(force: false)
        }
        // Первая проверка — после заставки и восстановления сессии.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.check(force: true) }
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

// MARK: - Окно

enum Linia2UpdateText {
    static var en: Bool { (Locale.preferredLanguages.first ?? "ru").lowercased().hasPrefix("en") }
    static func title(_ v: String) -> String { en ? "New version \(v) is available" : "Доступна новая версия \(v)" }
    static func mandatoryTitle(_ v: String) -> String { en ? "Update required" : "Нужно обновить приложение" }
    static var mandatoryBody: String {
        en ? "This version is no longer supported. Please install version %@ to keep using Linia 2.0."
           : "Эта версия больше не поддерживается. Установите версию %@, чтобы продолжить пользоваться «Линией 2.0»."
    }
    static var whatsNew: String { en ? "What's new" : "Что нового" }
    static var update: String { en ? "Update" : "Обновить" }
    static var later: String { en ? "Later" : "Позже" }
    static var skip: String { en ? "Skip this version" : "Пропустить эту версию" }
    static func build(_ n: Int) -> String { en ? "build \(n)" : "сборка \(n)" }
}

final class Linia2UpdateOfferViewController: UIViewController {
    let info: Linia2Versions.Info
    let mandatory: Bool
    var onUpdate: (() -> Void)?
    var onLater: (() -> Void)?
    var onSkip: (() -> Void)?
    var onGone: (() -> Void)?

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

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = Linia2Appearance.interfaceStyle
        view.accessibilityIdentifier = mandatory ? "l2.update.mandatory" : "l2.update.sheet"
        view.backgroundColor = mandatory ? L2.background : UIColor.black.withAlphaComponent(0.55)

        let card = UIView()
        card.backgroundColor = mandatory ? .clear : L2.surface
        card.layer.cornerRadius = L2.r("sheet", 24)
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let icon = UIImageView(image: L2.symbol("arrow.down.circle.fill", mandatory ? 64 : 44, .semibold))
        icon.tintColor = L2.accent
        icon.contentMode = .scaleAspectFit

        let title = UILabel()
        title.text = mandatory ? Linia2UpdateText.mandatoryTitle(versionText) : Linia2UpdateText.title(versionText)
        title.font = L2.rounded(mandatory ? 26 : 21, .bold)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = L2.textPrimary
        title.numberOfLines = 0
        title.textAlignment = .center
        title.accessibilityIdentifier = "l2.update.title"

        var rows: [UIView] = [icon, title]
        if mandatory {
            let body = UILabel()
            body.text = String(format: Linia2UpdateText.mandatoryBody, versionText)
            body.font = L2.font(16)
            body.textColor = L2.textSecondary
            body.numberOfLines = 0
            body.textAlignment = .center
            rows.append(body)
        }

        let notes = (Linia2UpdateText.en ? info.notesEn : info.notesRu).trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackNotes = (Linia2UpdateText.en ? info.notesRu : info.notesEn).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = notes.isEmpty ? fallbackNotes : notes
        var scroll: UIScrollView?
        if !text.isEmpty {
            let head = UILabel()
            head.text = Linia2UpdateText.whatsNew
            head.font = L2.font(15, .semibold)
            head.textColor = L2.accent
            let body = UILabel()
            body.text = text
            body.font = L2.font(15)
            body.textColor = L2.textPrimary
            body.numberOfLines = 0
            body.accessibilityIdentifier = "l2.update.notes"
            let inner = UIStackView(arrangedSubviews: [head, body])
            inner.axis = .vertical
            inner.spacing = 6
            inner.translatesAutoresizingMaskIntoConstraints = false
            let sv = UIScrollView()
            sv.alwaysBounceVertical = false
            sv.addSubview(inner)
            NSLayoutConstraint.activate([
                inner.topAnchor.constraint(equalTo: sv.contentLayoutGuide.topAnchor),
                inner.bottomAnchor.constraint(equalTo: sv.contentLayoutGuide.bottomAnchor),
                inner.leadingAnchor.constraint(equalTo: sv.frameLayoutGuide.leadingAnchor),
                inner.trailingAnchor.constraint(equalTo: sv.frameLayoutGuide.trailingAnchor),
            ])
            let h = sv.heightAnchor.constraint(equalTo: inner.heightAnchor)
            h.priority = .defaultHigh
            h.isActive = true
            rows.append(sv)
            scroll = sv
        }

        let update = L2Button(Linia2UpdateText.update)
        update.accessibilityIdentifier = "l2.update.update"
        update.addAction(UIAction { [weak self] _ in self?.onUpdate?() }, for: .touchUpInside)
        var buttons: [UIView] = [update]
        if !mandatory {
            let later = L2Button(Linia2UpdateText.later, kind: .secondary)
            later.accessibilityIdentifier = "l2.update.later"
            later.addAction(UIAction { [weak self] _ in self?.onLater?() }, for: .touchUpInside)
            let skip = UIButton(type: .system)
            skip.setTitle(Linia2UpdateText.skip, for: .normal)
            skip.titleLabel?.font = L2.font(15, .medium)
            skip.setTitleColor(L2.textSecondary, for: .normal)
            skip.accessibilityIdentifier = "l2.update.skip"
            skip.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            skip.addAction(UIAction { [weak self] _ in self?.onSkip?() }, for: .touchUpInside)
            buttons += [later, skip]
        }
        let buttonStack = UIStackView(arrangedSubviews: buttons)
        buttonStack.axis = .vertical
        buttonStack.spacing = 10

        let stack = UIStackView(arrangedSubviews: rows + [buttonStack])
        stack.axis = .vertical
        stack.spacing = 16
        stack.setCustomSpacing(24, after: rows.last!)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        scroll?.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let g = view.safeAreaLayoutGuide
        let pad: CGFloat = mandatory ? 24 : 22
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: pad),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -pad + 6),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: pad),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -pad),
            card.centerXAnchor.constraint(equalTo: g.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: g.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: g.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(lessThanOrEqualTo: g.trailingAnchor, constant: -16),
            card.topAnchor.constraint(greaterThanOrEqualTo: g.topAnchor, constant: 16),
            card.bottomAnchor.constraint(lessThanOrEqualTo: g.bottomAnchor, constant: -16),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])
        let wide = card.widthAnchor.constraint(equalTo: g.widthAnchor, constant: -32)
        wide.priority = .defaultHigh
        wide.isActive = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil { onGone?() }
    }
}
