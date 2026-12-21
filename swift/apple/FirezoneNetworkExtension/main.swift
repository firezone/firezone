//
//  main.swift
//  (c) 2024 Firezone, Inc.
//  LICENSE: Apache-2.0
//

import FirezoneKit
import Foundation
import NetworkExtension

// Accepts the keychain agents' connections from launch, for every tunnel this process starts.
let tokenResolver = TokenResolver(keychainAgents: KeychainAgentServer())

//  Entrypoint for the macOS app
autoreleasepool {
  NEProvider.startSystemExtensionMode()
}

dispatchMain()
