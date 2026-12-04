//
//  RichTextLabel.swift
//  Tinodios
//
//  Copyright © 2019 Tinode. All rights reserved.
//

import UIKit

/// UITextView with some layout issues fixed.
class RichTextView: UITextView {

    override func layoutSubviews() {
        super.layoutSubviews()
        setup()
    }

    // If true, will automatically adjust height based on the held content
    // upon size change (i.e. when layoutSubviews() gets called).
    @IBInspectable var autoAdjustHeight: Bool = true

    func setup() {
        // Apple is a steaming pile of buggy $#14
        // See https://stackoverflow.com/questions/746670/how-to-lose-margin-padding-in-uitextview
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        contentInset = UIEdgeInsets.zero

        isScrollEnabled = false
        isUserInteractionEnabled = true
        isEditable = false
        isSelectable = true

        var b = bounds
        if !b.isEmpty && autoAdjustHeight {
            // Only change bounds for non-trivial (visible) RichTextViews.
            b.size.height = sizeThatFits(CGSize(width: bounds.size.width, height: CGFloat.greatestFiniteMagnitude)).height
            if b != bounds {
                bounds = b
            }
        }
    }

    // MARK: LINIA2: доступность
    // Текст сообщения и цитаты (ответ/пересылка) — нередактируемый: для VoiceOver и XCUITest это обычный
    // текст (StaticText) одним элементом с подписью = текст. Иначе UITextView в iOS 17/18 отдаётся как
    // TextView с вложенным TextView-фрагментом: подпись у вложенного, проверка «нажимаемости» по нему
    // не проходит (долгое нажатие по сообщению после закрытия меню не срабатывало), цитата над полем
    // ввода не читалась как текст. Без текста (только вложение) — поведение UITextView по умолчанию.
    /// Текст для доступности, если видимый текст нарисован картинкой (цитата ответа/пересылки — QuotedAttachment).
    var l2AccessibilityText: String?

    private var l2AccessibleText: String? {
        if let t = l2AccessibilityText?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        // Текст как есть (без обрезки пробелов: за текстом идут пробелы-отступ под время, по подписи ищут
        // фрагменты сообщения вместе с концевыми пробелами); пусто — только если кроме вложений ничего нет.
        let t = (attributedText?.string ?? text ?? "").replacingOccurrences(of: "\u{FFFC}", with: "")
        return t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : t
    }

    override var isAccessibilityElement: Bool {
        get { l2AccessibleText != nil ? true : super.isAccessibilityElement }
        set { super.isAccessibilityElement = newValue }
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get { l2AccessibleText != nil ? .staticText : super.accessibilityTraits }
        set { super.accessibilityTraits = newValue }
    }

    override var accessibilityLabel: String? {
        get { l2AccessibleText ?? super.accessibilityLabel }
        set { super.accessibilityLabel = newValue }
    }

    override var accessibilityValue: String? {
        get { l2AccessibleText != nil ? nil : super.accessibilityValue }
        set { super.accessibilityValue = newValue }
    }

    override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        super.setContentOffset(contentOffset, animated: false)
    }

    // MARK: public methods

    /// LINIA2 (next30): ссылка под точкой. Кандидаты — атрибут .link (Drafty LN) и адреса в тексте (NSDataDetector);
    /// попадание — по прямоугольникам символов ссылки (UITextInput и TextKit 1, с запасом под палец).
    /// getURLForTap (TextKit 1, один глиф) на iOS 17/18 для текста сообщения ссылку не находил.
    /// Диагностика последнего вызова — linia2LinkDiag (тестовый крючок).
    private(set) static var linia2LinkDiag = "-"
    public func linia2LinkAt(_ location: CGPoint) -> URL? {
        guard let text = attributedText, text.length > 0 else { RichTextView.linia2LinkDiag = "empty"; return nil }
        let full = NSRange(location: 0, length: text.length)
        var cands: [(NSRange, URL)] = []
        var nAttr = 0
        text.enumerateAttribute(.link, in: full) { v, r, _ in
            let u: URL?
            switch v {
            case let x as URL: u = x
            case let x as NSURL: u = x.absoluteURL
            case let x as String: u = URL(string: x)
            default: u = nil
            }
            if let u = u { cands.append((r, u)); nAttr += 1 }
        }
        var nDet = 0
        if let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for m in det.matches(in: text.string, options: [], range: full) {
                guard let u = m.url, let sc = u.scheme?.lowercased(), sc == "http" || sc == "https" else { continue }
                if !cands.contains(where: { NSIntersectionRange($0.0, m.range).length > 0 }) { cands.append((m.range, u)); nDet += 1 }
            }
        }
        var nRects = 0
        for (r, u) in cands {
            var rects: [CGRect] = []
            if let s = position(from: beginningOfDocument, offset: r.location),
               let e = position(from: s, offset: r.length), let tr = textRange(from: s, to: e) {
                rects += selectionRects(for: tr).map { $0.rect }
            }
            let gr = layoutManager.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(forGlyphRange: gr, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                                  in: textContainer) { rect, _ in
                rects.append(rect.offsetBy(dx: self.textContainerInset.left, dy: self.textContainerInset.top))
            }
            nRects += rects.count
            if rects.contains(where: { !$0.isEmpty && $0.insetBy(dx: -8, dy: -8).contains(location) }) {
                RichTextView.linia2LinkDiag = "ok"
                return u
            }
        }
        RichTextView.linia2LinkDiag = "L\(nAttr)D\(nDet)R\(nRects)p\(Int(location.x)),\(Int(location.y))b\(Int(bounds.width))x\(Int(bounds.height))"
        return nil
    }

    public func getURLForTap(_ location: CGPoint) -> URL? {
        // See discussion: https://stackoverflow.com/questions/19318092/how-to-detect-touch-on-nstextattachment/49153247#49153247

        let glyphIndex: Int = layoutManager.glyphIndex(for: location, in: textContainer, fractionOfDistanceThroughGlyph: nil)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)

        guard glyphRect.contains(location) else { return nil }

        let characterIndex: Int = layoutManager.characterIndexForGlyph(at: glyphIndex)

        guard characterIndex < textStorage.length else { return nil }

        // Check if an URL was tapped
        if let link = textStorage.attribute(.link, at: characterIndex, effectiveRange: nil) as? NSURL {
            return link.absoluteURL
        }

        guard NSTextAttachment.character == (textStorage.string as NSString).character(at: characterIndex) else { return nil }
        guard let attachment = textStorage.attribute(.attachment, at: characterIndex, effectiveRange: nil) as? NSTextAttachment else { return nil }

        if let button = attachment as? ButtonAttachment {
            return button.payload
        }

        if attachment is QuotedAttachment {
            return URL(string: "tinode:///quote")
        }

        guard let att = attachment as? EntityTextAttachment else { return URL(string: "tinode:///attachment/generic") }

        var urlComps = URLComponents(string: "tinode://")!
        if att.type == "image" {
            urlComps.path = "/image/preview"
        } else if att.type == "video" {
            urlComps.path = "/video"
        } else if att.type?.starts(with: "audio") ?? false {
            urlComps.path = "/\(att.type!)"
            // Click position in glyphRect coordinates
            if att.type == "audio/seek" {
                let pos: CGFloat = (location.x - glyphRect.minX) / glyphRect.width
                urlComps.queryItems = [URLQueryItem(name: "pos", value: pos.description)]
            }
        }

        if let key = att.draftyEntityKey {
            var queryItems = urlComps.queryItems ?? []
            queryItems.append(URLQueryItem(name: "key", value: String(key)))
            urlComps.queryItems = queryItems
        }

        return urlComps.url
    }
}
