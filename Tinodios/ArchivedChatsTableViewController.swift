//
//  ArchivedChatsTableViewController.swift
//  Tinodios
//
//  Copyright © 2019-2022 Tinode LLC. All rights reserved.
//

import UIKit
import TinodeSDK
import TinodiosDB

class ArchivedChatsTableViewController: UITableViewController {

    @IBOutlet var chatListTableView: UITableView!
    private var topics: [DefaultComTopic] = []
    override func viewDidLoad() {
        super.viewDidLoad()
        self.chatListTableView.register(UINib(nibName: "ChatListViewCell", bundle: nil), forCellReuseIdentifier: "ChatListViewCell")
        // LINIA2: как основной список (высота строки, фон), заголовок «Архив»
        tableView.rowHeight = 88
        tableView.backgroundColor = L2.background
        tableView.separatorColor = L2.separator
        title = "Архив"
        self.reloadData()
    }

    func reloadData() {
        self.topics = Cache.tinode.getFilteredTopics(filter: {(topic: TopicProto) in
            return topic.topicType.matches(TopicType.user) && Linia2ChatList.isArchived(topic) && topic.isJoiner && Linia2Horizon.isVisible(topic)
        })?.map {
            // Must succeed.
            $0 as! DefaultComTopic
        } ?? []
    }
    // MARK: - Table view data source

    override func numberOfSections(in tableView: UITableView) -> Int {
        return 1
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return self.topics.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "ChatListViewCell") as! ChatListViewCell

        let topic = self.topics[indexPath.row]
        cell.fillFromTopic(topic: topic)
        linia2InstallSwipe(cell, topic, reload: { [weak self] in self?.linia2ReloadAll() })   // LINIA2: свой свайп
        return cell
    }
    private func unarchiveTopic(topic: DefaultComTopic) {
        topic.updateArchived(archived: false)?.then(
            onSuccess: { [weak self] _ in
                DispatchQueue.main.async {
                    if let vc = self {
                        vc.reloadData()
                        vc.tableView.reloadData()
                        // If there are no more archived topics, close the view.
                        if vc.topics.isEmpty {
                            vc.navigationController?.popViewController(animated: true)
                            vc.dismiss(animated: true, completion: nil)
                        }
                    }
                }
                return nil
            },
            onFailure: UiUtils.ToastFailureHandler)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard indexPath.row < topics.count else { return nil }
        let topic = self.topics[indexPath.row]
        // LINIA2: «Вернуть» / «Удалить» / «Убрать звук» пилюлями (Linia2ChatListController.swift)
        if Linia2ChatList.enabled { return UISwipeActionsConfiguration(actions: []) }   // свой свайп (L2SwipeHost)
        let unarchive = UIContextualAction(style: .normal, title: NSLocalizedString("Unarchive", comment: "Swipe action"),
            handler: { _,_,_ in
                self.unarchiveTopic(topic: topic)
        })

        return UISwipeActionsConfiguration(actions: [unarchive])
    }

    override func tableView(_ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        Linia2ChatList.enabled ? UISwipeActionsConfiguration(actions: []) : nil
    }

    override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard Linia2ChatList.enabled, indexPath.row < topics.count else { return nil }
        let t = topics[indexPath.row]
        return UIContextMenuConfiguration(identifier: t.name as NSString, previewProvider: nil) { [weak self] _ in
            guard let self = self else { return nil }
            let unread = Linia2ChatList.hasUnread(t)
            let reload: () -> Void = { [weak self] in self?.linia2ReloadAll() }
            let done: (PromisedReply<ServerMessage>?) -> Void = { p in
                p?.then(onSuccess: { _ in DispatchQueue.main.async { reload() }; return nil }, onFailure: UiUtils.ToastFailureHandler)
            }
            var items: [UIMenuElement] = [
                UIAction(title: unread ? "Отметить как прочитанное" : "Отметить как непрочитанное", image: UIImage(systemName: unread ? "checkmark.message" : "message.badge")) { _ in
                    done(unread ? Linia2ChatList.markRead(t) : Linia2ChatList.markUnread(t))
                }]
            if t.isMuted {
                items.append(UIAction(title: "Включить звук", image: UIImage(systemName: "bell")) { _ in done(Linia2ChatList.setMute(t, until: -1)) })
            } else {
                items.append(UIMenu(title: "Убрать звук", image: UIImage(systemName: "bell.slash"), children: Linia2ChatList.muteOptions.map { (title, secs) in
                    UIAction(title: title) { _ in done(Linia2ChatList.setMute(t, until: secs > 0 ? Int64((Date().timeIntervalSince1970 + secs) * 1000) : 0)) }
                }))
            }
            items.append(UIAction(title: "Вернуть из архива", image: UIImage(systemName: "tray.and.arrow.up")) { _ in done(Linia2ChatList.setArchived(t, false)) })
            items.append(UIAction(title: "Удалить чат", image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.linia2DeleteSheet(t, from: nil, onDone: reload)
            })
            return UIMenu(title: "", children: items)
        }
    }

    /// LINIA2: после действия — перечитать архив; пусто — назад к списку.
    func linia2ReloadAll() {
        reloadData()
        tableView.reloadData()
        if topics.isEmpty { navigationController?.popViewController(animated: true) }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        Linia2ChatList.openTopic = self.topics[indexPath.row].name
        Linia2ChatList.clearMarkIfNeeded(self.topics[indexPath.row])
        self.performSegue(withIdentifier: "ArchivedChats2Messages",
                          sender: self.topics[indexPath.row].name)
    }

    // MARK: - Navigation
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        if segue.identifier == "ArchivedChats2Messages", let topicName = sender as? String {
            let messageController = segue.destination as! MessageViewController
            messageController.topicName = topicName
        }
    }
}
