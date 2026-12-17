//
//  main.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import NetworkExtension

PacketTunnelProvider.prepareProcess()
let xpcServer = TunnelUpdateDelivery.server

autoreleasepool {
  NEProvider.startSystemExtensionMode()
}

dispatchMain()
