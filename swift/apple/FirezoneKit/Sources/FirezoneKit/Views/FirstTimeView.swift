//
//  FirstTimeView.swift
//
//
//  Created by Jamil Bou Kheir on 4/2/24.
//

import SwiftUI

#if os(macOS)
  struct FirstTimeView: View {
    @EnvironmentObject var store: Store

    var body: some View {
      VStack(alignment: .leading, spacing: 20) {
        menuBar
        VStack(alignment: .leading, spacing: 8) {
          Text("Sign in from the menu bar")
            .font(.title2)
            .fontWeight(.semibold)
          Text(
            """
            Click the Firezone icon at the top of your screen to sign in.
            Firezone keeps running there after you close this window.
            """
          )
          .foregroundStyle(.secondary)
        }
        HStack {
          Button("Open Menu") {
            store.requestOpenMenuBar()
            AppView.WindowDefinition.main.window()?.close()
          }
          .buttonStyle(.borderedProminent)
          Button("Close") {
            AppView.WindowDefinition.main.window()?.close()
          }
        }
        .controlSize(.large)
      }
      .padding(32)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    /// A drawing of the menu bar that points out the icon to look for.
    private var menuBar: some View {
      HStack(spacing: 14) {
        Image("MenuBarIconSignedOut")
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        Group {
          Image(systemName: "wifi")
          Image(systemName: "battery.75")
          Text("9:41")
        }
        .foregroundStyle(.secondary)
      }
      .padding(.leading, 6)
      .padding(.trailing, 14)
      .padding(.vertical, 5)
      .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
      .accessibilityHidden(true)
    }
  }
#endif
