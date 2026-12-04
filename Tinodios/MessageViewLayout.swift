//
//  MessageViewLayout.swift
//  Tinodios
//
//  Copyright © 2019-2023 Tinode LLC. All rights reserved.
//

import UIKit
import ImageIO
import os

protocol MessageViewLayoutDelegate: AnyObject {
    func collectionView(_ collectionView: UICollectionView, fillAttributes: MessageViewLayoutAttributes)
    /// LINIA2 (1027, features.feedFast): «подпись» элемента. Совпала с прежней — атрибуты берутся из кэша
    /// без пересчёта (nil — пересчитывать всегда).
    func collectionView(_ collectionView: UICollectionView, layoutSignatureAt item: Int) -> MessageLayoutSignature?
}

/// LINIA2 (1027, feedFast): от чего зависят атрибуты ячейки — само сообщение (объект: новая версия = новый объект),
/// соседи (тот же отправитель / день), разделитель «Новые сообщения», место под реакции, «время своей строкой»,
/// эпоха (тема, Dynamic Type, поворот — пересчёт всего).
struct MessageLayoutSignature: Equatable {
    let item: AnyObject
    let prev: ObjectIdentifier?
    let next: ObjectIdentifier?
    let unreadSep: Bool
    let reactions: CGFloat
    let forcedBelow: Bool
    let epoch: Int

    static func == (a: MessageLayoutSignature, b: MessageLayoutSignature) -> Bool {
        a.item === b.item && a.prev == b.prev && a.next == b.next && a.unreadSep == b.unreadSep &&
            a.reactions == b.reactions && a.forcedBelow == b.forcedBelow && a.epoch == b.epoch
    }
}

/// feedFast: инвалидация при прокрутке — только плашка «Закреплённое» (липкая), ячейки не трогаем.
final class MessageViewHeaderOnlyInvalidation: UICollectionViewFlowLayoutInvalidationContext {}

class MessageViewLayout: UICollectionViewFlowLayout {

    // MARK: private vars

    weak var delegate: MessageViewLayoutDelegate!

    fileprivate var contentHeight: CGFloat = 0

    fileprivate var attrCellCache: [MessageViewLayoutAttributes] = []
    fileprivate var attrHeader: MessageViewLayoutAttributes!

    // LINIA2 (1027, feedFast): инкрементальная раскладка (см. prepareFast).
    var l2Fast = false
    fileprivate var l2Sigs: [MessageLayoutSignature?] = []
    fileprivate var l2NeedsCheck = true
    fileprivate var l2NeedsFull = false
    fileprivate var l2Width: CGFloat = -1
    /// Счётчики для автотестов и разбора: проходов prepare (полных/частичных), посчитанных и взятых из кэша ячеек.
    private(set) var l2Stats = (full: 0, partial: 0, measured: 0, reused: 0)

    /// Пересчитать все ячейки при следующей раскладке (тема, Dynamic Type, поворот).
    func l2InvalidateAll() {
        l2NeedsFull = true
        invalidateLayout()
    }

    fileprivate var contentWidth: CGFloat {
        guard let collectionView = collectionView else {
            return 0
        }
        let insets = collectionView.contentInset
        return collectionView.bounds.width - (insets.left + insets.right)
    }

    // MARK: overriden methods

    override class var layoutAttributesClass: AnyClass {
        return MessageViewLayoutAttributes.self
    }

    override var collectionViewContentSize: CGSize {
        return CGSize(width: contentWidth, height: contentHeight)
    }

    override func prepare() {
        guard let collectionView = collectionView else {
            return
        }
        if l2Fast {
            prepareFast(collectionView)
            return
        }

        let itemCount = collectionView.numberOfItems(inSection: 0)
        if attrCellCache.count == itemCount {
            // Item count did not change. Skip update
            return
        }

        // Calculate and cache cell attributes.
        attrCellCache.removeAll(keepingCapacity: true)
        let leftMargin = collectionView.layoutMargins.left
        self.attrHeader = MessageViewLayoutAttributes(forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, with: IndexPath(item: 0, section: 0))
        delegate.collectionView(collectionView, fillAttributes: self.attrHeader)

        var yOffset: CGFloat = self.attrHeader.frame.maxY
        for item in 0 ..< itemCount {
            let indexPath = IndexPath(item: item, section: 0)
            let cellAttr = MessageViewLayoutAttributes(forCellWith: indexPath)
            delegate.collectionView(collectionView, fillAttributes: cellAttr)
            // Adjust frame origin: add margin and shift down.
            cellAttr.frame.origin.y += yOffset
            cellAttr.frame.origin.x += leftMargin
            attrCellCache.append(cellAttr)
            yOffset = cellAttr.frame.maxY + cellAttr.cellSpacing
            contentHeight = cellAttr.frame.maxY
        }
    }

    /// feedFast: считаются только новые и изменившиеся ячейки (подпись не совпала); остальные берутся из кэша,
    /// меняется лишь вертикальное смещение. Полный пересчёт — при смене ширины или l2InvalidateAll().
    private func prepareFast(_ collectionView: UICollectionView) {
        let itemCount = collectionView.numberOfItems(inSection: 0)
        let width = collectionView.bounds.width
        if !l2NeedsCheck && !l2NeedsFull && attrCellCache.count == itemCount && width == l2Width && attrHeader != nil {
            return
        }
        let full = l2NeedsFull || width != l2Width || attrCellCache.count != l2Sigs.count
        l2NeedsCheck = false
        l2NeedsFull = false
        l2Width = width
        let sp = Linia2FeedFast.signposter.beginInterval("layout.prepare")

        var reuse: [ObjectIdentifier: (MessageLayoutSignature, MessageViewLayoutAttributes)] = [:]
        if !full {
            reuse.reserveCapacity(attrCellCache.count)
            for (i, a) in attrCellCache.enumerated() {
                if let s = l2Sigs[i] { reuse[ObjectIdentifier(s.item)] = (s, a) }
            }
        }

        let leftMargin = collectionView.layoutMargins.left
        let header = MessageViewLayoutAttributes(forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader, with: IndexPath(item: 0, section: 0))
        delegate.collectionView(collectionView, fillAttributes: header)
        self.attrHeader = header

        var cache: [MessageViewLayoutAttributes] = []
        cache.reserveCapacity(itemCount)
        var sigs: [MessageLayoutSignature?] = []
        sigs.reserveCapacity(itemCount)
        var measured = 0
        var yOffset: CGFloat = header.frame.maxY
        for item in 0 ..< itemCount {
            let indexPath = IndexPath(item: item, section: 0)
            let sig = delegate.collectionView(collectionView, layoutSignatureAt: item)
            let cellAttr: MessageViewLayoutAttributes
            if let s = sig, let cached = reuse[ObjectIdentifier(s.item)], cached.0 == s {
                cellAttr = cached.1.copy() as! MessageViewLayoutAttributes
                cellAttr.indexPath = indexPath
                cellAttr.frame.origin = .zero
            } else {
                cellAttr = MessageViewLayoutAttributes(forCellWith: indexPath)
                delegate.collectionView(collectionView, fillAttributes: cellAttr)
                measured += 1
            }
            // Adjust frame origin: add margin and shift down.
            cellAttr.frame.origin.y += yOffset
            cellAttr.frame.origin.x += leftMargin
            cache.append(cellAttr)
            sigs.append(sig)
            yOffset = cellAttr.frame.maxY + cellAttr.cellSpacing
            contentHeight = cellAttr.frame.maxY
        }
        attrCellCache = cache
        l2Sigs = sigs
        if full { l2Stats.full += 1 } else { l2Stats.partial += 1 }
        l2Stats.measured += measured
        l2Stats.reused += itemCount - measured
        Linia2FeedFast.signposter.endInterval("layout.prepare", sp, "n=\(itemCount) measured=\(measured) full=\(full ? 1 : 0)")
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var visibleAttributes = [UICollectionViewLayoutAttributes]()
        if attrCellCache.isEmpty {
            return visibleAttributes
        }

        visibleAttributes.append(adjustHeaderAttributesIfNeeded(attrHeader))

        if l2Fast {
            // Кэш отсортирован по y: двоичный поиск первой ячейки, нижний край которой ниже rect.minY.
            var lo = 0, hi = attrCellCache.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if attrCellCache[mid].frame.maxY < rect.minY { lo = mid + 1 } else { hi = mid }
            }
            var i = lo
            while i < attrCellCache.count {
                let attr = attrCellCache[i]
                if attr.frame.minY > rect.maxY { break }
                if attr.frame.intersects(rect) { visibleAttributes.append(attr) }
                i += 1
            }
            return visibleAttributes
        }

        // Loop through the cache and look for items in the rect
        for attr in attrCellCache {
            if attr.frame.intersects(rect) {
                visibleAttributes.append(attr)
            }
        }

        return visibleAttributes
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard attrCellCache.indices.contains(indexPath.item) else {
            // FIXME: this shouldn't happen.
            Cache.log.error("MessageViewLayout attributes cache missing index %d", indexPath.item)
            return MessageViewLayoutAttributes(forCellWith: indexPath)
        }
        return attrCellCache[indexPath.item]
    }

    override func layoutAttributesForSupplementaryView(ofKind kind: String, at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        return adjustHeaderAttributesIfNeeded(attrHeader)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        // Как раньше — true (прокрутка и жесты опираются на это); при feedFast контекст ниже — только плашка
        // «Закреплённое», prepare() при той же ширине ничего не пересчитывает (O(1)).
        return true
    }

    override func invalidationContext(forBoundsChange newBounds: CGRect) -> UICollectionViewLayoutInvalidationContext {
        guard l2Fast, let cv = collectionView, newBounds.width == cv.bounds.width else {
            return super.invalidationContext(forBoundsChange: newBounds)
        }
        let ctx = MessageViewHeaderOnlyInvalidation()
        ctx.invalidateSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader, at: [IndexPath(item: 0, section: 0)])
        return ctx
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
        super.invalidateLayout(with: context)
        if l2Fast && !(context is MessageViewHeaderOnlyInvalidation) {
            l2NeedsCheck = true
        }
    }

    override func invalidateLayout() {
        super.invalidateLayout()

        if l2Fast {
            // feedFast: не сбрасывать кэш — prepare сверит подписи и пересчитает только изменившиеся ячейки.
            l2NeedsCheck = true
        } else {
            attrCellCache.removeAll(keepingCapacity: true)
        }
    }

    // MARK: helper methods
    private func adjustHeaderAttributesIfNeeded(_ attr: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        guard let collectionView = collectionView else { return attr }
        guard attr.indexPath.section == 0 else { return attr }

        attr.frame = CGRect(origin: CGPoint(x: attr.frame.origin.x, y: max(0, collectionView.contentOffset.y)), size: attr.size)
        return attr
    }
}

class MessageViewLayoutAttributes: UICollectionViewLayoutAttributes {
    // Avatar position and size
    var avatarFrame: CGRect = .zero
    // Sender name label position and size
    var senderNameFrame: CGRect = .zero

    // Message bubble position and size
    var containerFrame: CGRect = .zero

    // Message content inside the bubble.
    var contentFrame: CGRect = .zero

    // Delivery marker.
    var deliveryMarkerFrame: CGRect = .zero

    // Timestamp.
    var timestampFrame: CGRect = .zero

    // Edited marker.
    var editedMarkerFrame: CGRect = .zero

    // Optional new date label above message bubble
    var newDateFrame: CGRect = .zero

    // Vertical spacing between cells
    var cellSpacing: CGFloat = 0

    // Progress bar.
    var progressViewFrame: CGRect = .zero

    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone) as! MessageViewLayoutAttributes

        copy.avatarFrame = avatarFrame
        copy.senderNameFrame = senderNameFrame
        copy.containerFrame = containerFrame
        copy.contentFrame = contentFrame
        copy.deliveryMarkerFrame = deliveryMarkerFrame
        copy.timestampFrame = timestampFrame
        copy.editedMarkerFrame = editedMarkerFrame
        copy.newDateFrame = newDateFrame
        copy.cellSpacing = cellSpacing
        copy.progressViewFrame = progressViewFrame
        return copy
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? MessageViewLayoutAttributes else { return false }

        return super.isEqual(object) && other.avatarFrame == avatarFrame &&
            other.senderNameFrame == senderNameFrame &&
            other.containerFrame == containerFrame &&
            other.contentFrame == contentFrame &&
            other.deliveryMarkerFrame == deliveryMarkerFrame &&
            other.timestampFrame == timestampFrame &&
            other.editedMarkerFrame == editedMarkerFrame &&
            other.newDateFrame == newDateFrame &&
            other.cellSpacing == cellSpacing &&
            other.progressViewFrame == progressViewFrame
    }
}

// MARK: - LINIA2 (1027): features.feedFast
//  Линия 2.0 (сборка 1027): плавная лента сообщений — features.feedFast (в 1027 по умолчанию выключено,
//  включается с сервера: app-config.json → features.feedFast = true; в автотестах -l2-feature-on=feedFast).
//  С 1028 всё ускорение ленты — один ключ features.feedFastV2 (по умолчанию вкл.): старый feedFast=false на сервере
//  держит выключенным ускорение 1027 (там ошибка короткой ленты) и в этой сборке не читается.
//
//  Что делает флаг (при false — прежнее поведение 1:1):
//   1) кэш размеров пузыря по объекту сообщения + ширине, Dynamic Type, статусу (MessageViewController.l2ContainerSize);
//   2) MessageInteractor: события ленты сливаются (~50 мс, ~20 Гц), новые входящие дочитываются из базы без перечитывания
//      всей страницы, неизменные сообщения сохраняют объект и отформатированный текст (cachedContent);
//   3) вставка — performBatchUpdates без reloadSections, позиция чтения сохраняется; галочки, реакции,
//      подписки и «Закреплённое» — точечно (видимые ячейки / reconfigureItems), без reloadItems;
//   4) MessageViewLayout: пересчёт только новых и изменившихся ячеек, при прокрутке — только плашка «Закреплённое».
//  Замеры — os_signpost (подсистема приложения, категория «feed»): layout.prepare, feed.apply, feed.load.

enum Linia2FeedFast {
    /// Флаг читается при открытии чата (в течение жизни экрана не меняется).
    /// 1027 вышла с выключенным; в next28 по умолчанию снова включено (проверка исправления короткой ленты);
    /// 1028: ключ features.feedFastV2 (по умолчанию вкл.); в автотестах -l2-feature-on/off=feedFastV2.
    static var enabled: Bool { Linia2Config.shared.feature("feedFastV2", default: true) }

    static let signposter = OSSignposter(subsystem: Bundle.main.bundleIdentifier ?? "linia2", category: "feed")

    /// LINIA2 (1028, feedFast2): картинки ленты — уменьшение при декоде (ImageIO / Kingfisher).
    static var downsampleImages: Bool {
        enabled
    }

    /// Декод картинки сразу в размер не больше maxPoints (в точках экрана) — без полного битмапа в памяти.
    /// pixelSize — исходный размер в пикселях (для раскладки, как у UIImage(data:)).
    static func decodeThumbnail(_ data: Data, maxPoints: CGSize) -> (image: UIImage, pixelSize: CGSize)? {
        guard maxPoints.width > 0, maxPoints.height > 0,
              let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        // Ориентация EXIF: UIImage(data:) учитывает её в size — тогда ширина и высота меняются местами.
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let pixel = orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        let scale = UIScreen.main.scale
        let maxPixel = Int(ceil(max(maxPoints.width, maxPoints.height) * scale))
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Без немедленного декода: битмап (уже уменьшенный) декодируется при первой отрисовке, а не при
            // раскладке — открытие чата не ждёт декода всех картинок страницы.
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: min(maxPixel, Int(max(w, h))),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return (UIImage(cgImage: cg, scale: scale, orientation: .up), pixel)
    }

    // MARK: feedFast2 — фоновая подготовка текста (форматирование Drafty → NSAttributedString вне главного потока)

    /// Снимок параметров ленты открытого чата (задаёт главный поток, читает очередь интерактора).
    struct PrepContext {
        let topic: String
        let cellWidth: CGFloat
        let screenWidth: CGFloat
        let frameHeight: CGFloat
        let groupAvatars: Bool
        let myUid: String?
        let dark: Bool
    }
    private static let prepLock = NSLock()
    private static var prepCtx: PrepContext?
    /// Объект сообщения → с какой шириной и темой подготовлен текст (главный поток сверяет перед замером).
    private static var prepKeys: [ObjectIdentifier: (width: CGFloat, dark: Bool)] = [:]

    static var prepEnabled: Bool { downsampleImages }
    static var prepContext: PrepContext? {
        get { prepLock.lock(); defer { prepLock.unlock() }; return prepCtx }
        set { prepLock.lock(); prepCtx = newValue; prepLock.unlock() }
    }
    static func notePrepared(_ m: AnyObject, width: CGFloat, dark: Bool) {
        prepLock.lock()
        prepKeys[ObjectIdentifier(m)] = (width, dark)
        if prepKeys.count > 5000 { prepKeys.removeAll() }
        prepLock.unlock()
    }
    static func takePrepared(_ m: AnyObject) -> (width: CGFloat, dark: Bool)? {
        prepLock.lock(); defer { prepLock.unlock() }
        return prepKeys.removeValue(forKey: ObjectIdentifier(m))
    }

    /// Только под -l2-uitest: состояние ленты открытого чата (MessageViewController.l2FeedDiag).
    static var probe: (() -> String)?

    /// Только под -l2-uitest: последние события ленты (для разбора падений автотестов).
    private(set) static var events: [String] = []
    static func note(_ s: @autoclosure @escaping () -> String) {
        guard Linia2TestHook.enabled else { return }
        let text = s()
        DispatchQueue.main.async {
            events.append(text)
            if events.count > 40 { events.removeFirst(events.count - 40) }
        }
    }

    /// Окно связи пачки событий ленты (мс): первое событие — сразу, следующие в пределах окна — одним проходом.
    static let coalesceMs = 50
}

/// «l2.test.feed» — состояние ленты для автотеста пачки сообщений (только под -l2-uitest).
final class Linia2TestFeedView: UIView {
    override var accessibilityValue: String? {
        get { Linia2FeedFast.probe?() ?? "none" }
        set {}
    }

    static func make(_ frame: CGRect) -> UIView {
        let v = Linia2TestFeedView(frame: frame)
        v.isAccessibilityElement = true
        v.accessibilityIdentifier = "l2.test.feed"
        v.accessibilityLabel = "test-feed"
        v.backgroundColor = .clear
        return v
    }
}
