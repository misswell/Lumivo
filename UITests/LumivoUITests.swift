import XCTest

final class LumivoUITests: XCTestCase {
  @MainActor func testMockImport() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-onlyNew", "NO", "-target", "files"]
    app.launch()
    func tap(_ name: String) {
      let button = app.buttons[name]
      XCTAssertTrue(button.waitForExistence(timeout: 12))
      button.tap()
    }
    tap("mock")
    for i in 0..<4 { tap("asset-\(i)") }
    tap("choose")
    tap("start")
    tap("pause")
    tap("resume")
    XCTAssertTrue(
      app.staticTexts.containing(NSPredicate(format: "label == '4 / 4 saved'")).firstMatch
        .waitForExistence(timeout: 35))
    app.terminate()
    app.launch()
    app.tabBars.buttons["Transfers"].tap()
    XCTAssertTrue(
      app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'MOCK0000'")).firstMatch
        .waitForExistence(timeout: 10))
  }
}
