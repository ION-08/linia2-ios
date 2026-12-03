//
//  MessageViewController+MessageDisplayLogic.swift
//  Tinodios
//
//  Copyright © 2023-2025 Tinode LLC. All rights reserved.
//

import UIKit
import TinodeSDK
import TinodiosDB

// Methods for updating title area and refreshing messages.
extension MessageViewController: MessageDisplayLogic {
    private func showInvitationDialog() {
        guard self.presentedViewController == nil else { return }
        let attrs = [ NSAttributedString.Key.font: UIFont.systemFont(ofSize: 20.0) ]
        let title = NSAttributedString(string: NSLocalizedString("New Chat", comment: "View title"), attributes: attrs)
        let alert = UIAlertController(
            title: nil,
            message: NSLocalizedString("You are invited to start a new chat. What would you like?", comment: "Call to action"),
            preferredStyle: .actionSheet)
        alert.setValue(title, forKey: "attributedTitle")
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Accept", comment: "Invite reaction button"), style: .default,
            handler: { _ in
                self.interactor?.acceptInvitation()
        }))
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Ignore", comment: "Invite reaction button"), style: .default,
            handler: { _ in
                self.interactor?.ignoreInvitation()
        }))
        alert.addAction(UIAlertAction(
            title: NSLocalizedString("Block", comment: "Invite reaction button"), style: .default,
            handler: { _ in
                self.interactor?.blockTopic()
        }))
        self.present(alert, animated: true)
    }

    func switchTopic(topic: String?) {
        topicName = topic
    }

    func updateTitleBar(pub: TheCard?, online: Bool?, deleted: Bool) {
        assert(Thread.isMainThread)
        let isSlf = self.topic?.isSlfType ?? false
        self.navigationItem.title = isSlf ?
            Linia2Chrome.savedTitle :   // LINIA2: «Избранное»
            pub?.fn ?? NSLocalizedString("Undefined", comment: "Undefined chat name")
        navBarAvatarView.set(pub: pub, id: topicName, online: isSlf ? nil : online, deleted: deleted)
        navBarAvatarView.bounds = CGRect(x: 0, y: 0, width: Constants.kNavBarAvatarSmallState, height: Constants.kNavBarAvatarSmallState)

        navBarAvatarView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
                navBarAvatarView.heightAnchor.constraint(equalToConstant: Constants.kNavBarAvatarSmallState),
                navBarAvatarView.widthAnchor.constraint(equalTo: navBarAvatarView.heightAnchor)
            ])
        var items = [UIBarButtonItem(customView: navBarAvatarView)]
        if let t = self.topic, t.callsAllowed {
            items.append(self.navBarCallBtn)
        }
        if !Linia2Chrome.floatingHeader {   // в плавающей шапке аватар — в пилюле с именем
            self.navigationItem.setRightBarButtonItems(items, animated: false)
        }
        linia2StyleTitleBar(pub: pub, online: isSlf ? nil : online)
    }

    func displayPinnedMessages(pins: [Int], selected: Int) {
        assert(Thread.isMainThread)
        guard collectionView != nil else { return }

        // LINIA2: закрепление выключено в удалённых настройках — плашку не показываем.
        self.pinnedMessageSeqs = Linia2Config.shared.feature("pins") ? pins : []
        if selected >= 0 && selected < pins.count {
            self.pinnedSelectionIndex = selected
        }
        if l2FeedFast {
            l2RefreshPinnedHeader()   // feedFast: только плашка, без перерисовки всех ячеек
            return
        }
        collectionView.reloadSections(IndexSet(integer: 0))
        collectionView.layoutIfNeeded()
    }

    func reloadPinned(forSeq seq: Int) {
        if self.pinnedMessageSeqs.contains(where: { $0 == seq }) {
            if l2FeedFast {
                l2RefreshPinnedHeader()
                return
            }
            collectionView.reloadSections(IndexSet(integer: 0))
            collectionView.layoutIfNeeded()
        }
    }

    func setOnline(online: Bool?) {
        assert(Thread.isMainThread)
        navBarAvatarView.online = online
        navBarAvatarView.linia2StyleIndicator()
        linia2SetStatus(online)
        // L2_LASTSEEN: pres «off» обновляет время визита в MeTopic — перечитать чуть позже, чтобы не показать старое
        if online == false {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.linia2RefreshSeen() }
        }
    }

    func runTypingAnimation() {
        assert(Thread.isMainThread)
        navBarAvatarView.presentTypingAnimation(steps: 30)
        linia2SetTyping()
    }

    func reloadAllMessages() {
        assert(Thread.isMainThread)
        if l2FeedFast {
            // feedFast: подписки/отметки — перенастроить существующие ячейки, без пересоздания и пересчёта раскладки.
            l2ReconfigureExisting(Array(0 ..< messages.count))
            linia2ProcessBurn(messages.compactMap { $0 as? StoredMessage })
            return
        }
        collectionView.reloadSections(IndexSet(integer: 0))
        linia2ProcessBurn(messages.compactMap { $0 as? StoredMessage })   // прочитали — удалить сообщения режима
    }

    func displayChatMessages(messages: [StoredMessage], _ scrollToMostRecentMessage: Bool) {
        assert(Thread.isMainThread)
        guard collectionView != nil else { return }
        let oldData = self.messages
        // LINIA2: исчезающие сообщения (Linia2Burn.swift) — исчезнувшие скрываются сразу.
        let newData: [StoredMessage] = linia2ExtractReactions(linia2ProcessBurn(messages))

        // Both empty: no change.
        guard !oldData.isEmpty || !newData.isEmpty else { return }
        if !newData.isEmpty { Linia2Perf.chatMessagesShown(newData.count) }   // LINIA2 (1027): chat-open-ms

        if l2FeedFast {
            l2DisplayFast(old: oldData, new: newData, scroll: scrollToMostRecentMessage)
            return
        }

        self.messageSeqIdIndex = newData.enumerated().reduce([Int: Int]()) { (dict, item) -> [Int: Int] in
            var dict = dict
            dict[item.element.seqId] = item.offset
            return dict
        }
        self.messageDbIdIndex = newData.enumerated().reduce([Int64: Int]()) { (dict, item) -> [Int64: Int] in
            var dict = dict
            dict[item.element.msgId] = item.offset
            return dict
        }

        // Update batch stats.
        let now = Date()
        let delta = newData.count - oldData.count
        if now.millisecondsSince1970 > self.lastMessageReceived.millisecondsSince1970 + Constants.kUpdateBatchTimeDeltaThresholdMs {
            self.updateBatchSize = delta
        } else {
            self.updateBatchSize += delta
        }
        self.lastMessageReceived = now

        if oldData.isEmpty || newData.isEmpty || self.updateBatchSize > Constants.kUpdateBatchFullRefreshThreshold {
            self.messages = newData
            collectionView.reloadSections(IndexSet(integer: 0))
            collectionView.layoutIfNeeded()
            if scrollToMostRecentMessage, !linia2ApplyJump(), !linia2ScrollToUnreadSep() {   // LINIA2_UNREAD: сначала — к «Новые сообщения»
                collectionView.scrollToBottom()
            }
        } else {
            // Get indexes of inserted and deleted items.
            let diff = Utils.diffMessageArray(sortedOld: oldData, sortedNew: newData)

            // Each insertion or deletion may change the appearance of the preceeding and following messages.
            // Calculate indexes of all items which need to be updated.
            var refresh: [Int] = []
            for index in diff.mutated {
                if index > 0 {
                    // Refresh the preceeding item.
                    refresh.append(index - 1)
                }
                if index < newData.count - 1 {
                    // Refresh the following item.
                    refresh.append(index + 1)
                }
                if index < newData.count {
                    refresh.append(index)
                }
            }
            // Ensure uniqueness of values. No need to reload newly inserted values.
            // The app will crash if the same index is marked as removed and refreshed. Which seems
            // to be an Apple bug because removed index is against the old array, refreshed against the new.
            refresh = Array(Set(refresh).subtracting(Set(diff.inserted)))

            if !diff.inserted.isEmpty || !diff.removed.isEmpty {
                collectionView.performBatchUpdates({ () -> Void in
                    self.messages = newData
                    if diff.removed.count > 0 {
                        collectionView.deleteItems(at: diff.removed.map { IndexPath(item: $0, section: 0) })
                    }
                    if diff.inserted.count > 0 {
                        collectionView.insertItems(at: diff.inserted.map { IndexPath(item: $0, section: 0) })
                    }
                }, completion: nil)
            }
            if !refresh.isEmpty {
                collectionView.performBatchUpdates({ () -> Void in
                    self.messages = newData
                    self.collectionView.reloadItems(at: refresh.map { IndexPath(item: $0, section: 0) })
                    self.collectionView.layoutIfNeeded()
                    if scrollToMostRecentMessage, !self.linia2ApplyJump(), !self.linia2ScrollToUnreadSep() {
                        self.collectionView.scrollToBottom()
                    }
                }, completion: nil)
            }
        }
        // LINIA2 (next25): открытие по уведомлению — к нужному сообщению, как только оно в ленте.
        if linia2JumpSeq > 0 {
            DispatchQueue.main.async { [weak self] in self?.linia2ApplyJump() }
        }
    }

    func reloadMessages(fromSeqId loId: Int, toSeqId hiId: Int) {
        assert(Thread.isMainThread)
        guard self.collectionView != nil else { return }
        if l2FeedFast {
            l2UpdateMarkers(fromSeqId: loId, toSeqId: hiId)
            linia2ProcessBurn(messages.compactMap { $0 as? StoredMessage })   // прочитали — удалить сообщения режима
            return
        }
        let hiIdUpper = hiId + 1
        let rowIds = (loId..<hiIdUpper).map { self.messageSeqIdIndex[$0] }.filter { $0 != nil }
        self.collectionView.reloadItems(at: rowIds.map { IndexPath(item: $0!, section: 0) })
        linia2ProcessBurn(messages.compactMap { $0 as? StoredMessage })   // прочитали — удалить сообщения режима
    }

    func updateProgress(forMsgId msgId: Int64, progress: Float) {
        assert(Thread.isMainThread)
        if let index = self.messageDbIdIndex[msgId],
            let cell = self.collectionView.cellForItem(at: IndexPath(row: index, section: 0)) as? MessageCell {
            cell.progressView.setProgress(progress)
        }
    }

    func applyTopicPermissions(withError err: Error? = nil) {
        assert(Thread.isMainThread)
        // Make sure the view is visible.
        guard self.isViewLoaded && ((self.view?.window) != nil) else { return }

        if !(self.topic?.isReader ?? false) || err != nil {
            self.collectionView.showNoAccessOverlay(withMessage: err?.localizedDescription)
        } else {
            self.collectionView.removeNoAccessOverlay()
        }

        let publishingForbidden = !(self.topic?.isWriter ?? false) || err != nil
        // No "W" permission. Replace input field with a message "Not available".
        self.sendMessageBar.toggleNotAvailableOverlay(visible: publishingForbidden)
        if publishingForbidden {
            // Dismiss all pending messages.
            self.togglePreviewBar(with: nil)
            self.interactor?.dismissPendingMessage()
        }
        // The peer is missing either "W" or "R" permissions. Show "Peer's messaging is disabled" message.
        if let acs = self.topic?.peer?.acs, let missing = acs.missing {
            self.sendMessageBar.togglePeerMessagingDisabled(visible: acs.isJoiner(for: .want) && (missing.isReader || missing.isWriter))
        }
        // We are offered to join a chat.
        if let acs = self.topic?.accessMode, acs.isJoiner(for: Acs.Side.given) && (acs.excessive?.description.contains("RW") ?? false) {
            self.showInvitationDialog()
        }
    }

    func endRefresh() {
        assert(Thread.isMainThread)
        self.refreshControl.endRefreshing()
    }

    func dismissVC() {
        assert(Thread.isMainThread)
        self.navigationController?.popViewController(animated: true)
        self.dismiss(animated: true)
    }

    func togglePreviewBar(with preview: NSAttributedString?, onAction action: PendingPreviewAction = .none) {
        if preview == nil {
            isForwardingMessage = false
        }
        if isForwardingMessage {
            self.forwardMessageBar.togglePendingPreviewBar(with: preview)
        } else {
            self.sendMessageBar.togglePendingPreviewBar(withMessage: preview, onAction: action)
        }
        self.reloadInputViews()
    }
}

// MARK: - LINIA2 (1027): features.feedFast — плавная лента

/// Параметры замера пузыря: совпали (и объект сообщения тот же) — размер берётся из кэша.
struct L2MeasureKey: Equatable {
    let maxWidth: CGFloat
    let category: UIContentSizeCategory
    let avatars: Bool
    let progress: Bool
    let forcedBelow: Bool
    let status: Int?
    let seq: Int
    let epoch: Int
}

final class L2MeasureEntry {
    weak var message: StoredMessage?
    let key: L2MeasureKey
    let size: CGSize
    let timeInline: Bool
    init(message: StoredMessage, key: L2MeasureKey, size: CGSize, timeInline: Bool) {
        self.message = message
        self.key = key
        self.size = size
        self.timeInline = timeInline
    }
}

extension MessageViewController {
    /// Размер пузыря и «время на последней строке» — из кэша, если сообщение и условия замера не менялись.
    func l2ContainerSize(for message: Message, avatarsVisible: Bool, progressVisible: Bool) -> (size: CGSize, timeInline: Bool) {
        guard let sm = message as? StoredMessage, !Linia2StaleCall.mayChange(sm) else {
            let size = calcContainerSize(for: message, avatarsVisible: avatarsVisible, progressVisible: progressVisible)
            return (size, textSizeHelper.lastTimeInline)
        }
        let key = L2MeasureKey(
            maxWidth: calcMaxContentWidth(for: message, avatarsVisible: avatarsVisible),
            category: traitCollection.preferredContentSizeCategory,
            avatars: avatarsVisible, progress: progressVisible,
            forcedBelow: Linia2TimeGap.forcedBelow(topic: topicName, seq: message.seqId),
            status: sm.status, seq: sm.seqId, epoch: l2LayoutEpoch)
        let id = ObjectIdentifier(sm)
        // Текст (cachedContent) мог быть сброшен (поворот, тема) — тогда замер заново, он же форматирует текст.
        if let e = l2MeasureCache[id], e.message === sm, e.key == key, sm.cachedContent != nil {
            return (e.size, e.timeInline)
        }
        if let p = Linia2FeedFast.takePrepared(sm) {
            // Текст подготовлен в фоне — те же ли ширина и тема? Нет — отформатировать заново здесь.
            let expected = calcMaxContentWidth(for: message, avatarsVisible: avatarsVisible)
            if abs(p.width - expected) > 0.5 || p.dark != (traitCollection.userInterfaceStyle == .dark) {
                sm.cachedContent = nil
            }
        }
        let size = calcContainerSize(for: message, avatarsVisible: avatarsVisible, progressVisible: progressVisible)
        let timeInline = textSizeHelper.lastTimeInline
        l2MeasureCache[id] = L2MeasureEntry(message: sm, key: key, size: size, timeInline: timeInline)
        if l2MeasureCache.count > 2 * messages.count + 200 {
            l2MeasureCache = l2MeasureCache.filter { $0.value.message != nil }
        }
        return (size, timeInline)
    }

    /// feedFast2: снимок параметров ленты для фоновой подготовки текста (в очереди интерактора).
    func l2UpdatePrepContext() {
        guard l2FeedFast2, let cv = collectionView, cv.frame.width > 0, let name = topicName else { return }
        Linia2FeedFast.prepContext = Linia2FeedFast.PrepContext(
            topic: name, cellWidth: calcCellWidth(), screenWidth: cv.bounds.width, frameHeight: cv.frame.height,
            groupAvatars: (topic?.isGrpType ?? false) && !(topic?.isChannel ?? false),
            myUid: myUID, dark: traitCollection.userInterfaceStyle == .dark)
    }

    /// feedFast2 (очередь интерактора, только для новых объектов, которых главный поток ещё не видел):
    /// отформатировать текст сообщения теми же параметрами, что calcContentSize, — главный поток только измеряет.
    static func l2Prepare(_ m: StoredMessage, _ c: Linia2FeedFast.PrepContext) {
        guard m.cachedContent == nil, !Linia2StaleCall.mayChange(m), m.content != nil || m.isDeleted else { return }
        if !m.isDeleted, let head = m.head, head["replace"] == nil,
           head[Linia2Burn.kModeHeader] != nil || head[Linia2Burn.kScreenshotHeader] != nil || head[Linia2Burn.kAutoDeleteHeader] != nil {
            return   // системная строка — свой текст
        }
        let round = Linia2Round.roundEntity(m) != nil
        if !m.isDeleted && round { return }
        let outgoing = m.from == c.myUid
        let pure = !m.isDeleted && m.isVisualMedia && !round &&
            (m.content?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let insets = pure ? Constants.kL2MediaInset : (outgoing ? Constants.kOutgoingMessageContentInset : Constants.kIncomingMessageContentInset)
        let avatarW: CGFloat = c.groupAvatars && !outgoing ? Constants.kAvatarSize : 0
        let far = max(Constants.kFarSideHorizontalSpacing, c.cellWidth - (c.screenWidth * Constants.kMaxBubbleWidthFraction).rounded(.down))
        let maxWidth = c.cellWidth - avatarW - far - insets.left - insets.right
        guard maxWidth > 0 else { return }
        let color: UIColor = m.isDeleted ? Constants.kDeletedMessageTextColor :
            (c.dark ? (outgoing ? Constants.kOutgoingTextColorDark : Constants.kIncomingTextColorDark)
                    : (outgoing ? Constants.kOutgoingTextColorLight : Constants.kIncomingTextColorLight))
        _ = m.attributedContent(fitIn: CGSize(width: maxWidth, height: c.frameHeight * 0.66),
                                withDefaultAttributes: [.font: Constants.kContentFont, .foregroundColor: color])
        Linia2FeedFast.notePrepared(m, width: maxWidth, dark: c.dark)
    }

    /// Тема, Dynamic Type, поворот: пересчитать все размеры и всю раскладку.
    func l2InvalidateAllMeasurements() {
        l2LayoutEpoch += 1
        l2MeasureCache.removeAll()
        (collectionView?.collectionViewLayout as? MessageViewLayout)?.l2InvalidateAll()
    }

    /// Подпись ячейки для инкрементальной раскладки (MessageViewLayout.prepareFast).
    func collectionView(_ collectionView: UICollectionView, layoutSignatureAt item: Int) -> MessageLayoutSignature? {
        guard l2FeedFast, item < messages.count, let m = messages[item] as? StoredMessage, !Linia2StaleCall.mayChange(m) else { return nil }
        let prev = item > 0 ? ObjectIdentifier(messages[item - 1] as AnyObject) : nil
        let next = item + 1 < messages.count ? ObjectIdentifier(messages[item + 1] as AnyObject) : nil
        return MessageLayoutSignature(
            item: m, prev: prev, next: next,
            unreadSep: linia2IsUnreadSep(at: IndexPath(item: item, section: 0)),
            reactions: linia2ReactionSpacing(for: m.seqId),
            forcedBelow: Linia2TimeGap.forcedBelow(topic: topicName, seq: m.seqId),
            epoch: l2LayoutEpoch)
    }

    /// Перенастроить уже созданные ячейки (видимые и подготовленные заранее) без пересоздания и без пересчёта раскладки.
    func l2ReconfigureExisting(_ items: [Int]) {
        guard let cv = collectionView else { return }
        let n = cv.numberOfItems(inSection: 0)
        let paths = items.filter { $0 >= 0 && $0 < n && $0 < messages.count }.map { IndexPath(item: $0, section: 0) }
        guard !paths.isEmpty else { return }
        cv.reconfigureItems(at: paths)
    }

    /// Галочки «доставлено / прочитано»: видимым ячейкам — сразу, подготовленным заранее — через reconfigureItems.
    func l2UpdateMarkers(fromSeqId loId: Int, toSeqId hiId: Int) {
        guard let cv = collectionView, loId <= hiId else { return }
        var hidden: [Int] = []
        let visible = Set(cv.indexPathsForVisibleItems.map { $0.item })
        if hiId - loId > messages.count {
            for (i, m) in messages.enumerated() where m.seqId >= loId && m.seqId <= hiId {
                if visible.contains(i) { continue }
                hidden.append(i)
            }
        } else {
            for seq in loId ... hiId {
                guard let i = messageSeqIdIndex[seq], !visible.contains(i) else { continue }
                hidden.append(i)
            }
        }
        for case let cell as MessageCell in cv.visibleCells {
            guard let ip = cv.indexPath(for: cell), ip.item < messages.count else { continue }
            let m = messages[ip.item]
            guard m.seqId >= loId && m.seqId <= hiId else { continue }
            applyDeliveryMarker(cell: cell, message: m)
        }
        l2ReconfigureExisting(hidden)
    }

    /// «Закреплённое»: пересчитать только плашку (и сдвиг ячеек под ней), ячейки не пересоздавать.
    func l2RefreshPinnedHeader() {
        guard let cv = collectionView else { return }
        cv.collectionViewLayout.invalidateLayout()
        cv.layoutIfNeeded()
        for case let h as PinnedMessagesView in cv.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
            configurePinnedHeader(h)
        }
    }

    /// Новая версия ленты (уже без реакций и исчезнувших): вставки/удаления — performBatchUpdates; соседние и
    /// изменившиеся ячейки — reconfigureItems; позиция чтения сохраняется (вниз — только если были внизу
    /// или это своё сообщение).
    func l2DisplayFast(old oldData: [Message], new newData: [StoredMessage], scroll: Bool) {
        guard let cv = collectionView else { return }
        let sp = Linia2FeedFast.signposter.beginInterval("feed.apply")
        defer { Linia2FeedFast.signposter.endInterval("feed.apply", sp) }
        l2UpdatePrepContext()

        var seqIndex: [Int: Int] = [:]
        seqIndex.reserveCapacity(newData.count)
        var dbIndex: [Int64: Int] = [:]
        dbIndex.reserveCapacity(newData.count)
        for (i, m) in newData.enumerated() {
            seqIndex[m.seqId] = i
            dbIndex[m.msgId] = i
        }

        var styleChanged = false
        if l2ContentStyle != traitCollection.userInterfaceStyle {
            // Текст отформатирован в другой теме (сменили, пока экран был в фоне) — отформатировать заново.
            styleChanged = l2ContentStyle != .unspecified
            l2ContentStyle = traitCollection.userInterfaceStyle
            if styleChanged {
                newData.forEach { $0.cachedContent = nil }
                l2InvalidateAllMeasurements()
            }
        }

        if oldData.isEmpty || newData.isEmpty {
            // Первое заполнение или очистка — как раньше.
            self.messageSeqIdIndex = seqIndex
            self.messageDbIdIndex = dbIndex
            self.messages = newData
            cv.reloadData()
            cv.layoutIfNeeded()
            if scroll, !linia2ApplyJump(), !linia2ScrollToUnreadSep() {
                cv.scrollToBottom()
            }
            if linia2JumpSeq > 0 {
                DispatchQueue.main.async { [weak self] in self?.linia2ApplyJump() }
            }
            return
        }

        let diff = Utils.diffMessageArray(sortedOld: oldData, sortedNew: newData)
        let inserted = Set(diff.inserted)
        // Соседи вставленных/удалённых и изменившиеся (новый объект = новая версия: текст, статус, удаление).
        let oldObjects = Set(oldData.map { ObjectIdentifier($0 as AnyObject) })
        var refresh = Set<Int>()
        func touch(_ i: Int) {
            refresh.insert(i)
            if i > 0 { refresh.insert(i - 1) }
            if i + 1 < newData.count { refresh.insert(i + 1) }
        }
        for i in diff.mutated where i < newData.count { touch(i) }
        for (i, m) in newData.enumerated() where !inserted.contains(i) && !oldObjects.contains(ObjectIdentifier(m)) { touch(i) }
        refresh.subtract(inserted)

        // Где был пользователь: внизу ленты (следовать за новыми) или читал выше (держать сообщение на месте).
        let atBottom = cv.contentOffset.y + cv.frame.height + 120 >= cv.contentSize.height
        var anchor: (obj: ObjectIdentifier, seq: Int, dy: CGFloat)?
        if let top = cv.indexPathsForVisibleItems.map({ $0.item }).filter({ $0 < oldData.count }).min(),
           let a = cv.layoutAttributesForItem(at: IndexPath(item: top, section: 0)) {
            anchor = (ObjectIdentifier(oldData[top] as AnyObject), oldData[top].seqId, a.frame.minY - cv.contentOffset.y)
        }
        let mineInserted = diff.inserted.contains { $0 < newData.count && isFromCurrentSender(message: newData[$0]) }
        let follow = scroll && (atBottom || mineInserted)
        let appendOnly = !diff.inserted.isEmpty && diff.removed.isEmpty &&
            (diff.inserted.min() ?? 0) >= newData.count - diff.inserted.count
        Linia2FeedFast.note("disp:old=\(oldData.count),new=\(newData.count),ins=\(diff.inserted.count),rm=\(diff.removed.count),scroll=\(scroll ? 1 : 0),bottom=\(atBottom ? 1 : 0),off=\(Int(cv.contentOffset.y))")

        // Страховка: разница не сходится (дубли seq?) — перезагрузка вместо исключения UICollectionView.
        let consistent = oldData.count - diff.removed.count + diff.inserted.count == newData.count &&
            cv.numberOfItems(inSection: 0) == oldData.count
        if styleChanged || !consistent {
            self.messageSeqIdIndex = seqIndex
            self.messageDbIdIndex = dbIndex
            self.messages = newData
            cv.reloadData()
        } else if diff.inserted.isEmpty && diff.removed.isEmpty {
            self.messageSeqIdIndex = seqIndex
            self.messageDbIdIndex = dbIndex
            self.messages = newData
            if !refresh.isEmpty {
                cv.collectionViewLayout.invalidateLayout()   // пересчитаются только изменившиеся ячейки
            }
        } else {
            let update = {
                cv.performBatchUpdates({
                    self.messageSeqIdIndex = seqIndex
                    self.messageDbIdIndex = dbIndex
                    self.messages = newData
                    if !diff.removed.isEmpty {
                        cv.deleteItems(at: diff.removed.map { IndexPath(item: $0, section: 0) })
                    }
                    if !diff.inserted.isEmpty {
                        cv.insertItems(at: diff.inserted.map { IndexPath(item: $0, section: 0) })
                    }
                }, completion: nil)
            }
            if follow && appendOnly {
                update()   // новые снизу и мы внизу — обычная анимация вставки
            } else {
                UIView.performWithoutAnimation(update)
            }
        }
        cv.layoutIfNeeded()
        if !refresh.isEmpty && !styleChanged && consistent {
            l2ReconfigureExisting(Array(refresh))
        }

        if scroll && (linia2ApplyJump() || linia2ScrollToUnreadSep()) {
            // прокрутку решили переход к сообщению / «Новые сообщения»
        } else if follow {
            cv.scrollToBottom()
        } else if let a = anchor {
            // Держим верхнее видимое сообщение на том же месте экрана (подгрузка истории сверху, вставки выше).
            let idx = newData.firstIndex { ObjectIdentifier($0) == a.obj } ?? seqIndex[a.seq]
            if let i = idx, let attr = cv.layoutAttributesForItem(at: IndexPath(item: i, section: 0)) {
                let minY = -cv.adjustedContentInset.top
                let maxY = max(minY, cv.contentSize.height - cv.frame.height + cv.adjustedContentInset.bottom)
                let y = min(max(attr.frame.minY - a.dy, minY), maxY)
                if abs(y - cv.contentOffset.y) > 0.5 {
                    cv.contentOffset.y = y
                }
            }
        }
        if linia2JumpSeq > 0 {
            DispatchQueue.main.async { [weak self] in self?.linia2ApplyJump() }
        }
    }

    /// Только для автотестов (l2.test.feed): флаг, число сообщений, дубли, порядок, seq (кроме неотправленных), раскладка.
    func l2FeedDiag() -> String {
        let seqs = messages.map { $0.seqId }.filter { $0 > 0 && $0 < 2_000_000_000 }
        let dup = seqs.count - Set(seqs).count
        var unsorted = 0
        for i in 1 ..< max(1, seqs.count) where seqs[i] <= seqs[i - 1] { unsorted += 1 }
        var p = ["ff=\(l2FeedFast ? 1 : 0)", "n=\(messages.count)", "dup=\(dup)", "unsorted=\(unsorted)"]
        if let cv = collectionView {
            p.append("items=\(cv.numberOfItems(inSection: 0))")
            p.append("off=\(Int(cv.contentOffset.y)) h=\(Int(cv.contentSize.height))")
            if let l = cv.collectionViewLayout as? MessageViewLayout {
                let s = l.l2Stats
                p.append("lfull=\(s.full) lpart=\(s.partial) meas=\(s.measured) reuse=\(s.reused)")
            }
        }
        p.append("ev=" + Linia2FeedFast.events.joined(separator: ";"))
        p.append("seqs=" + seqs.map(String.init).joined(separator: ","))
        return p.joined(separator: " ")
    }
}
