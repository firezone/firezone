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
    @State private var skippedNotifications = false

    var body: some View {
      VStack(spacing: 20) {
        Image("LogoText")
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 260)
        Text("Complete these steps to start using Firezone.")
          .font(.title3)
          .foregroundStyle(.secondary)
        VStack(spacing: 0) {
          SetupStepView(
            number: 1, title: "Enable the system extension", state: systemExtensionStep
          ) {
            Text(
              """
              1. Click the button below.
              2. Click "Open System Settings" in the dialog that appears.
              3. Ensure the FirezoneNetworkExtension is toggled ON.
              4. Click Done.
              """
            )
            Button("Enable System Extension") {
              installSystemExtension()
            }
            .buttonStyle(.borderedProminent)
          }
          Divider()
          SetupStepView(
            number: 2, title: "Allow notifications (optional)", state: notificationsStep
          ) {
            Text(
              """
              Firezone notifies you when something needs your attention.
              Click the button below, then choose "Allow" in the notification that appears.
              """
            )
            HStack {
              Button("Allow Notifications") {
                grantNotifications()
              }
              .buttonStyle(.borderedProminent)
              .disabled(store.decision == nil)
              Button("Skip") {
                skippedNotifications = true
              }
            }
          }
          Divider()
          SetupStepView(
            number: 3, title: "Allow the VPN configuration", state: vpnConfigurationStep
          ) {
            Text("Click the button below, then click \"Allow\" in the dialog that appears.")
            Button("Grant VPN Permission") {
              installVPNConfiguration()
            }
            .buttonStyle(.borderedProminent)
          }
        }
        .controlSize(.large)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .frame(width: 520)
        .animation(.default, value: [systemExtensionStep, notificationsStep, vpnConfigurationStep])
      }
      .padding(20)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    /// macOS only prompts once, so a refusal ends the step like skipping it does.
    private var notificationsStep: SetupStepState {
      switch store.decision {
      case nil, .notDetermined:
        if skippedNotifications { return .skipped }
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

  /// A row of the setup checklist, which shows its content only while it is the current step.
  private struct SetupStepView<Content: View>: View {
    let number: Int
    let title: String
    let state: SetupStepState
    @ViewBuilder let content: Content

    var body: some View {
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        icon
          .font(.title2)
        VStack(alignment: .leading, spacing: 10) {
          Text(title)
            .font(.title3)
            .fontWeight(state == .current ? .semibold : .regular)
            .foregroundStyle(state == .current ? .primary : .secondary)
          if state == .current {
            content
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .padding(12)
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
