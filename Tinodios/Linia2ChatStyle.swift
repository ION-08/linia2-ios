//
//  Linia2ChatStyle.swift
//  Линия 2.0: оформление списка чатов и экрана переписки по макету.
//

import UIKit
import TinodeSDK
import TinodiosDB

// MARK: - Список чатов: шапка, поиск, фильтры «Все / Непрочитанные»

extension ChatListViewController: UITextFieldDelegate {
    func linia2Setup() {
        tableView.backgroundColor = L2.background
        tableView.separatorColor = L2.separator
        tableView.separatorInset = UIEdgeInsets(top: 0, left: 90, bottom: 0, right: 20)   // Дизайн: от начала имени (аватар 20+56+14)
        tableView.rowHeight = 88
        tableView.keyboardDismissMode = .onDrag
        tableView.alwaysBounceVertical = true   // короткий список тоже тянется вниз (строка «Архив» как в Telegram)
        tableView.contentInset.bottom = Linia2TabBarController.reservedBottom + 20
        tableView.verticalScrollIndicatorInsets.bottom = Linia2TabBarController.reservedBottom
        linia2InstallHeader()
        NotificationCenter.default.addObserver(forName: Linia2Config.changedNotification, object: nil, queue: .main) { [weak self] _ in
            self?.linia2InstallHeader()
        }
    }

    private func linia2BannerView(_ b: Linia2Config.Banner) -> UIView {
        let v = UIControl()
        v.backgroundColor = b.color.map { L2.hex($0, 0.18) } ?? L2.accent.withAlphaComponent(0.18)
        v.layer.cornerRadius = 16
        v.layer.borderWidth = 1
        v.layer.borderColor = (b.color.map { L2.hex($0, 0.5) } ?? L2.accent.withAlphaComponent(0.5)).cgColor
        let icon = UIImageView(image: L2.symbol("megaphone.fill", 16, .semibold))
        icon.tintColor = b.color.map { L2.hex($0) } ?? L2.accent
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let l = UILabel()
        l.text = b.text
        l.numberOfLines = 0
        l.font = L2.font(15, .medium)
        l.textColor = L2.textPrimary
        let row = UIStackView(arrangedSubviews: [icon, l])
        row.spacing = 10
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(row)
        NSLayoutConstraint.activate([row.topAnchor.constraint(equalTo: v.topAnchor, constant: 12), row.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -12),
                                     row.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 14), row.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: -14)])
        if let url = b.url {
            v.addAction(UIAction { _ in Linia2Browser.open(url, from: nil) }, for: .touchUpInside)   // LINIA2 (next30)
        }
        v.isAccessibilityElement = true
        v.accessibilityLabel = "Объявление: " + b.text
        return v
    }

    func linia2InstallHeader() {
        let addContact = L2CircleButton(symbol: "person.badge.plus", accessibility: "Добавить контакт")
        addContact.addTarget(self, action: #selector(linia2AddContact), for: .touchUpInside)
        let compose = L2CircleButton(symbol: "square.and.pencil", accessibility: "Новый чат")
        compose.addTarget(self, action: #selector(linia2NewChat), for: .touchUpInside)
        let header = L2Header(title: Linia2Config.shared.tabs.first { $0.id == "chats" }?.title ?? L2T("l2.tab.chats", "Чаты"),
                              buttons: [addContact, compose])
        let search = L2SearchField()
        search.text = linia2Query
        search.delegate = self
        search.addTarget(self, action: #selector(linia2SearchChanged(_:)), for: .editingChanged)
        let chips = L2Chips(["Все", "Непрочитанные"])
        chips.select(linia2FilterIndex)
        chips.onChange = { [weak self] i in
            self?.linia2FilterIndex = i
            self?.linia2Refilter()
        }
        var parts: [UIView] = [header]
        if let b = Linia2Config.shared.banner { parts.append(linia2BannerView(b)) }   // объявление из админки
        if Linia2Config.shared.feature("search") { parts.append(search) } else if !linia2Query.isEmpty { linia2Query = ""; linia2Refilter() }
        parts.append(chips)
        // «Архив» и панель «Изменить порядок» (Linia2ChatListController), потом «Избранное» (slf) — закреплено сверху, как в Telegram.
        parts.append(contentsOf: linia2ExtraHeaderParts())
        if Linia2Chrome.savedOn && !linia2Sorting { parts.append(linia2SavedRow()) }
        let h = L2TableHeader(parts, spacing: 18)
        h.install(in: tableView)
        linia2Header = h
        linia2HeaderWidth = tableView.bounds.width
        // Баннер, поиск, название — меняются с сервера без перезапуска.
        NotificationCenter.default.removeObserver(self, name: Linia2Config.changedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(linia2ConfigChanged), name: Linia2Config.changedNotification, object: nil)
    }

    @objc func linia2ConfigChanged() {
        guard !(tableView.tableHeaderView?.subviews.contains { $0.isFirstResponder } ?? false) else { return }
        linia2InstallHeader()
        linia2Apply(animated: false)
    }

    func linia2LayoutHeaderIfNeeded() {
        if abs(tableView.bounds.width - linia2HeaderWidth) > 0.5, !(tableView.tableHeaderView?.subviews.contains { $0.isFirstResponder } ?? false) {
            linia2InstallHeader()
        }
    }

    func linia2Filtered(_ all: [DefaultComTopic]) -> [DefaultComTopic] {
        let q = linia2Query.trimmingCharacters(in: .whitespaces).lowercased()
        let saved = Linia2Chrome.savedOn
        return all.filter { t in
            if saved && t.isSlfType { return false }   // показано закреплённой строкой «Избранное» над списком
            if linia2FilterIndex == 1 && !Linia2ChatList.hasUnread(t) { return false }   // и «Непрочитано» (linia2-unread)
            guard !q.isEmpty else { return true }
            let name = (t.pub?.fn ?? "").lowercased()
            let tags = (t.tags ?? []).joined(separator: " ").lowercased()
            return name.contains(q) || tags.contains(q)
        }
    }

    func linia2Refilter() {
        linia2UpdateArchiveRow()   // «Архив» прячется при фильтре «Непрочитанные»
        linia2Apply(animated: false)
    }

    @objc func linia2SearchChanged(_ f: UITextField) {
        linia2Query = f.text ?? ""
        linia2Refilter()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    @objc func linia2NewChat() {
        navigationController?.pushViewController(Linia2NewChatViewController(mode: .newChat), animated: true)
    }

    @objc func linia2AddContact() {
        navigationController?.pushViewController(Linia2NewChatViewController(mode: .addContact), animated: true)
    }

    func linia2EmptyNote() -> UIView {
        if linia2FilterIndex == 1 { return l2EmptyState("Всё прочитано", "Непрочитанных сообщений нет", symbol: "checkmark.bubble") }
        if !linia2Query.isEmpty { return l2EmptyState("Ничего не найдено", "Попробуйте другое имя", symbol: "magnifyingglass") }
        return l2EmptyState("Чатов пока нет", "Нажмите на карандаш, чтобы начать переписку", symbol: "bubble.left.and.bubble.right")
    }
}

// MARK: - Ячейка чата

/// «🛡 Безопасность» → «Безопасность»: ведущий эмодзи убирается, если после него есть текст (эмодзи уже в аватаре).
func linia2NameWithoutLeadingEmoji(_ name: String) -> String {
    var rest = Substring(name)
    var dropped = false
    while let ch = rest.first, ch.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x2000) }) {
        rest = rest.dropFirst()
        dropped = true
    }
    guard dropped else { return name }
    let trimmed = rest.trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? name : trimmed
}

extension ChatListViewCell {
    private static let kTimeTag = 0x4C32
    private static let kPinTag = 0x4C33

    /// Подпись времени справа: сегодня — ЧЧ:ММ, вчера — «Вчера», на неделе — день, иначе — дата.
    static func linia2Time(_ date: Date?) -> String {
        guard let date = date else { return "" }
        let cal = Calendar.current
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        if cal.isDateInToday(date) { f.dateFormat = "HH:mm"; return f.string(from: date) }
        if cal.isDateInYesterday(date) { return "Вчера" }
        if let days = cal.dateComponents([.day], from: date, to: Date()).day, days < 7 {
            f.dateFormat = "EEEEEE"
            return f.string(from: date).capitalized
        }
        f.dateFormat = "dd.MM.yy"
        return f.string(from: date)
    }

    func linia2Style(_ topic: DefaultComTopic) {
        backgroundColor = L2.background
        contentView.backgroundColor = L2.background
        let sel = UIView()
        sel.backgroundColor = L2.surface
        selectedBackgroundView = sel

        // LINIA2_UNREAD: непрочитанный чат — имя жирнее и превью ярче (как в вебе L2_UNREAD).
        let l2Unread = Linia2ChatList.hasUnread(topic)
        title.font = L2.font(18, l2Unread ? .bold : .semibold)
        // Имя «🛡 Безопасность»: эмодзи уже в аватаре — в строке без ведущего эмодзи.
        if let t = title.text { title.text = linia2NameWithoutLeadingEmoji(t) }
        title.textColor = L2.textPrimary
        subtitle.textColor = L2.textSecondary
        // Без превью (нового чата ещё нет сообщений) имя — по центру строки, а не над серединой
        // (xib: низ имени = центр − 1, ниже — превью; пустое превью оставляло имя выше аватара).
        let noPreview = (subtitle.attributedText?.string ?? subtitle.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        subtitle.isHidden = noPreview
        if let c = contentView.constraints.first(where: {
            ($0.firstItem as? UIView) === title && $0.firstAttribute == .bottom && $0.secondAttribute == .centerY
        }) {
            c.constant = noPreview ? (title.font.lineHeight / 2).rounded(.up) : -1
        }
        if let att = subtitle.attributedText, att.length > 0 {
            let m = NSMutableAttributedString(attributedString: att)
            m.addAttribute(.foregroundColor, value: l2Unread && !topic.isMuted ? L2.textPrimary : L2.textSecondary, range: NSRange(location: 0, length: m.length))
            subtitle.attributedText = m
        }

        // Бейдж непрочитанных — фиолетовый круг; «без звука» — серый (как в Telegram).
        let l2Grey = UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1)
        unreadCount.backgroundColor = topic.isMuted ? l2Grey : L2.accent
        unreadCount.textColor = topic.isMuted ? .white : L2.onAccent
        // «Непрочитано» (linia2-unread) без новых сообщений — пустой кружок.
        if topic.unread == 0, Linia2ChatList.isMarkedUnread(topic) {
            unreadCount.text = " "
            unreadCount.isHidden = false
        }
        unreadCount.font = L2.font(13, .bold)
        unreadCount.textAlignment = .center
        unreadCount.layer.cornerRadius = 11
        unreadCount.clipsToBounds = true
        if !unreadCount.isHidden { unreadCountWidth.constant = 22 }
        unreadCount.accessibilityIdentifier = "l2.chats.unread"
        unreadCount.accessibilityValue = topic.unread > 0 ? String(topic.unread) : nil

        // Время последней активности справа сверху.
        var time = contentView.viewWithTag(Self.kTimeTag) as? UILabel
        if time == nil {
            let l = UILabel()
            l.tag = Self.kTimeTag
            l.font = L2.font(14)
            l.textAlignment = .right
            l.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(l)
            // По одной линии с именем; имя и превью — по вертикальному центру строки, как аватар.
            NSLayoutConstraint.activate([l.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),   // Дизайн: поля 20 как у шапки и «Избранного»
                                         l.centerYAnchor.constraint(equalTo: title.centerYAnchor)])
            time = l
        }
        time?.text = Self.linia2Time(topic.touched)
        time?.textColor = topic.unread > 0 && !topic.isMuted ? L2.accent : L2.textSecondary

        // 📌 закреплённый — на месте счётчика, если непрочитанных нет.
        var pin = contentView.viewWithTag(Self.kPinTag) as? UIImageView
        if pin == nil {
            let v = UIImageView(image: L2.symbol("pin.fill", 13, .semibold))
            v.tag = Self.kPinTag
            v.transform = CGAffineTransform(rotationAngle: .pi / 4)
            v.translatesAutoresizingMaskIntoConstraints = false
            v.accessibilityIdentifier = "l2.chats.pinIcon"
            contentView.addSubview(v)
            // под временем (по центру строки без превью счётчик и время на одной высоте — булавка не должна их закрывать)
            let anchor: NSLayoutYAxisAnchor = (contentView.viewWithTag(Self.kTimeTag) ?? unreadCount).bottomAnchor
            NSLayoutConstraint.activate([v.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -22),
                                         v.topAnchor.constraint(equalTo: anchor, constant: 8)])
            pin = v
        }
        pin?.tintColor = L2.textSecondary
        pin?.isHidden = !(unreadCount.isHidden && !topic.isArchived && Linia2ChatList.enabled && Linia2ChatList.isPinned(topic.name))
        accessibilityValue = [topic.isMuted ? "без звука" : nil, pin?.isHidden == false ? "закреплён" : nil,
                              Linia2ChatList.isMarkedUnread(topic) ? "отмечен непрочитанным" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

// MARK: - Индикатор «в сети»: только зелёная точка

extension AvatarWithOnlineIndicator {
    func linia2StyleIndicator() {
        onlineIndicator.layer.borderWidth = 2.5
        onlineIndicator.layer.borderColor = L2.background.cgColor
        if onlineIndicator.backgroundColor != AvatarWithOnlineIndicator.kOnlineColor {
            onlineIndicator.isHidden = true
        }
    }
}

// MARK: - Экран переписки: шапка «аватар + имя + в сети», справа звонок и «⋮»

extension MessageViewController {
    private static let kL2Name = 0x4C41, kL2Status = 0x4C42, kL2Dot = 0x4C43

    /// Контейнер имени и статуса: в плавающей шапке — по центру (titleView), иначе — слева.
    private var linia2TitleContainer: UIView? {
        Linia2Chrome.floatingHeader ? navigationItem.titleView : navigationItem.leftBarButtonItem?.customView
    }

    private func linia2TitleView() -> UIView {
        if let v = linia2TitleContainer, v.viewWithTag(Self.kL2Name) != nil { return v }
        let name = UILabel()
        name.tag = Self.kL2Name
        name.font = L2.font(18, .bold)
        name.textColor = L2.textPrimary
        let dot = UIView()
        dot.tag = Self.kL2Dot
        dot.backgroundColor = L2.online
        dot.layer.cornerRadius = 4
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let status = UILabel()
        status.tag = Self.kL2Status
        status.font = L2.font(13)
        status.textColor = L2.textSecondary
        let statusRow = UIStackView(arrangedSubviews: [dot, status])
        statusRow.axis = .horizontal
        statusRow.spacing = 6
        statusRow.alignment = .center
        let texts = UIStackView(arrangedSubviews: [name, statusRow])
        texts.axis = .vertical
        texts.spacing = 1
        let row = UIStackView(arrangedSubviews: [navBarAvatarView, texts])
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .center
        let tap = UITapGestureRecognizer(target: self, action: #selector(linia2TitleTapped))
        row.addGestureRecognizer(tap)
        row.isUserInteractionEnabled = true
        if Linia2Chrome.floatingHeader {
            // LINIA2: как в Telegram — «‹ Назад» слева, имя и статус по центру в полупрозрачных пилюлях.
            name.font = L2.font(16, .bold)
            name.lineBreakMode = .byTruncatingTail
            // Дизайн: шапка подбирает ширину titleView по «сжатому» размеру — при низком приоритете имя
            // всегда сжималось до «Диз…», хотя места хватало. Высокий приоритет (ниже предела 240 pt пилюли).
            name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            status.setContentCompressionResistancePriority(.defaultHigh - 1, for: .horizontal)
            status.font = L2.font(12)
            let glass = L2GlassView(insets: UIEdgeInsets(top: 3, left: 4, bottom: 3, right: 14))
            glass.content.addArrangedSubview(row)
            glass.heightAnchor.constraint(equalToConstant: 40).isActive = true
            glass.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
            glass.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(linia2TitleTapped)))
            glass.accessibilityIdentifier = "l2.chat.title"
            glass.accessibilityHint = "Информация о чате: блокировка, жалоба, автоудаление"
            navigationItem.titleView = glass
            navigationItem.leftBarButtonItem = UIBarButtonItem(customView: linia2BackCapsule())
            linia2ApplyFloatingAppearance()
            return glass
        }
        navigationItem.leftItemsSupplementBackButton = true
        navigationItem.leftBarButtonItem = UIBarButtonItem(customView: row)
        return row
    }

    @objc private func linia2TitleTapped() {
        if topic?.deleted ?? false { return }
        performSegue(withIdentifier: "Messages2TopicInfo", sender: nil)
    }

    func linia2StyleTitleBar(pub: TheCard?, online: Bool?) {
        navigationItem.backButtonDisplayMode = .minimal
        let tv = linia2TitleView()
        (tv.viewWithTag(Self.kL2Name) as? UILabel)?.text = navigationItem.title.map { linia2NameWithoutLeadingEmoji($0) }
        navigationItem.title = nil
        navBarAvatarView.linia2StyleIndicator()
        linia2SetStatus(online)

        if Linia2Chrome.floatingHeader {
            // Справа одна пилюля: 📞 📹 ⏱ 🔍 (chatHeader.buttons); действия «⋮» — по нажатию на аватар/имя.
            let right = linia2RightCapsule().map { [UIBarButtonItem(customView: $0)] } ?? []
            navigationItem.setRightBarButtonItems(right, animated: false)
            if let row = (tv as? L2GlassView)?.content.arrangedSubviews.first as? UIStackView, navBarAvatarView.superview !== row {
                navBarAvatarView.removeFromSuperview()
                row.insertArrangedSubview(navBarAvatarView, at: 0)
            }
            return
        }

        // Справа налево: ⏱ самоуничтожение, 📹 видео, 📞 аудио (на экране: 📞 📹 ⏱); «⋮» — только если в chatHeader.buttons.
        var items: [UIBarButtonItem] = []
        if Linia2Chrome.headerButtons.contains("more") {
            let more = UIBarButtonItem(image: L2.symbol("ellipsis", 18, .semibold), style: .plain,
                                       target: self, action: #selector(linia2TitleTapped))
            more.accessibilityLabel = "Информация о чате"
            more.accessibilityIdentifier = "l2.chat.more"
            items.append(more)
        }
        if let burn = linia2BurnBarButton() {
            items.append(burn)
        }
        if let t = topic, t.callsAllowed, Linia2Config.shared.feature("calls") {
            if Linia2Config.shared.feature("videoCalls") {
                items.append(navBarVideoBtn)
            }
            navBarCallBtn.image = L2.symbol("phone", 20, .regular)
            navBarCallBtn.accessibilityLabel = "Аудиозвонок"
            items.append(navBarCallBtn)
        }
        navigationItem.setRightBarButtonItems(items, animated: false)
    }

    func linia2SetStatus(_ online: Bool?) {
        guard let tv = linia2TitleContainer else { return }
        let status = tv.viewWithTag(Self.kL2Status) as? UILabel
        let dot = tv.viewWithTag(Self.kL2Dot)
        if topic?.isSlfType ?? false {
            status?.text = "заметки для себя"
            dot?.isHidden = true
        } else if topic?.isGrpType ?? false {
            status?.text = online == true ? "кто-то в сети" : "группа"
            dot?.isHidden = online != true
        } else {
            // L2_LASTSEEN: не «не в сети», а когда был(а): «был(а) 5 мин назад», «был(а) вчера в 22:04»…
            if online == true {
                status?.text = "в сети"
            } else if let t = topic {
                status?.text = Linia2ContactInfo.lastSeenText(of: t)
            } else {
                status?.text = "был(а) недавно"
            }
            dot?.isHidden = online != true
            Linia2SeenTicker.shared.register(self)
        }
    }

    /// L2_LASTSEEN: тик раз в минуту — только видимая шапка p2p; «печатает…» не перебиваем.
    func linia2RefreshSeen() {
        guard viewIfLoaded?.window != nil, topic?.isP2PType ?? false,
              let status = linia2TitleContainer?.viewWithTag(Self.kL2Status) as? UILabel,
              status.text != "печатает…" else { return }
        linia2SetStatus(topic?.online)
    }

    func linia2SetTyping() {
        guard Linia2Config.shared.feature("typing") else { return }
        guard let tv = linia2TitleContainer,
              let status = tv.viewWithTag(Self.kL2Status) as? UILabel else { return }
        status.text = "печатает…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.linia2SetStatus(self?.topic?.online)
        }
    }
}

// MARK: - Панель ввода: «+», поле «Сообщение», фиолетовая кнопка микрофона/отправки

extension SendMessageBar {
    func linia2Style(container: UIView) {
        container.backgroundColor = L2.background
        inputField.backgroundColor = L2.surface
        inputField.layer.cornerRadius = 20
        inputField.placeholderText = "Сообщение"
        inputField.font = L2.font(17)
        inputField.keyboardAppearance = .default
        // «+» — круг с плюсом строго по центру (картинка размером с кнопку).
        attachButton.setImage(L2.circleIcon("plus", diameter: 32, fill: L2.surface2, tint: L2.textPrimary), for: .normal)
        attachButton.backgroundColor = .clear
        attachButton.contentHorizontalAlignment = .center
        attachButton.contentVerticalAlignment = .center
        attachButton.imageView?.contentMode = .center
        sendButton.contentHorizontalAlignment = .center
        sendButton.contentVerticalAlignment = .center
        sendButton.imageView?.contentMode = .center
        if Linia2Chrome.floatingInput { linia2Float(container: container) }
    }

    private static let kGlassTag = 0x4C3271

    /// Плавающая строка ввода: прозрачная подложка (виден фон чата), поле — скруглённое полупрозрачное (blur) с тенью.
    private func linia2Float(container: UIView) {
        container.backgroundColor = .clear
        guard let host = inputField.superview else { return }
        host.backgroundColor = .clear
        for v in host.subviews where v is UIVisualEffectView && v.tag != Self.kGlassTag {
            v.isHidden = true   // сплошная подложка из xib — давала полосу другого цвета
        }
        inputField.backgroundColor = L2.surface.withAlphaComponent(0.55)
        guard host.viewWithTag(Self.kGlassTag) == nil else { return }
        let glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        glass.tag = Self.kGlassTag
        glass.isUserInteractionEnabled = false
        glass.clipsToBounds = true
        glass.layer.cornerRadius = inputField.layer.cornerRadius   // Дизайн: те же углы, что у поля (было 18 при поле 20 — «ступенька»)
        glass.accessibilityIdentifier = "l2.chat.inputGlass"
        glass.translatesAutoresizingMaskIntoConstraints = false
        host.insertSubview(glass, belowSubview: inputField)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: inputField.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: inputField.trailingAnchor),
            glass.topAnchor.constraint(equalTo: inputField.topAnchor),
            glass.bottomAnchor.constraint(equalTo: inputField.bottomAnchor),
        ])
    }
}

// MARK: - Чат: одно состояние фона ленты — загрузка / ошибка с «Повторить» / пусто (LINIA2_CHAT_LOAD)
//
// Раньше «Сообщений пока нет» (фон ленты при пустом массиве) и «Не удалось загрузить» (отдельный слой через 8 с)
// показывались независимо и перекрывались. Теперь одно место и одно состояние:
//  • есть сообщения (из локальной базы или с сервера) — ничего;
//  • «Сообщений пока нет» — только когда сервер подтвердил, что сообщений нет;
//  • «Не удалось загрузить» — только когда в базе пусто И сервер ответил ошибкой или не ответил за 12 с;
//  • иначе — «Загрузка…».

extension MessageViewController {
    static let kL2RetryTag = 0x4C3252
    static let kL2LoadTimeout: TimeInterval = 12

    /// Запуск ожидания ответа сервера (viewDidAppear, «Повторить»).
    func linia2ScheduleHistoryCheck() {
        linia2LoadTimer?.cancel()
        linia2LoadTimedOut = false
        let w = DispatchWorkItem { [weak self] in
            guard let self = self, self.view.window != nil else { return }
            if self.messages.isEmpty && !self.linia2ServerEmpty {
                self.linia2LoadTimedOut = true
                (self.interactor as? MessageInteractor)?.linia2LoadDiag("timeout", err: TinodeError.invalidState("нет ответа сервера за \(Int(Self.kL2LoadTimeout)) с"))
            }
            self.linia2RenderLoadState()
        }
        linia2LoadTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.kL2LoadTimeout, execute: w)
        linia2RenderLoadState()
    }

    /// Ответ интерактора: сервер подтвердил пустой чат или вернул ошибку.
    func linia2LoadResult(empty: Bool, error: String?) {
        if empty { linia2ServerEmpty = true; linia2LoadError = nil }
        if let e = error { linia2LoadError = e }
        linia2RenderLoadState()
    }

    /// Из numberOfItemsInSection — перерисовка после текущего прохода раскладки.
    func linia2ScheduleRenderLoadState() {
        guard !linia2RenderPending else { return }
        linia2RenderPending = true
        DispatchQueue.main.async { [weak self] in
            self?.linia2RenderPending = false
            self?.linia2RenderLoadState()
        }
    }

    func linia2RenderLoadState() {
        guard isViewLoaded, collectionView != nil else { return }
        collectionView.toggleNoMessagesNote(on: false)   // старая заглушка фона ленты — не используется
        let want: String?
        if !messages.isEmpty {
            want = nil
            linia2LoadError = nil
        } else if linia2ServerEmpty {
            want = "empty"
        } else if linia2LoadError != nil || linia2LoadTimedOut {
            want = "error"
        } else {
            want = "loading"
        }
        if let cur = linia2StateView, cur.superview != nil, cur.accessibilityIdentifier == "l2.chat.state." + (want ?? "") { return }
        linia2StateView?.removeFromSuperview()
        linia2StateView = nil
        guard let state = want else { return }
        let box: UIView
        switch state {
        case "empty":
            let v = l2EmptyState("Сообщений пока нет", "Напишите первое сообщение", symbol: "bubble.left.and.bubble.right")
            v.backgroundColor = .clear
            v.isUserInteractionEnabled = false
            let wrap = UIView()
            wrap.isUserInteractionEnabled = false
            v.accessibilityIdentifier = "l2.chat.empty"
            v.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(v)
            NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: wrap.topAnchor), v.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                                         v.leadingAnchor.constraint(equalTo: wrap.leadingAnchor), v.trailingAnchor.constraint(equalTo: wrap.trailingAnchor)])
            box = wrap
        case "error":
            box = linia2MakeRetryBox()
        default:
            let spin = Linia2PulseLine.loader()   // L2_UI1129: «пульс» при открытии чата
            let l = UILabel()
            l.text = "Загрузка сообщений…"
            l.font = L2.font(15)
            l.textColor = L2.textSecondary
            let st = UIStackView(arrangedSubviews: [spin, l])
            st.axis = .vertical
            st.alignment = .center
            st.spacing = 10
            st.isUserInteractionEnabled = false
            st.isAccessibilityElement = true
            st.accessibilityLabel = l.text
            box = st
        }
        box.accessibilityIdentifier = "l2.chat.state." + state
        box.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(box, aboveSubview: collectionView)
        NSLayoutConstraint.activate([
            box.centerYAnchor.constraint(equalTo: collectionView.centerYAnchor),
            box.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            box.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
        ])
        linia2StateView = box
    }

    private func linia2MakeRetryBox() -> UIView {
        let box = UIStackView()
        box.tag = Self.kL2RetryTag
        box.axis = .vertical
        box.alignment = .center
        box.spacing = 14
        let icon = UIImageView(image: L2.symbol("exclamationmark.bubble", 40, .regular))
        icon.tintColor = L2.textSecondary
        let title = UILabel()
        title.text = "Не удалось загрузить сообщения"
        title.font = L2.font(17, .semibold)
        title.textColor = L2.textPrimary
        let sub = UILabel()
        sub.text = Cache.tinode.isConnectionAuthenticated
            ? "Сервер не ответил. Попробуйте ещё раз."
            : "Нет соединения с сервером. Проверьте интернет и попробуйте ещё раз."
        sub.font = L2.font(15)
        sub.textColor = L2.textSecondary
        sub.numberOfLines = 0
        sub.textAlignment = .center
        let retry = L2Button("Повторить", kind: .outline, symbol: "arrow.clockwise")
        retry.accessibilityIdentifier = "l2.chat.retry"
        retry.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            self.linia2LoadError = nil
            self.interactor?.linia2RetryLoad()
            self.linia2ScheduleHistoryCheck()   // снова «Загрузка…» и ожидание
        }, for: .touchUpInside)
        [icon, title, sub, retry].forEach { box.addArrangedSubview($0) }
        retry.widthAnchor.constraint(equalToConstant: 200).isActive = true
        return box
    }
}

// MARK: - Дизайн: цвет текста по умолчанию для превью (цитата, пересылка, закреплённое)

extension NSAttributedString {
    /// Копия, где у фрагментов без своего цвета — `color` (иначе UITextView рисует их чёрным).
    func linia2WithDefaultColor(_ color: UIColor) -> NSAttributedString {
        let m = NSMutableAttributedString(attributedString: self)
        m.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: m.length)) { v, r, _ in
            if v == nil { m.addAttribute(.foregroundColor, value: color, range: r) }
        }
        return m
    }
}

extension MessageViewController: Linia2SeenRefreshable {}
