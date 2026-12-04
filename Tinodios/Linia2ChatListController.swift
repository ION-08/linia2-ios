//
//  Linia2ChatListController.swift
//  Линия 2.0: список чатов как в Telegram — diffable data source (стабильные id = имя топика), свайпы «пилюлями»,
//  меню по долгому нажатию, строка «Архив» сверху, закреплённые сверху с порядком перетаскиванием.
//  Данные и действия — Linia2ChatListActions.swift (те же ключи, что в вебе L2_CHATLIST).
//

import UIKit
import TinodeSDK
import TinodiosDB

/// Источник данных списка: строки — имена топиков; перемещать можно только закреплённые (режим «Изменить порядок»).
final class L2ChatListDataSource: UITableViewDiffableDataSource<Int, String> {
    weak var owner: ChatListViewController?

    override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        guard let o = owner, o.linia2Sorting, let name = itemIdentifier(for: indexPath) else { return false }
        return Linia2ChatList.isPinned(name)
    }

    override func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard let o = owner else { return }
        var names = snapshot().itemIdentifiers
        guard sourceIndexPath.row < names.count, destinationIndexPath.row < names.count else { return }
        let n = names.remove(at: sourceIndexPath.row)
        names.insert(n, at: destinationIndexPath.row)
        o.linia2MovedPinned(names)
    }
}

/// LINIA2 (next30): «Архив» как в Telegram (features.archiveRowTG). Раскрыта ли строка — на сеанс (при запуске свёрнута).
enum L2ArchiveTG {
    static var revealed = false
    static var on: Bool { Linia2Config.shared.feature("archiveRowTG", default: true) }
    /// Насколько потянуть список за верх, чтобы раскрыть (≈ высота строки 72 без отступов).
    static let pullThreshold: CGFloat = 64
}

extension ChatListViewController {
    // MARK: - Данные

    func linia2SetupDataSource() {
        let ds = L2ChatListDataSource(tableView: tableView) { [weak self] tv, ip, name in
            let cell = tv.dequeueReusableCell(withIdentifier: "ChatListViewCell", for: ip) as! ChatListViewCell
            if let t = self?.topics.first(where: { $0.name == name }) ?? self?.linia2All.first(where: { $0.name == name }) {
                cell.fillFromTopic(topic: t)
                cell.accessibilityIdentifier = "l2.chats.row." + linia2NameWithoutLeadingEmoji(t.pub?.fn ?? name)
            }
            self?.linia2InstallSwipe(cell, name)
            return cell
        }
        ds.owner = self
        ds.defaultRowAnimation = .fade
        linia2DataSource = ds
        tableView.dataSource = ds
    }

    /// Что видно в строке — изменилось ⇒ ячейку перенастроить (reconfigure, без перерисовки всего списка).
    private func linia2Signature(_ t: DefaultComTopic) -> String {
        "\(t.pub?.fn ?? "")|\(t.unread)|\(t.touched?.timeIntervalSince1970 ?? 0)|\(t.isMuted)|\(Linia2ChatList.isMarkedUnread(t))|" +
        "\(Linia2ChatList.isPinned(t.name))|\(t.online)|\(t.seq ?? 0)|\(t.read ?? 0)|\(t.recv ?? 0)|\(t.isJoiner)|\(t.deleted)|\((t.latestMessage as? StoredMessage)?.seqId ?? 0)"
    }

    func linia2Apply(animated: Bool? = nil) {
        guard let ds = linia2DataSource else { tableView.reloadData(); return }
        var seen = Set<String>()
        topics = Linia2ChatList.sorted(linia2Filtered(linia2All)).filter { seen.insert($0.name).inserted }
        rowIndex = Dictionary(topics.enumerated().map { ($0.element.name, $0.offset) }, uniquingKeysWith: { a, _ in a })
        let old = Set(ds.snapshot().itemIdentifiers)
        var sigs: [String: String] = [:]
        var changed: [String] = []
        for t in topics {
            let s = linia2Signature(t)
            sigs[t.name] = s
            if old.contains(t.name), linia2Signatures[t.name] != s { changed.append(t.name) }
        }
        linia2Signatures = sigs
        var snap = NSDiffableDataSourceSnapshot<Int, String>()
        snap.appendSections([0])
        snap.appendItems(topics.map { $0.name }, toSection: 0)
        if !changed.isEmpty { snap.reconfigureItems(changed) }
        let anim = animated ?? (view.window != nil && !old.isEmpty && !linia2Sorting)
        ds.apply(snap, animatingDifferences: anim)
        toggleNoChatsNote(on: topics.isEmpty)
    }

    func linia2Reconfigure(_ names: [String]) {
        guard let ds = linia2DataSource else { return }
        var snap = ds.snapshot()
        let have = Set(snap.itemIdentifiers)
        let list = names.filter { have.contains($0) }
        guard !list.isEmpty else { return }
        for n in list { if let t = topics.first(where: { $0.name == n }) { linia2Signatures[n] = linia2Signature(t) } }
        snap.reconfigureItems(list)
        ds.apply(snap, animatingDifferences: false)
    }

    private func linia2Topic(at ip: IndexPath) -> DefaultComTopic? {
        guard let name = linia2DataSource?.itemIdentifier(for: ip) else { return nil }
        return topics.first { $0.name == name }
    }

    private func linia2Reload() {
        DispatchQueue.main.async { [weak self] in self?.interactor?.loadAndPresentTopics() }
    }

    private func linia2Done(_ p: PromisedReply<ServerMessage>?) {
        p?.then(onSuccess: { [weak self] _ in self?.linia2Reload(); return nil }, onFailure: UiUtils.ToastFailureHandler)
    }

    // MARK: - Строка «Архив»

    func linia2UpdateArchiveRow() {
        let arch = (archivedTopics ?? []).filter { $0.isJoiner }
        let show = Linia2ChatList.enabled && !arch.isEmpty && linia2FilterIndex == 0 && !linia2Sorting   // при наборе в поиске шапку не пересобираем (клавиатура)
        if arch.isEmpty, archivedTopics != nil { L2ArchiveTG.revealed = false }   // архив опустел — следующий раз снова свёрнута
        if show {
            if linia2ArchiveRow == nil {
                let r = L2ArchiveRow()
                r.onOpen = { [weak self] in self?.performSegue(withIdentifier: "Chats2Archive", sender: nil) }
                r.onHide = { [weak self] in self?.linia2SetArchiveRevealed(false, animated: true) }
                linia2ArchiveRow = r
            }
            linia2ArchiveRow?.hideEnabled = L2ArchiveTG.on
            linia2ArchiveRow?.update(arch)
        }
        if show != linia2ArchiveShown {
            linia2ArchiveShown = show
            linia2InstallHeader()
        }
    }

    // MARK: - «Архив» как в Telegram (features.archiveRowTG, по умолчанию вкл.)
    //  Строка свёрнута; потянуть список вниз за верх (≥ высоты строки) — раскрывается и остаётся; прокрутка вверх мимо неё
    //  или смахивание вверх, свайп влево → «Скрыть» — снова свёрнута. Состояние — на сеанс (при запуске свёрнута).
    //  Выключено с сервера — строка видна всегда (как до next30).

    /// Видимая верхняя граница содержимого (под строкой состояния).
    private var linia2VisibleTop: CGFloat { tableView.contentOffset.y + tableView.adjustedContentInset.top }

    func linia2SetArchiveRevealed(_ on: Bool, animated: Bool) {
        L2ArchiveTG.revealed = on
        linia2ArchivePullArmed = false
        guard L2ArchiveTG.on, linia2ArchiveShown, let r = linia2ArchiveRow, let h = linia2Header, r.superview != nil, r.isHidden == on else { return }
        r.closeSwipe(animated: false)
        let tv = tableView!
        if !on, r.convert(r.bounds, to: tv).maxY <= linia2VisibleTop + 0.5 {
            // строка уже за верхним краем — свернуть, сдвинув смещение на ту же высоту (видимое не прыгает)
            let oldH = h.frame.height
            r.isHidden = true
            h.refit(in: tv)
            let dy = oldH - h.frame.height
            tv.contentOffset.y = max(-tv.adjustedContentInset.top, tv.contentOffset.y - dy)
            return
        }
        guard animated, view.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            r.isHidden = !on
            h.refit(in: tv)
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
            return
        }
        // Скрытие/показ в UIStackView — вне блока анимации (в блоке стек применяет его позже замера высоты шапки:
        // шапка выходила ниже нужного и строка сжималась — прогон 3: 38–50 pt вместо 72); после анимации — контрольный пересчёт.
        let collapse = {
            r.isHidden = !on
            let target = h.systemLayoutSizeFitting(CGSize(width: h.bounds.width, height: UIView.layoutFittingCompressedSize.height),
                                                   withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
            UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.92, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                h.frame.size.height = target
                h.layoutIfNeeded()
                tv.tableHeaderView = h
                tv.layoutIfNeeded()
                if on { r.alpha = 1 }
            } completion: { _ in
                r.alpha = 1
                h.refit(in: tv)   // контрольный пересчёт после раскладки стека (та же высота — без изменений на экране)
                UIAccessibility.post(notification: .layoutChanged, argument: nil)
            }
        }
        if on {
            r.alpha = 0
            collapse()
        } else {
            UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState]) { r.alpha = 0 } completion: { _ in
                guard !L2ArchiveTG.revealed, r.superview != nil, !r.isHidden else { r.alpha = 1; return }
                collapse()
            }
        }
    }

    /// Как в Telegram: строка раскрывается уже во время потягивания, как только пройден порог (и при отпускании — запасной путь).
    func linia2ArchiveDidScroll(_ sv: UIScrollView) {
        if sv.isDragging { linia2ArchiveMaxPull = max(linia2ArchiveMaxPull, -linia2VisibleTop) }
        guard L2ArchiveTG.on, linia2ArchiveShown, !L2ArchiveTG.revealed, sv.isDragging else { linia2ArchivePullArmed = false; return }
        linia2ArchivePullArmed = -linia2VisibleTop >= L2ArchiveTG.pullThreshold
        if linia2ArchivePullArmed {
            linia2SetArchiveRevealed(true, animated: true)
            linia2ArchiveProbe("pull")
        }
    }

    /// Автотест (-l2-uitest): состояние строки «Архив» — в accessibilityValue таблицы (в сообщении о падении теста).
    func linia2ArchiveProbe(_ ev: String) {
        guard Linia2TestHook.enabled else { return }
        tableView.accessibilityValue = "arch on=\(L2ArchiveTG.on) shown=\(linia2ArchiveShown) rev=\(L2ArchiveTG.revealed) " +
            "hidden=\(linia2ArchiveRow?.isHidden ?? true) inHdr=\(linia2ArchiveRow?.superview != nil) maxPull=\(Int(linia2ArchiveMaxPull)) " +
            "top=\(Int(linia2VisibleTop)) bounce=\(tableView.alwaysBounceVertical) ev=\(ev)"
    }

    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        linia2ArchiveMaxPull = 0
        guard L2ArchiveTG.on, let r = linia2ArchiveRow, linia2ArchiveShown, !r.isHidden else { linia2ArchiveDragFromVisible = false; return }
        linia2ArchiveDragFromVisible = r.convert(r.bounds, to: scrollView).maxY > linia2VisibleTop + 1
    }

    override func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        defer { linia2ArchiveProbe("end") }
        guard L2ArchiveTG.on, linia2ArchiveShown, let r = linia2ArchiveRow else { return }
        if !L2ArchiveTG.revealed || r.isHidden {
            if -linia2VisibleTop >= L2ArchiveTG.pullThreshold { linia2SetArchiveRevealed(true, animated: true) }
            return
        }
        // смахнули вверх, начав с видимой строкой: остановится, не уведя её за край, — свернуть сразу;
        // уведёт за край — свернётся по окончании прокрутки (без сдвига видимого)
        guard linia2ArchiveDragFromVisible, scrollView.panGestureRecognizer.translation(in: scrollView).y < -40 else { return }
        let landTop = targetContentOffset.pointee.y + scrollView.adjustedContentInset.top
        if landTop < r.convert(r.bounds, to: scrollView).maxY { linia2SetArchiveRevealed(false, animated: true) }
    }

    override func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { linia2ArchiveScrollEnded() }
    }

    override func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { linia2ArchiveScrollEnded() }

    override func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { linia2ArchiveScrollEnded() }

    override func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { linia2ArchiveScrollEnded() }

    /// Прокрутка закончилась, строка раскрыта, но уехала за верхний край — свернуть (как в Telegram).
    private func linia2ArchiveScrollEnded() {
        guard L2ArchiveTG.on, L2ArchiveTG.revealed, linia2ArchiveShown, let r = linia2ArchiveRow, !r.isHidden,
              !tableView.isDragging, !tableView.isDecelerating else { return }
        if r.convert(r.bounds, to: tableView).maxY <= linia2VisibleTop + 0.5 { linia2SetArchiveRevealed(false, animated: false) }
    }

    /// Части шапки списка, которые добавляет этот файл: «Архив» (перед «Избранным») и панель «Изменить порядок».
    func linia2ExtraHeaderParts() -> [UIView] {
        var parts: [UIView] = []
        if linia2Sorting {
            let bar = UIView()
            bar.backgroundColor = L2.accent.withAlphaComponent(0.15)
            bar.layer.cornerRadius = 14
            bar.accessibilityIdentifier = "l2.chats.pinSort"
            let l = UILabel()
            l.text = "Перетащите закреплённые чаты"
            l.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: L2.font(14, .medium), maximumPointSize: 20)
            l.adjustsFontForContentSizeCategory = true
            l.textColor = L2.textPrimary
            l.numberOfLines = 0
            let done = UIButton(type: .system)
            done.setTitle("Готово", for: .normal)
            done.titleLabel?.font = L2.font(15, .semibold)
            done.setTitleColor(L2.onAccent, for: .normal)
            done.backgroundColor = L2.accent
            done.layer.cornerRadius = 16
            done.contentEdgeInsets = UIEdgeInsets(top: 6, left: 16, bottom: 6, right: 16)
            done.accessibilityIdentifier = "l2.chats.pinSortDone"
            done.addAction(UIAction { [weak self] _ in self?.linia2SetSorting(false) }, for: .touchUpInside)
            done.setContentHuggingPriority(.required, for: .horizontal)
            let row = UIStackView(arrangedSubviews: [l, done])
            row.spacing = 10
            row.alignment = .center
            row.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(row)
            NSLayoutConstraint.activate([row.topAnchor.constraint(equalTo: bar.topAnchor, constant: 8), row.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
                                         row.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14), row.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8)])
            parts.append(bar)
        }
        if linia2ArchiveShown, let r = linia2ArchiveRow {
            r.isHidden = L2ArchiveTG.on && !L2ArchiveTG.revealed   // как в Telegram — свёрнута, пока не потянули вниз
            r.alpha = 1
            parts.append(r)
        }
        return parts
    }

    // MARK: - Порядок закреплённых

    func linia2SetSorting(_ on: Bool) {
        guard on != linia2Sorting else { return }
        linia2Sorting = on
        if on { linia2FilterIndex = 0; linia2Query = "" }
        linia2InstallHeader()
        linia2Apply(animated: false)
        tableView.setEditing(on, animated: true)
        L2.haptic()
    }

    func linia2MovedPinned(_ names: [String]) {
        let pins = Set(Linia2ChatList.pinned)
        let order = names.filter { pins.contains($0) }
        // снимок — в новом порядке (diffable требует согласованности после перемещения)
        if let ds = linia2DataSource {
            var snap = NSDiffableDataSourceSnapshot<Int, String>()
            snap.appendSections([0])
            snap.appendItems(names, toSection: 0)
            ds.apply(snap, animatingDifferences: false)
        }
        let byName = Dictionary(topics.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        topics = names.compactMap { byName[$0] }
        rowIndex = Dictionary(topics.enumerated().map { ($0.element.name, $0.offset) }, uniquingKeysWith: { a, _ in a })
        Linia2ChatList.savePinOrder(order).then(onSuccess: { [weak self] _ in self?.linia2Reload(); return nil }, onFailure: UiUtils.ToastFailureHandler)
    }

    override func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        linia2Sorting ? .none : .delete
    }

    override func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }

    override func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt source: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        let pinnedCount = topics.prefix { Linia2ChatList.isPinned($0.name) }.count
        return IndexPath(row: min(max(0, proposed.row), max(0, pinnedCount - 1)), section: 0)
    }

    // MARK: - Свайпы

    /// Кнопки свайпа (свой свайп L2SwipeHost; первое — у края экрана, выполняется длинным свайпом).
    func linia2SwipeItems(_ t: DefaultComTopic, leading: Bool) -> [L2SwipeItem] {
        guard Linia2ChatList.enabled, !linia2Sorting, !tableView.isEditing else { return [] }
        if leading {
            let unread = Linia2ChatList.hasUnread(t), pinned = Linia2ChatList.isPinned(t.name)
            return [
                L2SwipeItem(unread ? .read : .unread) { [weak self] in
                    self?.linia2Done(unread ? Linia2ChatList.markRead(t) : Linia2ChatList.markUnread(t))
                },
                L2SwipeItem(pinned ? .unpin : .pin) { [weak self] in self?.linia2Done(Linia2ChatList.setPinned(t.name, !pinned)) },
            ]
        }
        // справа налево: «В архив» (крайняя, длинный свайп), «Удалить», «Убрать звук»
        return [
            L2SwipeItem(.archive) { [weak self] in self?.linia2Done(Linia2ChatList.setArchived(t, true)) },
            L2SwipeItem(.delete) { [weak self] in
                guard let self = self else { return }
                self.linia2DeleteSheet(t, from: self.linia2Cell(t.name)) { [weak self] in self?.linia2Reload() }
            },
            L2SwipeItem(t.isMuted ? .unmute : .mute) { [weak self] in
                guard let self = self else { return }
                if t.isMuted { self.linia2Done(Linia2ChatList.setMute(t, until: -1)) } else { self.linia2MuteSheetReload(t) }
            },
        ]
    }

    /// Поставить свой свайп в ячейку (действия берутся в момент свайпа — по актуальному состоянию чата).
    func linia2InstallSwipe(_ cell: ChatListViewCell, _ name: String) {
        let provider: (Bool) -> [L2SwipeItem] = { [weak self] leading in
            guard let self = self, let t = self.topics.first(where: { $0.name == name }) else { return [] }
            return self.linia2SwipeItems(t, leading: leading)
        }
        if let h = cell.linia2Swipe { h.provider = provider } else { cell.linia2Swipe = L2SwipeHost(cell: cell, provider: provider) }
    }

    private func linia2MuteSheetReload(_ t: DefaultComTopic) {
        let ac = UIAlertController(title: "Убрать звук", message: t.pub?.fn, preferredStyle: .actionSheet)
        for (title, secs) in Linia2ChatList.muteOptions {
            ac.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                let until = secs > 0 ? Int64((Date().timeIntervalSince1970 + secs) * 1000) : 0
                self?.linia2Done(Linia2ChatList.setMute(t, until: until))
            })
        }
        ac.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        if let pop = ac.popoverPresentationController {
            let v = linia2Cell(t.name) ?? view!
            pop.sourceView = v
            pop.sourceRect = v.bounds
        }
        present(ac, animated: true)
    }

    private func linia2Cell(_ name: String) -> UIView? {
        guard let ip = linia2DataSource?.indexPath(for: name) else { return nil }
        return tableView.cellForRow(at: ip)
    }

    override func tableView(_ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        // свайпы — свои (L2SwipeHost в ячейке), системные выключены
        UISwipeActionsConfiguration(actions: [])
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !linia2Sorting, let t = linia2Topic(at: indexPath) else { return nil }
        if Linia2ChatList.enabled { return UISwipeActionsConfiguration(actions: []) }   // свой свайп (L2SwipeHost)
        // выключено с сервера — прежние «Удалить» / «В архив»
        let delete = UIContextualAction(style: .destructive, title: NSLocalizedString("Delete", comment: "Swipe action")) { [weak self] _, _, _ in
            self?.interactor?.deleteTopic(t.name)
        }
        let archive = UIContextualAction(style: .normal, title: NSLocalizedString("Archive", comment: "Swipe action")) { [weak self] _, _, _ in
            self?.interactor?.changeArchivedStatus(forTopic: t.name, archived: !t.isArchived)
        }
        return UISwipeActionsConfiguration(actions: [delete, archive])
    }

    // MARK: - Меню по долгому нажатию (и правой кнопке на Mac/iPad)

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard Linia2ChatList.enabled, !linia2Sorting, let t = linia2Topic(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: t.name as NSString, previewProvider: nil) { [weak self] _ in
            self?.linia2Menu(t, archived: false)
        }
    }

    func linia2Menu(_ t: DefaultComTopic, archived: Bool) -> UIMenu {
        let pinned = Linia2ChatList.isPinned(t.name), unread = Linia2ChatList.hasUnread(t)
        var items: [UIMenuElement] = []
        if !archived {
            items.append(UIAction(title: pinned ? "Открепить" : "Закрепить", image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { [weak self] _ in
                self?.linia2Done(Linia2ChatList.setPinned(t.name, !pinned))
            })
        }
        items.append(UIAction(title: unread ? "Отметить как прочитанное" : "Отметить как непрочитанное",
                              image: UIImage(systemName: unread ? "checkmark.message" : "message.badge")) { [weak self] _ in
            self?.linia2Done(unread ? Linia2ChatList.markRead(t) : Linia2ChatList.markUnread(t))
        })
        if !archived, pinned, Linia2ChatList.pinned.filter({ n in topics.contains { $0.name == n } }).count > 1 {
            items.append(UIAction(title: "Изменить порядок", image: UIImage(systemName: "arrow.up.arrow.down")) { [weak self] _ in
                self?.linia2SetSorting(true)
            })
        }
        if t.isMuted {
            let a = UIAction(title: "Включить звук", image: UIImage(systemName: "bell")) { [weak self] _ in
                self?.linia2Done(Linia2ChatList.setMute(t, until: -1))
            }
            if #available(iOS 15.0, *) { a.subtitle = Linia2ChatList.muteStatus(t) }
            items.append(a)
        } else {
            let opts = Linia2ChatList.muteOptions.map { (title, secs) in
                UIAction(title: title) { [weak self] _ in
                    let until = secs > 0 ? Int64((Date().timeIntervalSince1970 + secs) * 1000) : 0
                    self?.linia2Done(Linia2ChatList.setMute(t, until: until))
                }
            }
            items.append(UIMenu(title: "Убрать звук", image: UIImage(systemName: "bell.slash"), children: opts))
        }
        items.append(UIAction(title: archived ? "Вернуть из архива" : "В архив", image: UIImage(systemName: archived ? "tray.and.arrow.up" : "archivebox")) { [weak self] _ in
            self?.linia2Done(Linia2ChatList.setArchived(t, !archived))
        })
        items.append(UIAction(title: "Удалить чат", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            guard let self = self else { return }
            self.linia2DeleteSheet(t, from: self.linia2Cell(t.name)) { [weak self] in self?.linia2Reload() }
        })
        return UIMenu(title: "", children: items)
    }
}

// MARK: - Архив: те же свайпы и меню («Вернуть» вместо «В архив»)

extension ArchivedChatsTableViewController {
    func linia2SwipeItems(_ t: DefaultComTopic, leading: Bool, reload: @escaping () -> Void) -> [L2SwipeItem] {
        guard Linia2ChatList.enabled, !tableView.isEditing else { return [] }
        let done: (PromisedReply<ServerMessage>?) -> Void = { p in
            p?.then(onSuccess: { _ in DispatchQueue.main.async { reload() }; return nil }, onFailure: UiUtils.ToastFailureHandler)
        }
        if leading {
            let unread = Linia2ChatList.hasUnread(t)
            return [L2SwipeItem(unread ? .read : .unread) { done(unread ? Linia2ChatList.markRead(t) : Linia2ChatList.markUnread(t)) }]
        }
        return [
            L2SwipeItem(.unarchive) { done(Linia2ChatList.setArchived(t, false)) },
            L2SwipeItem(.delete) { [weak self] in self?.linia2DeleteSheet(t, from: nil, onDone: reload) },
            L2SwipeItem(t.isMuted ? .unmute : .mute) { [weak self] in
                if t.isMuted { done(Linia2ChatList.setMute(t, until: -1)) } else { self?.linia2MuteSheet(t, from: nil) }
            },
        ]
    }

    func linia2InstallSwipe(_ cell: ChatListViewCell, _ t: DefaultComTopic, reload: @escaping () -> Void) {
        let provider: (Bool) -> [L2SwipeItem] = { [weak self] leading in self?.linia2SwipeItems(t, leading: leading, reload: reload) ?? [] }
        if let h = cell.linia2Swipe { h.provider = provider } else { cell.linia2Swipe = L2SwipeHost(cell: cell, provider: provider) }
    }
}
