import XCTest

final class LumivoUITests: XCTestCase {
  @MainActor func testRememberHotspotPreferenceSurvivesRelaunch() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    func openPreference() -> XCUIElement {
      app.launch()
      XCTAssertTrue(app.buttons["camera.stop"].waitForExistence(timeout: 15))
      app.buttons["Settings"].tap()
      let toggle = app.switches["camera.rememberHotspot"].firstMatch
      XCTAssertTrue(toggle.waitForExistence(timeout: 6))
      return toggle
    }
    let first = openPreference()
    let automatic = app.switches["camera.autoReconnect"].firstMatch
    XCTAssertTrue(automatic.waitForExistence(timeout: 6))
    XCTAssertFalse(app.buttons["camera.forget"].exists)
    func flip(_ control: XCUIElement) {
      // A SwiftUI Form can expose both the whole row and its inner UISwitch.
      let inner = control.switches.firstMatch
      let target = inner.exists ? inner : control
      XCTAssertTrue(target.isEnabled && target.isHittable)
      if target.frame.width < 120 {
        target.tap()
      } else {
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.87, dy: 0.5)).tap()
      }
    }
    let beforeReconnect = automatic.value as? String
    let beforeMemory = first.value as? String
    XCTAssertTrue(["0", "1"].contains(beforeReconnect ?? ""))
    XCTAssertTrue(["0", "1"].contains(beforeMemory ?? ""))
    let newReconnect = beforeReconnect == "1" ? "0" : "1"
    let newMemory = beforeMemory == "1" ? "0" : "1"
    flip(automatic)
    XCTAssertEqual(automatic.value as? String, newReconnect)
    XCTAssertEqual(first.value as? String, beforeMemory)
    flip(first)
    XCTAssertEqual(first.value as? String, newMemory)
    XCTAssertEqual(automatic.value as? String, newReconnect)
    app.terminate()
    let next = openPreference()
    XCTAssertEqual(next.value as? String, newMemory)
    XCTAssertEqual(automatic.value as? String, newReconnect)
    if next.value as? String == newMemory { flip(next) }
    if automatic.value as? String == newReconnect { flip(automatic) }
    XCTAssertEqual(next.value as? String, beforeMemory)
    XCTAssertEqual(automatic.value as? String, beforeReconnect)
    app.buttons["settings.done"].tap()
    XCTAssertTrue(app.buttons["camera.stop"].waitForExistence(timeout: 6))
  }

  @MainActor func testDiscoveryWithoutCamera() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    app.launch()
    let stop = app.buttons["camera.stop"]
    XCTAssertTrue(stop.waitForExistence(timeout: 12))
    let guidance = app.staticTexts.matching(NSPredicate(
      format: "label CONTAINS %@ AND label CONTAINS %@", "shooting mode", "Add New Device"))
    XCTAssertTrue(guidance.firstMatch.waitForExistence(timeout: 3))
    XCTAssertFalse(app.textFields["IP"].exists)
    XCTAssertFalse(app.buttons["camera.advanced"].exists)
    stop.tap()
    let retry = app.buttons["camera.retry"]
    XCTAssertTrue(retry.waitForExistence(timeout: 4))
    app.buttons["Settings"].tap()
    XCTAssertTrue(app.buttons["settings.done"].waitForExistence(timeout: 6))
    app.buttons["settings.done"].tap()
    XCTAssertTrue(retry.waitForExistence(timeout: 6))
    XCTAssertFalse(stop.exists)
    retry.tap()
    XCTAssertTrue(stop.waitForExistence(timeout: 4))
    XCTAssertFalse(app.buttons["camera.candidate"].exists)
    XCTAssertFalse(app.secureTextFields.firstMatch.exists)
  }

  @MainActor func testWiFiRecoveryWaitsForConsentAndCancellationIsFinal() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest", "-LumivoWiFiRecoveryTest"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    app.launch()
    let proceed = app.buttons["camera.continueWiFi"]
    tap(app, "mock")
    XCTAssertTrue(proceed.waitForExistence(timeout: 8))
    XCTAssertFalse(app.staticTexts["gallery.count"].exists)
    tap(app, "camera.cancel")
    XCTAssertTrue(app.buttons["camera.retry"].waitForExistence(timeout: 8))
    XCTAssertEqual(app.staticTexts["camera.status"].label, "Setup incomplete")
    XCTAssertFalse(proceed.exists)
    XCTAssertFalse(app.staticTexts["gallery.count"].exists)
    tap(app, "mock")
    tap(app, "camera.continueWiFi")
    XCTAssertTrue(app.staticTexts["gallery.count"].waitForExistence(timeout: 12))
    XCTAssertFalse(proceed.exists)
  }

  @MainActor func testSavedWiFiOffersSetupAndDoesNotLoopAfterPickerFailure() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest", "-LumivoWiFiRecoveryTest",
                           "-LumivoSavedRouteTest"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    app.launch()
    tap(app, "mock")
    let authorize = app.buttons["camera.authorizeAutoJoin"]
    XCTAssertTrue(authorize.waitForExistence(timeout: 8))
    XCTAssertTrue(app.buttons["camera.continueWiFi"].exists)
    XCTAssertFalse(app.staticTexts["gallery.count"].exists)
    tap(app, "camera.authorizeAutoJoin")
    XCTAssertTrue(authorize.waitForNonExistence(timeout: 5))
    XCTAssertTrue(app.buttons["camera.continueWiFi"].exists)
    XCTAssertFalse(app.staticTexts["gallery.count"].exists)
    tap(app, "camera.cancel")
    XCTAssertTrue(app.buttons["camera.retry"].waitForExistence(timeout: 8))
    tap(app, "mock")
    XCTAssertTrue(authorize.waitForExistence(timeout: 8))
    tap(app, "camera.continueWiFi")
    XCTAssertTrue(app.staticTexts["gallery.count"].waitForExistence(timeout: 12))
  }

  @MainActor func testGalleryDenialRetryAndPaging() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest", "-LumivoGalleryDeniedTest"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    app.launch()
    func tap(_ id: String) {
      let button = app.buttons[id]
      XCTAssertTrue(button.waitForExistence(timeout: 15))
      button.tap()
    }
    tap("mock")
    tap("gallery.retry")
    let count = app.staticTexts["gallery.count"]
    XCTAssertTrue(count.waitForExistence(timeout: 15))
    XCTAssertEqual(count.label, "50 / 1050")
    let more = app.buttons["gallery.more"]
    for _ in 0..<8 {
      if more.isHittable { break }
      app.swipeUp(velocity: .fast)
    }
    tap("gallery.more")
    let loaded = NSPredicate(format: "label == '100 / 1050'")
    let expectation = XCTNSPredicateExpectation(predicate: loaded, object: count)
    XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 15), .completed)
    XCTAssertFalse(app.buttons["gallery.retry"].exists)
  }

  @MainActor private func launchBrowser(usePhotoLibrary: Bool = false) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest", "-photoGridColumnCount", "5"]
    if !usePhotoLibrary { app.launchArguments.append("-LumivoTestFolder") }
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    app.launch()
    tap(app, "mock")
    return app
  }

  @MainActor private func tap(_ app: XCUIApplication, _ id: String) {
    let button = id.hasPrefix("asset-") ? app.descendants(matching: .any).matching(identifier: id).firstMatch : app.buttons[id].firstMatch
    guard button.waitForExistence(timeout: 15) else { return XCTFail("Missing control \(id)") }
    button.tap()
  }

  @MainActor private func waitForEnabled(_ button: XCUIElement) {
    let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: button)
    XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 25), .completed)
  }

  @MainActor func testPhotoPreviewZoomPagingSelectionAndCancel() {
    let app = launchBrowser()
    tap(app, "gallery.open")
    tap(app, "asset-0-originalJPEG")
    let image = app.images["preview.image"].firstMatch
    guard image.waitForExistence(timeout: 6) else { return XCTFail("No preview image") }
    XCTAssertEqual(app.staticTexts["preview.title"].label, "MOCK0000.JPG")
    image.doubleTap()
    let zoomed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "250%"), object: image)
    XCTAssertEqual(XCTWaiter.wait(for: [zoomed], timeout: 4), .completed)
    image.doubleTap()
    let reset = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "100%"), object: image)
    XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 4), .completed)
    image.swipeLeft()
    let title = app.staticTexts["preview.title"]
    let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'MOCK0001.JPG'"), object: title)
    XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
    tap(app, "preview.select")
    tap(app, "preview.close")
    waitForEnabled(app.buttons["choose"])
    let second = app.descendants(matching: .any).matching(identifier: "asset-1-originalJPEG").firstMatch
    XCTAssertEqual(second.value as? String, "已选择")
    tap(app, "selection.cancel")
    tap(app, "gallery.open")
    XCTAssertTrue(app.buttons["choose"].waitForExistence(timeout: 6))
    XCTAssertFalse(app.buttons["choose"].isEnabled)
    tap(app, "selection.cancel")
  }

  @MainActor func testGridSweepPinchAndPreserveSelection() {
    let app = launchBrowser()
    tap(app, "gallery.open")
    tap(app, "selection.mode")
    let grid = app.collectionViews["selection.grid"].firstMatch
    let first = app.descendants(matching: .any).matching(identifier: "asset-0-originalJPEG").firstMatch
    let third = app.descendants(matching: .any).matching(identifier: "asset-2-originalJPEG").firstMatch
    guard first.waitForExistence(timeout: 6), third.exists else { return XCTFail("Missing cells") }
    first.press(forDuration: 0.08, thenDragTo: third)
    XCTAssertEqual(first.value as? String, "已选择")
    XCTAssertEqual(third.value as? String, "已选择")
    let three = app.staticTexts["已选 3 个"]
    XCTAssertTrue(three.exists)
    let oldSize = first.frame.width
    grid.pinch(withScale: 1.65, velocity: 1.5)
    let newSize = grid.cells.firstMatch.frame.width
    XCTAssertGreaterThan(newSize, oldSize)
    XCTAssertTrue(three.exists)
    grid.pinch(withScale: 0.60, velocity: -1.2)
    let compactSize = grid.cells.firstMatch.frame.width
    XCTAssertLessThan(compactSize, newSize * 0.9)
    XCTAssertTrue(three.exists)
    // At the first row a downward flick dismisses the sheet.
    if !first.exists || !first.isHittable { grid.swipeDown(velocity: .fast) }
    XCTAssertTrue(first.waitForExistence(timeout: 4))
    XCTAssertEqual(first.value as? String, "已选择")
    XCTAssertTrue(app.buttons["choose"].isEnabled)
    first.press(forDuration: 0.65)
    guard app.buttons["preview.select"].waitForExistence(timeout: 5) else { return XCTFail("No long-press preview") }
    XCTAssertEqual(app.buttons["preview.select"].value as? String, "已选择")
    tap(app, "preview.select")
    tap(app, "preview.close")
    XCTAssertTrue(app.staticTexts["已选 2 个"].waitForExistence(timeout: 5))
    tap(app, "selection.mode")
    first.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.12)).tap()
    XCTAssertTrue(three.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["preview.close"].exists)
    tap(app, "selection.cancel")
  }

  @MainActor func testBrowserClosesWithoutDisconnectAndSelectionCancels() {
    let app = launchBrowser()
    tap(app, "browser.close")
    tap(app, "browser.open")
    tap(app, "download")
    XCTAssertTrue(app.buttons["scope.edit"].waitForExistence(timeout: 6))
    XCTAssertFalse(app.buttons["scope.checkmark.circle"].isEnabled)
    XCTAssertFalse(app.buttons["scope.bolt"].exists)
    tap(app, "scope.edit")
    tap(app, "selection.all")
    let deselect = app.buttons["selection.all"]
    let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == '取消全选'"), object: deselect)
    XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 20), .completed)
    tap(app, "selection.cancel")
    tap(app, "download")
    XCTAssertTrue(app.buttons["scope.checkmark.circle"].waitForExistence(timeout: 6))
    XCTAssertFalse(app.buttons["scope.checkmark.circle"].isEnabled)
  }

  @MainActor func testFullScopePreparesInMenuAndOpensAlbumRoot() {
    let app = launchBrowser()
    tap(app, "download")
    let all = app.buttons["scope.photo.stack"]
    waitForEnabled(all)
    XCTAssertEqual(all.value as? String, "1050")
    XCTAssertEqual(app.buttons["scope.sparkles.rectangle.stack"].value as? String, "1050")
    tap(app, "scope.photo.stack")
    XCTAssertTrue(app.buttons["destination.switch"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["destination.local"].exists)
    XCTAssertFalse(app.buttons["index.resume"].exists)
    XCTAssertFalse(app.buttons["start"].isEnabled)
    tap(app, "destination.switch")
    tap(app, "destination.files")
    waitForEnabled(app.buttons["start"])
    tap(app, "destination.switch")
    tap(app, "destination.photos")
    XCTAssertFalse(app.buttons["start"].isEnabled)
    tap(app, "destination.cancel")
    tap(app, "download")
    XCTAssertTrue(all.waitForExistence(timeout: 8))
    XCTAssertEqual(all.value as? String, "1050")
    XCTAssertFalse(app.buttons["index.pause"].exists)
  }

  #if targetEnvironment(simulator)
  @MainActor func testAppIconSelectionSurvivesRelaunch() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-LumivoRadioTest"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    let system = app.buttons["settings.icon.system"]
    let light = app.buttons["settings.icon.light"]
    let dark = app.buttons["settings.icon.dark"]
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    func openSettings() {
      app.launch()
      XCTAssertTrue(app.buttons["camera.stop"].waitForExistence(timeout: 15))
      app.buttons["设置"].tap()
      XCTAssertTrue(system.waitForExistence(timeout: 6))
    }
    @discardableResult
    func choose(_ button: XCUIElement) -> Bool {
      XCTAssertFalse(button.isSelected)
      button.tap()
      // SpringBoard owns the success alert. Querying the covered app first
      // can stall its accessibility snapshot until the alert is dismissed.
      let message = springboard.alerts.firstMatch
      let confirmed = message.waitForExistence(timeout: 6)
      if confirmed {
        let iconMessage = NSPredicate(format: "label CONTAINS[c] 'icon' OR label CONTAINS '图标'")
        XCTAssertTrue(message.staticTexts.matching(iconMessage).firstMatch.exists)
        XCTAssertEqual(message.buttons.count, 1)
        message.buttons.firstMatch.tap()
      }
      XCTAssertTrue(button.wait(for: \.isSelected, toEqual: true, timeout: 5))
      XCTAssertFalse(app.staticTexts["暂时无法更换图标"].exists)
      XCTAssertEqual([system, light, dark].filter(\.isSelected).count, 1)
      return confirmed
    }
    openSettings()
    let cycle = [system, dark, light]
    let original = try XCTUnwrap(cycle.firstIndex(where: \.isSelected))
    XCTAssertTrue(dark.isEnabled && light.isEnabled && system.isEnabled)
    let next = cycle[(original + 1) % cycle.count]
    let confirmed = choose(next)
    app.terminate()
    openSettings()
    XCTAssertTrue(next.isSelected)
    XCTAssertEqual(cycle.filter(\.isSelected).count, 1)

    // On iOS 26 simulators LaunchServices can apply a change but fail to
    // load the confirmation UI (EIO), then reject further changes (EAGAIN).
    // In that case run one real transition per boot, advancing on each run.
    if !confirmed && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 {
      print("Icon persisted without a system alert. Continue the cycle after simulator reboot.")
      return
    }
    choose(cycle[(original + 2) % cycle.count])
    choose(cycle[original])
  }

  @MainActor func testPreviewFolderPaging() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest", "-LumivoDirectoryFixture",
                           "-LumivoSlowPages", "-photoGridColumnCount", "8"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    app.launch()
    tap(app, "mock")
    tap(app, "gallery.open")
    // The compact grid opens on 20 records and fills the viewport with one more page.
    let cells = app.collectionViews["selection.grid"].firstMatch.cells
    let last = cells.element(boundBy: 39)
    guard last.waitForExistence(timeout: 8) else { return XCTFail("Missing second page") }
    last.tap()
    let position = app.staticTexts["preview.position"]
    // All timestamps in the directory fixture match. The next 50 records sort
    // before the current one, so follow its media ID rather than the old index.
    let extended = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label BEGINSWITH '90 / 90'"), object: position)
    XCTAssertEqual(XCTWaiter.wait(for: [extended], timeout: 8), .completed)
    XCTAssertEqual(app.staticTexts["preview.title"].label, "P1400681.JPG")
    tap(app, "preview.select")
    app.swipeRight()
    let moved = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label == 'P1400680.JPG'"), object: app.staticTexts["preview.title"])
    XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 5), .completed)
    XCTAssertTrue(app.buttons["preview.close"].exists)
    app.swipeDown()
    waitForEnabled(app.buttons["choose"])
    XCTAssertTrue(app.staticTexts["已选 1 个"].exists)
    tap(app, "selection.cancel")
  }

  @MainActor func testChooseDestinationWhileIndexingVerifiedFolder() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest", "-LumivoDirectoryFixture", "-LumivoSlowPages"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    app.launch()
    tap(app, "mock")
    tap(app, "download")
    XCTAssertTrue(app.staticTexts["index.progress"].waitForExistence(timeout: 5))
    let all = app.buttons["scope.photo.stack"]
    let fresh = app.buttons["scope.sparkles.rectangle.stack"]
    XCTAssertTrue((fresh.value as? String)?.hasPrefix("已核对 ") == true)
    XCTAssertTrue(all.isEnabled)
    XCTAssertTrue(app.buttons["scope.sparkles.rectangle.stack"].isEnabled)
    XCTAssertEqual(all.value as? String, "681")
    all.tap()
    XCTAssertTrue(app.staticTexts["destination.index.progress"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["start"].isEnabled)
    tap(app, "destination.cancel")
    waitForEnabled(app.buttons["download"])
    tap(app, "download")
    tap(app, "scope.sparkles.rectangle.stack")
    XCTAssertTrue(app.buttons["destination.switch"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["destination.index.progress"].waitForNonExistence(timeout: 20))
    XCTAssertFalse(app.buttons["destination.index.resume"].exists)
    tap(app, "destination.cancel")
    tap(app, "download")
    XCTAssertTrue(all.waitForExistence(timeout: 5))
    XCTAssertEqual(all.value as? String, "681")
    XCTAssertFalse(app.buttons["index.pause"].exists)
    XCTAssertEqual(fresh.value as? String, "681")
    app.terminate()
    app.launch()
    tap(app, "mock")
    tap(app, "download")
    let cached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '约 681 个'"), object: fresh)
    XCTAssertEqual(XCTWaiter.wait(for: [cached], timeout: 5), .completed)
    XCTAssertTrue(app.staticTexts["index.progress"].exists)
    tap(app, "index.pause")
    XCTAssertTrue(app.buttons["index.resume"].waitForExistence(timeout: 5))
    XCTAssertTrue((fresh.value as? String)?.hasPrefix("已核对 ") == true)
  }

  @MainActor func testRootDirectoryRefreshAndReconnect() {
    let app = XCUIApplication()
    app.launchArguments = ["-AppleLanguages", "(en)", "-LumivoRadioTest", "-LumivoDirectoryFixture"]
    app.launchEnvironment["LUMIVO_UI_TEST_STORE"] = UUID().uuidString
    func openRoot() {
      app.launch()
      tap(app, "mock")
      XCTAssertTrue(app.buttons["gallery.open"].waitForExistence(timeout: 12))
      XCTAssertTrue(app.buttons["gallery.open"].label.contains("681"))
      tap(app, "folder.parent")
      let done = app.staticTexts.matching(NSPredicate(format: "label == '共 20 个文件夹'")).firstMatch
      XCTAssertTrue(done.waitForExistence(timeout: 10))
      XCTAssertFalse(app.buttons["download"].exists)
    }
    openRoot()
    XCTAssertFalse(app.buttons["folder.refresh"].exists)
    app.terminate()
    openRoot()
    XCTAssertTrue(app.buttons["folder.refresh"].exists)
    let older = app.buttons.matching(NSPredicate(format: "label == '打开文件夹 127'")).firstMatch
    XCTAssertTrue(older.waitForExistence(timeout: 5))
    older.tap()
    XCTAssertTrue(app.buttons["gallery.open"].waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["gallery.open"].label.contains("996"))
    tap(app, "folder.parent")
    tap(app, "folder.refresh")
    XCTAssertTrue(app.staticTexts["共 20 个文件夹"].waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["folder.refresh"].exists)
  }

  @MainActor func testPhotoLibraryAccessAndDirectSave() throws {
    // Exercise the simulator's actual Photos grants. Run once for each
    // permission state, without changing the user's library or system settings.
    try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Lumivo Folder Verification") == true)
    let app = launchBrowser(usePhotoLibrary: true)
    tap(app, "gallery.open")
    tap(app, "selection.mode")
    tap(app, "asset-0-originalJPEG")
    tap(app, "choose")
    XCTAssertTrue(app.buttons["destination.switch"].waitForExistence(timeout: 10))
    let library = app.buttons["destination.library"]
    let create = app.buttons["collection.add"]
    let files = app.buttons["photos.files"]
    let settings = app.buttons["photos.settings"]
    let request = app.buttons["photos.request"]
    XCTAssertFalse(app.buttons["start"].isEnabled)
    if create.exists {
      XCTAssertFalse(settings.exists || request.exists || files.exists)
      XCTAssertTrue(library.exists)
    } else {
      XCTAssertTrue(files.exists)
      XCTAssertTrue(settings.exists || request.exists)
      if !library.exists {
        XCTAssertTrue(settings.exists)
        tap(app, "destination.cancel")
        return
      }
      let explanation = app.staticTexts["photos.explanation"]
      XCTAssertTrue(explanation.exists)
      if request.exists && !explanation.label.contains("当前允许添加照片") {
        // No grant yet. Do not answer a system authorization prompt.
        XCTAssertTrue(explanation.label.contains("只添加照片到图库"))
        return
      }
      XCTAssertTrue(explanation.label.contains("可以直接保存到照片图库"))
    }
    tap(app, "destination.library")
    waitForEnabled(app.buttons["start"])
    XCTAssertTrue(app.buttons["start"].label.contains("照片图库"))
    tap(app, "start")
    XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS '成功 1'")).firstMatch.waitForExistence(timeout: 30))
    tap(app, "transfer.dismiss")
    tap(app, "download")
    waitForEnabled(app.buttons["scope.photo.stack"])
    XCTAssertEqual(app.buttons["scope.sparkles.rectangle.stack"].value as? String, "1049")
  }

  @MainActor func testNestedPhotoKitDestinations() throws {
    // This integration test writes disposable albums only on a dedicated simulator.
    try XCTSkipUnless(ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Lumivo Folder Verification") == true)
    let app = launchBrowser(usePhotoLibrary: true)
    tap(app, "gallery.open")
    tap(app, "selection.mode")
    tap(app, "asset-0-originalJPEG")
    tap(app, "choose")
    // A new simulator can have no Photos decision even after simctl setup.
    // Only handle the full-access choice on the disposable simulator above.
    XCTAssertTrue(app.buttons["destination.switch"].waitForExistence(timeout: 10))
    if app.buttons["photos.request"].exists {
      tap(app, "photos.request")
      let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
      let full = springboard.alerts.buttons.matching(NSPredicate(
        format: "label ==[c] 'Allow Full Access' OR label == '允许完全访问'"
      )).firstMatch
      // SpringBoard can expose the button while the prompt is still animating.
      // Verify dismissal here so XCTest cannot default to denial in the next test.
      if full.waitForExistence(timeout: 12) {
        let ready = XCTNSPredicateExpectation(
          predicate: NSPredicate(format: "hittable == true AND enabled == true"), object: full)
        guard XCTWaiter.wait(for: [ready], timeout: 8) == .completed else {
          return XCTFail("Photos permission button did not become tappable")
        }
        full.tap()
        if !full.waitForNonExistence(timeout: 4), full.exists && full.isHittable {
          full.tap()
        }
        XCTAssertTrue(full.waitForNonExistence(timeout: 10))
      }
    }
    guard app.buttons["collection.add"].waitForExistence(timeout: 10) else {
      return XCTFail("Album creation requires full access on the dedicated Photos test simulator")
    }
    let suffix = String(UUID().uuidString.prefix(6))
    func create(_ kind: String, _ name: String) {
      tap(app, "collection.add")
      tap(app, "collection." + kind)
      let field = app.alerts.textFields.firstMatch
      guard field.waitForExistence(timeout: 5) else { return XCTFail("Missing name prompt") }
      field.tap()
      field.typeText(name)
      tap(app, "collection.create")
      let row = app.staticTexts[name].firstMatch
      XCTAssertTrue(row.waitForExistence(timeout: 12))
      if kind == "folder" {
        XCTAssertFalse(app.buttons["start"].isEnabled)
        row.tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 8))
      }
    }
    create("folder", "Parent" + suffix)
    create("folder", "Child" + suffix)
    create("album", "Album" + suffix)
    waitForEnabled(app.buttons["start"])
    XCTAssertTrue(app.buttons["start"].label.contains("Album" + suffix))
    tap(app, "start")
    XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS '成功 1'")).firstMatch.waitForExistence(timeout: 30))
    tap(app, "transfer.dismiss")
    tap(app, "download")
    waitForEnabled(app.buttons["scope.photo.stack"])
    XCTAssertEqual(app.buttons["scope.sparkles.rectangle.stack"].value as? String, "1049")
  }
  #endif

  @MainActor func testMockImport() {
    let app = launchBrowser()
    tap(app, "gallery.open")
    tap(app, "selection.mode")
    for i in 0..<4 { tap(app, "asset-\(i)-originalJPEG") }
    tap(app, "choose")
    tap(app, "destination.switch")
    tap(app, "destination.files")
    tap(app, "start")
    tap(app, "pause")
    tap(app, "transfer.dismiss")
    tap(app, "resume")
    XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS '成功 4'")).firstMatch.waitForExistence(timeout: 35))
    tap(app, "transfer.dismiss")
    app.terminate()
    app.launch()
    app.tabBars.buttons["History"].tap()
    let saved = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'MOCK0000'")).firstMatch
    for _ in 0..<4 {
      if saved.exists { break }
      app.swipeUp()
    }
    XCTAssertTrue(saved.waitForExistence(timeout: 10))
  }
}

#if os(iOS) && !targetEnvironment(simulator)
/// Opt in explicitly from a standalone device test runner. Never confirm a transfer.
extension LumivoUITests {
  @MainActor func testConnectedCameraPickerGestures() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["LUMIVO_LIVE_PICKER"] == "1")
    continueAfterFailure = false
    let app = XCUIApplication(bundleIdentifier: "local.lumivo.phone")
    app.activate()
    let grid = app.collectionViews["selection.grid"].firstMatch
    if !grid.exists {
      if !app.buttons["gallery.open"].exists, app.buttons["browser.open"].exists {
        app.buttons["browser.open"].tap()
      }
      guard app.buttons["gallery.open"].waitForExistence(timeout: 48) else {
        return XCTFail("Open the connected camera folder before starting the gesture test")
      }
      tap(app, "gallery.open")
    }
    XCTAssertTrue(grid.waitForExistence(timeout: 8))
    let mode = app.buttons["selection.mode"]
    let options = app.buttons["selection.options"]
    let first = grid.cells.element(boundBy: 0)
    let third = grid.cells.element(boundBy: 2)
    guard app.staticTexts["照片与视频"].waitForExistence(timeout: 6), !app.buttons["choose"].isEnabled,
          options.label.contains("每行 5 张"), first.isHittable, third.isHittable else {
      return XCTFail("Expected a fresh five-column picker with no pending selection")
    }
    let start = first.frame.width
    mode.tap()
    first.press(forDuration: 0.08, thenDragTo: third)
    XCTAssertTrue(app.staticTexts["已选 3 个"].waitForExistence(timeout: 4))
    for i in 0...2 { XCTAssertEqual(grid.cells.element(boundBy: i).value as? String, "已选择") }
    print("PICKER drag selected=3")
    grid.pinch(withScale: 1.65, velocity: 1.5)
    let wide = grid.cells.firstMatch.frame.width
    XCTAssertGreaterThan(wide, start * 1.2)
    XCTAssertTrue(app.staticTexts["已选 3 个"].exists)
    print("PICKER spread width=\(Int(start)) -> \(Int(wide)) selected=3")
    grid.pinch(withScale: 0.60, velocity: -1.2)
    let compact = grid.cells.firstMatch.frame.width
    XCTAssertLessThan(compact, wide * 0.9)
    XCTAssertTrue(app.staticTexts["已选 3 个"].exists)
    print("PICKER pinch width=\(Int(wide)) -> \(Int(compact)) selected=3")
    if !options.label.contains("每行 5 张") {
      options.tap()
      app.buttons["每行显示"].firstMatch.tap()
      app.buttons["每行 5 张"].firstMatch.tap()
    }
    XCTAssertTrue(options.label.contains("每行 5 张"))
    if !first.isHittable { grid.swipeDown(velocity: .fast) }
    XCTAssertTrue(first.isHittable)
    first.press(forDuration: 0.08, thenDragTo: third)
    XCTAssertTrue(app.staticTexts["选择项目"].waitForExistence(timeout: 4))
    XCTAssertFalse(app.buttons["choose"].isEnabled)
    print("PICKER drag deselected=3")
    mode.tap()
    for i in 0..<3 {
      grid.cells.element(boundBy: i).tap()
      XCTAssertTrue(app.buttons["preview.close"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.images["preview.image"].firstMatch.exists)
      app.buttons["preview.close"].tap()
      XCTAssertTrue(grid.waitForExistence(timeout: 5))
    }
    print("PICKER previews=3")
    tap(app, "selection.cancel")
    XCTAssertTrue(app.buttons["gallery.open"].waitForExistence(timeout: 6))
  }
}
#endif
