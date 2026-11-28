//
//  ProgressView.swift
//  Tinodios
//
//  Copyright © 2020 Tinode. All rights reserved.
//

import UIKit

class ProgressView: UIView {

    @IBOutlet weak var containerView: UIView!
    @IBOutlet weak var progressView: UIProgressView!
    @IBOutlet weak var cancelButton: UIButton!

    override init(frame: CGRect) {
        super.init(frame: frame)
        loadNib()
    }
    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        loadNib()
    }

    private func loadNib() {
        Bundle.main.loadNibNamed("ProgressView", owner: self, options: nil)
        addSubview(containerView)
        containerView.frame = self.bounds
        containerView.autoresizingMask = [.flexibleWidth]
        // L2_UI1129: отправка файла — «пульс» слева от полосы выгрузки (как в вебе .uploader).
        for c in containerView.constraints where (c.firstItem === progressView && c.firstAttribute == .leading) {
            c.isActive = false
        }
        let pulse = Linia2PulseLine.loader(width: 30)
        pulse.isAccessibilityElement = false
        pulse.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(pulse)
        NSLayoutConstraint.activate([
            pulse.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            pulse.centerYAnchor.constraint(equalTo: containerView.centerYAnchor),
            progressView.leadingAnchor.constraint(equalTo: pulse.trailingAnchor, constant: 6),
        ])
    }

    @IBAction func cancelProgress(_ sender: Any) {
    }

    public func setProgress(_ progress: Float) {
        progressView.setProgress(progress, animated: true)
    }
}
