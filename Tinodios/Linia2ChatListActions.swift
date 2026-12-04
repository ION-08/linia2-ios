//
//  Linia2ChatListActions.swift
//  Линия 2.0: список чатов как в Telegram (владелец 29.11) — то же, что L2_CHATLIST в вебе.
//  Свайпы — свои (L2SwipeHost): строка уезжает целиком, кнопки — крупные цветные скруглённые, только значки.
//
//  • Свайп влево (кнопки справа): «Убрать звук» (оранжевая) / «Включить звук», «Удалить» (красная), «В архив» (серая) /
//    «Вернуть» в архиве; длинный свайп — крайняя кнопка («В архив» / «Вернуть»).
//  • Свайп вправо (кнопки слева): «Прочитано» / «Непрочитано» (крайняя, длинный свайп), «Закрепить» / «Открепить».
//  • Долгое нажатие — меню: те же действия + «Изменить порядок» закреплённых.
//  • Данные — на сервере (одинаково на всех устройствах и в вебе):
//      закреплённые — me.private.tpin (штатно Tinode; порядок = порядок в массиве, первый — сверху);
//      архив — private.arch подписки (штатно Tinode) + копия me.private «linia2-arch» {топик: true}
//        (private подписок p2p наш сервер в списке me не отдаёт — см. отчёт; me.private отдаёт всегда);
//      «Убрать звук» — want без P (сервер не шлёт push) + срок me.private «linia2-mute» {топик: мс} (нет ключа — навсегда);
//        по истечении срока клиент сам возвращает P (при загрузке списка);
//      «Непрочитано» — me.private «linia2-unread» {топик: true} (снимается при открытии чата / «Прочитано»).
//  • «Удалить»: «у меня» — del topic hard; «у обоих» (личный чат) — del msg hard 1…seq + del topic;
//    группа: владелец — «у всех», остальные — выйти.
//  Выключатель с сервера: app-config features.chatSwipes=false (остаются стандартные «Удалить»/«В архив»).
//

import UIKit
import TinodeSDK
import TinodiosDB

enum Linia2ChatList {
    static let archKey = "linia2-arch"
    static let muteKey = "linia2-mute"
    static let unreadKey = "linia2-unread"
    static var enabled: Bool { Linia2Config.shared.feature("chatSwipes") }

    // MARK: - Состояние (из подписки)

    static func number(_ v: JSONValue?) -> Int64 {
        guard let v = v else { return 0 }
        switch v {
        case .int(let x): return Int64(x)
        case .int64(let x): return x
        case .double(let x): return Int64(x)
        case .string(let s): return Int64(s) ?? 0
        default: return 0
        }
    }

    /// Срок «без звука» (мс с 1970), 0 — нет срока.
    /// Словарь {топик: значение} из me.private.
    static func meMap(_ key: String) -> [String: JSONValue] {
        guard let me = Cache.tinode.getMeTopic(), case .dict(let d)? = me.priv?[key] else { return [:] }
        return d.filter { $0.value.asString() != Tinode.kNullValue }
    }
    static func muteUntil(_ t: DefaultComTopic) -> Int64 { max(0, number(meMap(muteKey)[t.name])) }
    static func isMarkedUnread(_ t: DefaultComTopic) -> Bool { meMap(unreadKey)[t.name]?.asBool() == true }
    static func isArchived(_ t: TopicProto) -> Bool { t.isArchived || meMap(archKey)[t.name]?.asBool() == true }

    /// Изменить одну запись словаря в me.private (сервер сливает словари; null-символ — удалить).
    static func setMeMap(_ key: String, _ name: String, _ value: JSONValue?) -> PromisedReply<ServerMessage> {
        guard let me = Cache.tinode.getMeTopic() else { return PromisedReply(error: TinodeError.notConnected("нет связи")) }
        var full = meMap(key)
        if full[name] == value { return PromisedReply(value: ServerMessage()) }
        if let v = value { full[name] = v } else { full.removeValue(forKey: name) }
        var p = PrivateType()
        p[key] = .dict([name: value ?? .string(Tinode.kNullValue)])
        return me.setMeta(desc: MetaSetDesc(pub: nil, priv: p)).thenApply { _ in
            // SDK заменяет словарь целиком присланным кусочком — вернуть полный
            me.priv?[key] = .dict(full)
            return nil
        }
    }
    static func hasUnread(_ t: DefaultComTopic) -> Bool { t.unread > 0 || isMarkedUnread(t) }

    static var pinned: [String] {
        guard let me = Cache.tinode.getMeTopic(), case .array(let a)? = me.priv?["tpin"] else { return [] }
        return a.compactMap { $0.asString() }
    }
    static func isPinned(_ name: String) -> Bool { pinned.contains(name) }

    /// Закреплённые — сверху в порядке tpin, остальные — как были (по времени).
    static func sorted(_ topics: [DefaultComTopic]) -> [DefaultComTopic] {
        let pins = pinned
        guard !pins.isEmpty else { return topics }
        let rank = Dictionary(pins.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let top = topics.filter { rank[$0.name] != nil }.sorted { rank[$0.name]! < rank[$1.name]! }
        return top + topics.filter { rank[$0.name] == nil }
    }

    // MARK: - Действия (сервер)

    /// until: мс; 0 — навсегда; -1 — включить звук.
    static func setMute(_ t: DefaultComTopic, until: Int64) -> PromisedReply<ServerMessage> {
        let mute = until >= 0
        return setMeMap(muteKey, t.name, until > 0 ? .int64(until) : nil).thenApply { _ in
            t.isMuted == mute ? nil : t.updateMode(update: mute ? "-P" : "+P")
        }
    }

    /// Временно подписаться (read и del msg требуют подписки), потом уйти, если чат не открыт.
    private static func withAttached(_ t: DefaultComTopic, _ body: @escaping () -> PromisedReply<ServerMessage>?) -> PromisedReply<ServerMessage> {
        if t.attached { return body() ?? PromisedReply(value: ServerMessage()) }
        let get = t.metaGetBuilder().withDesc().build()
        return t.subscribe(set: nil, get: get).thenApply { _ in
            let r = body()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if t.attached, Linia2ChatList.openTopic != t.name { t.leave() }
            }
            return r
        }
    }
    /// Имя открытого сейчас чата (ставит MessageViewController через linia2NoteOpened).
    static var openTopic: String?

    static func markRead(_ t: DefaultComTopic) -> PromisedReply<ServerMessage> {
        let clear: () -> PromisedReply<ServerMessage>? = { isMarkedUnread(t) ? setMeMap(unreadKey, t.name, nil) : nil }
        guard t.unread > 0 else { return clear() ?? PromisedReply(value: ServerMessage()) }
        return withAttached(t) {
            t.noteRead()
            return clear()
        }
    }

    static func markUnread(_ t: DefaultComTopic) -> PromisedReply<ServerMessage> { setMeMap(unreadKey, t.name, .bool(true)) }

    static func clearMarkIfNeeded(_ t: DefaultComTopic) {
        if isMarkedUnread(t) { setMeMap(unreadKey, t.name, nil) }
    }

    static func setPinned(_ name: String, _ pin: Bool) -> PromisedReply<ServerMessage> {
        var a = pinned.filter { $0 != name }
        if pin { a.insert(name, at: 0) }
        return saveTpin(a)
    }

    static func savePinOrder(_ names: [String]) -> PromisedReply<ServerMessage> {
        let old = pinned
        let a = names + old.filter { !names.contains($0) }
        if a == old { return PromisedReply(value: ServerMessage()) }
        return saveTpin(a)
    }

    private static func saveTpin(_ a: [String]) -> PromisedReply<ServerMessage> {
        guard let me = Cache.tinode.getMeTopic() else { return PromisedReply(error: TinodeError.notConnected("нет связи")) }
        var p = PrivateType()
        p["tpin"] = a.isEmpty ? .string(Tinode.kNullValue) : .array(a.map { .string($0) })
        return me.setMeta(desc: MetaSetDesc(pub: nil, priv: p))
    }

    static func setArchived(_ t: DefaultComTopic, _ a: Bool) -> PromisedReply<ServerMessage> {
        t.updateArchived(archived: a)?.thenCatch { _ in nil }   // штатно Tinode; копия — в me.private
        return setMeMap(archKey, t.name, a ? .bool(true) : nil)
    }

    static func deleteForMe(_ t: DefaultComTopic) -> PromisedReply<ServerMessage> { t.delete(hard: true) }

    static func deleteForBoth(_ t: DefaultComTopic) -> PromisedReply<ServerMessage> {
        guard (t.seq ?? 0) > 0 else { return t.delete(hard: true) }
        // своё желаемое право D — уже после подписки (иначе сервер молча удаляет только у себя);
        // выданное собеседником D ставят наши клиенты при открытии чата
        return withAttached(t) {
            let wantD: PromisedReply<ServerMessage> = t.accessMode?.want?.isDeleter ?? false
                ? PromisedReply(value: ServerMessage()) : t.updateMode(update: "+D")
            return wantD.thenApply { _ in t.delMessages(hard: true) }
        }.thenApply { _ in t.delete(hard: true) }
    }

    /// Срок «без звука» истёк — вернуть звук (вызывается при загрузке списка, не чаще раза в 20 с).
    private static var lastSweep = Date.distantPast
    private static var sweeping = Set<String>()
    static func sweepExpiredMutes(_ topics: [DefaultComTopic]) {
        guard enabled, Cache.tinode.isConnected, Date().timeIntervalSince(lastSweep) > 20 else { return }
        lastSweep = Date()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let timed = meMap(muteKey)
        for t in topics where timed[t.name] != nil && !sweeping.contains(t.name) {
            let u = muteUntil(t)
            guard u > 0, u <= now else { continue }
            sweeping.insert(t.name)
            setMute(t, until: -1).thenFinally { DispatchQueue.main.asyncAfter(deadline: .now() + 30) { sweeping.remove(t.name) } }
        }
    }

    /// Значок приложения: см. Linia2Unread.total (без архивных и «без звука»).
    static func updateAppBadge(_ topics: [DefaultComTopic]) { Linia2Unread.updateBadgeSoon() }

    // MARK: - Подписи

    static func untilText(_ ms: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        let cal = Calendar.current
        f.dateFormat = "HH:mm"
        if cal.isDateInToday(d) { return "до " + f.string(from: d) }
        if cal.isDateInTomorrow(d) { return "до завтра, " + f.string(from: d) }
        f.dateFormat = "d MMMM, HH:mm"
        return "до " + f.string(from: d)
    }

    static func muteStatus(_ t: DefaultComTopic) -> String? {
        guard t.isMuted else { return nil }
        let u = muteUntil(t)
        return u > 0 ? "Без звука " + untilText(u) : "Без звука навсегда"
    }

    static let muteOptions: [(String, TimeInterval)] = [("На 1 час", 3600), ("На 8 часов", 8 * 3600), ("На 1 день", 86400), ("На 1 неделю", 7 * 86400), ("Навсегда", 0)]

    // MARK: - Кнопки свайпа (свои, не UIContextualAction)

    // Системные кнопки свайпа в iOS 26 рисуются маленькими кружками с обрезанными подписями, а строка при этом
    // гаснет (баг 1022). Поэтому свайп — свой (L2SwipeHost): строка сдвигается целиком, под ней — одинаковые
    // крупные скруглённые кнопки на всю высоту строки, только значки (подпись — для VoiceOver).

    enum Pill { case mute, unmute, delete, archive, unarchive, read, unread, pin, unpin }

    static func pillInfo(_ p: Pill) -> (title: String, symbol: String, color: UIColor) {
        let orange = UIColor(red: 1, green: 0.62, blue: 0.04, alpha: 1)        // #FF9F0A
        let red = UIColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)           // #FF3B30
        let grey = UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1)       // #8E8E93
        let blue = UIColor(red: 0.04, green: 0.52, blue: 1, alpha: 1)          // #0A84FF
        let green = UIColor(red: 0.169, green: 0.878, blue: 0.498, alpha: 1)   // #2BE07F
        switch p {
        case .mute: return ("Убрать звук", "bell.slash.fill", orange)
        case .unmute: return ("Включить звук", "bell.fill", orange)
        case .delete: return ("Удалить", "trash.fill", red)
        case .archive: return ("В архив", "archivebox.fill", grey)
        case .unarchive: return ("Вернуть", "tray.and.arrow.up.fill", grey)
        case .read: return ("Прочитано", "checkmark.message.fill", blue)
        case .unread: return ("Непрочитано", "message.badge.fill", blue)
        case .pin: return ("Закрепить", "pin.fill", green)
        case .unpin: return ("Открепить", "pin.slash.fill", green)
        }
    }
}

/// Кнопка свайпа: первое в списке — крайняя (у края экрана), выполняется длинным свайпом.
struct L2SwipeItem {
    let pill: Linia2ChatList.Pill
    let run: () -> Void
    init(_ pill: Linia2ChatList.Pill, _ run: @escaping () -> Void) { self.pill = pill; self.run = run }
}

/// Свой свайп строки списка чатов (как в Telegram): строка (contentView) сдвигается и сжимается, кнопки — в открывшейся полосе.
final class L2SwipeHost: NSObject, UIGestureRecognizerDelegate {
    /// leading = true — свайп вправо (кнопки слева). Пустой список — свайпа в эту сторону нет.
    var provider: (_ leading: Bool) -> [L2SwipeItem]

    private weak var cell: UITableViewCell?
    private let pan = UIPanGestureRecognizer()
    private let closeTap = UITapGestureRecognizer()
    private let box = UIView()
    private var items: [L2SwipeItem] = []
    private var buttons: [UIButton] = []
    private var leading = false
    private(set) var offset: CGFloat = 0     // > 0 — строка сдвинута вправо
    private var startOffset: CGFloat = 0
    private var armed = false
    private var animating = false
    private var scrollWatch: NSKeyValueObservation?
    private var scrollY: CGFloat = 0
    private static weak var current: L2SwipeHost?

    static let gap: CGFloat = 6, edge: CGFloat = 8, vpad: CGFloat = 6

    init(cell: UITableViewCell, provider: @escaping (_ leading: Bool) -> [L2SwipeItem]) {
        self.cell = cell
        self.provider = provider
        super.init()
        pan.addTarget(self, action: #selector(onPan(_:)))
        pan.delegate = self
        cell.addGestureRecognizer(pan)
        closeTap.addTarget(self, action: #selector(onCloseTap))
        closeTap.isEnabled = false
        cell.contentView.addGestureRecognizer(closeTap)
        box.clipsToBounds = true
        box.isHidden = true
        box.accessibilityIdentifier = "l2.swipe.box"
        box.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(onCloseTap)))   // мимо кнопок — закрыть
        cell.addSubview(box)
    }

    var isOpen: Bool { offset != 0 }

    // MARK: размеры

    private var width: CGFloat { cell?.bounds.width ?? UIScreen.main.bounds.width }
    private var buttonWidth: CGFloat { width < 350 ? 64 : 70 }
    private var edgeInset: CGFloat {
        guard let c = cell else { return Self.edge }
        return Self.edge + (leading ? c.safeAreaInsets.left : c.safeAreaInsets.right)
    }
    /// Ширина открытой полосы: отступ от края + кнопки + промежутки + промежуток до строки.
    private var openWidth: CGFloat {
        let n = CGFloat(items.count)
        return edgeInset + n * buttonWidth + max(0, n - 1) * Self.gap + Self.gap
    }
    /// Насколько можно увести строку за левый край (до начала имени, 12 pt отступ).
    private var avatarSlide: CGFloat {
        guard let t = (cell as? ChatListViewCell)?.title, let cv = cell?.contentView else { return 0 }
        return max(0, t.convert(t.bounds, to: cv).minX - 12)
    }
    private var fullWidth: CGFloat { min(width - 20, max(openWidth + 50, width * 0.6)) }

    // MARK: жесты

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan, let c = cell, !animating else { return g !== pan }
        let v = pan.velocity(in: c)
        guard abs(v.x) > abs(v.y) * 1.2 else { return false }
        if isOpen { return true }
        if (c.superview as? UITableView)?.isEditing == true { return false }
        let lead = v.x > 0
        let list = provider(lead)
        guard !list.isEmpty else { return false }
        prepare(lead, list)
        return true
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if g === closeTap { return isOpen }
        return true
    }

    private func prepare(_ lead: Bool, _ list: [L2SwipeItem]) {
        if let cur = Self.current, cur !== self { cur.close(animated: true) }
        leading = lead
        items = list
        buttons.forEach { $0.removeFromSuperview() }
        let tr = cell?.traitCollection
        let size = min(30, UIFontMetrics(forTextStyle: .title2).scaledValue(for: 24, compatibleWith: tr))
        buttons = list.enumerated().map { (i, it) -> UIButton in
            let info = Linia2ChatList.pillInfo(it.pill)
            let b = UIButton(type: .custom)
            b.backgroundColor = info.color
            b.layer.cornerRadius = 16
            b.layer.cornerCurve = .continuous
            b.clipsToBounds = true
            b.setImage(UIImage(systemName: info.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal), for: .normal)
            b.accessibilityLabel = info.title
            b.accessibilityIdentifier = "l2.swipe.\(it.pill)"
            b.tag = i
            b.addTarget(self, action: #selector(onButton(_:)), for: .touchUpInside)
            return b
        }
        // крайняя — сверху (остальные выезжают из-под неё)
        for b in buttons.reversed() { box.addSubview(b) }
        box.backgroundColor = cell?.backgroundColor ?? L2.background
        cell?.bringSubviewToFront(box)
        box.isHidden = false
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        guard let c = cell else { return }
        switch g.state {
        case .began:
            startOffset = offset
            Self.current = self
        case .changed:
            var o = startOffset + g.translation(in: c).x
            o = leading ? max(0, o) : min(0, o)
            let lim = width - 8
            if abs(o) > lim { o = (o > 0 ? 1 : -1) * (lim + (abs(o) - lim) * 0.2) }
            let wasArmed = armed
            armed = abs(o) >= fullWidth
            if armed != wasArmed { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
            if armed != wasArmed {
                UIView.animate(withDuration: 0.18) { self.setOffset(o) }
            } else {
                setOffset(o)
            }
        case .ended, .cancelled, .failed:
            let v = g.velocity(in: c).x * (leading ? 1 : -1)
            let r = abs(offset)
            if g.state == .ended, armed {
                performFull()
            } else if g.state == .ended, v > 350 || (r > openWidth / 2 && v > -350) {
                open()
            } else {
                close(animated: true)
            }
        default: break
        }
    }

    @objc private func onCloseTap() { close(animated: true) }

    @objc private func onButton(_ b: UIButton) {
        guard b.tag < items.count else { return }
        let run = items[b.tag].run
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        close(animated: true)
        run()
    }

    private func performFull() {
        guard let run = items.first?.run else { close(animated: true); return }
        UIView.animate(withDuration: 0.15, animations: { self.setOffset((self.leading ? 1 : -1) * max(abs(self.offset), self.fullWidth)) }) { _ in
            self.close(animated: true)
            run()
        }
    }

    private func open() {
        animating = true
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.4, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.setOffset((self.leading ? 1 : -1) * self.openWidth)
        } completion: { _ in self.animating = false }
        closeTap.isEnabled = true
        watchScroll()
        Self.current = self
        UIAccessibility.post(notification: .layoutChanged, argument: buttons.first)
    }

    func close(animated: Bool) {
        closeTap.isEnabled = false
        armed = false
        scrollWatch = nil
        if Self.current === self { Self.current = nil }
        guard offset != 0 || !box.isHidden else { return }
        let finish = {
            guard self.offset == 0 else { return }
            self.box.isHidden = true
            self.buttons.forEach { $0.removeFromSuperview() }
            self.buttons = []
        }
        if animated {
            animating = true
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                self.setOffset(0)
            } completion: { _ in self.animating = false; finish() }
        } else {
            setOffset(0)
            finish()
        }
    }

    /// Закрыть открытую строку (уход с экрана, прокрутка).
    static func closeCurrent() { current?.close(animated: false) }

    private func watchScroll() {
        guard let tv = cell?.superview as? UITableView ?? cell?.superview?.superview as? UITableView else { return }
        scrollY = tv.contentOffset.y
        scrollWatch = tv.observe(\.contentOffset, options: [.new]) { [weak self] tv, _ in
            DispatchQueue.main.async {
                guard let self = self, self.isOpen, abs(tv.contentOffset.y - self.scrollY) > 4 else { return }
                self.close(animated: true)
            }
        }
    }

    // MARK: раскладка

    /// Вызывается из layoutSubviews ячейки (после super): сдвиг строки и кнопки.
    func relayout() { setOffset(offset) }

    private func setOffset(_ o: CGFloat) {
        guard let c = cell else { return }
        offset = o
        let r = abs(o), h = c.bounds.height, w = c.bounds.width
        // строка сдвигается и сжимается, а не уезжает за край (имя обрезается «…» за 12 pt до кнопок/края экрана —
        // ChatListViewCell: имя ≤ край − 72): свайп вправо — аватар и имя видны, время уходит за правый край;
        // свайп влево — за край уходит только аватар, имя прижимается к левому краю, время — под кнопками.
        let slide = leading ? 0 : min(r, avatarSlide)
        let hide: CGFloat = r > 0 ? min(r, 60) : 0
        var f = c.contentView.frame
        f.origin.x = leading ? r : -slide
        f.size.width = max(180, w - r + slide + hide)   // не меньше аватара + имени + времени (иначе конфликт ограничений)
        if c.contentView.frame != f {
            c.contentView.frame = f
            c.contentView.layoutIfNeeded()
        }
        box.frame = leading ? CGRect(x: 0, y: 0, width: r, height: h) : CGRect(x: w - r, y: 0, width: r, height: h)
        guard !buttons.isEmpty else { return }
        let bw = buttonWidth, ow = openWidth, e = edgeInset
        let s = min(1, r / ow)
        let extra = max(0, r - ow)
        let bh = max(40, h - 2 * Self.vpad)
        for (i, b) in buttons.enumerated() {
            // расстояние от края экрана до кнопки (в открытом состоянии) × доля открытия
            var d = (e + CGFloat(i) * (bw + Self.gap)) * s
            var bwi = bw
            if armed {
                // длинный свайп: крайняя кнопка — на всю полосу, остальные прячутся под ней
                if i == 0 { bwi = r - e - Self.gap } else { d = e; bwi = bw }
                b.alpha = i == 0 ? 1 : 0
            } else {
                b.alpha = 1
                if i == 0 { bwi = bw + extra }
                else { d += extra }
            }
            let x = leading ? d : r - d - bwi
            b.frame = CGRect(x: x, y: (h - bh) / 2, width: max(0, bwi), height: bh)
        }
    }

    /// Те же действия для VoiceOver (свайпа нет).
    func accessibilityActions() -> [UIAccessibilityCustomAction] {
        (provider(false) + provider(true)).map { it in
            UIAccessibilityCustomAction(name: Linia2ChatList.pillInfo(it.pill).title) { _ in it.run(); return true }
        }
    }
}

// MARK: - Окна «Убрать звук» и «Удалить»

extension UIViewController {
    func linia2MuteSheet(_ t: DefaultComTopic, from source: UIView?) {
        let ac = UIAlertController(title: "Убрать звук", message: t.pub?.fn, preferredStyle: .actionSheet)
        for (title, secs) in Linia2ChatList.muteOptions {
            ac.addAction(UIAlertAction(title: title, style: .default) { _ in
                let until = secs > 0 ? Int64((Date().timeIntervalSince1970 + secs) * 1000) : 0
                Linia2ChatList.setMute(t, until: until).thenCatch(UiUtils.ToastFailureHandler)
            })
        }
        ac.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        linia2PresentSheet(ac, from: source)
    }

    func linia2DeleteSheet(_ t: DefaultComTopic, from source: UIView?, onDone: (() -> Void)? = nil) {
        let name = t.pub?.fn ?? "собеседником"
        let p2p = t.isP2PType, grp = t.isGrpType, owner = grp && t.isOwner
        let ac = UIAlertController(title: grp ? "Удалить группу «\(name)»?" : "Удалить чат с \(name)?",
                                   message: p2p ? "«У меня» — чат исчезнет только у вас. «У обоих» — переписка удалится и у собеседника."
                                       : owner ? "«У всех» — группа будет удалена для всех участников." : "Вы выйдете из группы, переписка исчезнет у вас.",
                                   preferredStyle: .actionSheet)
        ac.addAction(UIAlertAction(title: grp && !owner ? "Выйти и удалить" : "Удалить у меня", style: .destructive) { _ in
            Linia2ChatList.deleteForMe(t).then(onSuccess: { _ in DispatchQueue.main.async { onDone?() }; return nil }, onFailure: UiUtils.ToastFailureHandler)
        })
        if p2p {
            ac.addAction(UIAlertAction(title: "Удалить у обоих", style: .destructive) { _ in
                Linia2ChatList.deleteForBoth(t).then(onSuccess: { _ in DispatchQueue.main.async { onDone?() }; return nil }, onFailure: { err in
                    // нет права D у собеседника — удаляем у себя
                    UiUtils.showToast(message: "У собеседника удалить нельзя — удалено у вас")
                    Linia2ChatList.deleteForMe(t).thenFinally { DispatchQueue.main.async { onDone?() } }
                    return nil
                })
            })
        }
        if owner {
            ac.addAction(UIAlertAction(title: "Удалить у всех", style: .destructive) { _ in
                Linia2ChatList.deleteForMe(t).then(onSuccess: { _ in DispatchQueue.main.async { onDone?() }; return nil }, onFailure: UiUtils.ToastFailureHandler)
            })
        }
        ac.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        linia2PresentSheet(ac, from: source)
    }

    private func linia2PresentSheet(_ ac: UIAlertController, from source: UIView?) {
        if let pop = ac.popoverPresentationController {   // iPad / Mac
            let v = source ?? view!
            pop.sourceView = v
            pop.sourceRect = v.bounds
        }
        present(ac, animated: true)
    }
}

// MARK: - Строка «Архив» над списком (имена архивных чатов через запятую, серый счётчик)
//  LINIA2 (next30, features.archiveRowTG): как в Telegram — по умолчанию свёрнута, раскрывается потягиванием списка вниз,
//  прячется прокруткой/смахиванием вверх и свайпом влево → «Скрыть» (Linia2ChatListController, «Архив как в Telegram»).

final class L2ArchiveRow: UIView {
    /// Нажатие на строку — открыть архив; «Скрыть» (свайп влево) — свернуть строку.
    var onOpen: (() -> Void)?
    var onHide: (() -> Void)?
    /// Свайп «Скрыть» доступен (только в режиме как в Telegram).
    var hideEnabled = false { didSet { content.accessibilityCustomActions = hideEnabled ? [hideAction] : nil } }

    private let content = UIControl()
    private let hideButton = UIButton(type: .custom)
    private let icon = UIImageView()
    private let title = UILabel()
    private let names = UILabel()
    private let count = UILabel()
    private let pan = UIPanGestureRecognizer()
    private var slide: CGFloat = 0
    private var startSlide: CGFloat = 0
    private var armed = false
    private static let buttonWidth: CGFloat = 76
    private lazy var hideAction = UIAccessibilityCustomAction(name: "Скрыть") { [weak self] _ in self?.onHide?(); return true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        accessibilityIdentifier = "l2.chats.archiveRow"
        content.accessibilityIdentifier = "l2.chats.archive"
        content.isAccessibilityElement = true
        content.accessibilityTraits = .button
        content.backgroundColor = L2.background
        content.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            if self.slide != 0 { self.closeSwipe(animated: true) } else { self.onOpen?() }
        }, for: .touchUpInside)
        // «Скрыть» — под строкой справа (свайп влево), как в Telegram
        let grey = UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1)
        hideButton.backgroundColor = grey
        hideButton.layer.cornerRadius = 16
        hideButton.layer.cornerCurve = .continuous
        hideButton.setImage(UIImage(systemName: "eye.slash.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))?
            .withTintColor(.white, renderingMode: .alwaysOriginal), for: .normal)
        hideButton.accessibilityLabel = "Скрыть"
        hideButton.accessibilityIdentifier = "l2.chats.archive.hide"
        hideButton.isHidden = true
        hideButton.addAction(UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            self?.closeSwipe(animated: false)
            self?.onHide?()
        }, for: .touchUpInside)
        hideButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hideButton)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        icon.image = L2.symbol("archivebox.fill", 22, .semibold)
        icon.tintColor = .white
        icon.contentMode = .center
        icon.backgroundColor = grey
        icon.layer.cornerRadius = 28
        icon.clipsToBounds = true
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 56), icon.heightAnchor.constraint(equalToConstant: 56)])
        title.text = "Архив"
        title.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: L2.font(18, .semibold), maximumPointSize: 26)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = L2.textPrimary
        names.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: L2.font(15), maximumPointSize: 22)
        names.adjustsFontForContentSizeCategory = true
        names.textColor = L2.textSecondary
        names.lineBreakMode = .byTruncatingTail
        count.font = L2.font(13, .bold)
        count.textColor = .white
        count.backgroundColor = grey
        count.textAlignment = .center
        count.layer.cornerRadius = 11
        count.clipsToBounds = true
        count.translatesAutoresizingMaskIntoConstraints = false
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([count.heightAnchor.constraint(equalToConstant: 22), count.widthAnchor.constraint(greaterThanOrEqualToConstant: 22)])
        let texts = UIStackView(arrangedSubviews: [title, names])
        texts.axis = .vertical
        texts.spacing = 2
        let row = UIStackView(arrangedSubviews: [icon, texts, count])
        row.spacing = 14
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(row)
        let h = heightAnchor.constraint(equalToConstant: 72)
        h.priority = .defaultHigh
        NSLayoutConstraint.activate([
            h,
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            row.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: 4),
            row.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            hideButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            hideButton.widthAnchor.constraint(equalToConstant: Self.buttonWidth),
            hideButton.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            hideButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        pan.addTarget(self, action: #selector(onPan(_:)))
        addGestureRecognizer(pan)   // начать ли — UIView.gestureRecognizerShouldBegin (ниже)
    }

    required init?(coder: NSCoder) { return nil }

    func update(_ archived: [DefaultComTopic]) {
        let list = archived.sorted { ($0.touched ?? .distantPast) > ($1.touched ?? .distantPast) }
        names.text = list.map { linia2NameWithoutLeadingEmoji($0.pub?.fn ?? "Без названия") }.joined(separator: ", ")
        let n = list.filter { Linia2ChatList.hasUnread($0) }.count
        count.text = n > 0 ? (n > 99 ? "99+" : " \(n) ") : nil
        count.isHidden = n == 0
        content.accessibilityLabel = "Архив: " + (names.text ?? "") + ", чатов \(list.count)" + (n > 0 ? ", непрочитанных чатов \(n)" : "")
    }

    // MARK: свайп влево — «Скрыть»

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan else { return super.gestureRecognizerShouldBegin(g) }
        let v = pan.velocity(in: self)
        return hideEnabled && abs(v.x) > abs(v.y) * 1.2 && (v.x < 0 || slide != 0)
    }

    private var fullWidth: CGFloat { max(Self.buttonWidth + 60, bounds.width * 0.6) }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            startSlide = slide
            hideButton.isHidden = false
        case .changed:
            let s = min(0, startSlide + g.translation(in: self).x)
            let was = armed
            armed = -s >= fullWidth
            if armed != was { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
            setSlide(s)
        case .ended, .cancelled, .failed:
            let v = g.velocity(in: self).x
            if g.state == .ended, armed {
                closeSwipe(animated: false)
                onHide?()
            } else if g.state == .ended, v < -350 || (-slide > Self.buttonWidth / 2 && v < 350) {
                UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                    self.setSlide(-(Self.buttonWidth + 8))
                }
            } else {
                closeSwipe(animated: true)
            }
        default: break
        }
    }

    private func setSlide(_ s: CGFloat) {
        slide = s
        content.transform = CGAffineTransform(translationX: s, y: 0)
    }

    func closeSwipe(animated: Bool) {
        armed = false
        guard slide != 0 else { hideButton.isHidden = true; return }
        let done = { (_: Bool) in if self.slide == 0 { self.hideButton.isHidden = true } }
        if animated {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .curveEaseOut], animations: { self.setSlide(0) }, completion: done)
        } else {
            setSlide(0)
            done(true)
        }
    }
}

// MARK: - LINIA2_UNREAD (владелец 30.11): новые чаты и непрочитанные без перезапуска — то же, что L2_UNREAD в вебе.
//  • Значок приложения = сумма непрочитанных по списку без архивных (private.arch / me.private «linia2-arch») и «без звука»
//    (нет P в want); отметка «Непрочитано» без новых — +1 (как в Telegram).
//  • Возврат из фона и раз в минуту: ping канала (нет ответа 5 с — переподключение; после входа — снова me с ims)
//    и {get me sub ims} (ims = последнее известное).
//  • Разделитель «Новые сообщения» в чате — MessageViewController (linia2UnreadSepSeq).
//  Выключатель: app-config features.unreadSync=false (значок и синхронизация — как раньше, без проверки канала).
enum Linia2Unread {
    static var enabled: Bool { Linia2Config.shared.feature("unreadSync") }

    static func total() -> Int {
        guard let topics = Cache.tinode.getTopics() else { return 0 }
        let marks = Linia2ChatList.meMap(Linia2ChatList.unreadKey)
        return topics.reduce(into: 0) { n, t in
            guard t.topicType.matches(TopicType.user), t.isReader, t.isJoiner, !t.isMuted, !t.deleted,
                  !Linia2ChatList.isArchived(t), Linia2Horizon.isVisible(t) else { return }
            n += t.unread > 0 ? t.unread : (marks[t.name]?.asBool() == true ? 1 : 0)
        }
    }

    private static var badgeScheduled = false
    /// Пересчитать значок (не чаще раза в 0,3 с; главный поток).
    static func updateBadgeSoon() {
        DispatchQueue.main.async {
            guard !badgeScheduled else { return }
            badgeScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                badgeScheduled = false
                let n = total()
                if UIApplication.shared.applicationIconBadgeNumber != n { UIApplication.shared.applicationIconBadgeNumber = n }
            }
        }
    }

    private static var idleTimer: Timer?
    /// Досинхронизация me после фона/переподключения; «мёртвый» канал — переподключение.
    /// Пока приложение активно — раз в минуту: чаты «без звука» (без P сервер не шлёт {pres msg}) тоже обновляются.
    static func syncMe(_ why: String) {
        DispatchQueue.main.async {
            if idleTimer == nil, enabled {
                idleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
                    if UIApplication.shared.applicationState == .active { syncMe("idle") }
                }
            }
            let tinode = Cache.tinode
            guard tinode.myUid != nil else { return }
            // Канал «открыт», а сокет умер во сне — ping транспорта (5 с) и переподключение только при отсутствии ответа;
            // соединения нет — подключиться сразу (Tinode.linia2NetworkChanged, тот же путь, что при смене сети).
            if enabled { DispatchQueue.global(qos: .utility).async { tinode.linia2NetworkChanged(pingTimeout: 5) } }
            guard tinode.isConnectionAuthenticated, let me = tinode.getMeTopic(), me.attached else { return }
            me.getMeta(query: me.metaGetBuilder().withSub().withDesc().build()).then(
                onSuccess: { _ in updateBadgeSoon(); return nil },
                onFailure: { _ in nil })
        }
    }
}
