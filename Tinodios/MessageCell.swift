//
//  MessageCell.swift
//
//  Copyright © 2019-2025 Tinode. All rights reserved.
//

import MobileVLCKit
import UIKit
import TinodeSDK

extension UIFont {
    /// LINIA2: шрифт стиля с Dynamic Type, но не крупнее `limit` — для времени, галочек и подписей
    /// фиксированной высоты (при крупном шрифте не обрезаются и не наезжают на текст).
    static func l2Capped(_ style: UIFont.TextStyle, limit: UIContentSizeCategory = .extraLarge) -> UIFont {
        let cur = UIApplication.shared.preferredContentSizeCategory
        let cat = cur > limit ? limit : cur
        return UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: cat))
    }
}

/// A protocol used to detect events in the chat message.
protocol MessageCellDelegate: AnyObject {
    /// Long tap anywhere in massage cell.
    func didLongTap(in cell: MessageCell)
    /// Tap on the message bubble.
    func didTapMessage(in cell: MessageCell)
    /// Tap on message content.
    func didTapContent(in cell: MessageCell, url: URL?)
    /// Tap on avatar.
    func didTapAvatar(in cell: MessageCell)
    /// Tap outside of message.
    func didTapOutsideContent(in cell: MessageCell)
    /// Clicked on cancel upload.
    func didTapCancelUpload(in cell: MessageCell)
    /// Activated media player.
    func didActivateMedia(in cell: MessageCell, audioPlayer: VLCMediaPlayer)
    /// Activated media player.
    func didPauseMedia(in cell: MessageCell, audioPlayer: VLCMediaPlayer)
    /// Media playback reached the end of the record.
    func didEndMediaPlayback(in cell: MessageCell, audioPlayer: VLCMediaPlayer)
    /// Seek operation completed.
    func didSeekMedia(in cell: MessageCell, audioPlayer: VLCMediaPlayer, pos: Float)
    /// LINIA2: нажатие на время и галочки своего сообщения — «Информация о доставке».
    func linia2DidTapDelivery(in cell: MessageCell)
}

// Optional date, avatar, sender name, message bubble: content, delivery marker, timestamp.
class MessageCell: UICollectionViewCell {

    var seqId: Int = 0
    var isDeleted: Bool = false
    /// LINIA2 (next30): ссылка под пальцем при последнем долгом нажатии (меню ссылки).
    var linia2LongPressURL: URL?
    var timeStamp: Date? = nil

    // Player for audio messages.
    var audioPlayer: VLCMediaPlayer?
    // Which entity is configured in the player: entity key.
    var mediaEntityKey: Int?
    /// LINIA2: плеер остановлен нами (не дослушан) — без автоперехода к следующему.
    var linia2StopRequested = false

    // MARK: - Initializers

    public override init(frame: CGRect) {
        super.init(frame: frame)
        // LINIA2: строки прозрачные — под всеми сообщениями один общий фон чата.
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        setupSubviews()
    }

    public required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        setupSubviews()
    }

    deinit {
        self.audioPlayer?.stop()
        self.audioPlayer = nil
    }

    /// The image view with the avatar.
    var avatarView: RoundImageView = RoundImageView()

    /// The UIImageView with background being the bubble,
    /// holds the message's content view.
    var containerView: UIImageView = {
        let view = UIImageView()
        view.clipsToBounds = true
        view.layer.masksToBounds = true
        return view
    }()

    /// The message content
    var content: RichTextView = {
        let content = RichTextView()
        content.isUserInteractionEnabled = true
        content.contentInsetAdjustmentBehavior = .never

        content.isScrollEnabled = false
        content.isUserInteractionEnabled = true
        content.isEditable = false
        content.isSelectable = true

        return content
    }()

    /// The label above the messageBubble which holds the date of conversation.
    var newDateLabel: PaddedLabel = {
        let label = PaddedLabel()
        label.textAlignment = .center
        return label
    }()

    /// The label under the messageBubble: sender's name in group topics.
    var senderNameLabel: PaddedLabel = {
        let label = PaddedLabel()
        label.textAlignment = .natural
        return label
    }()

    /// Delivery marker.
    var deliveryMarker: UIImageView = {
        let view = UIImageView()
        view.contentMode = UIView.ContentMode.scaleAspectFit
        return view
    }()

    /// Message timestamp.
    var timestampLabel: PaddedLabel = {
        let label = PaddedLabel()
        label.font = UIFont.l2Capped(.caption2)
        return label
    }()

    /// Edited marker.
    var editedMarker: PaddedLabel = {
        let label = PaddedLabel()
        label.font = UIFont.l2Capped(.caption2).withTraits(traits: .traitItalic)
        label.textAlignment = .right
        label.adjustsFontSizeToFitWidth = true
        return label
    }()

    var progressView = ProgressView()

    /// LINIA2: тёмная полупрозрачная пилюля под временем и галочками своих сообщений.
    var linia2MetaPill: UIView = {
        let v = UIView()
        v.backgroundColor = UIColor.black.withAlphaComponent(0x40 / 255.0)
        v.isUserInteractionEnabled = false
        v.isHidden = true
        return v
    }()

    /// LINIA2: видео-кружок поверх содержимого (Linia2RoundVideo.swift).
    var linia2Round: Linia2RoundVideoView?

    /// LINIA2: область кнопки ▶ голосового — для VoiceOver и автотестов (касания проходят насквозь в ячейку).
    var linia2VoicePlay: UIView = {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.isAccessibilityElement = true
        v.accessibilityTraits = .button
        v.accessibilityLabel = "Голосовое сообщение"
        v.isHidden = true
        return v
    }()

    /// The `MessageCellDelegate` for the cell.
    weak var delegate: MessageCellDelegate?

    func setupSubviews() {
        contentView.addSubview(newDateLabel)
        contentView.addSubview(senderNameLabel)
        contentView.addSubview(containerView)
        containerView.addSubview(content)
        containerView.addSubview(linia2MetaPill)
        containerView.addSubview(timestampLabel)
        containerView.addSubview(deliveryMarker)
        containerView.addSubview(editedMarker)
        containerView.addSubview(linia2VoicePlay)
        contentView.addSubview(avatarView)
    }

    func showProgressBar() {
        containerView.addSubview(progressView)
        progressView.isHidden = false
        containerView.bringSubviewToFront(progressView)
    }

    override func prepareForReuse() {
        super.prepareForReuse()

        content.text = nil
        content.attributedText = nil
        content.textAlignment = .natural
        content.accessibilityIdentifier = nil
        newDateLabel.text = nil
        senderNameLabel.text = nil
        timestampLabel.text = nil
        editedMarker.text = nil
        deliveryMarker.image = nil
        avatarView.image = nil
        progressView.isHidden = true
        linia2MetaPill.isHidden = true
        // Кружок мог уже переехать в другую ячейку того же сообщения (reloadItems) — тогда его не трогаем.
        if let r = linia2Round, r.superview === containerView {
            r.stop()
            r.leftLabel.removeFromSuperview()
            r.removeFromSuperview()
        }
        linia2Round = nil
        linia2VoicePlay.isHidden = true
        linia2VoicePlay.accessibilityIdentifier = nil
        content.isHidden = false

        isDeleted = false

        linia2StopRequested = true
        audioPlayer?.stop()
        audioPlayer = nil
        seqId = 0
        mediaEntityKey = nil

        timeStamp = nil
    }

    /// Handle tap gesture on contentView and its subviews.
    func handleTapGesture(_ gesture: UIGestureRecognizer) {
        if gesture.isKind(of: UILongPressGestureRecognizer.self) {
            // LINIA2 (next30): ссылка под пальцем — для пунктов меню ссылки.
            let at = gesture.location(in: self)
            if content.frame.contains(convert(at, to: containerView)) {
                let p = convert(at, to: content)
                linia2LongPressURL = content.linia2LinkAt(p) ?? content.getURLForTap(p)
            } else {
                linia2LongPressURL = nil
            }
            Linia2Browser.lastHit = "lp:" + (linia2LongPressURL == nil ? "0" : "1") + ":" + RichTextView.linia2LinkDiag
            delegate?.didLongTap(in: self)
            return
        }

        let touchLocation = gesture.location(in: self)

        // LINIA2: кружок — воспроизведение/пауза; галочки своего сообщения — «Информация».
        if let r = linia2Round, r.superview != nil, r.frame.contains(convert(touchLocation, to: r.superview)) {
            r.togglePlay()
            return
        }
        if !linia2MetaPill.isHidden, linia2MetaPill.frame.insetBy(dx: -8, dy: -8).contains(convert(touchLocation, to: containerView)) {
            delegate?.linia2DidTapDelivery(in: self)
            return
        }

        switch true {
        case progressView.cancelButton.frame.contains(convert(touchLocation, to: progressView)):
            delegate?.didTapCancelUpload(in: self)
        case content.frame.contains(convert(touchLocation, to: containerView)):
            let p = convert(touchLocation, to: content)
            var url = content.getURLForTap(p)
            // LINIA2 (next30): ссылка в тексте — через UITextInput (getURLForTap её не находил).
            if url == nil { url = content.linia2LinkAt(p) }
            Linia2Browser.lastHit = "tap:" + (url == nil ? "0" : (url!.scheme ?? "?")) + ":" + RichTextView.linia2LinkDiag
            delegate?.didTapContent(in: self, url: url)
        case containerView.frame.contains(touchLocation):
            delegate?.didTapMessage(in: self)
        case avatarView.frame.contains(touchLocation):
            delegate?.didTapAvatar(in: self)
        default:
            delegate?.didTapOutsideContent(in: self)
            break
        }
    }

    @objc func cancelUploadClicked(sender: UIButton!) {
        delegate?.didTapCancelUpload(in: self)
    }

    /// Handle long press gesture, return true when gestureRecognizer's touch point in `containerView`'s frame
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let touchPoint = gestureRecognizer.location(in: self)
        guard gestureRecognizer.isKind(of: UILongPressGestureRecognizer.self) else { return false }
        return containerView.frame.contains(touchPoint)
    }

    /// This is needed for the context menu to work correctly.
    override var canBecomeFirstResponder: Bool {
        return true
    }

    /// LINIA2: пилюли реакций стоят под пузырём — в отступе между ячейками, за границами ячейки.
    /// Без этого касание (и проверка доступности XCUITest) до них не доходило: снять/поставить реакцию было нельзя.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        if let chips = contentView.viewWithTag(MessageViewController.kL2ChipTag), !chips.isHidden, chips.alpha > 0.01 {
            return chips.frame.contains(contentView.convert(point, from: self))
        }
        return false
    }

    override func resignFirstResponder() -> Bool {
        super.resignFirstResponder()
        return true
    }

    /// Highlights the cell by gradually changing its background color to a darker one and back.
    func highlightAnimated(withDuration duration: TimeInterval) {
        // Дизайн: раньше darker() и lighter() запускались одновременно и пузырь становился белым
        // с белым текстом (поиск, переход к цитате). Теперь — лёгкая акцентная подсветка и возврат к исходному цвету.
        let original = containerView.backgroundColor
        let flash = (original ?? L2.bubbleIn).linia2Blend(L2.accent, 0.35)
        UIView.animate(withDuration: 0.2, animations: {
            self.containerView.backgroundColor = flash
        }, completion: { _ in
            UIView.animate(withDuration: 0.6, delay: max(0, duration - 0.8), options: [.allowUserInteraction], animations: {
                self.containerView.backgroundColor = original
            })
        })
    }
}

private extension UIColor {
    /// Смесь двух цветов (t — доля второго), с учётом текущей темы.
    func linia2Blend(_ other: UIColor, _ t: CGFloat) -> UIColor {
        UIColor { tc in
            var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
            var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
            self.resolvedColor(with: tc).getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
            other.resolvedColor(with: tc).getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
            return UIColor(red: r1 + (r2 - r1) * t, green: g1 + (g2 - g1) * t, blue: b1 + (b2 - b1) * t, alpha: max(a1, a2))
        }
    }
}
