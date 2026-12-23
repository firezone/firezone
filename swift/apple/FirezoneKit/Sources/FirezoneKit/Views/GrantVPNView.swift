//
//  GrantVPNView.swift
//
//
//  Created by Jamil Bou Kheir on 4/2/24.
//

import SwiftUI

#if os(iOS)
  struct GrantVPNView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var errorHandler: GlobalErrorHandler

    var body: some View {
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
    }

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
  }
#endif
