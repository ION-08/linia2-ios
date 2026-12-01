//
//  ViewPager.swift
//  Tinodios
//
//  Copyright © 2023-2025 Tinode LLC. All rights reserved.
//


import UIKit

public protocol PagerViewDelegate: AnyObject {
    func didSelectPage(index: Int)
}

@IBDesignable
public class PagerView: UIView, UICollectionViewDelegateFlowLayout, UICollectionViewDataSource {
    private static let kCornerRadius: CGFloat = 10

    // MARK: - Properties
    public weak var delegate: PagerViewDelegate?
    public var pages: [UIView] {
        didSet {
            self.collectionView.reloadData()
        }
    }

    // MARK: - Initialization
    init(pages: [UIView] = []) {
        self.pages = pages
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        self.pages = []
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        self.translatesAutoresizingMaskIntoConstraints = false

        self.addSubview(collectionView)
        // Make right-side corners round.
        collectionView.layer.cornerRadius = PagerView.kCornerRadius
        collectionView.layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]

        NSLayoutConstraint.activate([
            collectionView.widthAnchor.constraint(equalTo: self.widthAnchor),
            collectionView.heightAnchor.constraint(equalTo: self.heightAnchor),
            collectionView.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            collectionView.centerYAnchor.constraint(equalTo: self.centerYAnchor)
        ])
    }

    // Дизайн: внешний вид UICollectionView.appearance() (фон экрана) применяется при входе в окно и
    // перетирает .clear из инициализатора — повторяем после.
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        collectionView.backgroundColor = .clear
    }

    private lazy var collectionView: UICollectionView = {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        let collectionView = UICollectionView(frame: self.bounds, collectionViewLayout: layout)
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.isPagingEnabled = true
        collectionView.register(PagerViewCell.self, forCellWithReuseIdentifier: "PagerViewCell")
        collectionView.delegate = self
        collectionView.dataSource = self
        collectionView.translatesAutoresizingMaskIntoConstraints =  false
        // Дизайн: прозрачная — иначе внешний вид UICollectionView (фон экрана) давал «коробку в коробке» на плашке «Закреплённое».
        collectionView.backgroundColor = .clear
        return collectionView
    }()

    // MARK: - Data Source
    public func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        return pages.count
    }

    public func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "PagerViewCell", for: indexPath) as! PagerViewCell
        let page = self.pages[indexPath.item]
        cell.view = page
        return cell
    }

    // MARK: - Actions
    public func moveToPage(at index: Int) {
        self.collectionView.scrollToItem(at: IndexPath(item: index, section: 0), at: .centeredHorizontally, animated: true)
    }

    // MARK: - Delegate
    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        // LINIA2 (1025): ширина 0 (экран уходит в фон / ещё не разложен) — Int(NaN/∞) = вылет SIGTRAP.
        let w = self.collectionView.frame.size.width
        let x = self.collectionView.contentOffset.x / w
        guard w > 0, x.isFinite else { return }
        let page = Int(x)

        self.delegate?.didSelectPage(index: page)
    }

    // MARK: - Layout Delegate
    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {

        return CGSize(width: self.collectionView.frame.width, height: self.collectionView.frame.height)
    }

    public func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, minimumLineSpacingForSectionAt section: Int) -> CGFloat {
        return 0
    }
}
