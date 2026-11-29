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

extension ChatListViewController {
    // MARK: - Данные

    func linia2SetupDataSource() {
        let ds = L2ChatListDataSource(tableView: tableView) { [weak self] tv, ip, name in
            let cell = tv.dequeueReusableCell(withIdentifier: "ChatListViewCell", for: ip) as! ChatListViewCell
            if let t = self?.topics.first(where: { $0.name == name }) ?? self?.linia2All.first(where: { $0.name == name }) {
                cell.fillFromTopic(topic: t)
                cell.accessibilityIdentifier = "l2.chats.row." + linia2NameWithoutLeadingEmoji(t.pub?.fn ?? name)
            }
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
        if show {
            if linia2ArchiveRow == nil {
                let r = L2ArchiveRow()
                r.addAction(UIAction { [weak self] _ in self?.performSegue(withIdentifier: "Chats2Archive", sender: nil) }, for: .touchUpInside)
                linia2ArchiveRow = r
            }
            linia2ArchiveRow?.update(arch)
        }
        if show != linia2ArchiveShown {
            linia2ArchiveShown = show
            linia2InstallHeader()
        }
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
        if linia2ArchiveShown, let r = linia2ArchiveRow { parts.append(r) }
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

    private func linia2Swipe(_ t: DefaultComTopic, leading: Bool, archived: Bool) -> UISwipeActionsConfiguration {
        let h = tableView.rowHeight > 0 ? tableView.rowHeight : 88
        let tr = traitCollection, bg = L2.background
        if leading {
            let unread = Linia2ChatList.hasUnread(t), pinned = Linia2ChatList.isPinned(t.name)
            let read = Linia2ChatList.contextual(unread ? .read : .unread, height: h, traits: tr, background: bg) { [weak self] in
                self?.linia2Done(unread ? Linia2ChatList.markRead(t) : Linia2ChatList.markUnread(t))
            }
            var acts = [read]
            if !archived {
                acts.append(Linia2ChatList.contextual(pinned ? .unpin : .pin, height: h, traits: tr, background: bg) { [weak self] in
                    self?.linia2Done(Linia2ChatList.setPinned(t.name, !pinned))
                })
            }
            let c = UISwipeActionsConfiguration(actions: acts)   // первое — крайнее слева, выполняется длинным свайпом
            c.performsFirstActionWithFullSwipe = true
            return c
        }
        let arch = Linia2ChatList.contextual(archived ? .unarchive : .archive, height: h, traits: tr, background: bg) { [weak self] in
            self?.linia2Done(Linia2ChatList.setArchived(t, !archived))
        }
        let del = Linia2ChatList.contextual(.delete, height: h, traits: tr, background: bg) { [weak self] in
            guard let self = self else { return }
            self.linia2DeleteSheet(t, from: self.linia2Cell(t.name)) { [weak self] in self?.linia2Reload() }
        }
        let mute = Linia2ChatList.contextual(t.isMuted ? .unmute : .mute, height: h, traits: tr, background: bg) { [weak self] in
            guard let self = self else { return }
            if t.isMuted { self.linia2Done(Linia2ChatList.setMute(t, until: -1)) } else { self.linia2MuteSheetReload(t) }
        }
        // справа налево: «В архив» (крайняя, длинный свайп), «Удалить», «Убрать звук»
        let c = UISwipeActionsConfiguration(actions: [arch, del, mute])
        c.performsFirstActionWithFullSwipe = true
        return c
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
        guard Linia2ChatList.enabled, !linia2Sorting, let t = linia2Topic(at: indexPath) else { return nil }
        return linia2Swipe(t, leading: true, archived: false)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !linia2Sorting, let t = linia2Topic(at: indexPath) else { return nil }
        if Linia2ChatList.enabled { return linia2Swipe(t, leading: false, archived: false) }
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
    func linia2Swipe(_ t: DefaultComTopic, leading: Bool, reload: @escaping () -> Void) -> UISwipeActionsConfiguration? {
        guard Linia2ChatList.enabled else { return nil }
        let h = tableView.rowHeight > 0 ? tableView.rowHeight : 88
        let tr = traitCollection, bg = L2.background
        let done: (PromisedReply<ServerMessage>?) -> Void = { p in
            p?.then(onSuccess: { _ in DispatchQueue.main.async { reload() }; return nil }, onFailure: UiUtils.ToastFailureHandler)
        }
        if leading {
            let unread = Linia2ChatList.hasUnread(t)
            let c = UISwipeActionsConfiguration(actions: [Linia2ChatList.contextual(unread ? .read : .unread, height: h, traits: tr, background: bg) {
                done(unread ? Linia2ChatList.markRead(t) : Linia2ChatList.markUnread(t))
            }])
            c.performsFirstActionWithFullSwipe = true
            return c
        }
        let un = Linia2ChatList.contextual(.unarchive, height: h, traits: tr, background: bg) { done(Linia2ChatList.setArchived(t, false)) }
        let del = Linia2ChatList.contextual(.delete, height: h, traits: tr, background: bg) { [weak self] in
            self?.linia2DeleteSheet(t, from: nil, onDone: reload)
        }
        let mute = Linia2ChatList.contextual(t.isMuted ? .unmute : .mute, height: h, traits: tr, background: bg) { [weak self] in
            if t.isMuted { done(Linia2ChatList.setMute(t, until: -1)) } else { self?.linia2MuteSheet(t, from: nil) }
        }
        let c = UISwipeActionsConfiguration(actions: [un, del, mute])
        c.performsFirstActionWithFullSwipe = true
        return c
    }
}
