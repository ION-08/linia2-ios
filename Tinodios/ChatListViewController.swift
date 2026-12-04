//
//  ChatListViewController.swift
//  Tinodios
//
//  Copyright © 2019 Tinode. All rights reserved.
//

import UIKit
import TinodeSDK
import TinodiosDB

protocol ChatListDisplayLogic: AnyObject {
    func displayChats(_ topics: [DefaultComTopic], archivedTopics: [DefaultComTopic]?)
    func displayLoginView()
    func updateChat(_ name: String)
    func deleteChat(_ name: String)
}

class ChatListViewController: UITableViewController, ChatListDisplayLogic {

    private static let kFooterHeight: CGFloat = 30

    @IBOutlet var chatListTableView: UITableView!

    var interactor: ChatListBusinessLogic?
    var topics: [DefaultComTopic] = []
    var archivedTopics: [DefaultComTopic]?
    var numArchivedTopics: Int { return archivedTopics?.count ?? 0 }

    // Index of contacts: name => position in topics
    var rowIndex: [String: Int] = [:]
    var router: ChatListRoutingLogic?
    // Archived chats footer
    var archivedChatsFooter: UIView?
    // LINIA2: поиск и фильтры «Все / Непрочитанные».
    var linia2All: [DefaultComTopic] = []
    var linia2FilterIndex = 0
    var linia2Query = ""
    var linia2Header: L2TableHeader?
    private var linia2ChatsLogged = false
    var linia2HeaderWidth: CGFloat = 0
    // LINIA2 (список как в Telegram): diffable data source — строки по имени топика, без перерисовки всего списка.
    var linia2DataSource: L2ChatListDataSource?
    var linia2Signatures: [String: String] = [:]
    var linia2ArchiveRow: L2ArchiveRow?
    var linia2ArchiveShown = false
    // LINIA2 (next30, «Архив» как в Telegram): потянули за верх достаточно / жест начался с видимой строкой «Архив».
    var linia2ArchivePullArmed = false { didSet { if linia2ArchivePullArmed && !oldValue { L2.haptic() } } }
    var linia2ArchiveDragFromVisible = false
    var linia2ArchiveMaxPull: CGFloat = 0
    var linia2Sorting = false

    private func setup() {
        let viewController = self
        let interactor = ChatListInteractor()
        let presenter = ChatListPresenter()
        let router = ChatListRouter()

        viewController.interactor = interactor
        viewController.router = router
        interactor.presenter = presenter
        interactor.router = router
        presenter.viewController = viewController
        router.viewController = viewController

        self.chatListTableView.register(UINib(nibName: "ChatListViewCell", bundle: nil), forCellReuseIdentifier: "ChatListViewCell")
        linia2SetupDataSource()

        // Footer for Archived Chats link.
        archivedChatsFooter = UIView(frame: CGRect(x: 0, y: 0, width: tableView.frame.width, height: ChatListViewController.kFooterHeight))
        archivedChatsFooter!.backgroundColor = tableView.backgroundColor
        let button = UIButton(frame: CGRect(x: 0, y: 0, width: tableView.frame.width, height: ChatListViewController.kFooterHeight))
        button.setTitle(NSLocalizedString("Archived Chats", comment: "View title"), for: .normal)
        button.setTitleColor(L2.accent, for: .normal)
        button.titleLabel?.font = button.titleLabel?.font.withSize(15)
        button.addTarget(self, action: #selector(navigateToArchive), for: .touchUpInside)
        archivedChatsFooter!.addSubview(button)
        tableView.tableFooterView = archivedChatsFooter
        // Customize the title if needed.
        if let serviceName = SharedUtils.serviceName {
            self.title = serviceName
        }
    }

    private func toggleFooter(visible: Bool) {
        // LINIA2: архив — строкой «Архив» сверху списка (Linia2ChatListActions); старая ссылка внизу — только если выключено с сервера.
        let visible = visible && !Linia2ChatList.enabled
        let count = numArchivedTopics > 9 ? "9+" : String(numArchivedTopics)
        guard let button = archivedChatsFooter?.subviews.first as? UIButton else { return }
        button.setTitle(String(format: NSLocalizedString("Archived Chats (%@)", comment: "Button to open chat archive"), count), for: .normal)
        archivedChatsFooter!.isHidden = !visible
        tableView.tableFooterView = archivedChatsFooter
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Do any additional setup after loading the view, typically from a nib.
        setup()
        linia2Setup()
        Linia2ScrollHitch.shared.track(tableView, "list")   // LINIA2 (1027): hitch прокрутки списка

        NotificationCenter.default.addObserver(
            self, selector: #selector(self.appGoingInactive),
            name: UIApplication.willResignActiveNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(self.appBecameActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil)
    }
    deinit {
        NotificationCenter.default.removeObserver(
            self,
            name: UIApplication.willResignActiveNotification,
            object: nil)
        NotificationCenter.default.removeObserver(
            self,
            name: UIApplication.didBecomeActiveNotification,
            object: nil)
    }
    @objc
    func appBecameActive() {
        self.interactor?.setup()
        self.interactor?.attachToMeTopic()
        // Reload topics after the app became active.
        self.interactor?.loadAndPresentTopics()
        // LINIA2_UNREAD: досинхронизация после фона ({get me sub ims}); канал «умер» во сне — переподключение.
        // LINIA2 (1025): дельта подписок при возврате — источник вылета 1024 (исправлен в MeTopic); выключаемо флагом.
        if Linia2Config.shared.feature("unreadSyncForeground", default: true) { Linia2Unread.syncMe("foreground") }
    }
    @objc
    func appGoingInactive() {
        self.interactor?.cleanup()
        self.interactor?.leaveMeTopic()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Linia2ChatList.openTopic = nil

        self.interactor?.setup()
        self.interactor?.attachToMeTopic()
        self.interactor?.loadAndPresentTopics()
    }

    // Continue listening on meTopic even when the VC isn't visible.
    // TODO: remote this.
    // override func viewDidDisappear(_ animated: Bool) {
    //     self.interactor?.cleanup()
    // }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: animated)
    }

    /// LINIA2 (1027): hitch прокрутки списка (только палец/инерция).
    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        Linia2ScrollHitch.shared.didScroll(scrollView, "list")
        linia2ArchiveDidScroll(scrollView)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        linia2LayoutHeaderIfNeeded()
    }

    func displayLoginView() {
        UiUtils.logoutAndRouteToLoginVC()
    }

    func displayChats(_ topics: [DefaultComTopic], archivedTopics: [DefaultComTopic]?) {
        assert(Thread.isMainThread)
        if !linia2ChatsLogged {
            linia2ChatsLogged = true
            Linia2LaunchLog.shared.step("chatlist", ["n": topics.count, "arch": archivedTopics?.count ?? 0])
        }
        Linia2Perf.chatListShown(topics.count)   // LINIA2 (1027): «список чатов отрисован» (chatlist-ms)
        if Linia2TestProbe.listMs < 0, !topics.isEmpty {
            Linia2TestProbe.listMs = Int(Date().timeIntervalSince(AppDelegate.launchedAt) * 1000)
        }
        self.linia2All = topics
        self.archivedTopics = archivedTopics
        Linia2ChatList.sweepExpiredMutes(topics + (archivedTopics ?? []))
        Linia2Unread.updateBadgeSoon()   // LINIA2_UNREAD: значок = список без архивных и «без звука»
        linia2UpdateArchiveRow()
        linia2Apply()
    }

    func updateChat(_ name: String) {
        assert(Thread.isMainThread)
        // LINIA2: строка должна существовать в таблице (иначе NSInternalInconsistencyException).
        Linia2Unread.updateBadgeSoon()
        // LINIA2_UNREAD: нового чата в списке ещё нет (первое сообщение от нового собеседника) — перечитать список.
        guard let position = rowIndex[name], position < topics.count else { self.interactor?.loadAndPresentTopics(); return }
        linia2Reconfigure([name])
        self.toggleFooter(visible: self.numArchivedTopics > 0)
    }

    func deleteChat(_ name: String) {
        assert(Thread.isMainThread)
        linia2All.removeAll { $0.name == name }
        guard let position = rowIndex[name], position < topics.count, topics[position].name == name else { return }
        _ = position
        // LINIA2: строка убирается из снимка diffable (индексы пересобираются там же).
        linia2Apply()
        self.toggleFooter(visible: self.numArchivedTopics > 0)
    }

    @objc private func navigateToArchive() {
        self.performSegue(withIdentifier: "Chats2Archive", sender: nil)
    }
}

// UITableViewController
extension ChatListViewController {
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        if segue.identifier == "Chats2Messages", let topicName = sender as? String {
            router?.routeToChat(withName: topicName, for: segue)
        }
    }

    // LINIA2: строки и ячейки — linia2DataSource (diffable); свайпы и меню — Linia2ChatListController.swift.

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !linia2Sorting, indexPath.row < topics.count else { return }
        let t = self.topics[indexPath.row]
        Linia2ChatList.openTopic = t.name
        Linia2ChatList.clearMarkIfNeeded(t)
        Linia2Perf.chatOpenBegin()   // LINIA2 (1027): «открыл чат → сообщения видны» (chat-open-ms)
        self.performSegue(withIdentifier: "Chats2Messages", sender: t.name)
    }
}

extension ChatListViewController {

    /// Show notification that the chat list is empty
    public func toggleNoChatsNote(on show: Bool) {
        if show {
            tableView.backgroundView = linia2EmptyNote()
            return
        }
        if show {
            let rect = CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.height)
            let messageLabel = UILabel(frame: rect)
            messageLabel.text = NSLocalizedString("You have no chats\n\n¯\\_(ツ)_/¯", comment: "Placeholder when no chats found")
            messageLabel.textColor = .darkGray
            messageLabel.numberOfLines = 0
            messageLabel.textAlignment = .center
            messageLabel.font = UIFont.preferredFont(forTextStyle: .body)
            messageLabel.sizeToFit()

            tableView.backgroundView = messageLabel
        } else {
            tableView.backgroundView = nil
        }
    }
}
