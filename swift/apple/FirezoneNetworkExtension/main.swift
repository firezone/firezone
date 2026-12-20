//
//  main.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import NetworkExtension

//  Entrypoint for the macOS app
let tokenResolver = TokenResolver(keychainAgents: KeychainAgentServer())

autoreleasepool {
  NEProvider.startSystemExtensionMode()
}

dispatchMain()
