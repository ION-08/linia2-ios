//
//  Linia2Versions.swift
//  Линия 2.0: «Предложение обновиться» — разбор раздела `ios` из versions.json и решение, что показать
//  (чистая логика без UIKit, покрыта юнит-тестами TinodeSDKTests). Контракт: /opt/linia2/CONTRACTS.md,
//  раздел «Версии и „Предложение обновиться“».
//

import Foundation

public enum Linia2Versions {

    /// Раздел `ios` из versions.json (публичного или полного /invite/api/versions).
    public struct Info: Equatable {
        public var current: String
        public var build: Int
        public var min: String
        public var url: String
        public var testflight: String
        public var notesRu: String
        public var notesEn: String

        public init(current: String, build: Int = 0, min: String = "", url: String = "", testflight: String = "",
                    notesRu: String = "", notesEn: String = "") {
            self.current = current; self.build = build; self.min = min; self.url = url
            self.testflight = testflight; self.notesRu = notesRu; self.notesEn = notesEn
        }

        /// Ключ версии для «Пропустить эту версию».
        public var skipKey: String { build > 0 ? "\(current)(\(build))" : current }

        /// Разбор целого versions.json (берётся `ios`); nil — нет раздела / битый JSON.
        public static func parse(_ data: Data) -> Info? {
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return parse(obj)
        }

        public static func parse(_ obj: [String: Any]) -> Info? {
            guard let ios = obj["ios"] as? [String: Any] else { return nil }
            func str(_ k: String) -> String { ((ios[k] as? String) ?? (ios[k] as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespaces) }
            let notes = ios["notes"] as? [String: Any] ?? [:]
            var build = 0
            if let n = ios["build"] as? NSNumber { build = n.intValue } else if let s = ios["build"] as? String { build = Int(s) ?? 0 }
            return Info(current: str("current"), build: build, min: str("min"), url: str("url"), testflight: str("testflight"),
                        notesRu: (notes["ru"] as? String) ?? "", notesEn: (notes["en"] as? String) ?? "")
        }
    }

    public enum Decision: Equatable {
        case none
        /// Доступна новая версия: [Обновить] [Позже] [Пропустить эту версию].
        case optional
        /// Своя версия ниже `min`: только [Обновить], окно не закрывается.
        case mandatory
        /// Есть что показать, но идёт звонок — показать после его окончания.
        case deferred(mandatory: Bool)
    }

    /// Сравнение версий по числам через точку: "1.2.10" > "1.2.9", "1.2" == "1.2.0". Нечисловые хвосты отбрасываются.
    public static func compare(_ a: String, _ b: String) -> ComparisonResult {
        func parts(_ s: String) -> [Int] {
            s.split(separator: ".").map { p in Int(p.prefix { $0.isNumber }) ?? 0 }
        }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// Сервер новее установленной: `build` (если > 0) против CFBundleVersion, иначе `current` против CFBundleShortVersionString.
    public static func isNewer(_ info: Info, appVersion: String, appBuild: Int) -> Bool {
        if info.build > 0 {
            if info.build != appBuild { return info.build > appBuild }
            return false
        }
        guard !info.current.isEmpty else { return false }
        return compare(info.current, appVersion) == .orderedDescending
    }

    /// Установленная ниже `min`: `min` без точки (целое) — номер сборки против CFBundleVersion, иначе — маркетинговая версия.
    public static func isBelowMin(_ info: Info, appVersion: String, appBuild: Int) -> Bool {
        let m = info.min
        guard !m.isEmpty else { return false }
        if !m.contains("."), let mb = Int(m) { return mb > 0 && appBuild > 0 && appBuild < mb }
        return compare(appVersion, m) == .orderedAscending
    }

    /// Что показать. `skipped` — ключ версии, которую пользователь пропустил; `postponed` — «Позже» в этом запуске.
    public static func decide(_ info: Info, appVersion: String, appBuild: Int, skipped: String?,
                              postponed: Bool, inCall: Bool) -> Decision {
        let d: Decision
        if isBelowMin(info, appVersion: appVersion, appBuild: appBuild) {
            d = .mandatory
        } else if isNewer(info, appVersion: appVersion, appBuild: appBuild), skipped != info.skipKey, !postponed {
            d = .optional
        } else {
            d = .none
        }
        if inCall, d != .none { return .deferred(mandatory: d == .mandatory) }
        return d
    }

    /// Куда ведёт «Обновить»: App Store (`url`), иначе `testflight`, иначе приложение TestFlight (itms-beta://),
    /// иначе страница TestFlight. Относительный `url` достраивается от `host`.
    public static func updateURLs(_ info: Info, host: String) -> [URL] {
        var out: [URL] = []
        for s in [info.url, info.testflight] where !s.isEmpty {
            if s.hasPrefix("/") { if let u = URL(string: "https://\(host)\(s)") { out.append(u) } }
            else if let u = URL(string: s) { out.append(u) }
        }
        if let u = URL(string: "itms-beta://") { out.append(u) }
        if let u = URL(string: "https://testflight.apple.com") { out.append(u) }
        return out
    }
}
