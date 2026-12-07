import XCTest

final class WorkspaceTests: XCTestCase {
    @MainActor
    func testRepresentativeScreens() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--parolu-ui-test"]
        app.launch()
        let title = app.descendants(matching: .any).matching(identifier: "reader-book-title").firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 25), app.debugDescription)
        let displayed = [title.label, title.value as? String ?? "", title.title]
        XCTAssertTrue(displayed.contains { $0.hasPrefix("La fenestro restis malfermita.") }, "Reader title: \(displayed)")
        let passage = NSPredicate(format: "value CONTAINS %@", "Mia fratino metis freŝajn florojn")
        let reader = app.textViews.matching(passage).firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(app.buttons["Ripeti frazon"].firstMatch.exists, app.debugDescription)
        capture("01-legilo", app)

        open("classics", title: "Klasikaj verkoj", in: app)
        let classic = app.descendants(matching: .any).matching(identifier: "classic-kredu-min").firstMatch
        XCTAssertTrue(classic.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(contains("Kredu min, Sinjorino!", element: classic), classic.debugDescription)
        capture("02-klasikaj-verkoj", app)

        open("export", title: "Sonlibroj", in: app)
        #if os(macOS)
        if app.windows.firstMatch.exists { capture("diagnostic-export-window", app) }
        #endif
        let sectionTitle = app.descendants(matching: .any).matching(identifier: "export-chapters-title").firstMatch
        XCTAssertTrue(sectionTitle.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(contains("Ĉapitroj", element: sectionTitle), sectionTitle.debugDescription)
        XCTAssertTrue(app.buttons["Elekti ĉiujn"].firstMatch.exists, app.debugDescription)
        capture("03-sonlibroj", app)

        open("library", title: "Biblioteko", in: app)
        let collection = app.descendants(matching: .any).matching(identifier: "library-collection").firstMatch
        XCTAssertTrue(collection.waitForExistence(timeout: 12), app.debugDescription)
        capture("04-biblioteko", app)
    }

    @MainActor
    private func contains(_ title: String, element: XCUIElement) -> Bool {
        let values = [element.label, element.value as? String ?? "", element.title]
        if values.contains(where: { $0.contains(title) }) { return true }
        let predicate = NSPredicate(format: "label CONTAINS %@", title)
        return element.descendants(matching: .any).matching(predicate).firstMatch.exists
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
