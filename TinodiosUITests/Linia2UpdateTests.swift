//
//  Linia2UpdateTests.swift
//  Линия 2.0: «Предложение обновиться» (L2_VERUPD) — ответ versions.json подменяется аргументом
//  `-l2-fake-versions '<json>'` (только под -l2-uitest, сеть не используется).
//  test1 — сервер новее (build 999999): окно «Доступно обновление» с версией, «Что нового» (3 строки + «Подробнее»),
//          ползунок «Смахните, чтобы обновить» (id l2.update.update, для VoiceOver — кнопка «Обновить»), ✕ (= «Позже»),
//          «Пропустить эту версию». Ползунок, отпущенный на полпути, обновление НЕ запускает; дотянутый до конца —
//          запускает (под тестом вместо App Store появляется метка l2.update.launched). ✕ закрывает окно.
//  test2 — своя версия ниже min: полноэкранная заглушка только с ползунком (без ✕ / «Пропустить»), смахивание
//          запускает обновление, окно не закрывается.
//  test3 — та же версия, что у сервера (build 0, current 0.0.1): окна нет.
//

import XCTest

final class Linia2UpdateTests: Linia2CallTestBase {

    private func launch(_ json: String) {
        app.launchArguments += ["-l2-fake-versions", json]
        app.launch()
        dismissSpringboardAlerts()
        // PIN мог остаться от предыдущих тестов на этом симуляторе.
        if app.staticTexts["Введите PIN-код"].waitForExistence(timeout: 4) { enterPin() }
    }

    /// Тянуть ползунок от ручки до доли `to` его ширины.
    private func drag(_ slider: XCUIElement, to: CGFloat) {
        let start = slider.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 30, dy: 0))
        let end = slider.coordinate(withNormalizedOffset: CGVector(dx: to, dy: 0.5))
        start.press(forDuration: 0.15, thenDragTo: end)
    }

    func test1_OptionalUpdateLaterCloses() {
        let notes = "Проверка окна обновления: первая строка заметок. Вторая строка — что исправлено в этой версии. " +
            "Третья строка — новые функции. Четвёртая строка, которая должна спрятаться под «Подробнее». Пятая строка."
        launch(#"{"schema":1,"ios":{"current":"9.9.9","build":999999,"min":"","url":"","testflight":"","notes":{"ru":"\#(notes)","en":"Update window check"}}}"#)
        let sheet = any("l2.update.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: 20), "окно «Доступно обновление» не показано")
        XCTAssertTrue(any("l2.update.title").exists, "нет заголовка")
        XCTAssertTrue(any("l2.update.version").label.contains("9.9.9"), "нет версии: \(any("l2.update.version").label)")
        XCTAssertTrue(any("l2.update.notes").exists, "нет «Что нового»")
        let slider = app.buttons["l2.update.update"]
        XCTAssertTrue(slider.exists, "нет ползунка «Смахните, чтобы обновить» (кнопка «Обновить» для VoiceOver)")
        XCTAssertTrue(app.buttons["l2.update.skip"].exists, "нет «Пропустить эту версию»")
        XCTAssertTrue(app.buttons["l2.update.close"].exists, "нет ✕")
        screenshot("Окно обновления")
        if app.buttons["l2.update.more"].exists {
            app.buttons["l2.update.more"].tap()
            screenshot("Окно обновления — Подробнее")
        }
        // Отпустил на полпути — пружиной назад, обновление не запускается.
        drag(slider, to: 0.45)
        sleep(1)
        XCTAssertFalse(any("l2.update.launched").exists, "обновление запустилось от неполного смахивания")
        // Дотянул до конца — запуск обновления.
        drag(slider, to: 0.98)
        XCTAssertTrue(any("l2.update.launched").waitForExistence(timeout: 5), "смахивание до конца не запустило обновление")
        // ✕ (= «Позже») закрывает.
        wait(app.buttons["l2.update.close"], "✕").tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: sheet)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(app.state, .runningForeground)
    }

    func test2_MandatoryHasOnlyUpdate() {
        launch(#"{"schema":1,"ios":{"current":"9.9.9","build":999999,"min":"9.0","url":"","testflight":"","notes":{"ru":"Обязательное","en":"Required"}}}"#)
        let wall = any("l2.update.mandatory")
        XCTAssertTrue(wall.waitForExistence(timeout: 20), "обязательная заглушка не показана")
        let slider = app.buttons["l2.update.update"]
        XCTAssertTrue(slider.exists, "нет ползунка «Обновить»")
        XCTAssertFalse(app.buttons["l2.update.close"].exists, "у обязательного не должно быть ✕ («Позже»)")
        XCTAssertFalse(app.buttons["l2.update.skip"].exists, "у обязательного не должно быть «Пропустить»")
        screenshot("Обязательное обновление")
        drag(slider, to: 0.98)
        XCTAssertTrue(any("l2.update.launched").waitForExistence(timeout: 5), "смахивание не запустило обновление")
        // Не закрывается смахиванием.
        app.swipeDown()
        sleep(1)
        XCTAssertTrue(wall.exists, "обязательная заглушка закрылась")
    }

    func test3_SameVersionNoWindow() {
        launch(#"{"schema":1,"ios":{"current":"0.0.1","build":0,"min":"","url":"","testflight":"","notes":{"ru":"","en":""}}}"#)
        sleep(6)
        XCTAssertFalse(any("l2.update.sheet").exists, "окно показано, хотя сервер не новее")
        XCTAssertFalse(any("l2.update.mandatory").exists)
    }
}
