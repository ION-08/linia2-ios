//
//  Linia2Reactions.swift
//  Линия 2.0: реакции, меню долгого нажатия (как в Telegram) и ответ свайпом.
//
//  Реакция = обычное сообщение с текстом-эмодзи и заголовками:
//    "reply": "<seq сообщения>", "linia2-react": "<эмодзи>".
//  Снять — сообщение с "linia2-unreact": "<эмодзи>" (видно всем; удалять сообщения в личном чате права нет).
//  Обрабатываются по порядку seq; оба вида скрыты из ленты. Другие клиенты Tinode увидят ответ-эмодзи.
//  Эмодзи — только системные (Apple Color Emoji), никаких картинок и чужих анимаций.
//  Всё настраивается с сервера (app-config.json): features.reactions / reply / swipeReply / forward / edit /
//  delete / pins, reactions.primary / more / fullList, menus.message, limits.editWindowMinutes.
//

import UIKit
import TinodeSDK
import TinodiosDB

extension MessageViewController {
    static let kL2ReactHeader = "linia2-react"
    static let kL2UnreactHeader = "linia2-unreact"
    static let kL2PrimaryReactions = ["👍", "🤝", "🔥", "✅", "❤️", "👏", "😂", "🙏"]
    static let kL2MoreReactions = ["👎", "❌", "💯", "🤔", "👀", "💰", "🚀", "😮", "😢", "🎉", "⏳", "📌"]
    static let kL2DefaultMessageMenu = ["reply", "copy", "forward", "edit", "pin", "delete", "deleteAll", "report"]
    static let kL2ChipTag = 0x4C52   // ряд пилюль реакций под пузырём (MessageCell.point(inside:) учитывает его)
    /// LINIA2 (next25): реакции v2 — снятие повторным нажатием и через меню, без ложных срабатываний при прокрутке,
    /// анимация; открытие чата по уведомлению на сообщении; голосовые не играют сами при открытии.
    static var l2ReactionsV2: Bool { Linia2Config.shared.feature("reactionsV2", default: true) }
    /// reactionsV2: шрифт пилюли растёт с Dynamic Type (не больше 22 pt), отступ под сообщением — по высоте пилюли.
    static var l2ChipFont: UIFont {
        guard l2ReactionsV2 else { return .systemFont(ofSize: 15, weight: .semibold) }
        return UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .semibold), maximumPointSize: 22)
    }

    /// Первый ряд реакций (reactions.primary; старое reactions.emoji — тоже первый ряд).
    static var l2PrimaryReactions: [String] { Linia2Config.shared.reactionList("primary") ?? Linia2Config.shared.reactionEmoji ?? kL2PrimaryReactions }
    /// Второй ряд по «+» (reactions.more).
    static var l2MoreReactions: [String] { Linia2Config.shared.reactionList("more") ?? kL2MoreReactions }

    /// Убирает сообщения-реакции из ленты и пересчитывает таблицу реакций.
    func linia2ExtractReactions(_ all: [StoredMessage]) -> [StoredMessage] {
        if !all.isEmpty { view.viewWithTag(Self.kL2RetryTag)?.removeFromSuperview() }   // история пришла — убрать «Повторить»
        var map: [Int: [String: [String]]] = [:]
        var mine: [Int: [String: Int]] = [:]
        var visible: [StoredMessage] = []
        visible.reserveCapacity(all.count)
        for m in all {
            if Linia2Disappearing.isExpired(m) { continue }   // истёкшие исчезающие сообщения не показываем
            if let head = m.head, case .string(let emoji)? = head[Self.kL2UnreactHeader],
               case .string(let target)? = head["reply"], let seq = Int(target) {
                let from = m.from ?? ""
                map[seq]?[emoji]?.removeAll { $0 == from }
                if map[seq]?[emoji]?.isEmpty ?? false { map[seq]?[emoji] = nil }
                if map[seq]?.isEmpty ?? false { map[seq] = nil }
                if Cache.tinode.isMe(uid: from) { mine[seq]?[emoji] = nil }
                continue
            }
            if let head = m.head, case .string(let emoji)? = head[Self.kL2ReactHeader],
               case .string(let target)? = head["reply"], let seq = Int(target) {
                if m.isDeleted || emoji.isEmpty { continue }
                let from = m.from ?? ""
                if !(map[seq]?[emoji]?.contains(from) ?? false) {
                    map[seq, default: [:]][emoji, default: []].append(from)
                }
                if Cache.tinode.isMe(uid: from) && m.seqId > 0 {
                    mine[seq, default: [:]][emoji] = m.seqId
                }
                continue
            }
            visible.append(m)
        }
        let changed = map != linia2Reactions || mine.mapValues { Set($0.keys) } != linia2MyReactions.mapValues { Set($0.keys) }
        // LINIA2 (1027, feedFast): какие сообщения затронуты — только их ячейки (раскладка сверит место под реакции).
        var touched = Set<Int>()
        if changed && l2FeedFast {
            for seq in Set(map.keys).union(linia2Reactions.keys) where map[seq] != linia2Reactions[seq] { touched.insert(seq) }
            for seq in Set(mine.keys).union(linia2MyReactions.keys)
                where Set(mine[seq].map { Array($0.keys) } ?? []) != Set(linia2MyReactions[seq].map { Array($0.keys) } ?? []) { touched.insert(seq) }
        }
        linia2Reactions = map
        linia2MyReactions = mine
        if changed && l2FeedFast {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let cv = self.collectionView else { return }
                cv.collectionViewLayout.invalidateLayout()
                cv.layoutIfNeeded()
                self.l2ReconfigureExisting(touched.compactMap { self.messageSeqIdIndex[$0] })
                self.linia2RerenderVisibleReactions()
            }
        } else if changed {
            DispatchQueue.main.async { [weak self] in
                self?.collectionView?.collectionViewLayout.invalidateLayout()
                self?.collectionView?.reloadData()
                self?.linia2RerenderVisibleReactions()
            }
        }
        return visible
    }

    /// Прямая перерисовка пилюль в видимых ячейках (reloadData мог не дойти до ячейки: после открытия по уведомлению
    /// пилюля на своём свежем сообщении появлялась только после повторного открытия чата).
    func linia2RerenderVisibleReactions() {
        guard let cv = collectionView else { return }
        cv.layoutIfNeeded()
        for case let cell as MessageCell in cv.visibleCells {
            guard let ip = cv.indexPath(for: cell), ip.item < messages.count else { continue }
            linia2RenderReactions(cell: cell, message: messages[ip.item])
        }
    }

    /// Только для автотестов (l2.test.react): состояние реакции на сообщение seq — данные, индекс, ячейка, ряд пилюль.
    func linia2ReactDiag(_ seq: Int) -> String {
        var p: [String] = ["seq=\(seq)"]
        p.append("vc=" + (isViewLoaded && view.window != nil ? "on" : "off"))
        p.append("map=" + (linia2Reactions[seq].map { $0.keys.sorted().joined(separator: ",") } ?? "-"))
        p.append("mine=" + (linia2MyReactions[seq].map { $0.keys.sorted().joined(separator: ",") } ?? "-"))
        p.append("n=\(messages.count) last=\(messages.last?.seqId ?? -1)")
        guard let i = messageSeqIdIndex[seq] else { p.append("idx=-"); return p.joined(separator: " ") }
        p.append("idx=\(i)")
        if i < messages.count { p.append("mseq=\(messages[i].seqId)") }
        guard let cv = collectionView else { p.append("cv=-"); return p.joined(separator: " ") }
        p.append("items=\(cv.numberOfItems(inSection: 0))")
        if let cell = cv.cellForItem(at: IndexPath(item: i, section: 0)) as? MessageCell {
            p.append("cell=\(cell.seqId) h=\(Int(cell.bounds.height))")
            if let row = cell.contentView.viewWithTag(Self.kL2ChipTag) {
                p.append("row=\(Int(row.frame.minY))/\(Int(row.frame.height)) hid=\(row.isHidden ? 1 : 0)")
            } else {
                p.append("row=-")
            }
        } else {
            p.append("cell=-")
        }
        return p.joined(separator: " ")
    }

    /// Дополнительный отступ под сообщением с реакциями.
    func linia2ReactionSpacing(for seq: Int) -> CGFloat {
        (linia2Reactions[seq]?.isEmpty ?? true) || !Linia2Config.shared.feature("reactions") ? 0
            : (Self.l2ReactionsV2 ? max(30, (Self.l2ChipFont.lineHeight + 6 + 4).rounded(.up)) : 30)
    }

    /// Пилюли «эмодзи + счётчик» под пузырём; своя — мятная; нажатие ставит/снимает.
    func linia2RenderReactions(cell: MessageCell, message: Message) {
        cell.contentView.viewWithTag(Self.kL2ChipTag)?.removeFromSuperview()
        guard Linia2Config.shared.feature("reactions"), !message.isDeleted,
              let r = linia2Reactions[message.seqId], !r.isEmpty else { return }
        cell.clipsToBounds = false
        cell.contentView.clipsToBounds = false

        let mineSet = Set(linia2MyReactions[message.seqId]?.keys.map { $0 } ?? [])
        let sorted = r.sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key }
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 6
        row.tag = Self.kL2ChipTag
        row.accessibilityIdentifier = "l2.reactions.\(message.seqId)"
        let v2 = Self.l2ReactionsV2
        for (emoji, users) in sorted.prefix(6) {
            let my = mineSet.contains(emoji)
            let b: UIButton = v2 ? Linia2ReactionChip(type: .custom) : UIButton(type: .custom)
            b.setTitle(users.count > 1 ? "\(emoji) \(users.count)" : emoji, for: .normal)
            b.titleLabel?.font = Self.l2ChipFont
            b.setTitleColor(my ? L2.onAccent : L2.textPrimary, for: .normal)
            b.backgroundColor = my ? L2.hex(Linia2Config.shared.color("accent") ?? 0x7EE0C3) : L2.surface2
            b.layer.cornerRadius = 13
            b.contentEdgeInsets = UIEdgeInsets(top: 3, left: 9, bottom: 3, right: 9)
            b.isAccessibilityElement = true
            b.accessibilityLabel = "Реакция \(emoji) \(users.count)" + (my ? ", моя" : "")
            b.accessibilityIdentifier = "l2.reaction.\(emoji)"
            let seq = message.seqId
            if let chip = b as? Linia2ReactionChip {
                // reactionsV2: нажатие засчитывается, только если палец не сдвинулся и лента не прокручивалась.
                chip.accessibilityHint = my ? "Снять реакцию" : "Поставить реакцию"
                chip.addAction(UIAction { [weak self, weak chip] _ in
                    guard let chip = chip, chip.l2IsCleanTap else { return }
                    self?.linia2ToggleReaction(emoji, on: seq)
                }, for: .touchUpInside)
                if let p = linia2ReactPulse, p.seq == seq, p.emoji == emoji, Date().timeIntervalSince(p.at) < 1.5 {
                    linia2ReactPulse = nil
                    chip.transform = CGAffineTransform(scaleX: 0.3, y: 0.3)
                    chip.alpha = 0.2
                    UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.55, initialSpringVelocity: 0.8,
                                   options: [.allowUserInteraction, .beginFromCurrentState]) {
                        chip.transform = .identity
                        chip.alpha = 1
                    }
                }
            } else {
                b.addAction(UIAction { [weak self] _ in self?.linia2ToggleReaction(emoji, on: seq) }, for: .touchUpInside)
            }
            row.addArrangedSubview(b)
        }
        row.isAccessibilityElement = false
        row.accessibilityLabel = "Реакции: " + sorted.map { "\($0.key) \($0.value.count)" }.joined(separator: ", ")
        let size = row.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let c = cell.containerView.frame
        var x = isFromCurrentSender(message: message) ? max(4, c.maxX - size.width - 4) : c.minX + 4
        if v2 {   // узкий экран / крупный шрифт: ряд пилюль не вылезает за край ленты
            let limit = cell.contentView.bounds.width - 4
            if x + size.width > limit { x = max(4, limit - size.width) }
        }
        row.frame = CGRect(x: x, y: c.maxY + 2, width: size.width, height: max(26, size.height))
        cell.contentView.addSubview(row)
    }

    /// Двойное касание по сообщению — первая реакция первого ряда.
    func linia2InstallReactionGestures() {
        let dbl = UITapGestureRecognizer(target: self, action: #selector(linia2DoubleTap(_:)))
        dbl.numberOfTapsRequired = 2
        dbl.cancelsTouchesInView = false
        dbl.delaysTouchesBegan = false
        collectionView?.addGestureRecognizer(dbl)
        linia2InstallSwipeReply()
    }

    @objc private func linia2DoubleTap(_ g: UITapGestureRecognizer) {
        guard Linia2Config.shared.feature("reactions") else { return }
        // reactionsV2: два быстрых касания во время прокрутки — не реакция.
        if Self.l2ReactionsV2, let cv = collectionView, cv.isDragging || cv.isDecelerating { return }
        guard let cv = collectionView, let ip = cv.indexPathForItem(at: g.location(in: cv)), ip.item < messages.count else { return }
        let msg = messages[ip.item]
        guard !msg.isDeleted, msg.seqId > 0 else { return }
        linia2ToggleReaction(Self.l2PrimaryReactions.first ?? "👍", on: msg.seqId)
    }

    /// Пункт «Реакция» исходного меню (оставлен для совместимости).
    @objc func linia2ReactMenu(sender: UIMenuController) {}

    /// Поставить реакцию или снять свою.
    func linia2ToggleReaction(_ emoji: String, on seq: Int) {
        guard let topic = topic else { return }
        L2.haptic()
        if Linia2TestHook.enabled { Linia2TestHook.reactProbe = { [weak self] in self?.linia2ReactDiag(seq) ?? "vc=gone" } }
        let remove = linia2MyReactions[seq]?[emoji] != nil
        var removeAnimated = false
        if Self.l2ReactionsV2 {
            if remove {
                // Снятие — пилюля плавно исчезает, затем лента перечитывается.
                if let i = messageSeqIdIndex[seq], let cell = collectionView?.cellForItem(at: IndexPath(item: i, section: 0)),
                   let row = cell.contentView.viewWithTag(Self.kL2ChipTag) as? UIStackView,
                   let chip = row.arrangedSubviews.first(where: { $0.accessibilityIdentifier == "l2.reaction.\(emoji)" }) {
                    removeAnimated = true
                    UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseIn, .allowUserInteraction]) {
                        chip.transform = CGAffineTransform(scaleX: 0.3, y: 0.3)
                        chip.alpha = 0
                    }
                }
                linia2ReactPulse = nil
            } else {
                linia2ReactPulse = (seq: seq, emoji: emoji, at: Date())
            }
            UIAccessibility.post(notification: .announcement, argument: remove ? "Реакция снята" : "Реакция \(emoji)")
        }
        var head: [String: JSONValue] = ["reply": .string(String(seq)), (remove ? Self.kL2UnreactHeader : Self.kL2ReactHeader): .string(emoji)]
        for (k, v) in Linia2Burn.extraHead(topic: topic.name) ?? [:] { head[k] = v }   // режим самоуничтожения
        // Сервер не присылает своё сообщение обратно (noecho), поэтому ленту перечитываем сами:
        // сразу (черновик реакции уже в кэше) и после подтверждения (seq — «моя» реакция).
        // Раньше пилюля появлялась/исчезала только после повторного открытия чата.
        topic.publish(content: Drafty(content: emoji), withExtraHeaders: head).then(
            onSuccess: { [weak self] _ in
                DispatchQueue.main.async { self?.interactor?.loadMessagesFromCache(scrollToMostRecentMessage: false) }
                // Сервер подтвердил: ещё раз перечитать ленту и перерисовать (пилюля на своём свежем сообщении
                // не должна зависеть от того, успела ли лента обновиться в первый раз).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.interactor?.loadMessagesFromCache(scrollToMostRecentMessage: false)
                    self?.collectionView?.collectionViewLayout.invalidateLayout()
                    self?.collectionView?.reloadData()
                    self?.linia2RerenderVisibleReactions()
                }
                return nil
            },
            onFailure: { err in
                Cache.log.error("Linia2: реакция не отправлена: %@", err.localizedDescription)
                DispatchQueue.main.async { UiUtils.showToast(message: remove ? "Не удалось снять реакцию" : "Не удалось отправить реакцию") }
                return nil
            })
        if removeAnimated {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.interactor?.loadMessagesFromCache(scrollToMostRecentMessage: false)
            }
        } else {
            interactor?.loadMessagesFromCache(scrollToMostRecentMessage: false)
        }
    }

    /// reactionsV2: пункт меню «Снять реакцию» — снять все свои реакции с сообщения.
    @objc func linia2UnreactMenu(sender: UIMenuController) {
        guard let item = sender.menuItems?.first as? MessageMenuItem, item.seqId > 0 else { return }
        let mine: [String] = linia2MyReactions[item.seqId].map { Array($0.keys) } ?? []
        for e in mine { linia2ToggleReaction(e, on: item.seqId) }
    }
}

// MARK: - Меню долгого нажатия как в Telegram

struct Linia2MenuAction {
    let id: String
    let title: String
    let symbol: String
    let destructive: Bool
    let action: Selector
}

final class Linia2MessageMenuViewController: UIViewController {
    private let anchor: CGRect
    private let primary: [String]
    private let more: [String]
    private let fullList: Bool
    private let selected: Set<String>
    private let actions: [Linia2MenuAction]
    var onReact: ((String) -> Void)?
    var onAction: ((Selector) -> Void)?
    /// Меню закрыто; true — выбран пункт или реакция (а не тап по фону / свайп).
    var onDismiss: ((Bool) -> Void)?
    private var byAction = false

    private let reactBox = UIView()
    private let moreRow = UIStackView()
    private var reactButtons: [UIButton] = []
    private weak var listHolder: UIView?
    /// L2_CTXMENU (1023): «снимок» сообщения по центру экрана, над ним — реакции, под ним — действия (как в Telegram).
    private let snapshot: UIView?
    /// Исходный пузырь в ленте: скрыт, пока открыто меню (снимок «вылетает» из его места и возвращается обратно).
    private weak var sourceView: UIView?
    private let blur = UIVisualEffectView(effect: nil)
    private let blurEffect = UIBlurEffect(style: .systemUltraThinMaterial)
    private let dim = UIView()
    private var snapTarget: CGRect = .zero
    private var reactTarget: CGRect = .zero
    private var listTarget: CGRect = .zero
    private var laidOutSize: CGSize = .zero
    private var appeared = false
    private var dismissing = false

    init(anchor: CGRect, primary: [String], more: [String], fullList: Bool, selected: Set<String>, actions: [Linia2MenuAction],
         snapshot: UIView? = nil, sourceView: UIView? = nil) {
        self.anchor = anchor
        self.snapshot = snapshot
        self.sourceView = sourceView
        self.primary = primary
        self.more = more
        self.fullList = fullList
        self.selected = selected
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve   // показ/скрытие анимируются сами (снимок, фон, панели) — present(animated: false)
        // Строка состояния скрыта, пока открыто меню: иначе касание у верхнего края забирает система
        // («прокрутить наверх») — фон-«закрыть» его не получал, меню оставалось открытым, и следующее
        // долгое нажатие по сообщению попадало в фон меню (меню закрывалось, а не открывалось новое).
        modalPresentationCapturesStatusBarAppearance = true
    }

    override var prefersStatusBarHidden: Bool { true }

    required init?(coder: NSCoder) { return nil }

    /// Ширина ячейки эмодзи: 46 pt, на узком экране — меньше (до 36), чтобы ряд с «+» влез целиком.
    private var emojiSide: CGFloat = 46

    private func emojiButton(_ e: String) -> UIButton {
        let b = UIButton(type: .custom)
        b.setTitle(e, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: (emojiSide * 36 / 46).rounded())   // системные эмодзи (Apple Color Emoji)
        b.layer.cornerRadius = emojiSide / 2 - 1
        if selected.contains(e) { b.backgroundColor = L2.accent.withAlphaComponent(0.35) }
        b.accessibilityIdentifier = "l2.react." + e
        b.accessibilityLabel = e + (selected.contains(e) ? ", снять реакцию" : "")
        b.widthAnchor.constraint(equalToConstant: emojiSide).isActive = true
        b.heightAnchor.constraint(equalToConstant: emojiSide + 2).isActive = true
        b.addAction(UIAction { [weak self, weak b] _ in
            guard let self = self, let b = b else { return }
            self.pick(e, from: b)
        }, for: .touchUpInside)
        reactButtons.append(b)
        return b
    }

    private func scrollRow(_ items: [UIView], id: String) -> UIScrollView {
        let row = UIStackView(arrangedSubviews: items)
        row.axis = .horizontal
        row.spacing = 0
        row.alignment = .center   // «+» и эмодзи — по центру ряда по вертикали
        row.translatesAutoresizingMaskIntoConstraints = false
        let sc = UIScrollView()
        sc.showsHorizontalScrollIndicator = false
        sc.accessibilityIdentifier = id
        sc.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: sc.contentLayoutGuide.leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: sc.contentLayoutGuide.trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: sc.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: sc.contentLayoutGuide.bottomAnchor),
            row.heightAnchor.constraint(equalTo: sc.frameLayoutGuide.heightAnchor),
            sc.heightAnchor.constraint(equalToConstant: 52)])
        return sc
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "l2.menu"
        // Размытие фона, как в Telegram (светлое в светлой теме, тёмное — в тёмной); появляется плавно.
        view.backgroundColor = .clear
        blur.frame = view.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(blur)
        dim.frame = view.bounds
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor.black.withAlphaComponent(0.35) : UIColor.black.withAlphaComponent(0.12) }
        dim.isUserInteractionEnabled = false
        dim.alpha = 0
        view.addSubview(dim)
        // Закрытие: тап по затемнённому фону, свайп вниз, после выбора пункта или реакции.
        let backdrop = UIButton(type: .custom)
        backdrop.frame = view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.accessibilityIdentifier = "l2.menu.backdrop"
        backdrop.accessibilityLabel = "Закрыть меню"
        backdrop.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        view.addSubview(backdrop)
        let tap = UITapGestureRecognizer(target: self, action: #selector(close(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swipedDown(_:)))
        swipe.direction = .down
        view.addGestureRecognizer(swipe)

        // Ширина: целиком в экране с отступами 12 pt.
        let screenW = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
        let width = min(screenW - 24, 470)
        let plusW: CGFloat = (!more.isEmpty || fullList) ? 48 : 0
        let fixed: CGFloat = 8 + 12 + plusW   // поля пилюли и ряда + «+»
        if !primary.isEmpty {
            let fit = (width - fixed) / CGFloat(primary.count)
            emojiSide = max(36, min(46, fit.rounded(.down)))   // не влезло и при 36 — ряд прокручивается
        }

        // Снимок сообщения — над фоном-«закрыть», под панелями.
        if let snap = snapshot {
            snap.isUserInteractionEnabled = false
            snap.isAccessibilityElement = true
            snap.accessibilityIdentifier = "l2.menu.message"
            snap.accessibilityLabel = "Выбранное сообщение"
            snap.accessibilityTraits = .none
            snap.layer.shadowColor = UIColor.black.cgColor
            snap.layer.shadowOpacity = 0.18
            snap.layer.shadowRadius = 10
            snap.layer.shadowOffset = CGSize(width: 0, height: 3)
            snap.bounds = CGRect(origin: .zero, size: anchor.size)
            snap.center = CGPoint(x: anchor.midX, y: anchor.midY)
            view.addSubview(snap)
        }

        // Тёмная «пилюля» с эмодзи: первый ряд + «+».
        if !primary.isEmpty {
            reactBox.backgroundColor = L2.dyn(0x1B2133, 0xFFFFFF, 0.96, 0.98)   // Дизайн: в светлой теме — светлая подложка
            reactBox.layer.cornerRadius = 28
            reactBox.accessibilityIdentifier = "l2.menu.reactions"
            var items: [UIView] = primary.map { emojiButton($0) }
            if !more.isEmpty || fullList {
                let plus = UIButton(type: .system)
                plus.setImage(L2.symbol("plus", 20, .bold), for: .normal)
                plus.tintColor = L2.textPrimary
                plus.backgroundColor = L2.surface2
                plus.layer.cornerRadius = 19
                plus.accessibilityIdentifier = "l2.react.more"
                plus.accessibilityLabel = "Ещё реакции"
                plus.widthAnchor.constraint(equalToConstant: 38).isActive = true
                plus.heightAnchor.constraint(equalToConstant: 38).isActive = true
                plus.addAction(UIAction { [weak self] _ in self?.showMore() }, for: .touchUpInside)
                let wrap = UIView()
                wrap.translatesAutoresizingMaskIntoConstraints = false
                plus.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(plus)
                // Высота обёртки обязательна: в ряду с alignment .center у пустого UIView она 0 —
                // «+» рисовался за её пределами, не нажимался и не был виден VoiceOver/XCUITest.
                NSLayoutConstraint.activate([wrap.widthAnchor.constraint(equalToConstant: 48),
                                             wrap.heightAnchor.constraint(equalToConstant: 48),
                                             plus.centerXAnchor.constraint(equalTo: wrap.centerXAnchor),
                                             plus.centerYAnchor.constraint(equalTo: wrap.centerYAnchor)])
                items.append(wrap)
            }
            let inner = UIStackView(arrangedSubviews: [scrollRow(items, id: "l2.menu.row1")])
            inner.axis = .vertical
            inner.spacing = 2
            inner.translatesAutoresizingMaskIntoConstraints = false
            reactBox.translatesAutoresizingMaskIntoConstraints = true
            reactBox.addSubview(inner)
            NSLayoutConstraint.activate([
                inner.topAnchor.constraint(equalTo: reactBox.topAnchor, constant: 2),
                inner.bottomAnchor.constraint(equalTo: reactBox.bottomAnchor, constant: -2),
                inner.leadingAnchor.constraint(equalTo: reactBox.leadingAnchor, constant: 4),
                inner.trailingAnchor.constraint(equalTo: reactBox.trailingAnchor, constant: -4)])
            view.addSubview(reactBox)
        }

        // Действия.
        let list = UIStackView()
        list.axis = .vertical
        let listBox = UIView()
        listBox.backgroundColor = L2.dyn(0x1B2133, 0xFFFFFF, 0.96, 0.98)   // Дизайн: в светлой теме тёмный текст был на тёмном
        listBox.layer.cornerRadius = 16
        listBox.clipsToBounds = true
        for (i, a) in actions.enumerated() {
            let b = UIButton(type: .system)
            b.contentHorizontalAlignment = .leading
            b.setTitle(a.title, for: .normal)
            let color = a.destructive ? L2.danger : L2.textPrimary
            b.tintColor = color
            b.setTitleColor(color, for: .normal)
            b.titleLabel?.font = L2.font(16)
            // Дизайн: значки в колонке фиксированной ширины 24 pt — подписи начинаются с одной линии
            // (раньше текст сдвигался на ширину значка: «Изменить» левее «Копировать»).
            let icon = UIImageView(image: L2.symbol(a.symbol, 18, .medium))
            icon.tintColor = color
            icon.contentMode = .center
            icon.isUserInteractionEnabled = false
            icon.translatesAutoresizingMaskIntoConstraints = false
            b.addSubview(icon)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: 16),
                icon.centerYAnchor.constraint(equalTo: b.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 24),
                icon.heightAnchor.constraint(equalToConstant: 24)])
            b.contentEdgeInsets = UIEdgeInsets(top: 0, left: 16 + 24 + 12, bottom: 0, right: 16)
            b.heightAnchor.constraint(equalToConstant: 46).isActive = true
            b.accessibilityIdentifier = "l2.menu." + a.id
            b.accessibilityLabel = a.title
            let sel = a.action
            b.addAction(UIAction { [weak self] _ in
                self?.byAction = true
                self?.dismiss(animated: true) { self?.onAction?(sel) }
            }, for: .touchUpInside)
            list.addArrangedSubview(b)
            if i < actions.count - 1 {
                let sep = UIView()
                sep.backgroundColor = L2.textSecondary.withAlphaComponent(0.15)
                sep.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
                list.addArrangedSubview(sep)
            }
        }
        list.translatesAutoresizingMaskIntoConstraints = false
        let listScroll = UIScrollView()
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.showsVerticalScrollIndicator = true
        listScroll.alwaysBounceVertical = false
        listScroll.accessibilityIdentifier = "l2.menu.actions"
        listBox.addSubview(listScroll)
        listScroll.addSubview(list)
        NSLayoutConstraint.activate([
            listScroll.topAnchor.constraint(equalTo: listBox.topAnchor), listScroll.bottomAnchor.constraint(equalTo: listBox.bottomAnchor),
            listScroll.leadingAnchor.constraint(equalTo: listBox.leadingAnchor), listScroll.trailingAnchor.constraint(equalTo: listBox.trailingAnchor),
            list.topAnchor.constraint(equalTo: listScroll.contentLayoutGuide.topAnchor),
            list.bottomAnchor.constraint(equalTo: listScroll.contentLayoutGuide.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: listScroll.contentLayoutGuide.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: listScroll.contentLayoutGuide.trailingAnchor),
            list.widthAnchor.constraint(equalTo: listScroll.frameLayoutGuide.widthAnchor)])
        if !actions.isEmpty {
            listHolder = listBox
            listBox.translatesAutoresizingMaskIntoConstraints = true
            view.addSubview(listBox)
        }
        // До показа: панели прозрачные, снимок — на месте сообщения в ленте. Начальные размеры — по содержимому
        // (рамки задаёт раскладка; нулевая рамка давала бы конфликт ограничений внутри пилюли).
        reactBox.frame = CGRect(x: 0, y: 0, width: width, height: 56)
        listBox.frame = CGRect(x: 0, y: 0, width: min(250, width), height: max(1, CGFloat(actions.count) * Self.rowH))
        for v in [reactBox, listBox] { v.alpha = 0 }
    }

    // MARK: L2_CTXMENU — раскладка: [реакции] / [снимок] / [действия], всё в safe area

    private static let gap: CGFloat = 8
    private static let rowH: CGFloat = 46.5

    /// Ширина пилюли реакций по содержимому (как в Telegram), не шире экрана.
    private func reactSize(maxW: CGFloat) -> CGSize {
        guard !primary.isEmpty, reactBox.superview != nil else { return .zero }
        let plusW: CGFloat = (!more.isEmpty || fullList) ? 48 : 0
        let w = min(maxW, 8 + 12 + plusW + CGFloat(primary.count) * emojiSide)
        let h = reactBox.systemLayoutSizeFitting(CGSize(width: w, height: 0), withHorizontalFittingPriority: .required,
                                                 verticalFittingPriority: .fittingSizeLevel).height
        return CGSize(width: w, height: max(56, h))
    }

    /// Расчёт целевых рамок снимка, реакций и списка. Геометрия — в Linia2MenuLayout.
    private func computeLayout() {
        let ins = view.window?.safeAreaInsets ?? view.safeAreaInsets
        let area = view.bounds.inset(by: UIEdgeInsets(top: ins.top + Self.gap, left: ins.left + 12,
                                                      bottom: ins.bottom + Self.gap, right: ins.right + 12))
        let tc = traitCollection
        let side = (tc.horizontalSizeClass == .regular && tc.verticalSizeClass == .regular) || tc.verticalSizeClass == .compact
        let r = Linia2MenuLayout.compute(area: area, anchor: anchor, react: reactSize(maxW: area.width),
                                         listW: actions.isEmpty ? 0 : min(250, area.width),
                                         listH: CGFloat(actions.count) * Self.rowH,
                                         side: side, keepInPlace: tc.horizontalSizeClass == .regular && tc.verticalSizeClass == .regular)
        snapTarget = r.snap
        reactTarget = r.react
        listTarget = r.list
        laidOutSize = view.bounds.size
    }

    private func place(_ snap: UIView, _ f: CGRect) {
        let s = anchor.width > 0 ? f.width / anchor.width : 1
        snap.transform = CGAffineTransform(scaleX: s, y: s)
        snap.center = CGPoint(x: f.midX, y: f.midY)
    }

    private func applyTargets() {
        if let snap = snapshot { place(snap, snapTarget) }
        reactBox.transform = .identity
        listHolder?.transform = .identity
        reactBox.frame = reactTarget
        listHolder?.frame = listTarget
    }

    /// Панели «вырастают» со стороны снимка.
    private func shrunk(_ v: UIView, toward y: CGFloat) -> CGAffineTransform {
        let dy = (y - v.frame.midY) * 0.3
        return CGAffineTransform(translationX: 0, y: dy).scaledBy(x: 0.6, y: 0.6)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !dismissing, view.bounds.size != laidOutSize else { return }
        computeLayout()
        if appeared { applyTargets() }   // поворот / смена размера окна — без анимации
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sourceView?.alpha = 0
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self = self, self.appeared, !self.dismissing else { return }
            self.computeLayout()
            self.applyTargets()
        })
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil || isBeingDismissed {
            sourceView?.alpha = 1
            let cb = onDismiss
            onDismiss = nil
            cb?(byAction)
        }
    }

    /// Закрытие: снимок возвращается на место сообщения, панели и размытие гаснут.
    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        guard flag, appeared, !dismissing, presentedViewController == nil else {
            if presentedViewController == nil { sourceView?.alpha = 1 }
            super.dismiss(animated: flag, completion: completion)
            return
        }
        dismissing = true
        view.isUserInteractionEnabled = false
        var back = anchor
        if let src = sourceView, src.window != nil { back = src.convert(src.bounds, to: view) }
        let snapMid = snapTarget.midY
        UIView.animate(withDuration: 0.26, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            if let snap = self.snapshot {
                let s = self.anchor.width > 0 ? back.width / self.anchor.width : 1
                snap.transform = CGAffineTransform(scaleX: s, y: s)
                snap.center = CGPoint(x: back.midX, y: back.midY)
                snap.layer.shadowOpacity = 0
            }
            for v in [self.reactBox, self.listHolder].compactMap({ $0 }) {
                v.alpha = 0
                v.transform = self.shrunk(v, toward: snapMid)
            }
            self.blur.effect = nil
            self.dim.alpha = 0
        } completion: { _ in
            self.sourceView?.alpha = 1
            self.snapshot?.alpha = 0
            super.dismiss(animated: false, completion: completion)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // L2_CTXMENU: снимок «вылетает» с места сообщения в центр, панели вырастают от него, фон размывается.
        view.layoutIfNeeded()
        computeLayout()
        reactBox.frame = reactTarget
        listHolder?.frame = listTarget
        let snapMid = snapTarget.midY
        for v in [reactBox, listHolder].compactMap({ $0 }) { v.transform = shrunk(v, toward: snapMid) }
        appeared = true
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.3,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            if let snap = self.snapshot { self.place(snap, self.snapTarget) }
            for v in [self.reactBox, self.listHolder].compactMap({ $0 }) { v.alpha = 1; v.transform = .identity }
            self.dim.alpha = 1
        }
        UIView.animate(withDuration: 0.3) { self.blur.effect = self.blurEffect }
        // Эмодзи появляются с лёгким «прыжком».
        for (i, b) in reactButtons.enumerated() {
            b.transform = CGAffineTransform(scaleX: 0.4, y: 0.4)
            UIView.animate(withDuration: 0.35, delay: Double(i) * 0.02, usingSpringWithDamping: 0.55, initialSpringVelocity: 0.8, options: []) {
                b.transform = .identity
            }
        }
    }

    /// «+»: второй ряд; при fullList — кнопка «Все эмодзи» с поиском.
    private func showMore() {
        guard moreRow.superview == nil, let inner = reactBox.subviews.first as? UIStackView else {
            if fullList { openFullList() }
            return
        }
        var items: [UIView] = more.map { emojiButton($0) }
        if fullList {
            let all = UIButton(type: .system)
            all.setImage(L2.symbol("magnifyingglass", 18, .bold), for: .normal)
            all.tintColor = L2.textPrimary
            all.accessibilityIdentifier = "l2.react.all"
            all.accessibilityLabel = "Все эмодзи"
            all.widthAnchor.constraint(equalToConstant: 48).isActive = true
            all.addAction(UIAction { [weak self] _ in self?.openFullList() }, for: .touchUpInside)
            items.append(all)
        }
        // Дизайн: ряды не длиннее первого (8 эмодзи + «+») — раньше 10-й эмодзи срезался краем пилюли.
        let perRow = max(1, primary.count + 1)
        var rows: [UIScrollView] = []
        var i = 0
        while i < items.count {
            let chunk = Array(items[i..<min(i + perRow, items.count)])
            let sc = scrollRow(chunk, id: rows.isEmpty ? "l2.menu.row2" : "l2.menu.row\(rows.count + 2)")
            sc.alpha = 0
            inner.addArrangedSubview(sc)
            rows.append(sc)
            i += perRow
        }
        moreRow.tag = 1
        inner.addSubview(moreRow)   // признак, что второй ряд уже показан
        // Второй ряд делает пилюлю выше — раскладка пересчитывается (снимок уменьшается/сдвигается, список
        // укорачивается и прокручивается), всё остаётся в экране.
        computeLayout()
        UIView.animate(withDuration: 0.25) { rows.forEach { $0.alpha = 1 }; self.applyTargets(); self.view.layoutIfNeeded() }
        for b in reactButtons.suffix(more.count) {
            b.transform = CGAffineTransform(scaleX: 0.4, y: 0.4)
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.55, initialSpringVelocity: 0.8, options: []) { b.transform = .identity }
        }
    }

    private func openFullList() {
        let picker = Linia2EmojiPickerViewController()
        picker.onPick = { [weak self] e in
            // Закрыть и список эмодзи, и само меню.
            guard let self = self else { return }
            self.byAction = true
            let react = self.onReact
            if let host = self.presentingViewController {
                host.dismiss(animated: true) { react?(e) }
            } else {
                self.dismiss(animated: false) { react?(e) }
            }
        }
        present(picker, animated: true)
    }

    /// Эмодзи увеличивается, подпрыгивает и «летит» в сообщение; лёгкая вибрация.
    private func pick(_ e: String, from b: UIButton) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        byAction = true
        let fly = UILabel()
        fly.text = e
        fly.font = .systemFont(ofSize: 36)
        fly.sizeToFit()
        fly.center = b.convert(CGPoint(x: b.bounds.midX, y: b.bounds.midY), to: view)
        view.addSubview(fly)
        b.alpha = 0
        let target = snapshot != nil ? CGPoint(x: snapTarget.midX, y: snapTarget.maxY) : CGPoint(x: anchor.midX, y: anchor.maxY)
        UIView.animateKeyframes(withDuration: 0.55, delay: 0, options: [.calculationModeCubic]) {
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.3) {
                fly.transform = CGAffineTransform(scaleX: 1.6, y: 1.6)
                fly.center.y -= 24
            }
            UIView.addKeyframe(withRelativeStartTime: 0.3, relativeDuration: 0.7) {
                fly.center = target
                fly.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
            }
        } completion: { [weak self] _ in
            fly.removeFromSuperview()
            self?.dismiss(animated: true) { self?.onReact?(e) }
        }
    }

    @objc private func close(_ g: UITapGestureRecognizer) {
        let p = g.location(in: view)
        if view.hitTest(p, with: nil) is UIButton { return }   // кнопки (в т.ч. фон-«закрыть») обрабатывают сами
        // Вне пилюли реакций и списка действий (а не всей колонки) — закрыть.
        let boxes = [reactBox, listHolder].compactMap { $0 }.filter { $0.window != nil }
        if !boxes.contains(where: { $0.convert($0.bounds, to: view).contains(p) }) && presentedViewController == nil {
            dismiss(animated: true)
        }
    }

    @objc private func swipedDown(_ g: UISwipeGestureRecognizer) {
        guard presentedViewController == nil else { return }
        dismiss(animated: true)
    }

    override func accessibilityPerformEscape() -> Bool {
        dismiss(animated: true)
        return true
    }
}

/// L2_CTXMENU (1023): геометрия меню сообщения, как в Telegram.
/// Телефон (портрет): сверху вниз [реакции] [снимок сообщения] [действия], группа — по центру safe area по вертикали;
/// высокий снимок (большое фото, крупный шрифт) уменьшается, чтобы всё поместилось; не помещается и при мин. снимке —
/// список действий укорачивается (прокрутка). По горизонтали — со стороны сообщения (своё — справа, чужое — слева).
/// iPad / горизонталь (side): реакции над снимком, действия — сбоку от него (как popover); на iPad снимок остаётся у
/// своего места в ленте (keepInPlace), только сдвигается в экран.
struct Linia2MenuLayout {
    let snap: CGRect
    let react: CGRect
    let list: CGRect

    static func compute(area: CGRect, anchor: CGRect, react rs: CGSize, listW: CGFloat, listH natural: CGFloat,
                        side: Bool, keepInPlace: Bool) -> Linia2MenuLayout {
        let gap: CGFloat = 8
        let s0 = CGSize(width: max(1, anchor.width), height: max(1, anchor.height))
        let outgoing = anchor.midX > area.midX
        let hasReact = rs.height > 0
        let hasList = listW > 0 && natural > 0
        let rH = hasReact ? rs.height + gap : 0
        func clampX(_ x: CGFloat, _ w: CGFloat) -> CGFloat { max(area.minX, min(x, area.maxX - w)) }
        func clampY(_ y: CGFloat, _ h: CGFloat) -> CGFloat { max(area.minY, min(y, area.maxY - h)) }
        func alignX(_ w: CGFloat, to f: CGRect) -> CGFloat { clampX(outgoing ? f.maxX - w : f.minX, w) }
        func reactFrame(_ y: CGFloat, _ snap: CGRect) -> CGRect {
            hasReact ? CGRect(x: alignX(rs.width, to: snap), y: y, width: rs.width, height: rs.height) : .zero
        }

        // Колонка [реакции / снимок] и список действий рядом с ней (не под пилюлей реакций — без наложений).
        let rW = hasReact ? rs.width : 0
        if side && hasList && area.width >= max(rW, 120) + gap + listW {
            let colMax = area.width - listW - gap
            let scale = min(1, max(40, area.height - rH) / s0.height, colMax / s0.width)
            let w = s0.width * scale, h = s0.height * scale
            let colW = max(w, rW)
            var cx = outgoing ? min(anchor.maxX, area.maxX) - colW : max(anchor.minX, area.minX)
            cx = outgoing ? max(cx, area.minX + listW + gap) : min(cx, area.maxX - listW - gap - colW)
            let groupH = rH + h
            let top = keepInPlace ? clampY(anchor.minY - rH, groupH) : clampY(area.midY - groupH / 2, groupH)
            let snap = CGRect(x: outgoing ? cx + colW - w : cx, y: top + rH, width: w, height: h)
            let react = hasReact ? CGRect(x: outgoing ? cx + colW - rW : cx, y: top, width: rW, height: rs.height) : .zero
            let lh = min(natural, area.height)
            let list = CGRect(x: outgoing ? cx - gap - listW : cx + colW + gap, y: clampY(snap.minY, lh), width: listW, height: lh)
            return Linia2MenuLayout(snap: snap, react: react, list: list)
        }

        let lGap: CGFloat = hasList ? gap : 0
        var lh: CGFloat = hasList ? natural : 0
        let minSnapH = min(s0.height, 100)
        if area.height - rH - lGap - lh < minSnapH {
            lh = max(min(natural, 140), area.height - rH - lGap - minSnapH)
        }
        let scale = min(1, max(1, area.height - rH - lGap - lh) / s0.height, area.width / s0.width)
        let w = s0.width * scale, h = s0.height * scale
        let total = rH + h + lGap + lh
        let top = clampY(area.midY - total / 2, total)
        let x = clampX(outgoing ? min(anchor.maxX, area.maxX) - w : max(anchor.minX, area.minX), w)
        let snap = CGRect(x: x, y: top + rH, width: w, height: h)
        let list = hasList ? CGRect(x: alignX(listW, to: snap), y: snap.maxY + lGap, width: listW, height: lh) : .zero
        return Linia2MenuLayout(snap: snap, react: reactFrame(top, snap), list: list)
    }
}

// MARK: - Полный список эмодзи с поиском (системные эмодзи)

final class Linia2EmojiPickerViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UISearchBarDelegate {
    var onPick: ((String) -> Void)?
    private var all: [(String, String)] = []   // эмодзи, ключевые слова
    private var shown: [String] = []
    private var collection: UICollectionView!

    /// Русские ключевые слова для частых эмодзи (поиск по-русски); остальные — по английскому названию Unicode.
    private static let ru: [String: String] = [
        "👍": "класс лайк да хорошо", "👎": "нет плохо дизлайк", "❤️": "сердце любовь", "🔥": "огонь круто",
        "😂": "смех ржу", "😮": "удивление вау", "😢": "грусть слёзы", "👏": "аплодисменты браво", "🙏": "спасибо пожалуйста",
        "🤝": "рукопожатие договорились", "✅": "готово галочка да", "❌": "нет крестик", "💯": "сто идеально",
        "🤔": "думаю хм", "👀": "смотрю глаза", "💰": "деньги", "🚀": "ракета быстро", "🎉": "праздник ура",
        "⏳": "ждём время", "📌": "закрепить важно", "😀": "улыбка радость", "😍": "влюблён", "😡": "злость",
        "🥳": "праздник", "😎": "круто очки", "🤣": "смех", "😘": "поцелуй", "👌": "окей хорошо", "💪": "сила",
    ]

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = L2.background
        view.accessibilityIdentifier = "l2.emoji.picker"
        all = Self.buildList()
        shown = all.map { $0.0 }
        let search = UISearchBar()
        search.placeholder = L2T("l2.emoji.search", "Поиск эмодзи")
        search.searchBarStyle = .minimal
        search.delegate = self
        search.searchTextField.accessibilityIdentifier = "l2.emoji.search"
        search.translatesAutoresizingMaskIntoConstraints = false
        let layout = UICollectionViewFlowLayout()
        layout.itemSize = CGSize(width: 48, height: 48)
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collection.backgroundColor = .clear
        collection.dataSource = self
        collection.delegate = self
        collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "e")
        collection.translatesAutoresizingMaskIntoConstraints = false
        collection.keyboardDismissMode = .onDrag
        view.addSubview(search)
        view.addSubview(collection)
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            search.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            search.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            collection.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 4),
            collection.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            collection.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            collection.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
    }

    private static func buildList() -> [(String, String)] {
        var out: [(String, String)] = []
        let ranges: [ClosedRange<UInt32>] = [0x1F600...0x1F64F, 0x1F44D...0x1F4FF, 0x1F300...0x1F44C, 0x1F680...0x1F6FF,
                                             0x1F900...0x1F9FF, 0x1FA70...0x1FAFF, 0x2600...0x27BF]
        var seen = Set<String>()
        for r in ranges {
            for v in r {
                guard let sc = Unicode.Scalar(v) else { continue }
                let p = sc.properties
                guard p.isEmoji else { continue }
                var s = String(Character(sc))
                if !p.isEmojiPresentation { s += "\u{FE0F}" }   // текстовые символы — в эмодзи-виде
                guard seen.insert(s).inserted else { continue }
                let name = (p.name ?? "").lowercased()
                out.append((s, name + " " + (ru[s] ?? ru[String(Character(sc))] ?? "")))
            }
        }
        // Сначала наши ряды, затем остальное.
        let first = MessageViewController.l2PrimaryReactions + MessageViewController.l2MoreReactions
        let head = first.map { e in (e, ru[e] ?? "") }
        return head + out.filter { !first.contains($0.0) }
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange text: String) {
        let q = text.trimmingCharacters(in: .whitespaces).lowercased()
        shown = q.isEmpty ? all.map { $0.0 } : all.filter { $0.1.contains(q) || $0.0 == q }.map { $0.0 }
        collection.reloadData()
    }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { shown.count }

    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: "e", for: ip)
        let l = (cell.contentView.viewWithTag(1) as? UILabel) ?? {
            let l = UILabel(frame: cell.contentView.bounds)
            l.tag = 1
            l.textAlignment = .center
            l.font = .systemFont(ofSize: 32)
            l.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cell.contentView.addSubview(l)
            return l
        }()
        l.text = shown[ip.item]
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = shown[ip.item]
        cell.accessibilityIdentifier = "l2.emoji." + shown[ip.item]
        return cell
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let e = shown[ip.item]
        dismiss(animated: true) { [weak self] in self?.onPick?(e) }
    }
}

// MARK: - Сборка меню, ответ свайпом

final class Linia2SwipeReplyDelegate: NSObject, UIGestureRecognizerDelegate {
    static let shared = Linia2SwipeReplyDelegate()
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard Linia2Config.shared.feature("reply"), Linia2Config.shared.feature("swipeReply"),
              let pan = g as? UIPanGestureRecognizer, let v = pan.view else { return false }
        let vel = pan.velocity(in: v)
        // Только вправо, почти горизонтально и не от самого края (там «свайп назад»).
        return vel.x > 0 && abs(vel.x) > abs(vel.y) * 1.5 && pan.location(in: v.window).x > 40
    }
}

extension MessageViewController {
    private static var l2SwipeIndex: IndexPath?
    private static let kL2SwipeName = "l2.swipeReply"

    /// Выполнить действие исходного меню Tinode для сообщения seq (оно читает seq из UIMenuController).
    func linia2Perform(_ action: Selector, seq: Int) {
        UIMenuController.shared.menuItems = [MessageMenuItem(title: "", action: action, seqId: seq)]
        perform(action, with: UIMenuController.shared)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { UIMenuController.shared.menuItems = nil }
    }

    /// Меню по долгому нажатию: реакции сверху, затем действия по порядку из menus.message.
    func linia2PresentMessageMenu(items: [MessageMenuItem], cell: MessageCell) {
        sendMessageBar.inputField.nextResponderOverride = nil
        let seq = cell.seqId
        let cfg = Linia2Config.shared
        // id → (селектор, название, иконка, «опасное», флаг функции)
        let builtin: [String: [(Selector, String, String, Bool, String)]] = [
            "reply": [(#selector(showReplyPreview(sender:)), L2T("l2.menu.reply", "Ответить"), "arrowshape.turn.up.left", false, "reply")],
            "copy": [(#selector(copyMessageContent(sender:)), L2T("l2.menu.copy", "Копировать"), "doc.on.doc", false, "")],
            // L2_MEDIAMENU (1021): фото/видео/файл.
            "copyImage": [(#selector(linia2CopyImage(sender:)), L2T("l2.menu.copyImage", "Копировать"), "doc.on.doc", false, "")],
            "copyText": [(#selector(linia2CopyCaption(sender:)), L2T("l2.menu.copyText", "Копировать текст"), "text.quote", false, "")],
            "save": [(#selector(linia2SaveMedia(sender:)), L2T("l2.menu.save", "Сохранить"), "square.and.arrow.down", false, "")],
            "forward": [(#selector(showForwardSelector(sender:)), L2T("l2.menu.forward", "Переслать"), "arrowshape.turn.up.right", false, "forward")],
            "edit": [(#selector(showEditPreview(sender:)), L2T("l2.menu.edit", "Изменить"), "pencil", false, "edit")],
            "pin": [(#selector(pinMessage(sender:)), L2T("l2.menu.pin", "Закрепить"), "pin", false, "pins"),
                    (#selector(unpinMessage(sender:)), L2T("l2.menu.unpin", "Открепить"), "pin.slash", false, "pins")],
            "delete": [(#selector(deleteMessageSoft(sender:)), L2T("l2.menu.delete", "Удалить у меня"), "trash", true, "delete")],
            "deleteAll": [(#selector(deleteMessageHard(sender:)), L2T("l2.menu.deleteAll", "Удалить у всех"), "trash.fill", true, "delete")],
            "report": [(#selector(linia2ReportMessage(sender:)), L2T("l2.menu.report", "Пожаловаться"), "exclamationmark.bubble", true, "")],
            "info": [(#selector(linia2ShowReceiptInfo(sender:)), L2T("l2.msg.info", "Информация"), "info.circle", false, "readInfo")],
        ]
        let available = Set(items.map { $0.action })
        // Время на изменение своего сообщения.
        var editAllowed = true
        if let win = cfg.editWindowSeconds, let ts = cell.timeStamp, Date().timeIntervalSince(ts) > win { editAllowed = false }
        var order = cfg.menu("message") ?? Self.kL2DefaultMessageMenu
        if !order.contains("info") { order.append("info") }   // «Информация» — в конец, если её нет в списке
        // L2_MEDIAMENU: нет в порядке из app-config — «Копировать» (картинка) перед «Копировать», «Копировать текст»
        // и «Сохранить» — после него (как в вебе).
        if !order.contains("copyImage") { order.insert("copyImage", at: order.firstIndex(of: "copy") ?? min(1, order.count)) }
        var l2After = (order.firstIndex(of: "copy") ?? order.firstIndex(of: "copyImage") ?? 0) + 1
        for id in ["copyText", "save"] where !order.contains(id) {
            order.insert(id, at: min(l2After, order.count))
            l2After += 1
        }
        var actions: [Linia2MenuAction] = []
        var used = Set<String>()
        for id in order where !used.contains(id) {
            used.insert(id)
            for (sel, title, sym, destr, flag) in builtin[id] ?? [] where available.contains(sel) {
                if !flag.isEmpty && !cfg.feature(flag) { continue }
                if id == "edit" && !editAllowed { continue }
                // В «Избранном» (self-чат) один пункт «Удалить».
                let t = (id == "deleteAll" && !available.contains(#selector(deleteMessageSoft(sender:)))) ? L2T("l2.menu.deleteSelf", "Удалить") : title
                actions.append(Linia2MenuAction(id: sel == #selector(unpinMessage(sender:)) ? "unpin" : id, title: t, symbol: sym, destructive: destr, action: sel))
            }
        }
        // LINIA2 (next30): долгое нажатие на ссылку — пункты ссылки первыми (как в Telegram).
        if Linia2Browser.menuURL != nil {
            var link: [Linia2MenuAction] = []
            if Linia2Browser.featureOn {
                link.append(Linia2MenuAction(id: "openLink", title: L2T("l2.menu.openLink", "Открыть"), symbol: "safari",
                                             destructive: false, action: #selector(linia2OpenLinkInApp(sender:))))
            }
            link.append(Linia2MenuAction(id: "openLinkExternal", title: L2T("l2.menu.openLinkExternal", "Открыть в браузере"),
                                         symbol: "arrow.up.forward.app", destructive: false, action: #selector(linia2OpenLinkExternal(sender:))))
            link.append(Linia2MenuAction(id: "copyLink", title: L2T("l2.menu.copyLink", "Копировать ссылку"), symbol: "link",
                                         destructive: false, action: #selector(linia2CopyLink(sender:))))
            actions.insert(contentsOf: link, at: 0)
        }
        let canReact = cfg.feature("reactions") && seq > 0 && !cell.isDeleted && (messageSeqIdIndex[seq].map { messages[$0].isSynced } ?? false)
        // reactionsV2: есть своя реакция — первым пунктом «Снять реакцию».
        if canReact && Self.l2ReactionsV2, let mine = linia2MyReactions[seq], !mine.isEmpty {
            let title = L2T("l2.menu.unreact", "Снять реакцию") + (mine.count == 1 ? " " + (mine.keys.first ?? "") : "")
            actions.insert(Linia2MenuAction(id: "unreact", title: title, symbol: "minus.circle", destructive: false,
                                            action: #selector(linia2UnreactMenu(sender:))), at: 0)
        }
        let frame = cell.containerView.convert(cell.containerView.bounds, to: nil)
        let snap = Self.linia2Snapshot(of: cell.containerView, frame: frame)
        // L2_CTXMENU: клавиатура закрывается на время меню (иначе закрывала бы его низ) и возвращается,
        // если меню закрыли без выбора.
        let hadKeyboard = sendMessageBar.inputField.isFirstResponder
        if hadKeyboard { sendMessageBar.inputField.resignFirstResponder() }
        let menu = Linia2MessageMenuViewController(anchor: frame,
                                                   primary: canReact ? Self.l2PrimaryReactions : [],
                                                   more: canReact ? Self.l2MoreReactions : [],
                                                   fullList: canReact && cfg.reactionsFullList,
                                                   selected: Set(linia2MyReactions[seq]?.keys.map { $0 } ?? []),
                                                   actions: actions,
                                                   snapshot: snap, sourceView: snap != nil ? cell.containerView : nil)
        menu.onReact = { [weak self] e in self?.linia2ToggleReaction(e, on: seq) }
        menu.onAction = { [weak self] sel in self?.linia2Perform(sel, seq: seq) }
        menu.onDismiss = { [weak self] byAction in
            if hadKeyboard && !byAction { self?.sendMessageBar.inputField.becomeFirstResponder() }
        }
        L2.haptic()
        // L2_CTXMENU: появление анимирует само меню (снимок вылетает из ленты) — без системного crossDissolve.
        self.present(menu, animated: snap == nil)
    }

    /// L2_CTXMENU: «снимок» пузыря сообщения (текст, фото, видео, файл, голосовое, звонок) для меню долгого нажатия.
    /// Пузырь целиком в окне — снимок экрана (drawHierarchy: видны и слои видео); выходит за край (высокое фото) —
    /// отрисовка слоёв (layer.render), иначе невидимая часть была бы пустой.
    static func linia2Snapshot(of v: UIView, frame: CGRect) -> UIView? {
        guard v.bounds.width > 1, v.bounds.height > 1, let win = v.window else { return nil }
        let fmt = UIGraphicsImageRendererFormat(for: v.traitCollection)
        fmt.opaque = false
        // Ограничение памяти: очень высокий пузырь рисуется с меньшим масштабом.
        let px = v.bounds.width * v.bounds.height * fmt.scale * fmt.scale
        if px > 12_000_000 { fmt.scale = max(1, (12_000_000 / (v.bounds.width * v.bounds.height)).squareRoot()) }
        let onScreen = win.bounds.contains(frame.insetBy(dx: 1, dy: 1))
        let img = UIGraphicsImageRenderer(bounds: v.bounds, format: fmt).image { ctx in
            if !(onScreen && v.drawHierarchy(in: v.bounds, afterScreenUpdates: false)) {
                v.layer.render(in: ctx.cgContext)
            }
        }
        let iv = UIImageView(image: img)
        iv.contentMode = .scaleToFill
        return iv
    }

    /// Свайп вправо по сообщению — «Ответить».
    func linia2InstallSwipeReply() {
        guard let cv = collectionView, !(cv.gestureRecognizers ?? []).contains(where: { $0.name == Self.kL2SwipeName }) else { return }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(linia2SwipeReply(_:)))
        pan.name = Self.kL2SwipeName
        pan.delegate = Linia2SwipeReplyDelegate.shared
        cv.addGestureRecognizer(pan)
    }

    @objc private func linia2SwipeReply(_ g: UIPanGestureRecognizer) {
        guard let cv = collectionView else { return }
        switch g.state {
        case .began:
            Self.l2SwipeIndex = cv.indexPathForItem(at: g.location(in: cv))
        case .changed:
            guard let ip = Self.l2SwipeIndex, let cell = cv.cellForItem(at: ip) else { return }
            let dx = min(max(0, g.translation(in: cv).x), 90)
            cell.contentView.transform = CGAffineTransform(translationX: dx * 0.8, y: 0)
        default:
            guard let ip = Self.l2SwipeIndex else { return }
            Self.l2SwipeIndex = nil
            let cell = cv.cellForItem(at: ip)
            let dx = g.translation(in: cv).x
            UIView.animate(withDuration: 0.2) { cell?.contentView.transform = .identity }
            guard g.state == .ended, dx > 60, ip.item < messages.count else { return }
            let msg = messages[ip.item]
            guard !msg.isDeleted, msg.seqId > 0, msg.isSynced else { return }
            L2.haptic()
            linia2Perform(#selector(showReplyPreview(sender:)), seq: msg.seqId)
        }
    }
}

// MARK: - LINIA2 (next25, reactionsV2): пилюля реакции без ложных срабатываний

/// Нажатие засчитывается, только если палец сдвинулся не больше чем на 8 pt и лента не прокручивалась в момент касания
/// (раньше: начал прокрутку с пилюли — реакция ставилась/снималась).
final class Linia2ReactionChip: UIButton {
    private var start: CGPoint?
    private var moved = false
    private var scrollingAtStart = false

    /// Касание «чистое»: без сдвига и не во время прокрутки (VoiceOver/клавиатура — всегда чистое).
    var l2IsCleanTap: Bool {
        defer { start = nil; moved = false; scrollingAtStart = false }
        return !moved && !scrollingAtStart && !enclosingScrollViewIsMoving
    }

    private var enclosingScrollViewIsMoving: Bool {
        var v = superview
        while let x = v {
            if let sc = x as? UIScrollView, sc.isDragging || sc.isDecelerating { return true }
            v = x.superview
        }
        return false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        start = touches.first?.location(in: window)
        moved = false
        scrollingAtStart = enclosingScrollViewIsMoving
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let s = start, let p = touches.first?.location(in: window), hypot(p.x - s.x, p.y - s.y) > 8 {
            moved = true
            isHighlighted = false
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        moved = true
        super.touchesCancelled(touches, with: event)
    }
}
