//
//  SettingsViewModel.swift
//  © 2025 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import Combine
import Foundation
import NetworkExtension

@MainActor
class SettingsViewModel: ObservableObject {
  private let configuration: Configuration
  private let store: Store?
  private var cancellables: Set<AnyCancellable> = []
  private var logDirectorySizeTask: Task<Void, Never>?
  private var savedURLs: (authURL: String, apiURL: String)
  private var savedControlPlane: ControlPlane = .custom
  private var recentlySavedTasks: [SettingsView.Field: Task<Void, Never>] = [:]

  // Save and Reset act on one tab's settings only.
  @Published var selectedTab: SettingsView.Tab
  @Published private(set) var shouldDisableResetButton = false
  // Kept apart from the URLs so that picking Custom does not snap back to the control plane they match.
  @Published private(set) var controlPlane: ControlPlane
  @Published var authURL: String
  @Published var apiURL: String
  @Published var logFilter: String
  /// Why the last save left a value out; nil when it was saved.
  @Published private(set) var authURLError: String?
  @Published private(set) var apiURLError: String?
  @Published private(set) var logFilterError: String?
  @Published var accountSlug: String
  @Published var connectOnStart: Bool
  @Published var startOnLogin: Bool
  /// Text fields whose saved value just changed; each drops out two seconds later.
  @Published private(set) var recentlySavedFields: Set<SettingsView.Field> = []

  /// Formatted size of the log directories; nil while a computation is running.
  @Published private(set) var logDirectorySizeText: String?
  @Published private(set) var isClearingLogs = false

  // Spans the whole export interaction, so the presentation flows (save panel,
  // share sheet) drive it from the view.
  @Published var isExportingLogs = false

  private static let logSizeFormatter: ByteCountFormatter = {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false
    formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB, .usePB]
    return formatter
  }()

  convenience init(store: Store, selectedTab: SettingsView.Tab = .settings) {
    self.init(configuration: store.configuration, store: store, selectedTab: selectedTab)
  }

  /// `store` powers the diagnostic logs actions; without one they report an
  /// unknown size and clear nothing.
  init(
    configuration: Configuration,
    store: Store? = nil,
    selectedTab: SettingsView.Tab = .settings
  ) {
    self.configuration = configuration
    self.store = store
    self.selectedTab = selectedTab
    savedURLs = (self.configuration.authURL, self.configuration.apiURL)

    authURL = self.configuration.authURL
    apiURL = self.configuration.apiURL
    controlPlane = .custom
    logFilter = self.configuration.logFilter
    accountSlug = self.configuration.accountSlug
    connectOnStart = self.configuration.connectOnStart
    startOnLogin = self.configuration.startOnLogin
    controlPlane = detectControlPlane()
    savedControlPlane = controlPlane

    Publishers.MergeMany(
      $authURL,
      $apiURL,
      $logFilter,
      $accountSlug
    )
    .receive(on: RunLoop.main)
    .sink(receiveValue: { [weak self] _ in
      self?.updateDerivedState()
    })
    .store(in: &cancellables)

    self.configuration.objectWillChange
      .receive(on: RunLoop.main)
      .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
      .sink(receiveValue: { [weak self] _ in
        self?.syncValuesFromConfiguration()
        self?.updateDerivedState()
      })
      .store(in: &cancellables)

    Publishers.MergeMany(
      $connectOnStart,
      $startOnLogin
    )
    .receive(on: RunLoop.main)
    .sink(receiveValue: { [weak self] _ in
      self?.updateDerivedState()
    })
    .store(in: &cancellables)

    // The sign-in note and the developer settings depend on whether the session is running.
    store?.$vpnStatus
      .sink(receiveValue: { [weak self] _ in self?.objectWillChange.send() })
      .store(in: &cancellables)

    store?.$forceRelayedConnections
      .sink(receiveValue: { [weak self] _ in self?.objectWillChange.send() })
      .store(in: &cancellables)

    $selectedTab
      .receive(on: RunLoop.main)
      .sink(receiveValue: { [weak self] _ in
        self?.updateDerivedState()
      })
      .store(in: &cancellables)

    updateDerivedState()
  }

  func reset() {
    syncValuesFromConfiguration()
    switch selectedTab {
    case .settings:
      if !configuration.isAuthURLForced { authURL = ConfigurationDefaults.authURL }
      if !configuration.isApiURLForced { apiURL = ConfigurationDefaults.apiURL }
      if !configuration.isAccountSlugForced { accountSlug = ConfigurationDefaults.accountSlug }
      if !configuration.isConnectOnStartForced {
        connectOnStart = ConfigurationDefaults.connectOnStart
      }
      if !configuration.isStartOnLoginForced { startOnLogin = ConfigurationDefaults.startOnLogin }
      controlPlane = detectControlPlane()
    case .logs:
      if !configuration.isLogFilterForced { logFilter = ConfigurationDefaults.logFilter }
    case .deviceTrust, .developer:
      break
    }

    updateDerivedState()
  }

  /// Saves the settings of `tab`, or of the selected tab, skipping any that are invalid.
  func save(_ tab: SettingsView.Tab? = nil) async throws {
    let previousTextValues = savedTextValues
    // Picking a control plane fills in its URLs, which the picker already shows.
    let isSwitchingControlPlane = controlPlane != savedControlPlane

    switch tab ?? selectedTab {
    case .settings:
      syncValuesFromConfiguration()
      authURLError = isAuthURLValid() ? nil : "Enter a valid http:// or https:// URL"
      apiURLError = isApiURLValid() ? nil : "Enter a valid ws:// or wss:// URL"

      if areURLsValid() {
        if !isControlPlaneForced, controlPlane != .custom,
          ControlPlane.of(authURL: configuration.authURL, apiURL: configuration.apiURL) == .custom
        {
          configuration.lastCustomURLs = (configuration.authURL, configuration.apiURL)
        }
        if !configuration.isAuthURLForced { configuration.authURL = authURL }
        if !configuration.isApiURLForced { configuration.apiURL = apiURL }
        if controlPlane == .custom, !isControlPlaneForced {
          configuration.lastCustomURLs = (authURL, apiURL)
        }
        savedURLs = (configuration.authURL, configuration.apiURL)
        savedControlPlane = controlPlane
      }
      if !configuration.isAccountSlugForced { configuration.accountSlug = accountSlug }
      if !configuration.isConnectOnStartForced { configuration.connectOnStart = connectOnStart }
      if !configuration.isStartOnLoginForced { configuration.startOnLogin = startOnLogin }
    case .logs:
      logFilterError = logFilterProblem()

      if !configuration.isLogFilterForced, isLogFilterValid() {
        configuration.logFilter = logFilter
      }
    case .deviceTrust, .developer:
      break
    }

    for (field, value) in savedTextValues where value != previousTextValues[field] {
      if isSwitchingControlPlane, field == .authURL || field == .apiURL { continue }

      markRecentlySaved(field)
    }

    updateDerivedState()
  }

  /// Whether `field` holds a value that differs from the saved one.
  func isDraft(_ field: SettingsView.Field) -> Bool {
    switch field {
    case .accountSlug: return accountSlug != configuration.accountSlug
    case .authURL: return authURL != configuration.authURL
    case .apiURL: return apiURL != configuration.apiURL
    case .logFilter: return logFilter != configuration.logFilter
    }
  }

  private var savedTextValues: [SettingsView.Field: String] {
    [
      .accountSlug: configuration.accountSlug,
      .authURL: configuration.authURL,
      .apiURL: configuration.apiURL,
      .logFilter: configuration.logFilter,
    ]
  }

  private func markRecentlySaved(_ field: SettingsView.Field) {
    recentlySavedFields.insert(field)

    recentlySavedTasks[field]?.cancel()
    recentlySavedTasks[field] = Task {
      try? await Task.sleep(for: .seconds(2))

      guard !Task.isCancelled else { return }

      recentlySavedFields.remove(field)
    }
  }

  /// Picks `controlPlane` on the user's behalf: Firezone Cloud brings its own URLs, and Custom brings
  /// back the last ones saved with it, if any.
  func selectControlPlane(_ controlPlane: ControlPlane) {
    syncValuesFromConfiguration()
    guard controlPlane != self.controlPlane, !isControlPlaneForced else { return }

    self.controlPlane = controlPlane

    guard let urls = controlPlane.urls ?? configuration.lastCustomURLs else { return }

    authURL = urls.authURL
    apiURL = urls.apiURL
  }

  func refreshLogDirectorySize() {
    logDirectorySizeTask?.cancel()
    logDirectorySizeText = nil

    logDirectorySizeTask = Task {
      let size = await store?.logDirectorySize()

      guard !Task.isCancelled else { return }

      logDirectorySizeText =
        size.map { Self.logSizeFormatter.string(fromByteCount: Int64(clamping: $0)) } ?? "Unknown"
    }
  }

  func cancelLogDirectorySizeRefresh() {
    logDirectorySizeTask?.cancel()
  }

  func clearLogs() {
    guard !isClearingLogs else { return }

    isClearingLogs = true
    logDirectorySizeTask?.cancel()

    Task {
      do {
        try await store?.clearLogs()
      } catch {
        Log.error(error)
      }

      isClearingLogs = false
      refreshLogDirectorySize()
    }
  }

  func logArchiveFileName() -> String {
    "firezone_logs_\(LogExporter.now()).zip"
  }

  /// Puts invalid values back to the saved ones, so that the settings reopen showing what is in
  /// effect.
  func discardInvalidDrafts() {
    if !areURLsValid() {
      authURL = configuration.authURL
      apiURL = configuration.apiURL
      controlPlane = detectControlPlane()
    }
    if !isLogFilterValid() { logFilter = configuration.logFilter }

    authURLError = nil
    apiURLError = nil
    logFilterError = nil
    updateDerivedState()
  }

  func areURLsValid() -> Bool {
    isAuthURLValid() && isApiURLValid()
  }

  private func isAuthURLValid() -> Bool {
    guard let authURL = URL(string: authURL),
      authURL.host != nil,
      ["http", "https"].contains(authURL.scheme),
      authURL.pathComponents.isEmpty
    else {
      return false
    }

    return true
  }

  private func isApiURLValid() -> Bool {
    guard let apiURL = URL(string: apiURL),
      apiURL.host != nil,
      ["wss", "ws"].contains(apiURL.scheme),
      apiURL.pathComponents.isEmpty
    else {
      return false
    }

    return true
  }

  func isLogFilterValid() -> Bool {
    logFilterProblem() == nil
  }

  /// An admin may use syntax the subset leaves out, and the user cannot edit a forced value.
  private func logFilterProblem() -> String? {
    if configuration.isLogFilterForced { return nil }

    if !LogFilter.isValid(logFilter) {
      return "Use a level such as info, or target=level pairs separated by commas"
    }

    return nil
  }

  /// Whether the running session signed in with an account slug or control plane other than the one
  /// drafted or saved here.
  var showsSignInChangeNote: Bool {
    guard let store, [.connected, .connecting, .reasserting].contains(store.vpnStatus),
      let signedInWith = configuration.signedInWith
    else { return false }

    let draft = SignInSettings(accountSlug: accountSlug, authURL: authURL, apiURL: apiURL)

    return draft != signedInWith || configuration.signInSettings != signedInWith
  }

  var isControlPlaneForced: Bool {
    configuration.isAuthURLForced || configuration.isApiURLForced
  }

  // With only one of the URLs forced, `custom` keeps the other one editable.
  private func detectControlPlane() -> ControlPlane {
    guard configuration.isAuthURLForced == configuration.isApiURLForced else { return .custom }

    return ControlPlane.of(authURL: authURL, apiURL: apiURL)
  }

  private func updateDerivedState() {
    switch selectedTab {
    case .settings:
      let isAllForced =
        configuration.isAuthURLForced && configuration.isApiURLForced
        && configuration.isAccountSlugForced && configuration.isConnectOnStartForced
        && configuration.isStartOnLoginForced
      let isDefault =
        (configuration.isAuthURLForced || authURL == ConfigurationDefaults.authURL)
        && (configuration.isApiURLForced || apiURL == ConfigurationDefaults.apiURL)
        && (configuration.isAccountSlugForced || accountSlug == ConfigurationDefaults.accountSlug)
        && (configuration.isConnectOnStartForced
          || connectOnStart == ConfigurationDefaults.connectOnStart)
        && (configuration.isStartOnLoginForced
          || startOnLogin == ConfigurationDefaults.startOnLogin)

      shouldDisableResetButton = isAllForced || isDefault
    case .logs:
      shouldDisableResetButton =
        configuration.isLogFilterForced || logFilter == ConfigurationDefaults.logFilter
    case .deviceTrust, .developer:
      shouldDisableResetButton = true
    }
  }

  private func syncValuesFromConfiguration() {
    let configuredURLs = (authURL: configuration.authURL, apiURL: configuration.apiURL)
    if configuredURLs != savedURLs {
      if authURL == savedURLs.authURL, apiURL == savedURLs.apiURL,
        controlPlane == savedControlPlane
      {
        authURL = configuredURLs.authURL
        apiURL = configuredURLs.apiURL
        controlPlane = detectControlPlane()
      }
      savedURLs = configuredURLs
      savedControlPlane = ControlPlane.of(
        authURL: configuredURLs.authURL, apiURL: configuredURLs.apiURL)
    }
    if configuration.isAuthURLForced { authURL = configuration.authURL }
    if configuration.isApiURLForced { apiURL = configuration.apiURL }
    if configuration.isLogFilterForced { logFilter = configuration.logFilter }
    if configuration.isAccountSlugForced { accountSlug = configuration.accountSlug }
    if configuration.isConnectOnStartForced { connectOnStart = configuration.connectOnStart }
    if configuration.isStartOnLoginForced { startOnLogin = configuration.startOnLogin }
    if isControlPlaneForced {
      controlPlane = detectControlPlane()
      savedControlPlane = controlPlane
    }
  }
}
