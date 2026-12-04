//
//  Linia2Settings.swift
//  Линия 2.0: вкладка «Настройки» и вложенные экраны (уведомления, конфиденциальность, внешний вид, о приложении).
//

import UIKit
import AVFoundation
import UserNotifications
import SafariServices
import TinodeSDK
import TinodiosDB

// MARK: - Данные профиля

enum Linia2Profile {
    static var me: DefaultMeTopic? { Cache.tinode.getMeTopic() }

    /// Логин: псевдоним, тег basic:логин, сохранённое имя входа или uid.
    static var login: String? {
        if let alias = me?.alias, !alias.isEmpty { return alias }
        if let basic = me?.tagValueByPrefix("basic:"), !basic.isEmpty { return basic }
        if let saved = SharedUtils.getSavedLoginUserName(), !saved.isEmpty { return saved }
        return nil
    }

    static var name: String {
        if let fn = me?.pub?.fn?.trimmingCharacters(in: .whitespacesAndNewlines), !fn.isEmpty { return fn }
        return login ?? "Профиль"
    }
}

// MARK: - Ячейки

/// Строка меню: цветная круглая иконка SF Symbol, заголовок, необязательный подзаголовок, шеврон.
final class L2MenuCell: UITableViewCell {
    static let reuseId = "L2MenuCell"
    private let iconBack = UIView()
    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = L2.surface
        let sel = UIView()
        sel.backgroundColor = L2.surface2
        selectedBackgroundView = sel

        iconBack.layer.cornerRadius = 17
        iconBack.translatesAutoresizingMaskIntoConstraints = false
        icon.tintColor = .white
        icon.contentMode = .center
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBack.addSubview(icon)

        titleLabel.font = L2.font(17, .medium)
        titleLabel.textColor = L2.textPrimary
        titleLabel.numberOfLines = 0
        subtitleLabel.font = L2.font(14)
        subtitleLabel.textColor = L2.textSecondary
        subtitleLabel.numberOfLines = 0
        let texts = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        texts.axis = .vertical
        texts.spacing = 2
        texts.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(iconBack)
        contentView.addSubview(texts)
        NSLayoutConstraint.activate([
            iconBack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            iconBack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            iconBack.widthAnchor.constraint(equalToConstant: 34),
            iconBack.heightAnchor.constraint(equalToConstant: 34),
            icon.centerXAnchor.constraint(equalTo: iconBack.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBack.centerYAnchor),
            texts.leadingAnchor.constraint(equalTo: iconBack.trailingAnchor, constant: 14),
            texts.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            texts.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 13),
            texts.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -13),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).withPriority(.defaultHigh),
        ])
        separatorInset = UIEdgeInsets(top: 0, left: 64, bottom: 0, right: 0)
    }

    required init?(coder: NSCoder) { return nil }

    func configure(symbol: String, color: UIColor, title: String, subtitle: String? = nil, chevron: Bool = true) {
        icon.image = L2.symbol(symbol, 15, .semibold)
        iconBack.backgroundColor = color
        titleLabel.text = title
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = (subtitle ?? "").isEmpty
        accessoryType = chevron ? .disclosureIndicator : .none
        selectionStyle = .default
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: UILayoutPriority) -> NSLayoutConstraint {
        priority = p
        return self
    }
}

/// Карточка профиля: большой аватар, имя, @логин.
final class L2ProfileCell: UITableViewCell {
    static let reuseId = "L2ProfileCell"
    let avatar = RoundImageView()
    private let nameLabel = UILabel()
    private let loginLabel = UILabel()
    private let hintLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = L2.surface
        let sel = UIView()
        sel.backgroundColor = L2.surface2
        selectedBackgroundView = sel
        accessoryType = .disclosureIndicator

        avatar.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.font = L2.rounded(22, .bold)
        nameLabel.textColor = L2.textPrimary
        nameLabel.numberOfLines = 2
        loginLabel.font = L2.font(16, .medium)
        loginLabel.textColor = L2.accent
        hintLabel.font = L2.font(13)
        hintLabel.textColor = L2.textSecondary
        hintLabel.text = "Имя, фото и описание"
        let texts = UIStackView(arrangedSubviews: [nameLabel, loginLabel, hintLabel])
        texts.axis = .vertical
        texts.spacing = 3
        texts.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(avatar)
        contentView.addSubview(texts)
        NSLayoutConstraint.activate([
            avatar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            avatar.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            avatar.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 16),
            avatar.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -16),
            avatar.widthAnchor.constraint(equalToConstant: 72),
            avatar.heightAnchor.constraint(equalToConstant: 72),
            texts.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 16),
            texts.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            texts.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            texts.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 14),
            texts.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -14),
            contentView.heightAnchor.constraint(equalToConstant: 104).withPriority(.defaultLow),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    func configure() {
        let me = Linia2Profile.me
        nameLabel.text = Linia2Profile.name
        if let login = Linia2Profile.login {
            loginLabel.text = "@" + login
        } else {
            loginLabel.text = Cache.tinode.myUid
        }
        avatar.set(pub: me?.pub, id: Cache.tinode.myUid, deleted: false)
        avatar.letterTileFont = L2.rounded(30, .semibold)
        accessibilityLabel = "Профиль: " + (nameLabel.text ?? "") + ", " + (loginLabel.text ?? "")
    }
}

// MARK: - Базовый экран-список (insetGrouped, тёмный)

class Linia2GroupedTableViewController: UITableViewController {
    struct Row {
        let symbol: String
        let color: UIColor
        let title: String
        var subtitle: String? = nil
        let action: () -> Void
    }

    struct Group {
        var header: String? = nil
        var footer: String? = nil
        var rows: [Row]
    }

    /// Простые меню задают группы строк; экраны со своими ячейками переопределяют источник данных.
    var groups: [Group] = [] { didSet { if isViewLoaded { tableView.reloadData() } } }

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = L2.background
        tableView.backgroundColor = L2.background
        tableView.separatorColor = L2.separator
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.register(L2MenuCell.self, forCellReuseIdentifier: L2MenuCell.reuseId)
        navigationItem.largeTitleDisplayMode = .never
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { groups.count }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        groups[section].rows.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        groups[section].header
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        groups[section].footer
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = groups[indexPath.section].rows[indexPath.row]
        guard let cell = tableView.dequeueReusableCell(withIdentifier: L2MenuCell.reuseId, for: indexPath) as? L2MenuCell else { return UITableViewCell() }
        cell.configure(symbol: row.symbol, color: row.color, title: row.title, subtitle: row.subtitle)
        return cell
    }

    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // Глобальное оформление красит ячейки в цвет фона — в сгруппированных списках нужны «карточки».
        cell.backgroundColor = L2.surface
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section < groups.count, indexPath.row < groups[indexPath.section].rows.count else { return }
        groups[indexPath.section].rows[indexPath.row].action()
    }
}

// MARK: - Экран «Настройки»

final class Linia2SettingsViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private enum Sec: Int, CaseIterable { case profile, menu, logout }

    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private var header: L2TableHeader?
    private var headerWidth: CGFloat = 0
    private var listener: Linia2TinodeListener?

    /// Порядок и видимость пунктов — из удалённых настроек (menus.settings). «Выйти» показывается всегда.
    static let kDefaultSettingsMenu = ["profile", "notifications", "privacy", "appearance", "storage", "about"]
    /// «Данные» (очистка кэша) — и при меню с сервера без этого пункта (перед «О приложении»),
    /// если не выключено features.clearCache=false.
    private var settingsIds: [String] {
        var ids = Linia2Config.shared.menu("settings") ?? Self.kDefaultSettingsMenu
        // LINIA2 (next30): в «Данных» и настройка встроенного браузера — пункт нужен, если есть хоть одна функция.
        let storageUseful = Linia2Config.shared.feature("clearCache") || Linia2Browser.featureOn
        if !ids.contains("storage"), storageUseful {
            ids.insert("storage", at: ids.firstIndex(of: "about") ?? ids.count)
        }
        if !storageUseful { ids.removeAll { $0 == "storage" } }
        return ids
    }
    /// LINIA2: таблица работает со «снимком» пунктов, обновляемым только вместе с reloadData. Раньше меню
    /// вычислялось при каждом обращении: если удалённый конфиг менялся между numberOfRows и cellForRow
    /// (загрузка при старте + быстрая смена вкладок), menu[indexPath.row] выходил за границы → вылет.
    private var showProfile = true
    private var menu: [Linia2GroupedTableViewController.Row] = []
    private var configObserver: NSObjectProtocol?

    private func reloadTable() {
        showProfile = settingsIds.contains("profile")
        menu = buildMenu()
        tableView.reloadData()
    }

    deinit {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
    }

    private func buildMenu() -> [Linia2GroupedTableViewController.Row] {
        var out: [Linia2GroupedTableViewController.Row] = []
        for id in settingsIds {
            switch id {
            case "notifications":
                out.append(.init(symbol: "bell.fill", color: L2.hex(0xF0884A), title: L2T("l2.settings.notifications", "Уведомления")) { [weak self] in
                    self?.push(Linia2NotificationsViewController()) })
            case "privacy":
                out.append(.init(symbol: "lock.fill", color: L2.hex(0x5B8DEF), title: L2T("l2.settings.privacy", "Конфиденциальность")) { [weak self] in
                    self?.push(Linia2PrivacyViewController()) })
            case "appearance":
                out.append(.init(symbol: "paintbrush.fill", color: L2.accentStrong, title: L2T("l2.settings.appearance", "Внешний вид")) { [weak self] in
                    self?.push(Linia2AppearanceViewController()) })
            case "storage":
                out.append(.init(symbol: "internaldrive.fill", color: L2.hex(0x8A92A3), title: L2T("l2.settings.storage", "Данные")) { [weak self] in
                    self?.push(Linia2StorageViewController()) })
            case "about":
                out.append(.init(symbol: "info.circle.fill", color: L2.hex(0x2FB39A), title: L2T("l2.settings.about", "О приложении")) { [weak self] in
                    self?.push(Linia2AboutViewController()) })
            case "support":
                out.append(.init(symbol: "envelope.fill", color: L2.hex(0x7C8CF8), title: L2T("l2.settings.support", "Написать в поддержку"),
                                 subtitle: Linia2Config.shared.support("email") ?? Linia2Config.shared.support("telegram")) { [weak self] in
                    self?.openSupport() })
            case "deleteAccount":
                out.append(.init(symbol: "trash.fill", color: L2.danger, title: L2T("l2.settings.deleteAccount", "Удалить аккаунт")) { [weak self] in
                    self?.openProfileEditor() })
            default: continue
            }
        }
        return out
    }

    /// Поддержка: support.url → support.telegram → support.email → links.support.
    private func openSupport() {
        let c = Linia2Config.shared
        if let s = c.support("url"), let u = URL(string: s), u.scheme?.lowercased() == "https" { Linia2Links.open(u, from: self); return }
        if let t = c.support("telegram") {
            let name = t.replacingOccurrences(of: "@", with: "").replacingOccurrences(of: "https://t.me/", with: "")
            if let u = URL(string: "https://t.me/" + name) { UIApplication.shared.open(u); return }
        }
        if let e = c.support("email"), let u = URL(string: "mailto:" + e) { UIApplication.shared.open(u); return }
        Linia2Links.open(Linia2Links.support, from: self)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = L2.background

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = L2.background
        tableView.separatorColor = L2.separator
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.contentInset.bottom = Linia2TabBarController.reservedBottom + 20
        tableView.scrollIndicatorInsets = UIEdgeInsets(top: 0, left: 0, bottom: Linia2TabBarController.reservedBottom, right: 0)
        tableView.register(L2ProfileCell.self, forCellReuseIdentifier: L2ProfileCell.reuseId)
        tableView.register(L2MenuCell.self, forCellReuseIdentifier: L2MenuCell.reuseId)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "logout")
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        header = L2TableHeader([L2Header(title: Linia2Config.shared.tabs.first { $0.id == "settings" }?.title ?? L2T("l2.tab.settings", "Настройки"))])
        header?.install(in: tableView)
        headerWidth = tableView.bounds.width
        configObserver = NotificationCenter.default.addObserver(forName: Linia2Config.changedNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reloadTable()
        }
        reloadTable()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if tableView.bounds.width > 0, tableView.bounds.width != headerWidth {
            headerWidth = tableView.bounds.width
            header?.install(in: tableView)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: animated)
        if listener == nil {
            // Профиль (имя/аватар) может прийти с сервера уже после показа экрана.
            let l = Linia2TinodeListener { [weak self] in self?.reloadProfile() }
            listener = l
            Cache.tinode.addListener(l)
        }
        reloadTable()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
        if let l = listener {
            Cache.tinode.removeListener(l)
            listener = nil
        }
    }

    private func reloadProfile() {
        guard isViewLoaded else { return }
        // Частичное обновление — только если число строк не менялось (иначе NSInternalInconsistencyException).
        guard tableView.numberOfSections == Sec.allCases.count,
              tableView.numberOfRows(inSection: Sec.profile.rawValue) == (showProfile ? 1 : 0),
              viewIfLoaded?.window != nil else { reloadTable(); return }
        tableView.reloadSections(IndexSet(integer: Sec.profile.rawValue), with: .none)
    }

    private func push(_ vc: UIViewController) {
        navigationController?.pushViewController(vc, animated: true)
    }

    private func openProfileEditor() {
        // Экран профиля «Линия 2.0» (Linia2Profile.swift) работает с me-топиком.
        guard Cache.tinode.getMeTopic() != nil else {
            UiUtils.showToast(message: "Профиль ещё загружается, попробуйте через пару секунд.", level: .warning)
            return
        }
        push(Linia2ProfileViewController())
    }

    private func confirmLogout() {
        let alert = UIAlertController(title: "Выйти из аккаунта?",
                                      message: "Чтобы снова войти, понадобятся логин и пароль.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        alert.addAction(UIAlertAction(title: "Выйти", style: .destructive) { _ in
            UiUtils.logoutAndRouteToLoginVC()
        })
        present(alert, animated: true)
    }

    // MARK: UITableViewDataSource / Delegate

    func numberOfSections(in tableView: UITableView) -> Int { Sec.allCases.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Sec(rawValue: section) {
        case .menu: return menu.count
        case .profile: return showProfile ? 1 : 0
        case .logout: return 1
        case .none: return 0
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch Sec(rawValue: indexPath.section) {
        case .profile:
            guard let cell = tableView.dequeueReusableCell(withIdentifier: L2ProfileCell.reuseId, for: indexPath) as? L2ProfileCell else { return UITableViewCell() }
            cell.configure()
            cell.accessibilityIdentifier = "l2.settings.profile"
            return cell
        case .menu:
            guard indexPath.row < menu.count,
                  let cell = tableView.dequeueReusableCell(withIdentifier: L2MenuCell.reuseId, for: indexPath) as? L2MenuCell else { return UITableViewCell() }
            let row = menu[indexPath.row]
            cell.configure(symbol: row.symbol, color: row.color, title: row.title, subtitle: row.subtitle)
            return cell
        default:
            let cell = tableView.dequeueReusableCell(withIdentifier: "logout", for: indexPath)
            cell.textLabel?.text = "Выйти"
            cell.textLabel?.textColor = L2.danger
            cell.textLabel?.font = L2.font(17, .semibold)
            cell.textLabel?.textAlignment = .center
            cell.accessoryType = .none
            let sel = UIView()
            sel.backgroundColor = L2.surface2
            cell.selectedBackgroundView = sel
            return cell
        }
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        cell.backgroundColor = L2.surface
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        section == Sec.profile.rawValue ? 8 : 18
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? { UIView() }

    func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat { 8 }

    func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? { UIView() }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Sec(rawValue: indexPath.section) {
        case .profile: openProfileEditor()
        case .menu: if indexPath.row < menu.count { menu[indexPath.row].action() }
        case .logout: confirmLogout()
        case .none: break
        }
    }
}

// MARK: - Уведомления

/// Те же настройки, что в экране Tinode SettingsNotificationsViewController
/// (у него нет storyboardIdentifier, поэтому повторяем логику здесь).
final class Linia2NotificationsViewController: Linia2GroupedTableViewController {
    private let incognitoSwitch = UISwitch()
    private let receiptsSwitch = UISwitch()
    private let typingSwitch = UISwitch()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Уведомления"
        for s in [incognitoSwitch, receiptsSwitch, typingSwitch] { s.onTintColor = L2.accentStrong }
        incognitoSwitch.addTarget(self, action: #selector(incognitoChanged), for: .valueChanged)
        receiptsSwitch.addTarget(self, action: #selector(receiptsChanged), for: .valueChanged)
        typingSwitch.addTarget(self, action: #selector(typingChanged), for: .valueChanged)
        groups = [
            Group(header: nil, footer: nil, rows: [
                Row(symbol: "eye.slash.fill", color: L2.hex(0x7C8CF8), title: "Режим инкогнито") {},
            ]),
            Group(header: nil, footer: "Собеседники увидят, что вы прочитали сообщение или печатаете ответ.", rows: [
                Row(symbol: "checkmark.circle.fill", color: L2.hex(0x2FB39A), title: "Отчёты о прочтении") {},
                Row(symbol: "ellipsis.bubble.fill", color: L2.hex(0x5B8DEF), title: "Индикатор набора текста") {},
            ]),
            Group(header: nil, footer: "Звук, баннеры и значки на иконке настраиваются в системных настройках iOS.", rows: [
                Row(symbol: "gearshape.fill", color: L2.hex(0x8A92A3), title: "Системные настройки уведомлений") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                },
            ]),
        ]
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    private func refresh() {
        incognitoSwitch.setOn(Cache.tinode.getMeTopic()?.isMuted ?? false, animated: false)
        incognitoSwitch.isEnabled = Cache.tinode.getMeTopic() != nil
        receiptsSwitch.setOn(SharedUtils.kAppDefaults.bool(forKey: SharedUtils.kTinodePrefReadReceipts), animated: false)
        typingSwitch.setOn(SharedUtils.kAppDefaults.bool(forKey: SharedUtils.kTinodePrefTypingNotifications), animated: false)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = super.tableView(tableView, cellForRowAt: indexPath)
        switch (indexPath.section, indexPath.row) {
        case (0, 0): cell.accessoryView = incognitoSwitch
        case (1, 0): cell.accessoryView = receiptsSwitch
        case (1, 1): cell.accessoryView = typingSwitch
        default: cell.accessoryView = nil
        }
        if cell.accessoryView != nil {
            cell.accessoryType = .none
            cell.selectionStyle = .none
        }
        return cell
    }

    @objc private func incognitoChanged() {
        guard let me = Cache.tinode.getMeTopic() else { refresh(); return }
        let isOn = incognitoSwitch.isOn
        me.updateMuted(muted: isOn).then(
            onSuccess: { msg in
                UiUtils.ToastSuccessHandler(msg: msg)
                DispatchQueue.main.async { [weak self] in self?.refresh() }
                return nil
            },
            onFailure: { err in
                DispatchQueue.main.async { [weak self] in self?.refresh() }
                return UiUtils.ToastFailureHandler(err: err)
            })
    }

    @objc private func receiptsChanged() {
        SharedUtils.kAppDefaults.set(receiptsSwitch.isOn, forKey: SharedUtils.kTinodePrefReadReceipts)
    }

    @objc private func typingChanged() {
        SharedUtils.kAppDefaults.set(typingSwitch.isOn, forKey: SharedUtils.kTinodePrefTypingNotifications)
    }
}

// MARK: - Конфиденциальность

final class Linia2PrivacyViewController: Linia2GroupedTableViewController {
    fileprivate let recentsSwitch = UISwitch()

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        l2CellForRow(tableView, cellForRowAt: indexPath)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Конфиденциальность"
        recentsSwitch.onTintColor = L2.accentStrong
        recentsSwitch.isOn = CallProviderDelegate.includesCallsInRecents
        recentsSwitch.accessibilityIdentifier = "l2.settings.callsInRecents"
        recentsSwitch.addTarget(self, action: #selector(recentsChanged), for: .valueChanged)
        groups = [
            Group(header: nil, footer: "Звонки Линии 2.0 появятся в приложении «Телефон» → «Недавние» и синхронизируются с iCloud.", rows: [
                Row(symbol: "phone.fill", color: L2.hex(0x2FB39A), title: "Показывать звонки в истории iPhone") {},
            ]),
            Group(header: nil, footer: "PIN-код защищает переписку, если телефон попал в чужие руки.", rows: [
                Row(symbol: "lock.fill", color: L2.hex(0x2FB39A), title: "Блокировка приложения", subtitle: "PIN-код") { [weak self] in
                    self?.navigationController?.pushViewController(Linia2AppLockSettingsViewController(), animated: true)
                },
            ]),
            Group(header: nil, footer: nil, rows: [
                Row(symbol: "key.fill", color: L2.hex(0x5B8DEF), title: "Безопасность аккаунта", subtitle: "Пароль, заблокированные") { [weak self] in
                    self?.navigationController?.pushViewController(Linia2AccountSecurityViewController(), animated: true)
                },
            ]),
        ]
    }
}

extension Linia2PrivacyViewController {
    fileprivate func l2CellForRow(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = super.tableView(tableView, cellForRowAt: indexPath)
        if indexPath.section == 0 && indexPath.row == 0 {
            cell.accessoryView = recentsSwitch
            cell.accessoryType = .none
            cell.selectionStyle = .none
        } else {
            cell.accessoryView = nil
        }
        return cell
    }

    @objc fileprivate func recentsChanged() {
        CallProviderDelegate.includesCallsInRecents = recentsSwitch.isOn
        Cache.callManager.callDelegate.applySettings()
    }
}

// MARK: - Безопасность аккаунта

/// Экран Tinode SettingsSecurityViewController не имеет storyboardIdentifier (открывается только сегвеем
/// из «Account Settings»), поэтому основные действия повторены здесь, а остальное доступно через «Account Settings».
final class Linia2AccountSecurityViewController: Linia2GroupedTableViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Безопасность аккаунта"
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let blocked = Cache.tinode.countFilteredTopics(filter: { t in t.topicType.matches(TopicType.user) && !t.isJoiner })
        groups = [
            Group(header: nil, footer: nil, rows: [
                Row(symbol: "key.fill", color: L2.hex(0x5B8DEF), title: "Сменить пароль") { [weak self] in
                    self?.changePassword()
                },
                Row(symbol: "hand.raised.fill", color: L2.danger, title: "Заблокированные",
                    subtitle: blocked > 0 ? "Контактов: \(blocked)" : "Никого нет") { [weak self] in
                    self?.navigationController?.pushViewController(Linia2BlockedContactsViewController(), animated: true)
                },
            ]),
            Group(header: nil, footer: "Права доступа по умолчанию, удаление аккаунта и прочие параметры Tinode.", rows: [
                Row(symbol: "slider.horizontal.3", color: L2.hex(0x8A92A3), title: "Расширенные настройки аккаунта") { [weak self] in
                    self?.openAccountSettings()
                },
            ]),
        ]
    }

    private func openAccountSettings() {
        guard Cache.tinode.getMeTopic() != nil else {
            UiUtils.showToast(message: "Профиль ещё загружается, попробуйте через пару секунд.", level: .warning)
            return
        }
        // Экран Tinode «Account Settings» (AccountSettingsViewController): из него ведут сегвеи
        // в «Account and Security» (SettingsSecurityViewController), «Notifications» и т. д.
        let vc = UIStoryboard(name: "Main", bundle: nil).instantiateViewController(withIdentifier: "Account Settings")
        navigationController?.pushViewController(vc, animated: true)
    }

    private func changePassword() {
        let alert = UIAlertController(title: "Новый пароль", message: "Не короче 8 символов", preferredStyle: .alert)
        alert.addTextField { f in
            f.placeholder = "Новый пароль"
            f.isSecureTextEntry = true
            f.textContentType = .newPassword
        }
        alert.addTextField { f in
            f.placeholder = "Ещё раз"
            f.isSecureTextEntry = true
            f.textContentType = .newPassword
        }
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        alert.addAction(UIAlertAction(title: "Сохранить", style: .default) { [weak self] _ in
            let p1 = alert.textFields?.first?.text ?? ""
            let p2 = alert.textFields?.last?.text ?? ""
            self?.updatePassword(p1, p2)
        })
        present(alert, animated: true)
    }

    private func updatePassword(_ p1: String, _ p2: String) {
        guard p1.count >= 8 else {
            UiUtils.showToast(message: "Пароль слишком короткий: нужно не меньше 8 символов.")
            return
        }
        guard p1 == p2 else {
            UiUtils.showToast(message: "Пароли не совпадают.")
            return
        }
        guard let userName = SharedUtils.getSavedLoginUserName() else {
            UiUtils.showToast(message: "Не найден логин. Выйдите и войдите снова.")
            return
        }
        Cache.tinode.updateAccountBasic(uid: nil, username: userName, password: p1).then(
            onSuccess: { msg in
                DispatchQueue.main.async {
                    if let ctrl = msg?.ctrl, 200 <= ctrl.code && ctrl.code < 300 {
                        UiUtils.showToast(message: "Пароль изменён", level: .info)
                    } else {
                        UiUtils.showToast(message: "Ошибка сервера")
                    }
                }
                return nil
            },
            onFailure: { err in
                DispatchQueue.main.async {
                    UiUtils.showToast(message: "Не удалось сменить пароль: " + err.localizedDescription)
                }
                return nil
            })
    }
}

// MARK: - Заблокированные контакты

/// Аналог BlockedContactsTableViewController (у него нет storyboardIdentifier).
final class Linia2BlockedContactsViewController: Linia2GroupedTableViewController {
    private var topics: [DefaultComTopic] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Заблокированные"
        tableView.register(Linia2ContactCell.self, forCellReuseIdentifier: Linia2ContactCell.reuseId)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    private func reload() {
        topics = (Cache.tinode.getFilteredTopics(filter: { t in t.topicType.matches(TopicType.user) && !t.isJoiner }) ?? [])
            .compactMap { $0 as? DefaultComTopic }
        tableView.backgroundView = topics.isEmpty ?
            l2EmptyState("Никого нет", "Заблокированные собеседники появятся здесь", symbol: "hand.raised") : nil
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { topics.isEmpty ? 0 : 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { topics.count }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { nil }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        "Нажмите на собеседника, чтобы разблокировать или удалить."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: Linia2ContactCell.reuseId, for: indexPath) as? Linia2ContactCell else { return UITableViewCell() }
        cell.configure(topics[indexPath.row])
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let topic = topics[indexPath.row]
        let sheet = UIAlertController(title: Linia2ContactInfo.name(of: topic), message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Разблокировать", style: .default) { [weak self] _ in
            self?.unblock(topic)
        })
        sheet.addAction(UIAlertAction(title: "Удалить переписку", style: .destructive) { [weak self] _ in
            self?.deleteChat(topic)
        })
        sheet.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = tableView
            pop.sourceRect = tableView.rectForRow(at: indexPath)
        }
        present(sheet, animated: true)
    }

    // Общая логика разблокировки (Linia2Report.swift): как в BlockedContactsTableViewController —
    // подписка восстанавливает доступ, затем топик отпускается.
    private func unblock(_ topic: DefaultComTopic) {
        Linia2Moderation.setBlocked(false, topic: topic) { [weak self] _ in
            self?.reload()
        }
    }

    private func deleteChat(_ topic: DefaultComTopic) {
        topic.delete(hard: true).then(
            onSuccess: { [weak self] _ in
                DispatchQueue.main.async { self?.reload() }
                return nil
            },
            onFailure: UiUtils.ToastFailureHandler)
    }
}

// MARK: - Внешний вид: тема и цвет акцента (сохраняются и сразу применяются ко всему приложению)

final class Linia2AppearanceViewController: UIViewController {
    private let scroll = UIScrollView()
    private let stack = UIStackView()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Внешний вид"
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = L2.background
        scroll.translatesAutoresizingMaskIntoConstraints = false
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
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -32),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
        ])
        build()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }

    private func sectionTitle(_ t: String) -> UILabel {
        let l = UILabel()
        l.text = t.uppercased()
        l.font = L2.font(13, .semibold)
        l.textColor = L2.textSecondary
        return l
    }

    private func card(_ content: UIView) -> UIView {
        let c = UIView()
        c.backgroundColor = L2.surface
        c.layer.cornerRadius = 18
        content.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(content)
        NSLayoutConstraint.activate([content.topAnchor.constraint(equalTo: c.topAnchor, constant: 14),
                                     content.bottomAnchor.constraint(equalTo: c.bottomAnchor, constant: -14),
                                     content.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 14),
                                     content.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -14)])
        return c
    }

    private func build() {
        // Тема
        stack.addArrangedSubview(sectionTitle("Тема"))
        let themes: [(Linia2Appearance.Theme, String, String)] = [(.dark, "Тёмная", "moon.fill"), (.light, "Светлая", "sun.max.fill"), (.system, "Как в системе", "circle.lefthalf.filled")]
        let themeRow = UIStackView()
        themeRow.axis = .horizontal
        themeRow.spacing = 10
        themeRow.distribution = .fillEqually
        for (t, name, sym) in themes {
            let b = UIButton(type: .system)
            let on = Linia2Appearance.theme == t
            b.setTitle(name, for: .normal)
            b.setImage(L2.symbol(sym, 20, .medium), for: .normal)
            b.titleLabel?.font = L2.font(14, .semibold)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
            b.titleLabel?.minimumScaleFactor = 0.7
            b.backgroundColor = on ? L2.accent : L2.surface2
            b.tintColor = on ? L2.onAccent : L2.textPrimary
            b.setTitleColor(on ? L2.onAccent : L2.textPrimary, for: .normal)
            b.layer.cornerRadius = 16
            b.heightAnchor.constraint(equalToConstant: 84).isActive = true
            b.contentHorizontalAlignment = .center
            b.contentVerticalAlignment = .center
            // Иконка над подписью.
            b.imageEdgeInsets = UIEdgeInsets(top: -22, left: 0, bottom: 0, right: 0)
            b.titleEdgeInsets = UIEdgeInsets(top: 30, left: -20, bottom: 0, right: 0)
            b.tag = t.rawValue
            b.accessibilityLabel = "Тема: " + name + (on ? ", выбрана" : "")
            b.addTarget(self, action: #selector(themeTapped(_:)), for: .touchUpInside)
            themeRow.addArrangedSubview(b)
        }
        stack.addArrangedSubview(card(themeRow))

        // Цвет
        stack.setCustomSpacing(26, after: stack.arrangedSubviews.last ?? themeRow)
        stack.addArrangedSubview(sectionTitle("Цвет акцента"))
        let colors = UIStackView()
        colors.axis = .horizontal
        colors.distribution = .equalSpacing
        for (i, a) in L2.accents.enumerated() {
            let on = Linia2Appearance.accentIndex == i || (!L2.accents.indices.contains(Linia2Appearance.accentIndex) && i == 0)
            let b = UIButton(type: .custom)
            b.backgroundColor = L2.hex(a.strong)
            b.layer.cornerRadius = 22
            b.layer.borderWidth = on ? 3 : 0
            b.layer.borderColor = L2.textPrimary.resolvedColor(with: traitCollection).cgColor
            b.widthAnchor.constraint(equalToConstant: 44).isActive = true
            b.heightAnchor.constraint(equalToConstant: 44).isActive = true
            if on {
                b.setImage(L2.symbol("checkmark", 16, .bold), for: .normal)
                b.tintColor = .white
            }
            b.tag = i
            b.accessibilityLabel = a.name + (on ? ", выбран" : "")
            b.addTarget(self, action: #selector(accentTapped(_:)), for: .touchUpInside)
            colors.addArrangedSubview(b)
        }
        let colorsCard = card(colors)
        stack.addArrangedSubview(colorsCard)
        let accentName = UILabel()
        accentName.text = L2.accentSet.name
        accentName.font = L2.font(14)
        accentName.textColor = L2.textSecondary
        accentName.textAlignment = .center
        stack.addArrangedSubview(accentName)

        // Превью
        stack.setCustomSpacing(26, after: accentName)
        stack.addArrangedSubview(sectionTitle("Так будут выглядеть сообщения"))
        let preview = UIStackView()
        preview.axis = .vertical
        preview.spacing = 10
        preview.addArrangedSubview(bubble("Привет! Уже дома?", mine: false))
        preview.addArrangedSubview(bubble("Да, только приехала", mine: true))
        stack.addArrangedSubview(card(preview))
    }

    private func bubble(_ text: String, mine: Bool) -> UIView {
        let l = PaddedBubbleLabel()
        l.text = text
        l.font = L2.font(16)
        l.numberOfLines = 0
        l.textColor = mine ? .white : L2.textPrimary
        l.backgroundColor = mine ? L2.accentStrong : L2.surface2
        l.layer.cornerRadius = 16
        l.clipsToBounds = true
        let row = UIStackView(arrangedSubviews: mine ? [UIView(), l] : [l, UIView()])
        row.axis = .horizontal
        return row
    }

    @objc private func themeTapped(_ b: UIButton) {
        guard let t = Linia2Appearance.Theme(rawValue: b.tag), t != Linia2Appearance.theme else { return }
        L2.haptic()
        Linia2Appearance.theme = t
        Linia2Theme.reapplyEverywhere(reopen: { Linia2AppearanceViewController() })
    }

    @objc private func accentTapped(_ b: UIButton) {
        guard L2.accents.indices.contains(b.tag), b.tag != Linia2Appearance.accentIndex else { return }
        L2.haptic()
        Linia2Appearance.accentIndex = b.tag
        Linia2Theme.reapplyEverywhere(reopen: { Linia2AppearanceViewController() })
    }
}

private final class PaddedBubbleLabel: UILabel {
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: UIEdgeInsets(top: 9, left: 14, bottom: 9, right: 14))) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + 28, height: s.height + 18)
    }
}

// MARK: - О приложении

final class Linia2AboutViewController: UIViewController {
    private let transportLabel = UILabel()
    private static let siteURL = URL(string: "https://\(SharedUtils.kLinia2Host)")

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "О приложении"
        view.backgroundColor = L2.background
        navigationItem.largeTitleDisplayMode = .never

        let logo = L2LogoView(size: 34)
        let logoRow = UIStackView(arrangedSubviews: [logo])
        logoRow.axis = .vertical
        logoRow.alignment = .center

        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "—"
        let build = info?["CFBundleVersion"] as? String ?? "—"

        let versionLabel = label("Версия \(version) (сборка \(build))", L2.font(17, .semibold), L2.textPrimary)
        let serverLabel = label("Сервер: \(SharedUtils.kLinia2Host)", L2.font(15), L2.textSecondary)
        let tinodeLabel = label("Основано на Tinode (Apache 2.0)", L2.font(15), L2.textSecondary)
        // LINIA2 (1019): диагностика канала — транспорт · адрес · HTTP-версия · номер маршрута.
        transportLabel.text = "Соединение: " + Linia2Transports.shared.statusLine
        transportLabel.font = L2.font(13)
        transportLabel.textColor = L2.textSecondary
        transportLabel.textAlignment = .center
        transportLabel.numberOfLines = 0
        transportLabel.accessibilityIdentifier = "l2.about.transport"
        NotificationCenter.default.addObserver(forName: Linia2Transports.changedNotification, object: nil, queue: .main) { [weak self] _ in
            self?.transportLabel.text = "Соединение: " + Linia2Transports.shared.statusLine
        }

        let infoStack = UIStackView(arrangedSubviews: [versionLabel, serverLabel, tinodeLabel, transportLabel])
        infoStack.axis = .vertical
        infoStack.spacing = 8
        let infoCard = UIView()
        infoCard.backgroundColor = L2.surface
        infoCard.layer.cornerRadius = 20
        infoStack.translatesAutoresizingMaskIntoConstraints = false
        infoCard.addSubview(infoStack)
        NSLayoutConstraint.activate([
            infoStack.topAnchor.constraint(equalTo: infoCard.topAnchor, constant: 20),
            infoStack.bottomAnchor.constraint(equalTo: infoCard.bottomAnchor, constant: -20),
            infoStack.leadingAnchor.constraint(equalTo: infoCard.leadingAnchor, constant: 16),
            infoStack.trailingAnchor.constraint(equalTo: infoCard.trailingAnchor, constant: -16),
        ])

        let site = L2Button("Открыть \(SharedUtils.kLinia2Host)", kind: .outline, symbol: "safari")
        site.addTarget(self, action: #selector(openSite), for: .touchUpInside)

        // Страницы и документы: HTML страниц приходит из удалённых настроек (если нет — строку не показываем).
        var pageRows: [L2LinkRow] = []
        if Linia2Config.shared.page("about") != nil {
            pageRows.append(row("Подробнее о приложении", "info.circle", #selector(openAboutPage)))
        }
        if Linia2Config.shared.page("help") != nil {
            pageRows.append(row("Помощь", "questionmark.circle", #selector(openHelpPage)))
        }
        if Linia2Config.shared.page("whatsNew") != nil {
            pageRows.append(row("Что нового", "sparkles", #selector(openWhatsNewPage)))
        }
        let docRows = [
            row("Политика конфиденциальности", "hand.raised", #selector(openPrivacy)),
            row("Условия использования", "doc.text", #selector(openTerms)),
            row("Связаться с нами", "envelope", #selector(contactUs)),
        ]

        var items: [UIView] = [logoRow, infoCard]
        if !pageRows.isEmpty { items.append(Self.rowsCard(pageRows)) }
        items.append(Self.rowsCard(docRows))
        items.append(site)

        let stack = UIStackView(arrangedSubviews: items)
        stack.axis = .vertical
        stack.spacing = 24
        stack.setCustomSpacing(36, after: logoRow)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let scroll = UIScrollView()
        scroll.alwaysBounceVertical = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 40),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }

    private func label(_ text: String, _ font: UIFont, _ color: UIColor) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = font
        l.textColor = color
        l.textAlignment = .center
        l.numberOfLines = 0
        return l
    }

    @objc private func openSite() {
        guard let url = Self.siteURL else { return }
        Linia2Browser.open(url, from: self)
    }

    private func row(_ title: String, _ symbol: String, _ action: Selector) -> L2LinkRow {
        let r = L2LinkRow(title: title, symbol: symbol)
        r.addTarget(self, action: action, for: .touchUpInside)
        return r
    }

    /// Карточка со строками и тонкими разделителями.
    private static func rowsCard(_ rows: [L2LinkRow]) -> UIView {
        let card = UIView()
        card.backgroundColor = L2.surface
        card.layer.cornerRadius = 20
        card.clipsToBounds = true
        let v = UIStackView()
        v.axis = .vertical
        for (i, r) in rows.enumerated() {
            if i > 0 {
                let sep = UIView()
                sep.backgroundColor = L2.separator
                sep.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
                v.addArrangedSubview(sep)
            }
            v.addArrangedSubview(r)
        }
        v.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: card.topAnchor),
            v.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            v.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
        return card
    }

    private func openPage(_ name: String, title: String) {
        guard let html = Linia2Config.shared.page(name) else {
            UiUtils.showToast(message: "Страница пока недоступна. Попробуйте позже.", level: .warning)
            return
        }
        navigationController?.pushViewController(Linia2HTMLPageViewController(title: title, html: html), animated: true)
    }

    @objc private func openAboutPage() { openPage("about", title: "О приложении") }
    @objc private func openHelpPage() { openPage("help", title: "Помощь") }
    @objc private func openWhatsNewPage() { openPage("whatsNew", title: "Что нового") }

    @objc private func openPrivacy() { Linia2Links.open(Linia2Links.privacy, from: self) }
    @objc private func openTerms() { Linia2Links.open(Linia2Links.terms, from: self) }

    @objc private func contactUs() {
        guard let url = Linia2Links.support, url.scheme?.lowercased() == "mailto" || url.scheme?.lowercased() == "https" else {
            showSupportAddress()
            return
        }
        if url.scheme?.lowercased() == "https" {
            Linia2Links.open(url, from: self)
            return
        }
        UIApplication.shared.open(url, options: [:]) { [weak self] ok in
            if !ok { self?.showSupportAddress() }
        }
    }

    /// Почта не настроена: показываем адрес и копируем его в буфер обмена.
    private func showSupportAddress() {
        let address = Linia2Links.supportEmail
        UIPasteboard.general.string = address
        let alert = UIAlertController(title: "Связаться с нами",
                                      message: "Напишите нам на \(address)\nАдрес скопирован в буфер обмена.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

/// Строка-кнопка в карточке: иконка, заголовок, шеврон.
final class L2LinkRow: UIControl {
    init(title: String, symbol: String) {
        super.init(frame: .zero)
        let icon = UIImageView(image: L2.symbol(symbol, 18, .medium))
        icon.tintColor = L2.accent
        icon.contentMode = .center
        icon.translatesAutoresizingMaskIntoConstraints = false
        let label = UILabel()
        label.text = title
        label.font = L2.font(17, .medium)
        label.textColor = L2.textPrimary
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        let chevron = UIImageView(image: L2.symbol("chevron.right", 13, .semibold))
        chevron.tintColor = L2.textSecondary
        chevron.translatesAutoresizingMaskIntoConstraints = false
        for v in [icon, label, chevron] as [UIView] {
            v.isUserInteractionEnabled = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 26),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isAccessibilityElement = true
        accessibilityLabel = title
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { return nil }

    override var isHighlighted: Bool { didSet { backgroundColor = isHighlighted ? L2.surface2 : .clear } }
}

// MARK: - Ссылки на документы (из удалённых настроек, с запасными адресами)

enum Linia2Links {
    static let supportEmail = "ivan@melnikmail.com"

    static var privacy: URL? { Linia2Config.shared.link("privacy") ?? URL(string: "https://v2.chat-linia.site/privacy") }
    static var terms: URL? { Linia2Config.shared.link("terms") ?? URL(string: "https://v2.chat-linia.site/terms") }
    static var support: URL? { Linia2Config.shared.link("support") ?? URL(string: "mailto:" + supportEmail) }

    /// Открыть веб-страницу внутри приложения (SFSafariViewController); mailto — системным способом.
    static func open(_ url: URL?, from vc: UIViewController?) {
        guard let url = url else {
            UiUtils.showToast(message: "Ссылка недоступна. Попробуйте позже.", level: .warning)
            return
        }
        // Документы (политика, условия) — всегда во встроенном окне, независимо от настройки ссылок.
        if Linia2Browser.isWeb(url), let vc = vc {
            Linia2Browser.presentInApp(url, from: vc)
        } else {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}

// MARK: - LINIA2 (next30): встроенный браузер для ссылок (как в Telegram)

/// http/https — в SFSafariViewController поверх приложения (тема приложения, «Готово», системные «Поделиться» и
/// «Открыть в Safari»; без режима чтения). Остальные схемы (tel:, mailto:, itms…, liniya2://) и ссылки на звонок
/// по ссылке (…chat-linia.site/call/<токен>) — как раньше, системным путём.
/// Выключатели: features.inAppBrowser (сервер, по умолчанию вкл.) — функция целиком; «Настройки → Данные →
/// Открывать ссылки во встроенном браузере» (локально, по умолчанию вкл.).
/// SFSafariViewController не делает приложение неактивным — экран PIN при открытии/закрытии не появляется;
/// «Открыть в Safari» — это уход из приложения (PIN при возврате, как при любом уходе).
enum Linia2Browser {
    static let kPref = "l2.links.inAppBrowser"

    /// Сервер разрешил встроенный браузер (features.inAppBrowser, по умолчанию — да).
    static var featureOn: Bool { Linia2Config.shared.feature("inAppBrowser", default: true) }
    /// Настройка пользователя (по умолчанию — да).
    static var userOn: Bool {
        get { UserDefaults.standard.object(forKey: kPref) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: kPref) }
    }
    static var enabled: Bool { featureOn && userOn }

    /// Ссылка из долгого нажатия (меню сообщения): «Открыть», «Открыть в браузере», «Копировать ссылку».
    static var menuURL: URL?
    /// Последнее нажатие по тексту сообщения (для тестового крючка): «tap:https», «tap:0», «lp:1»…
    static var lastHit = "-"

    // Тестовый крючок (-l2-uitest): «l2.test.browser» = «inapp=N ext=N shown=0|1 last=<url>».
    // -l2-test-no-external — внешнее открытие http(s) только считается (без запуска Safari).
    private(set) static var inAppCount = 0
    private(set) static var externalCount = 0
    private(set) static var lastURL = ""
    private static weak var current: SFSafariViewController?
    static var probe: String {
        "inapp=\(inAppCount) ext=\(externalCount) shown=\(current?.viewIfLoaded?.window != nil ? 1 : 0) hit=\(lastHit) last=\(lastURL)"
    }

    static func isWeb(_ url: URL) -> Bool {
        let s = url.scheme?.lowercased() ?? ""
        return s == "http" || s == "https"
    }

    /// Ссылки, которые обрабатывает само приложение (звонок по ссылке на своём домене) — не во встроенный браузер.
    static func isAppLink(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), host == "chat-linia.site" || host.hasSuffix(".chat-linia.site") else { return false }
        return Linia2GuestLinks.token(from: url) != nil
    }

    /// Обычное открытие ссылки (нажатие в сообщении, баннер, «О приложении»).
    static func open(_ url: URL, from vc: UIViewController?) {
        if isWeb(url), enabled, !isAppLink(url), let top = topmost(from: vc) {
            presentInApp(url, from: top)
        } else {
            openExternal(url)
        }
    }

    /// Системным путём (Safari / приложение схемы).
    static func openExternal(_ url: URL) {
        externalCount += 1
        lastURL = url.absoluteString
        L2Log.event("l2_link_open", ["where": "external", "web": isWeb(url) ? 1 : 0])
        if isWeb(url) && Linia2TestHook.flag("-l2-test-no-external") { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    /// Встроенный браузер поверх vc (или верхнего показанного над ним экрана).
    static func presentInApp(_ url: URL, from vc: UIViewController) {
        guard isWeb(url) else { openExternal(url); return }
        let presenter = topmost(from: vc) ?? vc
        if presenter is SFSafariViewController { return }   // двойное нажатие — второй браузер не открываем
        let cfg = SFSafariViewController.Configuration()
        cfg.entersReaderIfAvailable = false
        cfg.barCollapsingEnabled = true
        let safari = SFSafariViewController(url: url, configuration: cfg)
        safari.overrideUserInterfaceStyle = Linia2Appearance.interfaceStyle
        let traits = UITraitCollection(userInterfaceStyle: Linia2Appearance.interfaceStyle == .unspecified
                                       ? presenter.traitCollection.userInterfaceStyle : Linia2Appearance.interfaceStyle)
        safari.preferredBarTintColor = L2.surface.resolvedColor(with: traits)
        safari.preferredControlTintColor = L2.accent.resolvedColor(with: traits)
        safari.dismissButtonStyle = .done
        safari.modalPresentationStyle = .fullScreen
        // Идёт звонок (плашка «Идёт звонок» сверху окна) — панель браузера ниже плашки.
        if Linia2CallCenter.shared.active != nil {
            safari.additionalSafeAreaInsets.top = Linia2CallBanner.height
        }
        inAppCount += 1
        lastURL = url.absoluteString
        current = safari
        L2Log.event("l2_link_open", ["where": "inapp"])
        presenter.present(safari, animated: true)
    }

    private static func topmost(from vc: UIViewController?) -> UIViewController? {
        guard var top = vc ?? Linia2Root.window?.rootViewController else { return nil }
        while let p = top.presentedViewController, !p.isBeingDismissed { top = p }
        return top.viewIfLoaded?.window != nil ? top : nil
    }
}

/// Неизменяемый текст с нажимаемыми ссылками (без выделения текста). Ссылки открываются в SFSafariViewController.
final class L2LegalTextView: UITextView, UITextViewDelegate {
    weak var presenter: UIViewController?

    /// parts: пары (текст, ссылка или nil).
    init(parts: [(String, URL?)]) {
        super.init(frame: .zero, textContainer: nil)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineSpacing = 2
        let text = NSMutableAttributedString()
        for (str, url) in parts {
            var attrs: [NSAttributedString.Key: Any] = [.font: L2.font(13), .foregroundColor: L2.textSecondary, .paragraphStyle: para]
            if let url = url { attrs[.link] = url }
            text.append(NSAttributedString(string: str, attributes: attrs))
        }
        attributedText = text
        linkTextAttributes = [.foregroundColor: L2.accent, .underlineStyle: NSUnderlineStyle.single.rawValue]
        isEditable = false
        isSelectable = true      // нужно для нажатия на ссылки; выделение текста сбрасываем ниже
        isScrollEnabled = false
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        dataDetectorTypes = []
        delegate = self
    }

    required init?(coder: NSCoder) { return nil }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }

    func textViewDidChangeSelection(_ textView: UITextView) {
        if textView.selectedRange.length > 0 { textView.selectedRange = NSRange(location: 0, length: 0) }
    }

    func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
        if interaction == .invokeDefaultAction {
            Linia2Links.open(URL, from: presenter)
        }
        return false
    }
}


// MARK: - Данные: очистка кэша (без выхода из аккаунта, работает и без связи)

final class Linia2StorageViewController: Linia2GroupedTableViewController {
    /// LINIA2 (next30): «Открывать ссылки во встроенном браузере» (если сервер не выключил features.inAppBrowser).
    private let browserSwitch = UISwitch()
    private var showBrowser = false
    private var showClear = true

    override func viewDidLoad() {
        super.viewDidLoad()
        title = L2T("l2.settings.storage", "Данные")
        browserSwitch.onTintColor = L2.accentStrong
        browserSwitch.accessibilityIdentifier = "l2.settings.inAppBrowser"
        browserSwitch.addTarget(self, action: #selector(browserChanged), for: .valueChanged)
        showBrowser = Linia2Browser.featureOn
        showClear = Linia2Config.shared.feature("clearCache") || !showBrowser
        var g: [Group] = []
        if showBrowser {
            g.append(Group(header: "Ссылки",
                           footer: "Сайты из сообщений открываются внутри приложения — как в Telegram. Открыть в Safari можно кнопкой в браузере или долгим нажатием на ссылку.",
                           rows: [Row(symbol: "safari.fill", color: L2.hex(0x5B8DEF), title: L2T("l2.settings.inAppBrowser", "Открывать ссылки во встроенном браузере")) { [weak self] in
                               guard let self = self else { return }
                               self.browserSwitch.setOn(!self.browserSwitch.isOn, animated: true)
                               self.browserChanged()
                           }]))
        }
        if showClear {
            g.append(Group(footer: "Удаляются сохранённые на устройстве сообщения, картинки, файлы и видео. Аккаунт, настройки и PIN-код остаются; переписка снова загрузится с сервера при подключении.",
                           rows: [Row(symbol: "trash.fill", color: L2.danger, title: "Очистить кэш") { [weak self] in self?.confirm() }]))
        }
        groups = g
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        browserSwitch.setOn(Linia2Browser.userOn, animated: false)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = super.tableView(tableView, cellForRowAt: indexPath)
        if showBrowser && indexPath.section == 0 {
            cell.accessoryView = browserSwitch
            cell.accessoryType = .none
            cell.accessibilityIdentifier = "l2.storage.inAppBrowser"
        } else {
            cell.accessoryView = nil
            cell.accessibilityIdentifier = "l2.storage.clear"
        }
        return cell
    }

    @objc private func browserChanged() {
        Linia2Browser.userOn = browserSwitch.isOn
        L2Log.event("l2_inapp_browser_pref", ["on": browserSwitch.isOn ? 1 : 0])
    }

    private func confirm() {
        guard Cache.callManager.callInProgress == nil, Linia2CallCenter.shared.active == nil else {
            UiUtils.showToast(message: "Нельзя очистить кэш во время звонка")
            return
        }
        let a = UIAlertController(title: "Очистить кэш?", message: "Сообщения и файлы будут удалены с этого устройства и загрузятся заново с сервера.", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        a.addAction(UIAlertAction(title: "Очистить", style: .destructive) { _ in Linia2Storage.clearCache() })
        present(a, animated: true)
    }
}


// MARK: - LINIA2: разрешения после первого входа (уведомления → микрофон → камера)

/// После первого успешного входа — по очереди: уведомления, микрофон, камера. Перед каждым системным
/// запросом — короткое пояснение. Доступ уже есть или уже запрещён — не спрашиваем (запрещённый микрофон
/// при звонке — подсказка «Открыть Настройки» на экране звонка). Тексты — из удалённых настроек
/// (texts: perm.push.*, perm.mic.*, perm.camera.*), выключение — feature «permissionsOnboarding».
final class Linia2PermissionsOnboarding {
    static let shared = Linia2PermissionsOnboarding()
    private var running = false
    private static let kSkipped = "linia2.perm.skipped"   // «Не сейчас» на пояснении: [вид]

    private static var isUITest: Bool { ProcessInfo.processInfo.arguments.contains("-l2-uitest") }

    /// Уведомления: системный запрос (с пояснением, если ещё не спрашивали). completion — главный поток.
    func requestNotifications(_ completion: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { st in
            DispatchQueue.main.async {
                let ask = {
                    Linia2AppLock.shared.expectSystemPrompt()
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
                        L2Log.event("l2_push_permission", ["granted": granted ? 1 : 0, "error": error != nil ? 1 : 0])
                        DispatchQueue.main.async { completion(granted) }
                    }
                }
                guard st.authorizationStatus == .notDetermined, !Linia2PermissionsOnboarding.isUITest,
                      Linia2Config.shared.feature("permissionsOnboarding", default: true) else {
                    // Уже решено (или автотест) — системный вызов вернётся сразу, без окна.
                    ask()
                    return
                }
                self.explain(kind: "push", title: "Уведомления",
                             text: "Чтобы вы не пропустили сообщения и звонки, «Линия 2.0» покажет уведомления. Разрешите их в следующем окне.",
                             proceed: ask, skip: { completion(false) })
            }
        }
    }

    /// Микрофон и камера — после уведомлений, по очереди.
    func requestMediaIfNeeded() {
        guard !running, !Linia2PermissionsOnboarding.isUITest, Linia2Config.shared.feature("permissionsOnboarding", default: true) else { return }
        running = true
        whenReady {
            self.requestMic {
                self.requestCamera { self.running = false }
            }
        }
    }

    private func requestMic(_ done: @escaping () -> Void) {
        let s = AVAudioSession.sharedInstance()
        guard s.recordPermission == .undetermined, !skipped("mic") else { done(); return }
        explain(kind: "mic", title: "Микрофон",
                text: "Микрофон нужен для звонков и голосовых сообщений — без него собеседник вас не услышит.",
                proceed: {
                    Linia2AppLock.shared.expectSystemPrompt()
                    s.requestRecordPermission { ok in
                        L2Log.event("l2_mic_permission", ["granted": ok ? 1 : 0, "where": "onboarding"])
                        DispatchQueue.main.async { done() }
                    }
                }, skip: done)
    }

    private func requestCamera(_ done: @escaping () -> Void) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined, !skipped("camera") else { done(); return }
        explain(kind: "camera", title: "Камера",
                text: "Камера нужна для видеозвонков, видеосообщений и фото в чатах.",
                proceed: {
                    Linia2AppLock.shared.expectSystemPrompt()
                    AVCaptureDevice.requestAccess(for: .video) { ok in
                        L2Log.event("l2_camera_permission", ["granted": ok ? 1 : 0, "where": "onboarding"])
                        DispatchQueue.main.async { done() }
                    }
                }, skip: done)
    }

    private func skipped(_ kind: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: Self.kSkipped) ?? []).contains(kind)
    }

    /// Пояснение перед системным окном. «Не сейчас» — больше не показываем при входе (спросим при звонке).
    private func explain(kind: String, title: String, text: String, proceed: @escaping () -> Void, skip: @escaping () -> Void) {
        whenReady {
            guard let top = Linia2PermissionsOnboarding.topController() else { proceed(); return }
            let cfg = Linia2Config.shared
            let a = UIAlertController(title: cfg.text("perm.\(kind).title") ?? title,
                                      message: cfg.text("perm.\(kind).text") ?? text, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "Не сейчас", style: .cancel) { _ in
                var list = UserDefaults.standard.stringArray(forKey: Self.kSkipped) ?? []
                if !list.contains(kind) { list.append(kind) }
                UserDefaults.standard.set(list, forKey: Self.kSkipped)
                L2Log.event("l2_perm_explain", ["kind": kind, "ok": 0])
                skip()
            })
            a.addAction(UIAlertAction(title: "Продолжить", style: .default) { _ in
                L2Log.event("l2_perm_explain", ["kind": kind, "ok": 1])
                proceed()
            })
            a.preferredAction = a.actions.last
            top.present(a, animated: true)
        }
    }

    /// Приложение на экране, PIN введён, нет звонка, ничего не показано модально поверх — тогда спрашиваем.
    private func whenReady(_ action: @escaping () -> Void, attempts: Int = 120) {
        let ready = UIApplication.shared.applicationState == .active && !Linia2AppLock.shared.isLocked
            && Cache.callManager.callInProgress == nil && Linia2PermissionsOnboarding.topController() != nil
            && !(Linia2PermissionsOnboarding.topController() is UIAlertController)
        if ready { action(); return }
        guard attempts > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.whenReady(action, attempts: attempts - 1) }
    }

    private static func topController() -> UIViewController? {
        guard var top = Linia2Root.window?.rootViewController else { return nil }
        while let p = top.presentedViewController, !p.isBeingDismissed { top = p }
        return top
    }
}
