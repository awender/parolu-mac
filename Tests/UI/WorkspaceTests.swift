import XCTest

final class WorkspaceTests: XCTestCase {
    @MainActor
    func testRepresentativeScreens() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--parolu-ui-test"]
        app.launch()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "La fenestro")).firstMatch.waitForExistence(timeout: 20))
        capture("01-legilo", app)

        open("classics", title: "Klasikaj verkoj", in: app)
        XCTAssertTrue(app.staticTexts["Kredu min, Sinjorino!"].firstMatch.waitForExistence(timeout: 12))
        capture("02-klasikaj-verkoj", app)

        open("export", title: "Sonlibroj", in: app)
        XCTAssertTrue(app.staticTexts["Ĉapitroj"].firstMatch.waitForExistence(timeout: 12))
        capture("03-sonlibroj", app)
    }

    @MainActor
    private func open(_ id: String, title: String, in app: XCUIApplication) {
        let direct = app.buttons["screen-\(id)"].firstMatch
        if direct.exists && direct.isHittable { activate(direct); return }
        let menu = app.buttons["screen-menu"].firstMatch
        if menu.exists && menu.isHittable {
            activate(menu)
            activate(app.buttons[title].firstMatch)
            return
        }
        let item = app.buttons[title].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        activate(item)
    }

    @MainActor
    private func activate(_ item: XCUIElement) {
        #if os(macOS)
        item.click()
        #else
        item.tap()
        #endif
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        #if os(macOS)
        let image = app.windows.firstMatch.screenshot()
        #else
        let image = XCUIScreen.main.screenshot()
        #endif
        let attachment = XCTAttachment(screenshot: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
