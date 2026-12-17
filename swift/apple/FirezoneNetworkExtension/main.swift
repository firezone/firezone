//
//  main.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import NetworkExtension

let tunnelListener = TunnelXPCListener(updates: ActiveTunnel.updates) { ProviderMessages() }

autoreleasepool {
  NEProvider.startSystemExtensionMode()
}

dispatchMain()
