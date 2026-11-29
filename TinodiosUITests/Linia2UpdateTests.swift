//
//  Linia2UpdateTests.swift
//  Линия 2.0: «Предложение обновиться» (L2_VERUPD) — ответ versions.json подменяется аргументом
//  `-l2-fake-versions '<json>'` (только под -l2-uitest, сеть не используется).
//  test1 — сервер новее (build 999999): окно с версией, «Что нового», [Обновить] [Позже] [Пропустить]; «Позже» закрывает.
//  test2 — своя версия ниже min: полноэкранная заглушка только с «Обновить» (без «Позже» / «Пропустить»), не закрывается.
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

    func test1_OptionalUpdateLaterCloses() {
        launch(#"{"schema":1,"ios":{"current":"9.9.9","build":999999,"min":"","url":"","testflight":"","notes":{"ru":"Проверка окна обновления","en":"Update window check"}}}"#)
        let sheet = any("l2.update.sheet")
        XCTAssertTrue(sheet.waitForExistence(timeout: 20), "окно «Доступна новая версия» не показано")
        XCTAssertTrue(any("l2.update.title").label.contains("9.9.9"), "в заголовке нет версии: \(any("l2.update.title").label)")
        XCTAssertTrue(any("l2.update.notes").exists, "нет «Что нового»")
        XCTAssertTrue(app.buttons["l2.update.update"].exists)
        XCTAssertTrue(app.buttons["l2.update.skip"].exists)
        screenshot("Окно обновления")
        wait(app.buttons["l2.update.later"], "«Позже»").tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: sheet)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(app.state, .runningForeground)
    }

    func test2_MandatoryHasOnlyUpdate() {
        launch(#"{"schema":1,"ios":{"current":"9.9.9","build":999999,"min":"9.0","url":"","testflight":"","notes":{"ru":"Обязательное","en":"Required"}}}"#)
        let wall = any("l2.update.mandatory")
        XCTAssertTrue(wall.waitForExistence(timeout: 20), "обязательная заглушка не показана")
        XCTAssertTrue(app.buttons["l2.update.update"].exists, "нет «Обновить»")
        XCTAssertFalse(app.buttons["l2.update.later"].exists, "у обязательного не должно быть «Позже»")
        XCTAssertFalse(app.buttons["l2.update.skip"].exists, "у обязательного не должно быть «Пропустить»")
        screenshot("Обязательное обновление")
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
