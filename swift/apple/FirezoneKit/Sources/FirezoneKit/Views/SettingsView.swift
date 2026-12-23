//
//  SettingsView.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

// TODO: Refactor to fix file length

import Combine
import OSLog
import SwiftUI

// TODO: Move business logic to ViewModel to remove dependency on Store and fix body length
public struct SettingsView: View {
  @StateObject private var viewModel: SettingsViewModel
  @Environment(\.dismiss) var dismiss
  @EnvironmentObject var errorHandler: GlobalErrorHandler

  private let store: Store
  private let configuration: Configuration

  enum Field: Hashable {
    case accountSlug
    case authURL
    case apiURL
    case logFilter
  }

  @FocusState private var focusedField: Field?
  @State private var isConfirmingReset = false
  @State private var versionTapCount = 0
  @AppStorage(DeveloperSettings.isUnlockedKey) private var isDeveloperSettingsUnlocked = false

  #if os(iOS)
    private struct LogArchive: Identifiable {
      let url: URL
      var id: URL { url }
    }

    @State private var exportedLogArchive: LogArchive?
    @State private var settingsContentHeight: CGFloat?
  #endif

  #if os(macOS)
    private static let paneWidth: CGFloat = 500
    @State private var deviceTrustContentHeight: CGFloat?
  #endif

  private struct PlaceholderText {
    static let authURL = "Admin portal auth URL"
    static let apiURL = "Control plane WebSocket URL"
    static let logFilter = "RUST_LOG-style filter string"
    static let accountSlug = "Account slug or ID (optional)"
  }

  /// The tabs of the settings screen.
  public enum Tab: Hashable {
    case settings
    case deviceTrust
    case logs
    case developer

    var title: String {
      switch self {
      case .settings: return "Settings"
      case .deviceTrust: return "Device Trust"
      case .logs: return "Diagnostics"
      case .developer: return "Developer"
      }
    }

    #if os(macOS)
      var systemImage: String {
        switch self {
        case .settings: return "gearshape"
        case .deviceTrust: return "checkmark.shield"
        case .logs: return "stethoscope"
        case .developer: return "hammer"
        }
      }
    #endif
  }

  public init(store: Store, selectedTab: Tab = .settings) {
    self.store = store
    self.configuration = store.configuration
    _viewModel = StateObject(
      wrappedValue: SettingsViewModel(
        configuration: store.configuration, store: store, selectedTab: selectedTab))
  }

  public var body: some View {
    sizedContent
      .onChange(of: focusedField) { _ in commitTextFields() }
      .onChange(of: viewModel.selectedTab) { _ in commitTextFields() }
      .onChange(of: viewModel.controlPlane) { _ in commit(.settings) }
      .onChange(of: viewModel.connectOnStart) { _ in commit(.settings) }
      .onChange(of: viewModel.startOnLogin) { _ in commit(.settings) }
      .onDisappear {
        commitTextFields()
        viewModel.discardInvalidDrafts()
      }
  }

  @ViewBuilder
  private var sizedContent: some View {
    #if os(iOS)
      if #available(iOS 18, *), UIDevice.current.userInterfaceIdiom == .pad {
        content
          .frame(idealHeight: viewModel.selectedTab == .settings ? settingsContentHeight : nil)
          .presentationSizing(
            .form.fitted(horizontal: false, vertical: viewModel.selectedTab == .settings))
      } else {
        content
      }
    #else
      content
    #endif
  }

  @ViewBuilder
  private var content: some View {
    #if os(iOS)
      NavigationView {
        ZStack {
          Color(UIColor.systemGroupedBackground)
            .ignoresSafeArea()

          TabView(selection: $viewModel.selectedTab) {
            settingsTab
              .tabItem {
                Image(systemName: "slider.horizontal.3")
                Text(Tab.settings.title)
              }
              .badge(viewModel.areURLsValid() ? nil : "!")
              .tag(Tab.settings)
            if store.deviceTrustCertificateSummary != nil {
              deviceTrustTab
                .tabItem {
                  Image(systemName: "rosette")
                  Text(Tab.deviceTrust.title)
                }
                .tag(Tab.deviceTrust)
            }
            logsTab
              .tabItem {
                Image(systemName: "doc.text")
                Text(Tab.logs.title)
              }
              .badge(viewModel.isLogFilterValid() ? nil : "!")
              .tag(Tab.logs)
            if isDeveloperSettingsUnlocked {
              developerTab
                .tabItem {
                  Image(systemName: "hammer")
                  Text(Tab.developer.title)
                }
                .tag(Tab.developer)
            }
          }
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") { commit(.settings, .logs, thenDismiss: true) }
            }
          }
          .navigationTitle(viewModel.selectedTab.title)
          .navigationBarTitleDisplayMode(.inline)
        }
      }
    #elseif os(macOS)
      TabView(selection: $viewModel.selectedTab) {
        settingsTab
          .tabItem { Label(Tab.settings.title, systemImage: Tab.settings.systemImage) }
          .tag(Tab.settings)
        if store.deviceTrustCertificateSummary != nil {
          deviceTrustTab
            .tabItem { Label(Tab.deviceTrust.title, systemImage: Tab.deviceTrust.systemImage) }
            .tag(Tab.deviceTrust)
        }
        logsTab
          .tabItem { Label(Tab.logs.title, systemImage: Tab.logs.systemImage) }
          .tag(Tab.logs)
        if isDeveloperSettingsUnlocked {
          developerTab
            .tabItem { Label(Tab.developer.title, systemImage: Tab.developer.systemImage) }
            .tag(Tab.developer)
        }
      }
    #else
      #error("Unsupported platform")
    #endif
  }

  private var controlPlaneSelection: Binding<ControlPlane> {
    Binding(
      get: { viewModel.controlPlane },
      set: { viewModel.selectControlPlane($0) }
    )
  }

  private var settingsTab: some View {
    #if os(macOS)
      Form {
        Section {
          TextField(
            text: $viewModel.accountSlug,
            prompt: Text(PlaceholderText.accountSlug)
          ) {
            managedLabel("Account Slug", isManaged: configuration.isAccountSlugForced)
          }
          .focused($focusedField, equals: .accountSlug)
          .onSubmit { commit(.settings) }
          .disabled(configuration.isAccountSlugForced)

          Picker(selection: controlPlaneSelection) {
            ForEach(ControlPlane.allCases) { controlPlane in
              Text(controlPlane.title).tag(controlPlane)
            }
          } label: {
            managedLabel(ControlPlane.pickerTitle, isManaged: viewModel.isControlPlaneForced)
          }
          .disabled(viewModel.isControlPlaneForced)

          if viewModel.controlPlane == .custom {
            TextField(
              text: $viewModel.authURL,
              prompt: Text(PlaceholderText.authURL)
            ) {
              managedLabel("Auth URL", isManaged: configuration.isAuthURLForced)
            }
            .focused($focusedField, equals: .authURL)
            .onSubmit { commit(.settings) }
            .disabled(configuration.isAuthURLForced)
            errorText(viewModel.authURLError)

            TextField(
              text: $viewModel.apiURL,
              prompt: Text(PlaceholderText.apiURL)
            ) {
              managedLabel("API URL", isManaged: configuration.isApiURLForced)
            }
            .focused($focusedField, equals: .apiURL)
            .onSubmit { commit(.settings) }
            .disabled(configuration.isApiURLForced)
            errorText(viewModel.apiURLError)
          }
        } header: {
          Text("Sign-in")
        } footer: {
          signInFooter
        }

        Section {
          Toggle(isOn: $viewModel.connectOnStart) {
            managedLabel(
              "Automatically connect when Firezone is launched",
              isManaged: configuration.isConnectOnStartForced)
          }
          .toggleStyle(.switch)
          .disabled(configuration.isConnectOnStartForced)

          Toggle(isOn: $viewModel.startOnLogin) {
            managedLabel(
              "Start Firezone when you sign into your Mac",
              isManaged: configuration.isStartOnLoginForced)
          }
          .toggleStyle(.switch)
          .disabled(configuration.isStartOnLoginForced)
        } header: {
          Text("Startup")
        } footer: {
          VStack(alignment: .leading, spacing: 4) {
            managedNote(
              configuration.isAccountSlugForced || viewModel.isControlPlaneForced
                || configuration.isConnectOnStartForced || configuration.isStartOnLoginForced)
            paneFooter
          }
        }
      }
      .formStyle(.grouped)
      .endsEditingOnTap($focusedField)
      .scrollDisabled(true)
      .fixedSize(horizontal: false, vertical: true)
      .frame(width: Self.paneWidth)
    #elseif os(iOS)
      VStack {
        Form {
          Section {
            VStack(alignment: .leading, spacing: 2) {
              managedLabel("Account Slug", isManaged: configuration.isAccountSlugForced)
                .foregroundStyle(.secondary)
                .font(.caption)
              HStack {
                TextField(
                  PlaceholderText.accountSlug,
                  text: $viewModel.accountSlug
                )
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.done)
                .focused($focusedField, equals: .accountSlug)
                .onSubmit { commit(.settings) }
                .disabled(configuration.isAccountSlugForced)
                saveStateSlot(.accountSlug, isManaged: configuration.isAccountSlugForced)
              }
            }
            .background {
              if #available(iOS 18, *), UIDevice.current.userInterfaceIdiom == .pad {
                SettingsFormSizeReader(height: $settingsContentHeight)
              }
            }

            // A menu rather than a form picker, so the choice sits under its caption like
            // the other fields instead of being pushed to a second, indented line.
            VStack(alignment: .leading, spacing: 2) {
              managedLabel(ControlPlane.pickerTitle, isManaged: viewModel.isControlPlaneForced)
                .foregroundStyle(.secondary)
                .font(.caption)
              Menu {
                Picker(ControlPlane.pickerTitle, selection: controlPlaneSelection) {
                  ForEach(ControlPlane.allCases) { controlPlane in
                    Text(controlPlane.title).tag(controlPlane)
                  }
                }
              } label: {
                HStack(spacing: 4) {
                  Text(viewModel.controlPlane.title)
                  Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote)
                }
              }
              .accessibilityLabel(ControlPlane.pickerTitle)
              .accessibilityValue(viewModel.controlPlane.title)
              .disabled(viewModel.isControlPlaneForced)
            }

            if viewModel.controlPlane == .custom {
              VStack(alignment: .leading, spacing: 2) {
                managedLabel("Auth URL", isManaged: configuration.isAuthURLForced)
                  .foregroundStyle(.secondary)
                  .font(.caption)
                HStack {
                  TextField(
                    PlaceholderText.authURL,
                    text: $viewModel.authURL
                  )
                  .autocorrectionDisabled()
                  .textInputAutocapitalization(.never)
                  .submitLabel(.done)
                  .focused($focusedField, equals: .authURL)
                  .onSubmit { commit(.settings) }
                  .disabled(configuration.isAuthURLForced)
                  saveStateSlot(.authURL, isManaged: configuration.isAuthURLForced)
                }
                errorText(viewModel.authURLError)
              }
              VStack(alignment: .leading, spacing: 2) {
                managedLabel("API URL", isManaged: configuration.isApiURLForced)
                  .foregroundStyle(.secondary)
                  .font(.caption)
                HStack {
                  TextField(
                    PlaceholderText.apiURL,
                    text: $viewModel.apiURL
                  )
                  .autocorrectionDisabled()
                  .textInputAutocapitalization(.never)
                  .submitLabel(.done)
                  .focused($focusedField, equals: .apiURL)
                  .onSubmit { commit(.settings) }
                  .disabled(configuration.isApiURLForced)
                  saveStateSlot(.apiURL, isManaged: configuration.isApiURLForced)
                }
                errorText(viewModel.apiURLError)
              }
            }
          } header: {
            Text("Sign-in")
          } footer: {
            signInFooter
          }
          Section {
            Toggle(isOn: $viewModel.connectOnStart) {
              managedLabel(
                "Automatically connect when Firezone is launched",
                isManaged: configuration.isConnectOnStartForced)
            }
            .toggleStyle(.switch)
            .disabled(configuration.isConnectOnStartForced)
          } header: {
            Text("Startup")
          } footer: {
            managedNote(
              configuration.isAccountSlugForced || viewModel.isControlPlaneForced
                || configuration.isConnectOnStartForced)
          }
          Section {
            resetButton
              .frame(maxWidth: .infinity)
          } footer: {
            Color.clear
              .frame(height: 0)
              .padding(.bottom)
          }
        }
        .endsEditingOnTap($focusedField)
      }
      .background(Color(uiColor: .secondarySystemBackground))
    #endif
  }

  private var logsTab: some View {
    #if os(iOS)
      VStack {
        Form {
          Section {
            VStack(alignment: .leading, spacing: 2) {
              managedLabel("Log Filter", isManaged: configuration.isLogFilterForced)
                .foregroundStyle(.secondary)
                .font(.caption)
              HStack {
                TextField(
                  PlaceholderText.logFilter,
                  text: $viewModel.logFilter
                )
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.done)
                .focused($focusedField, equals: .logFilter)
                .onSubmit { commit(.logs) }
                .disabled(configuration.isLogFilterForced)
                saveStateSlot(.logFilter, isManaged: configuration.isLogFilterForced)
              }
              errorText(viewModel.logFilterError)
            }
            LogFilesView(
              sizeText: viewModel.logDirectorySizeText,
              isExporting: viewModel.isExportingLogs,
              isClearing: viewModel.isClearingLogs,
              export: {
                viewModel.isExportingLogs = true
                Task {
                  do {
                    let archiveURL = try await store.exportLogs()
                    self.exportedLogArchive = LogArchive(url: archiveURL)
                  } catch {
                    Log.error(error)
                    viewModel.isExportingLogs = false
                  }
                }
              },
              clear: {
                viewModel.clearLogs()
              }
            )
            .onAppear {
              viewModel.refreshLogDirectorySize()
            }
            .onDisappear {
              viewModel.cancelLogDirectorySizeRefresh()
            }
            .sheet(
              item: $exportedLogArchive,
              onDismiss: {
                viewModel.isExportingLogs = false
              },
              content: { archive in
                ShareSheetView(
                  localFileURL: archive.url,
                  completionHandler: {
                    self.exportedLogArchive = nil
                  }
                )
              }
            )
          } header: {
            Text("Logs")
          } footer: {
            managedNote(configuration.isLogFilterForced)
          }
          Section("About") {
            versionRow
          }
        }
        .endsEditingOnTap($focusedField)
      }
    #elseif os(macOS)
      Form {
        Section {
          TextField(
            text: $viewModel.logFilter,
            prompt: Text(PlaceholderText.logFilter)
          ) {
            managedLabel("Log Filter", isManaged: configuration.isLogFilterForced)
          }
          .focused($focusedField, equals: .logFilter)
          .onSubmit { commit(.logs) }
          .disabled(configuration.isLogFilterForced)
          errorText(viewModel.logFilterError)

          LogFilesView(
            sizeText: viewModel.logDirectorySizeText,
            isExporting: viewModel.isExportingLogs,
            isClearing: viewModel.isClearingLogs,
            export: {
              self.exportLogsWithSavePanelOnMac()
            },
            clear: {
              viewModel.clearLogs()
            }
          )
          .onAppear {
            viewModel.refreshLogDirectorySize()
          }
          .onDisappear {
            viewModel.cancelLogDirectorySizeRefresh()
          }
        } header: {
          Text("Logs")
        } footer: {
          VStack(alignment: .leading, spacing: 4) {
            managedNote(configuration.isLogFilterForced)
            paneFooter
          }
        }
        Section("About") {
          versionRow
        }
      }
      .formStyle(.grouped)
      .endsEditingOnTap($focusedField)
      .scrollDisabled(true)
      .fixedSize(horizontal: false, vertical: true)
      .frame(width: Self.paneWidth)
    #else
      #error("Unsupported platform")
    #endif
  }

  @ViewBuilder
  private var deviceTrustTab: some View {
    #if os(macOS)
      if let summary = store.deviceTrustCertificateSummary {
        ScrollView {
          DeviceTrustSettingsView(summary: summary)
            .padding()
            .background {
              GeometryReader { geometry in
                Color.clear
                  .task(id: geometry.size.height) {
                    let window = NSApp.keyWindow ?? NSApp.mainWindow
                    let chromeHeight =
                      window.map {
                        $0.frame.height - $0.contentLayoutRect.height
                      } ?? 0
                    let screenHeight =
                      window?.screen?.visibleFrame.height ?? geometry.size.height + chromeHeight
                    deviceTrustContentHeight = min(
                      geometry.size.height, screenHeight - chromeHeight)
                  }
              }
            }
        }
        .frame(width: Self.paneWidth, height: deviceTrustContentHeight)
      }
    #elseif os(iOS)
      if let summary = store.deviceTrustCertificateSummary {
        DeviceTrustSettingsView(summary: summary)
      }
    #else
      #error("Unsupported platform")
    #endif
  }

  @ViewBuilder
  private func errorText(_ error: String?) -> some View {
    if let error {
      Text(error)
        .font(.caption)
        .foregroundStyle(.red)
    }
  }

  private var versionRow: some View {
    Group {
      #if os(macOS)
        LabeledContent("Version") { versionText }
      #elseif os(iOS)
        HStack {
          Text("Version")
            .foregroundStyle(.secondary)
          Spacer()
          versionText
        }
      #endif
    }
    .contentShape(Rectangle())
    .onTapGesture {
      versionTapCount += 1
      if versionTapCount == 7 { isDeveloperSettingsUnlocked = true }
    }
    .contextMenu {
      Button("Copy") { Clipboard.copy(BundleHelper.versionDescription) }
    }
  }

  @ViewBuilder
  private var versionText: some View {
    if let shortGitSha = BundleHelper.shortGitSha,
      let commitURL = BundleHelper.commitURL
    {
      HStack(spacing: 0) {
        Text("\(BundleHelper.version) (")
        Link(shortGitSha, destination: commitURL)
        Text(")")
      }
    } else {
      Text(BundleHelper.version)
    }
  }

  private var developerTab: some View {
    #if os(iOS)
      Form {
        developerSettingsSection
      }
    #elseif os(macOS)
      Form {
        developerSettingsSection
      }
      .formStyle(.grouped)
      .scrollDisabled(true)
      .fixedSize(horizontal: false, vertical: true)
      .frame(width: Self.paneWidth)
    #else
      #error("Unsupported platform")
    #endif
  }

  @ViewBuilder
  private var developerSettingsSection: some View {
    #if os(iOS)
      Section {
        Button("Reset connlib", action: resetConnlib)
          .disabled(store.vpnStatus != .connected)
        Toggle("Force relayed connections", isOn: forceRelayedConnections)
          .toggleStyle(.switch)
      }
      Section {
        Button("Hide Developer Settings", action: hideDeveloperSettings)
      }
    #elseif os(macOS)
      Section {
        LabeledContent("Reset connlib") {
          Button("Reset", action: resetConnlib)
            .disabled(store.vpnStatus != .connected)
        }
        Toggle("Force relayed connections", isOn: forceRelayedConnections)
          .toggleStyle(.switch)
      } footer: {
        HStack {
          Spacer()
          Button("Hide Developer Settings", action: hideDeveloperSettings)
        }
      }
    #else
      #error("Unsupported platform")
    #endif
  }

  private var forceRelayedConnections: Binding<Bool> {
    Binding(
      get: { store.forceRelayedConnections },
      set: { enabled in
        withErrorHandler { try await store.setForceRelayedConnections(enabled) }
      }
    )
  }

  private func resetConnlib() {
    withErrorHandler { try await store.resetConnlib() }
  }

  private func hideDeveloperSettings() {
    viewModel.selectedTab = .logs
    isDeveloperSettingsUnlocked = false
    versionTapCount = 0
    if store.forceRelayedConnections {
      withErrorHandler { try await store.setForceRelayedConnections(false) }
    }
  }

  private var resetButton: some View {
    Button("Reset to Defaults") { isConfirmingReset = true }
      .disabled(viewModel.shouldDisableResetButton)
      .alert("Reset settings to defaults?", isPresented: $isConfirmingReset) {
        Button("Reset", role: .destructive) {
          viewModel.reset()
          commit(viewModel.selectedTab)
        }
        Button("Cancel", role: .cancel) {}
      }
  }

  private func managedLabel(_ title: String, isManaged: Bool) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 4) {
      Text(LocalizedStringKey(title))
        .accessibilityHint(isManaged ? "Managed by your organization." : "")
      if isManaged {
        Image(systemName: "lock.fill")
          .font(.caption)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
    }
  }

  #if os(iOS)
    /// Always takes up the same room, so that the text field does not shift when an icon appears.
    private func saveStateSlot(_ field: Field, isManaged: Bool) -> some View {
      let isDraft = !isManaged && viewModel.isDraft(field)
      let isSaved = !isManaged && !isDraft && viewModel.recentlySavedFields.contains(field)

      return Image(systemName: "checkmark.circle.fill")
        .hidden()
        .overlay {
          if isDraft {
            Circle()
              .fill(.orange)
              .frame(width: 7, height: 7)
              .transition(.opacity)
              .accessibilityHidden(true)
          } else if isSaved {
            Image(systemName: "checkmark.circle.fill")
              .foregroundStyle(.green)
              .transition(.opacity)
              .accessibilityLabel("Saved")
              .onAppear {
                if #available(iOS 17, *) {
                  AccessibilityNotification.Announcement("Saved").post()
                }
              }
          }
        }
        .animation(.easeInOut, value: isDraft)
        .animation(.easeInOut, value: isSaved)
    }
  #endif

  @ViewBuilder
  private func managedNote(_ isManaged: Bool) -> some View {
    if isManaged {
      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Image(systemName: "lock.fill")
          .font(.caption)
          .accessibilityHidden(true)
        Text("Some settings are managed by your organization.")
          .multilineTextAlignment(.leading)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .foregroundStyle(Color.secondary)
    }
  }

  @ViewBuilder
  private var signInFooter: some View {
    if viewModel.showsSignInChangeNote {
      HStack(alignment: .firstTextBaseline, spacing: 4) {
        Image(systemName: "info.circle")
          .font(.caption)
          .accessibilityHidden(true)
        Text("Changes to account slug and control plane only take effect on the next sign-in.")
          .multilineTextAlignment(.leading)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .foregroundStyle(Color.secondary)
    }
  }

  /// Saves the settings of `tabs`.
  private func commit(_ tabs: Tab..., thenDismiss: Bool = false) {
    // Read now: the commit from `onDisappear` runs once the view is gone.
    let viewModel = viewModel

    withErrorHandler {
      for tab in tabs {
        try await viewModel.save(tab)
      }

      if thenDismiss { dismiss() }
    }
  }

  private func commitTextFields() {
    commit(.settings, .logs)
  }

  #if os(macOS)
    private var paneFooter: some View {
      HStack {
        Spacer()
        resetButton
      }
    }

    private func exportLogsWithSavePanelOnMac() {
      viewModel.isExportingLogs = true

      let savePanel = NSSavePanel()
      savePanel.prompt = "Save"
      savePanel.nameFieldLabel = "Save log archive to:"
      savePanel.nameFieldStringValue = viewModel.logArchiveFileName()

      guard let window = NSApp.keyWindow else {
        viewModel.isExportingLogs = false
        Log.log("Settings window not found. Can't show save panel.")
        return
      }

      savePanel.beginSheetModal(for: window) { response in
        guard response == .OK else {
          viewModel.isExportingLogs = false
          return
        }
        guard let destinationURL = savePanel.url else {
          viewModel.isExportingLogs = false
          return
        }

        Task {
          do {
            try await store.exportLogs(to: destinationURL)

            window.contentViewController?.presentingViewController?.dismiss(self)
          } catch {
            if let error = error as? IPCClient.Error,
              case IPCClient.Error.noIPCData = error
            {
              Log.warning(
                "\(#function): Error exporting logs: \(error). Is the XPC service running?")
            } else {
              Log.error(error)
            }

            MacOSAlert.show(for: error)
          }

          viewModel.isExportingLogs = false
        }
      }
    }
  #endif

  private func withErrorHandler(action: @escaping () async throws -> Void) {
    Task {
      do {
        try await action()
      } catch {
        Log.error(error)
        #if os(iOS)
          errorHandler.handle(ErrorAlert(title: "Error performing action", error: error))
        #elseif os(macOS)
          MacOSAlert.show(for: error)
        #endif
      }
    }
  }
}

extension View {
  /// A click or tap on a form's background does not take focus from its text fields. Only active
  /// while a field is focused, so that it never competes with the form's controls otherwise.
  fileprivate func endsEditingOnTap<Value: Hashable>(
    _ focus: FocusState<Value?>.Binding
  ) -> some View {
    contentShape(Rectangle())
      .gesture(
        TapGesture().onEnded { focus.wrappedValue = nil },
        including: focus.wrappedValue == nil ? .subviews : .all
      )
      #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
      #endif
  }
}

struct ButtonWithProgress: View {
  let systemImageName: String
  let title: String
  let isProcessing: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      if isProcessing {
        ProgressView().controlSize(.small)
          .frame(width: 16, height: 16)
      } else {
        Image(systemName: systemImageName)
          .frame(width: 16, height: 16)
      }
    }
    #if os(macOS)
      .buttonStyle(HoverHighlightButtonStyle())
    #else
      // Inside a Form row, any other style makes a tap anywhere on the row fire every button in it.
      .buttonStyle(.borderless)
      .hoverEffect(.highlight)
    #endif
    .disabled(isProcessing)
    .accessibilityLabel(title)
    .help(title)
  }
}

#if os(macOS)
  /// An icon button that shows a rounded highlight under the pointer, like the accessory
  /// buttons in System Settings.
  private struct HoverHighlightButtonStyle: ButtonStyle {
    func makeBody(configuration: ButtonStyleConfiguration) -> some View {
      HoverHighlightButton(configuration: configuration)
    }
  }

  private struct HoverHighlightButton: View {
    let configuration: ButtonStyleConfiguration

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
      configuration.label
        .padding(4)
        .background(
          RoundedRectangle(cornerRadius: 5)
            .fill(Color.primary.opacity(highlightOpacity))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    private var highlightOpacity: Double {
      guard isEnabled else { return 0 }

      if configuration.isPressed { return 0.15 }

      return isHovered ? 0.08 : 0
    }
  }
#endif

struct LogFilesView: View {
  /// nil while the size is being computed.
  let sizeText: String?
  let isExporting: Bool
  let isClearing: Bool
  let export: () -> Void
  let clear: () -> Void

  @State private var isConfirmingClear = false

  var body: some View {
    #if os(macOS)
      LabeledContent("Log Files") {
        controls
      }
    #elseif os(iOS)
      HStack {
        Text("Log Files")
          .foregroundStyle(.secondary)
        Spacer()
        controls
      }
    #endif
  }

  private var controls: some View {
    HStack(spacing: 12) {
      if let sizeText {
        Text(sizeText)
          .foregroundStyle(.secondary)
      } else {
        ProgressView().controlSize(.small)
          .frame(width: 16, height: 16)
      }
      ButtonWithProgress(
        systemImageName: "arrow.up.doc",
        title: "Export Logs",
        isProcessing: isExporting,
        action: export
      )
      ButtonWithProgress(
        systemImageName: "trash",
        title: "Clear Log Directory",
        isProcessing: isClearing,
        action: { isConfirmingClear = true }
      )
      .alert("Clear log files?", isPresented: $isConfirmingClear) {
        Button("Clear", role: .destructive) { clear() }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This deletes all log files on this device.")
      }
    }
  }
}

struct FormTextField: View {
  let title: String
  let baseURLString: String
  let placeholder: String
  let text: Binding<String>

  var body: some View {
    #if os(iOS)
      VStack(spacing: 10) {
        Spacer()
        HStack(spacing: 5) {
          Text(title)
          Spacer()
          TextField(baseURLString, text: text, prompt: Text(placeholder))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
        }
        Spacer()
      }
    #else
      HStack(spacing: 30) {
        Spacer()
        VStack(alignment: .leading) {
          Label(title, image: "")
            .labelStyle(.titleOnly)
            .multilineTextAlignment(.leading)
          TextField(baseURLString, text: text, prompt: Text(placeholder))
            .autocorrectionDisabled()
            .multilineTextAlignment(.leading)
            .foregroundColor(.secondary)
            .frame(maxWidth: 360)
        }
        Spacer()
      }
    #endif
  }
}

#if os(iOS)
  struct ShareSheetView: UIViewControllerRepresentable {
    let localFileURL: URL
    let completionHandler: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
      let controller = UIActivityViewController(
        activityItems: [self.localFileURL],
        applicationActivities: [])
      controller.completionWithItemsHandler = { _, _, _, _ in
        self.completionHandler()
      }
      return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
      // Nothing to do
    }
  }
#endif
