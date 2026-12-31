// SPDX-License-Identifier: MPL-2.0

//
//  OXRSysHomeApp.swift
//  OXRSys Home
//
//  Created by Yannick Comte on 19/03/2026.
//

import SwiftUI
import OXRSysSimulator

@main
struct OXRSysHomeApp: App {
    @NSApplicationDelegateAdaptor(OXRSysHomeAppDelegate.self) private var appDelegate
    @StateObject private var preferences = HomePreferences()

    var body: some Scene {
        WindowGroup {
            ContentView(model: appDelegate.model, preferences: preferences)
        }

        Window("OXRSys Simulator", id: HomeWindowID.simulator) {
            OXRSysSimulatorView()
        }
        .defaultSize(width: 1280, height: 720)
    }
}
