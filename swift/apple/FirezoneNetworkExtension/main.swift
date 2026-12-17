//
//  main.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import NetworkExtension

PacketTunnelProvider.prepareProcess()
let tunnelListener = TunnelXPCListener(broadcaster: TunnelUpdateDelivery.broadcaster) {
  ProviderMessageHandler()
}

autoreleasepool {
  NEProvider.startSystemExtensionMode()
}

dispatchMain()
