//
//  Linia2ChatListActions.swift
//  Линия 2.0: список чатов как в Telegram (владелец 29.11) — то же, что L2_CHATLIST в вебе.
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

    /// Значок приложения: непрочитанные без архива (сервер в push считает и архивные — см. отчёт).
    static func updateAppBadge(_ topics: [DefaultComTopic]) {
        let n = topics.reduce(0) { $0 + (isArchived($1) ? 0 : $1.unread) }
        if UIApplication.shared.applicationIconBadgeNumber != n { UIApplication.shared.applicationIconBadgeNumber = n }
    }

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

    // MARK: - «Пилюли» для свайпа (иконка + подпись в скруглённом прямоугольнике)

    enum Pill { case mute, unmute, delete, archive, unarchive, read, unread, pin, unpin }

    static func pillInfo(_ p: Pill) -> (title: String, symbol: String, color: UIColor) {
        switch p {
        case .mute: return ("Убрать звук", "bell.slash.fill", UIColor(red: 1, green: 0.62, blue: 0.04, alpha: 1))
        case .unmute: return ("Включить звук", "bell.fill", UIColor(red: 1, green: 0.62, blue: 0.04, alpha: 1))
        case .delete: return ("Удалить", "trash.fill", UIColor(red: 1, green: 0.27, blue: 0.23, alpha: 1))
        case .archive: return ("В архив", "archivebox.fill", UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1))
        case .unarchive: return ("Вернуть", "tray.and.arrow.up.fill", UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1))
        case .read: return ("Прочитано", "checkmark.message.fill", UIColor(red: 0.04, green: 0.52, blue: 1, alpha: 1))
        case .unread: return ("Непрочитано", "message.badge.fill", UIColor(red: 0.04, green: 0.52, blue: 1, alpha: 1))
        case .pin: return ("Закрепить", "pin.fill", UIColor(red: 0.19, green: 0.72, blue: 0.35, alpha: 1))
        case .unpin: return ("Открепить", "pin.slash.fill", UIColor(red: 0.19, green: 0.72, blue: 0.35, alpha: 1))
        }
    }

    private static var pillCache: [String: UIImage] = [:]
    static func pillImage(_ p: Pill, height: CGFloat, traits: UITraitCollection) -> UIImage {
        let info = pillInfo(p)
        let font = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits).withSize(
            min(15, max(11, UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traits).pointSize)))
        let key = "\(p)|\(Int(height))|\(font.pointSize)"
        if let im = pillCache[key] { return im }
        let w: CGFloat = max(68, ceil((info.title as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold)]).width) + 14)
        let size = CGSize(width: w, height: max(44, height - 10))
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = UIScreen.main.scale
        let im = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            info.color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 16).fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: UIColor.white]
            let ts = (info.title as NSString).size(withAttributes: attrs)
            let sym = UIImage(systemName: info.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            let ss = sym?.size ?? .zero
            let total = ss.height + 5 + ts.height
            let y0 = (size.height - total) / 2
            sym?.draw(in: CGRect(x: (size.width - ss.width) / 2, y: y0, width: ss.width, height: ss.height))
            (info.title as NSString).draw(at: CGPoint(x: (size.width - ts.width) / 2, y: y0 + ss.height + 5), withAttributes: attrs)
        }.withRenderingMode(.alwaysOriginal)
        im.accessibilityLabel = info.title
        pillCache[key] = im
        return im
    }

    static func contextual(_ p: Pill, height: CGFloat, traits: UITraitCollection, background: UIColor, run: @escaping () -> Void) -> UIContextualAction {
        let info = pillInfo(p)
        let a = UIContextualAction(style: .normal, title: nil) { _, _, done in
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            run()
            done(true)
        }
        a.image = pillImage(p, height: height, traits: traits)
        a.backgroundColor = background
        a.accessibilityLabel = info.title
        return a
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

final class L2ArchiveRow: UIControl {
    private let icon = UIImageView()
    private let title = UILabel()
    private let names = UILabel()
    private let count = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "l2.chats.archive"
        isAccessibilityElement = true
        accessibilityTraits = .button
        icon.image = L2.symbol("archivebox.fill", 22, .semibold)
        icon.tintColor = .white
        icon.contentMode = .center
        icon.backgroundColor = UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1)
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
        count.backgroundColor = UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1)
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
        addSubview(row)
        let h = heightAnchor.constraint(equalToConstant: 72)
        h.priority = .defaultHigh
        NSLayoutConstraint.activate([
            h,
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 4),
            row.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -4),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { return nil }

    func update(_ archived: [DefaultComTopic]) {
        let list = archived.sorted { ($0.touched ?? .distantPast) > ($1.touched ?? .distantPast) }
        names.text = list.map { linia2NameWithoutLeadingEmoji($0.pub?.fn ?? "Без названия") }.joined(separator: ", ")
        let n = list.filter { Linia2ChatList.hasUnread($0) }.count
        count.text = n > 0 ? (n > 99 ? "99+" : " \(n) ") : nil
        count.isHidden = n == 0
        accessibilityLabel = "Архив: " + (names.text ?? "") + (n > 0 ? ", непрочитанных чатов \(n)" : "")
    }
}
