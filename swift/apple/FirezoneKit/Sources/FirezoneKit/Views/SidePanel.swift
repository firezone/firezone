//
//  SidePanel.swift
//  (c) 2026 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import SwiftUI

#if os(macOS)
  /// The app icon and a short message, along the leading edge of the main window.
  struct SidePanel: View {
    let message: String

    var body: some View {
      HStack(spacing: 0) {
        VStack(spacing: 16) {
          Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
            .frame(width: 100)
          Text(message)
            .font(.title3)
            .contentTransition(.opacity)
        }
        .frame(width: 270)
        .frame(maxHeight: .infinity)
        .background(Color.primary.opacity(0.04))
        Divider()
      }
    }
  }
#endif
