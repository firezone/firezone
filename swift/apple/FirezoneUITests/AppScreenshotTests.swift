//
//  AppScreenshotTests.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

// Photographs the real macOS app against the mocked backend, one scenario,
// appearance and window per launch. Nothing is compared against a reference: the
// images are the output, and CI commits them to `swift/apple/screenshots/macos/<release>`.

#if os(macOS)
  import AppKit
  import XCTest

  @MainActor
  final class AppScreenshotTests: XCTestCase {
    private static let appBundleID = "dev.firezone.firezone"
    private static let pointerParkingSpot = CGVector(dx: 0.5, dy: 1.2)

    /// Each tab, with a label only its own content carries: a tab that never
    /// opened leaves the one before it on screen, holding perfectly still, and
    /// the gallery takes that as a picture of the tab it asked for.
    private static let settingsTabs = [
      (label: "Settings", name: "general", showing: "Account Slug"),
      (label: "Diagnostics", name: "logs", showing: "Clear Log Directory"),
    ]

    /// A field every parsed certificate carries, so the Device Trust tab can be
    /// told from the one that was showing before it.
    private static let certificateAnchor = "Signing Algorithm"

    private static let signInChangeNote =
      "Changes to account slug and control plane only take effect on the next sign-in."

    /// The scenarios describing the states of the certificate tab.
    private static let certificateScenarios = [
      "x509-filled",
      "x509-unknown-attribute",
      "x509-expired",
    ]

    /// What the Resources window says under each connection status.
    private static let connectedNote = "You're connected to a healthy Gateway in this Site."
    private static let offlineNote = "No healthy Gateways are online in this Site."
    private static let noActivityNote =
      "No connection has been attempted yet. Access the Resource to connect."

    /// The Resources the window is photographed showing, in the order they are selected,
    /// each with a label the screen before it does not carry.
    private static let resourceScreens = [
      (resource: "GitLab", name: "dns", showing: connectedNote),
      (resource: "Lab test bench", name: "offline", showing: offlineNote),
      (resource: "Internet Resource", name: "internet", showing: noActivityNote),
      (resource: "Lab hardware", name: "device-pool", showing: "Client ID"),
    ]

    private var brightness: [String: Double] = [:]

    /// What each capture came out as, so a test can tell two of its own screens apart.
    private var captured: [String: Data] = [:]

    func testGrantVPN() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(scenario: "grant-vpn", appearance: appearance, window: "main")
        defer { app.terminate() }

        capture(try onlyWindow(of: app), as: "grant-vpn", in: appearance)
      }
    }

    /// macOS draws the signed-out screen as `FirstTimeView`, so the images keep
    /// that name while the scenario keeps the state's.
    func testFirstTime() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(scenario: "welcome", appearance: appearance, window: "main")
        defer { app.terminate() }

        capture(try onlyWindow(of: app), as: "first-time", in: appearance)
      }
    }

    func testSettings() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(scenario: "connected", appearance: appearance, window: "settings")
        defer { app.terminate() }

        let window = try onlyWindow(of: app)

        // Settings is already selected, and is clicked anyway so that every tab
        // arrives the same way.
        for tab in Self.settingsTabs {
          try selectTab(tab.label, showing: tab.showing, in: window)
          capture(window, as: "settings-\(tab.name)", in: appearance)
        }
      }
    }

    func testManagedSettings() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(
          scenario: "managed-settings", appearance: appearance, window: "settings")
        defer { app.terminate() }

        let window = try onlyWindow(of: app)
        for tab in Self.settingsTabs {
          try selectTab(tab.label, showing: tab.showing, in: window)
          XCTAssertTrue(
            window.staticTexts["Some settings are managed by your organization."].firstMatch
              .waitForExistence(timeout: 10))
          capture(window, as: "settings-\(tab.name)-managed", in: appearance)
        }
      }
    }

    /// The Settings tab of an app configured for a self-hosted control plane.
    func testSettingsWithCustomControlPlane() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(
          scenario: "custom-control-plane", appearance: appearance, window: "settings")
        defer { app.terminate() }

        let window = try onlyWindow(of: app)
        try selectTab("Settings", showing: "API URL", in: window)
        capture(window, as: "settings-general-custom", in: appearance)
      }
    }

    /// The Settings tab while the running session signed in with other settings.
    func testSettingsPendingSignIn() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(
          scenario: "pending-sign-in", appearance: appearance, window: "settings")
        defer { app.terminate() }

        let window = try onlyWindow(of: app)
        try selectTab("Settings", showing: Self.signInChangeNote, in: window)
        capture(window, as: "settings-general-pending-sign-in", in: appearance)
      }
    }

    /// The Developer tab, which only an unlocked app shows, photographed in light only.
    func testDeveloperSettings() throws {
      let app = launchApp(
        scenario: "connected", appearance: .light, window: "settings",
        unlockingDeveloperSettings: true)
      defer { app.terminate() }

      let window = try onlyWindow(of: app)
      try selectTab("Developer", showing: "Reset connlib", in: window)
      capture(window, as: "settings-developer", in: .light)
    }

    /// The About panel the menu's "About Firezone" opens, which names the commit the
    /// app was built from.
    func testAboutPanel() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(scenario: "welcome", appearance: appearance, window: "about")
        defer { app.terminate() }

        let panel = try aboutPanel(of: app)
        try waitForIcon(in: panel)
        capture(panel, as: "about", in: appearance)
      }
    }

    /// The certificate tab, in each of the states a scenario describes.
    func testCertificate() throws {
      for scenario in Self.certificateScenarios {
        for appearance in Appearance.allCases {
          let app = launchApp(scenario: scenario, appearance: appearance, window: "settings")
          defer { app.terminate() }

          let window = try onlyWindow(of: app)
          try selectTab("Device Trust", showing: Self.certificateAnchor, in: window)
          capture(window, as: scenario, in: appearance)
        }
      }

      // Each scenario describes its own screen, so each should photograph as its
      // own picture. They collapse into one the moment the tab cannot read the
      // certificate it was handed, and every such screen says the same thing,
      // so the gallery looks plausible while carrying nothing.
      for appearance in Appearance.allCases {
        let images = Self.certificateScenarios.compactMap {
          captured["\($0)-\(appearance.rawValue)"]
        }

        XCTAssertEqual(
          Set(images).count,
          images.count,
          "two \(appearance.rawValue) certificate scenarios drew the same screen"
        )
      }
    }

    /// The Resources window: nothing selected, a Resource of each kind, then a search.
    func testResources() throws {
      for appearance in Appearance.allCases {
        let app = launchApp(
          scenario: "connected-favorites", appearance: appearance, window: "resources")
        defer { app.terminate() }

        let window = try onlyWindow(of: app)
        XCTAssertTrue(
          window.staticTexts["No Resource Selected"].firstMatch.waitForExistence(timeout: 30))
        capture(window, as: "resources", in: appearance)

        for screen in Self.resourceScreens {
          try selectResource(screen.resource, showing: screen.showing, in: window)
          capture(window, as: "resources-\(screen.name)", in: appearance)
        }

        let search = window.searchFields.firstMatch
        search.click()
        search.typeText("prod")
        XCTAssertTrue(
          window.staticTexts["Lab test bench"].firstMatch.waitForNonExistence(timeout: 10))

        // Selecting a result also takes the blinking insertion point out of the field.
        try selectResource("Production VPC", showing: Self.connectedNote, in: window)
        capture(window, as: "resources-search", in: appearance)
      }
    }

    /// The menu bar menu with a favorite hovered, so its submenu is open beside it.
    func testMenuWithResource() throws {
      try captureMenu(hovering: "GitLab", showing: "Copy address", as: "menu")
    }

    /// The menu bar menu with a favorite device pool hovered, so its connected devices
    /// are listed beside it.
    func testMenuWithDevicePool() throws {
      try captureMenu(
        hovering: "Lab hardware", showing: "bench-controller-01", as: "menu-device-pool")
    }

    /// Photographs the menu with the row titled `title` hovered, together with the
    /// submenu it opens, which is told apart from the others by carrying `anchor`.
    ///
    /// macOS 26 only: before it, the menu redraws its whole background a few steps
    /// differently on every run once the submenu is open, so there is no picture to keep.
    private func captureMenu(
      hovering title: String, showing anchor: String, as name: String
    ) throws {
      try XCTSkipIf(
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26,
        "the menu does not render repeatably before macOS 26"
      )

      for appearance in Appearance.allCases {
        let app = launchApp(
          scenario: "connected-favorites", appearance: appearance, window: "none")
        defer { app.terminate() }

        let menu = try openMenu(of: app, listing: title)
        // The row and the submenu it opens share the title.
        let row = menu.menuItems[title].firstMatch
        let menuFrame = menu.frame
        let rowFrame = row.frame

        // The pointer arrives from the side, because a row it highlights on its way
        // is redrawn a shade differently from its first draw, and it leaves through
        // the menu's padding rather than along the menu bar, where it would hand the
        // menu to whichever status item it passed. Offsets are taken from the menu:
        // an app with no window has no frame for a coordinate to be relative to.
        let corner = menu.coordinate(withNormalizedOffset: .zero)
        let rowY = rowFrame.midY - menuFrame.minY
        corner.withOffset(CGVector(dx: 4, dy: 4)).hover()
        corner.withOffset(CGVector(dx: -20, dy: 4)).hover()
        corner.withOffset(CGVector(dx: -20, dy: rowY)).hover()
        corner.withOffset(CGVector(dx: rowFrame.midX - menuFrame.minX, dy: rowY)).hover()

        let submenu = try openedSubmenu(of: row, showing: anchor)

        capture([menuFrame, submenu.frame], as: name, in: appearance)

        // Only the pointer resting on the row holds the submenu open, and the
        // capture waits seconds for the screen to hold still. A submenu that
        // closed in that time leaves the plain menu behind, which holds still
        // perfectly and photographs as a screen this test never asked for.
        guard submenuIsOpen(of: row, showing: anchor) else {
          print("The submenu closed while it was photographed; the row presents:")
          print(row.debugDescription)

          throw AppScreenshotError.menuDidNotStayOpen
        }
      }
    }

    private func launchApp(
      scenario: String, appearance: Appearance, window: String,
      unlockingDeveloperSettings: Bool = false
    ) -> XCUIApplication {
      let app = XCUIApplication()
      app.launchArguments = [
        "--mock-tunnel", "--mock-scenario", scenario,
        "--mock-appearance", appearance.rawValue,
        "--mock-window", window,
      ]
      if unlockingDeveloperSettings {
        // The argument domain holds the unlock for this launch only, where a written
        // default would put the tab on every screen photographed after it.
        app.launchArguments += ["-isDeveloperSettingsUnlocked", "YES"]
      }
      app.launch()

      // The app opens Settings itself, which a menu bar app cannot always rely on.
      if window == "settings", !app.windows.firstMatch.waitForExistence(timeout: 10) {
        app.typeKey(",", modifierFlags: .command)
      }

      return app
    }

    /// Clicks the status item and hands back its open menu.
    ///
    /// The rows reach the accessibility tree before the menu is ever shown, so the
    /// store's resources are waited for first, by the row titled `title`: a title set
    /// on a menu that is already showing is drawn a shade differently from one drawn
    /// as it opens.
    private func openMenu(of app: XCUIApplication, listing title: String) throws -> XCUIElement {
      let item = app.statusItems.firstMatch

      guard item.waitForExistence(timeout: 30) else {
        print("No status item appeared; the app presents:\n\(app.debugDescription)")

        throw AppScreenshotError.statusItemNotFound
      }

      let row = app.menuItems[title].firstMatch

      guard row.waitForExistence(timeout: 30) else {
        print("The menu never listed the resources; the app presents:\n\(app.debugDescription)")

        throw AppScreenshotError.menuDidNotOpen
      }

      item.click()

      // The menu is reported as the status item's child on some releases and as
      // the app's on others.
      let candidates = [item.menus.firstMatch, app.menus.firstMatch]

      guard let menu = candidates.first(where: { $0.waitForExistence(timeout: 10) }) else {
        print("The menu did not open; the app presents:\n\(app.debugDescription)")

        throw AppScreenshotError.menuDidNotOpen
      }

      return menu
    }

    /// Whether the submenu the hovered `row` opens, which carries `anchor`, is on screen.
    ///
    /// Hittable rather than present: every resource carries a submenu and they are
    /// all in the tree before any of them is shown.
    private func submenuIsOpen(of row: XCUIElement, showing anchor: String) -> Bool {
      let item = row.menuItems[anchor].firstMatch

      return item.exists && item.isHittable
    }

    /// Waits for the submenu the hovered `row` opens, and hands it back.
    ///
    /// The row's own, rather than the tallest menu that is not the menu: every resource
    /// carries a submenu and they are all in the tree before any of them is shown, so
    /// that handed back menus that were never on screen, whose frame the capture was
    /// then cropped to.
    private func openedSubmenu(
      of row: XCUIElement, showing anchor: String
    ) throws -> XCUIElement {
      let deadline = Date().addingTimeInterval(10)

      while Date() < deadline {
        if submenuIsOpen(of: row, showing: anchor) { return row.menus.firstMatch }

        Thread.sleep(forTimeInterval: 0.5)
      }

      print("The submenu did not open; the row presents:\n\(row.debugDescription)")

      throw AppScreenshotError.menuDidNotOpen
    }

    /// Photographs the window and pins that its dark capture is actually dark.
    ///
    /// Brightness rather than equality: an appearance the app ignored puts a light
    /// picture in the gallery under both names, and those two still differ by the
    /// odd pixel, so comparing them tells nothing.
    private func capture(_ window: XCUIElement, as name: String, in appearance: Appearance) {
      window.coordinate(withNormalizedOffset: Self.pointerParkingSpot).hover()

      // A capture takes whatever is on the screen inside the window's frame, and
      // a foreign window over it is photographed too. That has already put a
      // Finder dialog in the gallery.
      guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.appBundleID else {
        XCTFail("\(name) was not photographed: something else was in front of it")

        return
      }

      record(deliver(window, as: name, in: appearance), as: name, in: appearance)
    }

    /// Photographs the region a screen covers when it is more than one element:
    /// a menu together with the submenu it has open.
    private func capture(_ frames: [CGRect], as name: String, in appearance: Appearance) {
      record(deliver(frames, as: name, in: appearance), as: name, in: appearance)
    }

    private func record(_ image: Data, as name: String, in appearance: Appearance) {
      brightness["\(name)-\(appearance.rawValue)"] = meanBrightness(of: image)
      captured["\(name)-\(appearance.rawValue)"] = image

      guard
        let light = brightness["\(name)-light"],
        let dark = brightness["\(name)-dark"]
      else { return }

      print("Brightness of \(name): light \(light), dark \(dark)")

      XCTAssertLessThan(dark, light - 50, "\(name) is no darker in the dark appearance")
    }

    /// The mean brightness of a PNG, from every eighth pixel, on a 0 to 255 scale.
    private func meanBrightness(of image: Data) -> Double {
      guard let bitmap = NSBitmapImageRep(data: image) else { return 0 }

      var total = 0.0
      var samples = 0.0

      for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) {
          guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
            continue
          }

          total += (pixel.redComponent + pixel.greenComponent + pixel.blueComponent) / 3
          samples += 1
        }
      }

      return samples > 0 ? total / samples * 255 : 0
    }

    private func onlyWindow(of app: XCUIApplication) throws -> XCUIElement {
      let window = app.windows.firstMatch

      guard window.waitForExistence(timeout: 30) else {
        // Tells a window that never came from one that came up as something else.
        print("No window appeared; the app presents:\n\(app.debugDescription)")

        throw AppScreenshotError.windowDidNotAppear
      }

      return window
    }

    /// The About panel is a panel rather than a window, which XCUITest may report as
    /// a dialog.
    private func aboutPanel(of app: XCUIApplication) throws -> XCUIElement {
      let candidates = [app.windows.firstMatch, app.dialogs.firstMatch]
      let deadline = Date().addingTimeInterval(30)

      while Date() < deadline {
        if let panel = candidates.first(where: { $0.exists }) { return panel }

        Thread.sleep(forTimeInterval: 0.5)
      }

      print("No About panel appeared; the app presents:\n\(app.debugDescription)")

      throw AppScreenshotError.windowDidNotAppear
    }

    /// Selects the Resource named `name` in the sidebar and waits for `anchor`, which its
    /// details carry and the screen before them does not.
    private func selectResource(
      _ name: String, showing anchor: String, in window: XCUIElement
    ) throws {
      // Until a Resource is selected, only its sidebar row carries its name.
      let row = window.staticTexts[name].firstMatch

      guard row.waitForExistence(timeout: 10) else {
        throw AppScreenshotError.resourceNotFound(name)
      }

      row.click()

      let details = window.descendants(matching: .any)[anchor].firstMatch

      guard details.waitForExistence(timeout: 10) else {
        print("\(name) did not open; the window presents:\n\(window.debugDescription)")

        throw AppScreenshotError.resourceDidNotOpen(name)
      }
    }

    /// Waits until the panel draws the app icon, which macOS loads after the panel appears
    /// and stands in for with a blank square until then.
    private func waitForIcon(in panel: XCUIElement) throws {
      let icon = panel.images.firstMatch
      let deadline = Date().addingTimeInterval(10)

      while Date() < deadline {
        if icon.exists, hasColor(icon.screenshot().pngRepresentation) { return }

        Thread.sleep(forTimeInterval: 0.5)
      }

      print("The About panel never drew its icon; it presents:\n\(panel.debugDescription)")

      throw AppScreenshotError.windowDidNotAppear
    }

    /// Whether any pixel of a PNG is saturated, which the blank placeholder's are not.
    private func hasColor(_ image: Data) -> Bool {
      guard let bitmap = NSBitmapImageRep(data: image) else { return false }

      for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
          guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
            continue
          }

          let red = pixel.redComponent
          let green = pixel.greenComponent
          let blue = pixel.blueComponent

          if max(red, green, blue) - min(red, green, blue) > 0.3 { return true }
        }
      }

      return false
    }

    /// Opens the tab named `label` and waits for `anchor`, which only its own
    /// content carries.
    ///
    /// SwiftUI has drawn the macOS tab picker as different controls across
    /// releases, so the first kind that answers to `label` wins. A click that
    /// lands while the window is still arriving is dropped without a word, so it
    /// is repeated until the content it asks for is on screen. The tab's own
    /// selected trait would be the cheaper signal, but these controls do not
    /// report it, not even for the tab that is already showing.
    private func selectTab(
      _ label: String, showing anchor: String, in window: XCUIElement
    ) throws {
      let candidates = [
        window.toolbars.buttons[label],
        window.toolbarButtons[label],
        window.tabs[label],
        window.tabGroups.buttons[label],
        window.radioButtons[label],
        window.buttons[label],
      ]

      guard let tab = candidates.first(where: { $0.waitForExistence(timeout: 5) }) else {
        throw AppScreenshotError.tabNotFound(label)
      }

      for _ in 0..<3 {
        tab.click()

        if window.descendants(matching: .any)[anchor].waitForExistence(timeout: 10) {
          return
        }
      }

      throw AppScreenshotError.tabDidNotOpen(label)
    }
  }

  private enum AppScreenshotError: Error {
    case windowDidNotAppear
    case statusItemNotFound
    case menuDidNotOpen
    case menuDidNotStayOpen
    case tabNotFound(String)
    case tabDidNotOpen(String)
    case resourceNotFound(String)
    case resourceDidNotOpen(String)
  }
#endif
