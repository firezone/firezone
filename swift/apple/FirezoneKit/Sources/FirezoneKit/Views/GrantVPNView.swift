//
//  GrantVPNView.swift
//
//
//  Created by Jamil Bou Kheir on 4/2/24.
//

import Combine
import SwiftUI

#if os(macOS)
  import SystemExtensions
#endif

struct GrantVPNView: View {
  @EnvironmentObject var store: Store
  @EnvironmentObject var errorHandler: GlobalErrorHandler

  var body: some View {
    #if os(iOS)
      VStack(
        alignment: .center,
        spacing: 32,
        content: {
          Spacer()
          Image("LogoText")
            .resizable()
            .scaledToFit()
            .frame(maxWidth: 320)
            .padding(.horizontal, 10)
          Text(
            """
            Firezone requires your permission to create VPN configurations.
            Until it has that permission, all functionality will be disabled.
            """
          )
          .font(.body)
          .multilineTextAlignment(.center)
          .padding(EdgeInsets(top: 0, leading: 5, bottom: 0, trailing: 5))
          Image(systemName: "network.badge.shield.half.filled")
            .imageScale(.large)
          VStack {
            Button("Grant VPN Permission") {
              installVPNConfiguration()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Text(
              "After \(actionVerbage()) on the above button,\nclick on 'Allow' when prompted."
            ).font(.caption)
              .multilineTextAlignment(.center)
          }
          Spacer()
        }
      )
    #elseif os(macOS)
      VStack(
        alignment: .center,
        spacing: 24,
        content: {
          Spacer()
          Image("LogoText")
            .resizable()
            .scaledToFit()
            .frame(maxWidth: 400)
            .padding(.horizontal, 10)
          Text(
            """
            Firezone needs you to enable a System Extension and allow a VPN configuration in order to function.
            Notifications are optional and tell you when your session ends.
            """
          )
          .font(.title2)
          .multilineTextAlignment(.center)
          .padding(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 15))
          // The buttons share a row, so they sit right under the steps whichever
          // column runs longer, with no spacer for macOS 15 to size as unbounded.
          Grid(alignment: .top, horizontalSpacing: 30, verticalSpacing: 10) {
            GridRow {
              Text("Step 1: Enable the system extension")
                .font(.title3)
                .strikethrough(isInstalled(), color: .primary)
                .frame(width: Self.stepWidth)
              Text("Step 2: Allow notifications")
                .font(.title3)
                .strikethrough(hasDecidedOnNotifications, color: .primary)
                .opacity(laterStepsOpacity)
                .frame(width: Self.stepWidth)
              Text("Step 3: Allow the VPN configuration")
                .font(.title3)
                .opacity(laterStepsOpacity)
                .frame(width: Self.stepWidth)
            }
            GridRow {
              Text(
                """
                1. Click the button below.
                2. Click "Open System Settings" in the dialog that appears.
                3. Ensure the FirezoneNetworkExtension is toggled ON.
                4. Click Done.
                """
              )
              .font(.body)
              .fixedSize(horizontal: false, vertical: true)
              .opacity(isInstalled() ? 0.5 : 1.0)
              .frame(width: Self.stepWidth)
              Text(
                """
                1. Click the button below.
                2. Choose "Allow" in the notification that appears.
                """
              )
              .font(.body)
              .fixedSize(horizontal: false, vertical: true)
              .opacity(canAskForNotifications ? 1.0 : 0.5)
              .frame(width: Self.stepWidth)
              Text(
                """
                1. Click the button below.
                2. Click "Allow" in the dialog that appears.
                """
              )
              .font(.body)
              .fixedSize(horizontal: false, vertical: true)
              .opacity(laterStepsOpacity)
              .frame(width: Self.stepWidth)
            }
            GridRow {
              Button(
                action: {
                  installSystemExtension()
                },
                label: {
                  Label("Enable System Extension", systemImage: "gearshape")
                }
              )
              .buttonStyle(.borderedProminent)
              .controlSize(.large)
              .disabled(isInstalled())
              Button(
                action: {
                  grantNotifications()
                },
                label: {
                  Label("Allow Notifications", systemImage: "bell")
                }
              )
              .buttonStyle(.borderedProminent)
              .controlSize(.large)
              .disabled(!canAskForNotifications)
              .opacity(canAskForNotifications ? 1.0 : 0.5)
              Button(
                action: {
                  installVPNConfiguration()
                },
                label: {
                  Label("Grant VPN Permission", systemImage: "network.badge.shield.half.filled")
                }
              )
              .buttonStyle(.borderedProminent)
              .controlSize(.large)
              .disabled(!isInstalled())
              .opacity(laterStepsOpacity)
            }
          }
          Spacer()
        }
      )
    #endif
  }

  #if os(macOS)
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

    // Fits all three steps next to each other in the window's default width.
    private static let stepWidth: CGFloat = 270

    private var laterStepsOpacity: Double {
      isInstalled() ? 1.0 : 0.5
    }

    /// macOS only prompts once, so a refusal completes the step like a permission does.
    private var hasDecidedOnNotifications: Bool {
      store.decision != nil && store.decision != .notDetermined
    }

    private var canAskForNotifications: Bool {
      isInstalled() && store.decision == .notDetermined
    }
  #endif

  #if os(iOS)
    func installVPNConfiguration() {
      Task {
        errorHandler.clear()

        do {
          try await store.installVPNConfiguration()
        } catch {
          Log.error(error)

          errorHandler.handle(
            ErrorAlert(
              title: "Error granting VPN permission",
              error: error
            ))
        }
      }
    }
  #endif
}
