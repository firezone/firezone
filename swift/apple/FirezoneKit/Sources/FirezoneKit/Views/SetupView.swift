//
//  SetupView.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import SwiftUI

#if os(macOS)
  /// Walks the user through what macOS has to allow before Firezone can run, one step at a time.
  struct SetupView: View {
    @EnvironmentObject var store: Store
    @State private var askedForNotifications = false

    var body: some View {
      HStack(spacing: 0) {
        VStack(spacing: 16) {
          Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
            .frame(width: 100)
          Text("Let's get your Mac ready.")
            .font(.title3)
        }
        .frame(width: 270)
        .frame(maxHeight: .infinity)
        .background(Color.primary.opacity(0.04))
        Divider()
        steps
          .padding(32)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }

    private var steps: some View {
      VStack(spacing: 4) {
        SetupStepView(
          number: 1, title: "Enable the system extension", state: systemExtensionStep
        ) {
          Text(
            """
            Firezone uses it to connect your Mac to your organization's Resources.
            In System Settings, turn on FirezoneNetworkExtension, then click Done.
            """
          )
          Button("Continue") {
            installSystemExtension()
          }
        }
        SetupStepView(
          number: 2, title: "Allow notifications", state: notificationsStep, isOptional: true
        ) {
          Text(
            """
            Firezone notifies you when something needs your attention.
            macOS asks for your permission in the top-right corner of the screen.
            """
          )
          Button("Continue") {
            askedForNotifications = true
            grantNotifications()
          }
          .disabled(store.decision == nil)
        }
        SetupStepView(
          number: 3, title: "Add the VPN configuration", state: vpnConfigurationStep, isLast: true
        ) {
          Text(
            """
            This lets Firezone start and stop the VPN on your Mac.
            When macOS asks for your permission, click Allow.
            """
          )
          Button("Continue") {
            installVPNConfiguration()
          }
        }
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .animation(.default, value: [systemExtensionStep, notificationsStep, vpnConfigurationStep])
    }

    func installSystemExtension() {
      Task {
        do {
          try await store.installSystemExtension()

          // The window has a tendency to go to the background after installing
          // the system extension
          NSApp.activate(ignoringOtherApps: true)
        } catch {
          Log.error(error)
          MacOSAlert.show(for: error)
        }
      }
    }

    func grantNotifications() {
      Task {
        do {
          try await store.grantNotifications()
        } catch {
          Log.error(error)
          MacOSAlert.show(for: error)
        }
      }
    }

    func installVPNConfiguration() {
      Task {
        do {
          try await store.installVPNConfiguration()
        } catch let error as NSError {
          if error.domain == "NEVPNErrorDomain" && error.code == 5 {
            // Warn when the user doesn't click "Allow" on the VPN dialog
            let alert = NSAlert()
            alert.messageText = "Permission required."
            alert.informativeText =
              "Firezone requires permission to install VPN configurations. Without it, all functionality will be disabled."
            _ = await MacOSAlert.show(alert)
          } else {
            throw error
          }
        } catch {
          Log.error(error)
          MacOSAlert.show(for: error)
        }
      }
    }

    func isInstalled() -> Bool {
      return store.systemExtensionStatus == .installed
    }

    private var systemExtensionStep: SetupStepState {
      isInstalled() ? .done : .current
    }

    /// The step is over once macOS has prompted, so that an unanswered prompt doesn't hold up setup.
    private var notificationsStep: SetupStepState {
      switch store.decision {
      case nil, .notDetermined:
        if askedForNotifications { return .skipped }
        // With a VPN configuration in place, setup is over once the extension is enabled.
        return isInstalled() && store.vpnConfigurationManager == nil ? .current : .upcoming
      case .denied:
        return .skipped
      default:
        return .done
      }
    }

    private var vpnConfigurationStep: SetupStepState {
      // An MDM profile can hand us a configuration before the extension exists.
      if store.vpnConfigurationManager != nil { return .done }

      return isInstalled() && notificationsStep != .current ? .current : .upcoming
    }
  }

  private enum SetupStepState {
    case upcoming
    case current
    case done
    case skipped
  }

  /// A step of the setup checklist, which shows its content only while it is the current one.
  private struct SetupStepView<Content: View>: View {
    let number: Int
    let title: String
    let state: SetupStepState
    var isOptional = false
    var isLast = false
    @ViewBuilder let content: Content

    var body: some View {
      HStack(alignment: .top, spacing: 12) {
        VStack(spacing: 4) {
          icon
            .font(.system(size: 26))
          if !isLast {
            Rectangle()
              .fill(Color(nsColor: .separatorColor))
              .frame(width: 2)
          }
        }
        VStack(alignment: .leading, spacing: 10) {
          HStack(spacing: 8) {
            Text(title)
              .font(.title3)
              .fontWeight(state == .current ? .semibold : .regular)
              .foregroundStyle(state == .current ? .primary : .secondary)
            if isOptional && (state == .upcoming || state == .current) {
              Text("Optional")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.08), in: Capsule())
            }
          }
          .frame(height: 26)
          if state == .current {
            content
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(.bottom, isLast ? 4 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      // Limits the line to the height of the text next to it.
      .fixedSize(horizontal: false, vertical: true)
      // The content unfolds from under the title instead of being drawn over the next step.
      .clipped()
    }

    @ViewBuilder private var icon: some View {
      switch state {
      case .upcoming:
        Image(systemName: "\(number).circle")
          .foregroundStyle(.secondary)
      case .current:
        Image(systemName: "\(number).circle.fill")
          .foregroundStyle(Color.accentColor)
      case .done:
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(.green)
          .accessibilityLabel("Done")
      case .skipped:
        Image(systemName: "minus.circle.fill")
          .foregroundStyle(.secondary)
          .accessibilityLabel("Skipped")
      }
    }
  }
#endif
