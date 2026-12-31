// SPDX-License-Identifier: MPL-2.0

import Foundation
import XCTest
@testable import OXRSys_Home

private struct HomeLauncherTestFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
final class HomeLauncherTests: XCTestCase {
    func testBundleInspection() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let appURL = root.appendingPathComponent("Godot Test.app", isDirectory: true)
        try makeAppBundle(
            at: appURL,
            bundleIdentifier: "org.godotengine.godot",
            bundleName: "Godot Test",
            executableName: "Godot"
        )

        let app = LauncherAppInspector.inspectApp(at: appURL, source: .automatic, allowUnknown: false)
        try expect(app?.kind == .godot, "Expected Godot bundle to be recognized")
        try expect(app?.name == "Godot Test", "Expected bundle display name")
        try expect(app?.executablePath.hasSuffix("Contents/MacOS/Godot") == true, "Expected executable path")
    }

    func testLauncherMergeDeduplicatesManualApps() throws {
        let automatic = LauncherApp(
            name: "Godot",
            bundleIdentifier: "org.godotengine.godot",
            bundlePath: "/Applications/Godot.app",
            executablePath: "/Applications/Godot.app/Contents/MacOS/Godot",
            kind: .godot,
            source: .automatic,
            lastSeen: Date()
        )
        let manual = LauncherApp(
            name: "Godot Custom",
            bundleIdentifier: "org.godotengine.godot",
            bundlePath: "/Applications/Godot.app",
            executablePath: "/Applications/Godot.app/Contents/MacOS/Godot",
            kind: .godot,
            source: .manual,
            lastSeen: Date()
        )
        let hidden = LauncherApp(
            name: "Unity",
            bundleIdentifier: "com.unity3d.UnityEditor5.x",
            bundlePath: "/Applications/Unity/Hub/Editor/6000.0.0f1/Unity.app",
            executablePath: "/Applications/Unity/Hub/Editor/6000.0.0f1/Unity.app/Contents/MacOS/Unity",
            kind: .unity,
            source: .automatic,
            lastSeen: Date()
        )
        let store = LauncherAppsStore(
            manualApps: [manual],
            hiddenAutomaticAppPaths: [hidden.bundlePath]
        )

        let merged = LauncherAppPersistence.merge(automaticApps: [automatic, hidden], store: store)
        try expect(merged.count == 1, "Expected hidden auto app to be removed and duplicate to collapse")
        try expect(merged.first?.name == "Godot Custom", "Expected manual app to win over detected app")
        try expect(merged.first?.source == .manual, "Expected merged app to stay manual")
    }

    func testLaunchArgumentsPersistenceWithLegacyStore() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("launcher_apps.json")
        try Data("""
        {
          "manualApps": [{
            "name": "Game",
            "bundlePath": "/Applications/Game.app",
            "executablePath": "/Applications/Game.app/Contents/MacOS/Game",
            "kind": "custom",
            "source": "manual",
            "lastSeen": "2026-01-01T00:00:00Z"
          }],
          "hiddenAutomaticAppPaths": ["/Applications/Hidden.app"]
        }
        """.utf8).write(to: storeURL)

        var store = LauncherAppPersistence.load(from: storeURL.path)
        let game = try XCTUnwrap(store.manualApps.first)
        XCTAssertNil(store.launchArgumentsByAppID)
        let hiddenPaths = store.hiddenAutomaticAppPaths
        let arguments = #"--vr --profile "My Profile""#
        store.setLaunchArguments(arguments, for: game.id)
        let otherAppID = "/Applications/Other.app"
        store.setLaunchArguments("--other", for: otherAppID)
        try LauncherAppPersistence.save(store, to: storeURL.path)

        store = LauncherAppPersistence.load(from: storeURL.path)
        XCTAssertEqual(store.manualApps, [game])
        XCTAssertEqual(store.hiddenAutomaticAppPaths, hiddenPaths)
        XCTAssertEqual(store.launchArgumentsByAppID?[game.id], arguments)
        store.setLaunchArguments(nil, for: game.id)
        try LauncherAppPersistence.save(store, to: storeURL.path)
        XCTAssertEqual(LauncherAppPersistence.load(from: storeURL.path).launchArgumentsByAppID, [otherAppID: "--other"])
    }

    func testLaunchArgumentParsing() throws {
        XCTAssertEqual(try LauncherArguments.parse("  \t\n"), [])
        XCTAssertEqual(
            try LauncherArguments.parse(#"--vr --profile="My Profile" '一 二' a\ b "" "say \"hi\"" "a\b" 'c\d' $HOME *"#),
            ["--vr", "--profile=My Profile", "一 二", "a b", "", "say \"hi\"", #"a\b"#, #"c\d"#, "$HOME", "*"]
        )
        for invalid in ["--profile 'My Profile", "--profile \"My Profile", "--profile tail\\", "--profile a\0b"] {
            XCTAssertThrowsError(try LauncherArguments.parse(invalid))
        }
    }

    func testTerminalScriptPassesLiteralArguments() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundleURL = root.appendingPathComponent("Quoted App.app", isDirectory: true)
        try makeAppBundle(at: bundleURL, bundleIdentifier: "test.quoted", bundleName: "Quoted App", executableName: "it'works")
        let executableURL = bundleURL.appendingPathComponent("Contents/MacOS/it'works")
        try makeExecutableScript(at: executableURL, contents: #"""
        #!/bin/zsh
        printf '%s\0' "$XR_RUNTIME_JSON" "$@"
        """#)
        let app = LauncherApp(
            name: "Quoted App",
            bundleIdentifier: nil,
            bundlePath: bundleURL.path,
            executablePath: executableURL.path,
            kind: .custom,
            source: .manual,
            lastSeen: Date()
        )
        let runtimeManifestPath = "/tmp/Runtime's/oxrsys-runtime.json"
        let arguments = try LauncherArguments.parse(#"""
        --vr --profile "My Profile" "it's literal" '$(printf wrong)' ; * ""
        """#)
        let script = TerminalLaunchScriptBuilder.script(app: app, runtimeManifestPath: runtimeManifestPath, arguments: arguments)
        let scriptURL = root.appendingPathComponent("launch.command")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [scriptURL.path]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(data, Data("\(runtimeManifestPath)\0--vr\0--profile\0My Profile\0it's literal\0$(printf wrong)\0;\0*\0\0".utf8))
    }

    func testQuestUsbDeviceParsing() throws {
        let devices = QuestUsbBridge.parseDevices("""
        List of devices attached
        1WMHH000000000 device usb:336592896X product:hollywood model:Quest_3 device:eureka transport_id:4
        ABC unauthorized usb:1-1 transport_id:5
        """)

        try expect(devices.count == 2, "Expected two parsed adb devices")
        try expect(devices[0].serial == "1WMHH000000000", "Expected serial")
        try expect(devices[0].isUsable, "Expected device state to be usable")
        try expect(!devices[1].isUsable, "Expected unauthorized state to be unusable")
    }

    func testQuestUsbDeviceParsingWithoutHeader() throws {
        let devices = QuestUsbBridge.parseDevices("""
        1WMHH000000000 device usb:336592896X product:hollywood model:Quest_3 device:eureka transport_id:4
        ABC unauthorized usb:1-1 transport_id:5
        """)

        try expect(devices.count == 2, "Expected two parsed adb server devices")
        try expect(devices[0].serial == "1WMHH000000000", "Expected first adb server serial")
        try expect(devices[0].isUsable, "Expected adb server device state to be usable")
        try expect(!devices[1].isUsable, "Expected adb server unauthorized state to be unusable")
    }

    func testQuestUsbReverseParsing() throws {
        let ports = QuestUsbBridge.parseReversePorts("""
        UsbFfs tcp:55504 tcp:55504
        UsbFfs tcp:9944 tcp:9944
        UsbFfs tcp:9945 tcp:9945
        UsbFfs tcp:9946 tcp:9946
        UsbFfs tcp:9948 tcp:9948
        """)

        try expect(ports == Set([9944, 9945, 9946, 9948]), "Expected configured USB reverse ports")
    }

    func testAdbPublicKeyEncoding() throws {
        // Throwaway 2048-bit key; the expected value is `adb pubkey` output for the same key.
        let pkcs1 = try XCTUnwrap(Data(base64Encoded: """
        MIIBCgKCAQEArVT4GzUjhYRjDTEBZLGv/Buz7HCbTGSCE5C61r1P3hW4bZH7zgG5p1uwyIfJxdY+GVFDvYlEDLIfkLm1/hEH
        qxtFfQ5fn6l4x91Vt1TdjvHVYK0t6dp7y2yuXvv2Nbp+kIs229gGxs8zUF0PPghw5QXPbpJBhbHc0q2Z+3Iuw9U7tu45oNHp
        p6jmiJIjTlDK3o7Un/28U1JF3w5HdQytLywdmfQ0f9gQ8wmyDGlZdu+rKVRgCMoHv4kceYiE6MI8EydjHpvUPYHdtDEQOgK7
        QrbNalIK9HmNRwZ8Ae75JS44cQoPzUbtsij6qK1GWcvwgy8Z8mrAU7ty5KjZXymbpQIDAQAB
        """, options: .ignoreUnknownCharacters))
        let spki = try XCTUnwrap(Data(base64Encoded: """
        MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEArVT4GzUjhYRjDTEBZLGv/Buz7HCbTGSCE5C61r1P3hW4bZH7zgG5
        p1uwyIfJxdY+GVFDvYlEDLIfkLm1/hEHqxtFfQ5fn6l4x91Vt1TdjvHVYK0t6dp7y2yuXvv2Nbp+kIs229gGxs8zUF0PPghw
        5QXPbpJBhbHc0q2Z+3Iuw9U7tu45oNHpp6jmiJIjTlDK3o7Un/28U1JF3w5HdQytLywdmfQ0f9gQ8wmyDGlZdu+rKVRgCMoH
        v4kceYiE6MI8EydjHpvUPYHdtDEQOgK7QrbNalIK9HmNRwZ8Ae75JS44cQoPzUbtsij6qK1GWcvwgy8Z8mrAU7ty5KjZXymb
        pQIDAQAB
        """, options: .ignoreUnknownCharacters))
        let expected = """
        QAAAANMrUDClmylf2ajkcrtTwGryGS+D8MtZRq2o+iiy7UbNDwpxOC4l+e4BfAZHjXn0ClJqzbZCuwI6EDG03YE91JseYycT
        PMLohIh5HIm/B8oIYFQpq+92WWkMsgnzENh/NPSZHSwvrQx1Rw7fRVJTvP2f1I7eylBOI5KI5qin6dGgOe62O9XDLnL7ma3S
        3LGFQZJuzwXlcAg+D11QM8/GBtjbNouQfro19vtermzLe9rpLa1g1fGO3VS3Vd3HeKmfXw59RRurBxH+tbmQH7IMRIm9Q1EZ
        PtbFyYfIsFunuQHO+5FtuBXeT73WupATgmRMm3Dssxv8r7FkATENY4SFIzUb+FSt4hCCtgT5/dMEXwR+n+GDq428aV7lJjah
        9w61sneGrBMtkWqGzlgkQUsqh3T2X8zZV4FDbK5iUv/N4akelcOh49+uElJV6apSZmdrULNeb7I8VCBqLCdgAPU/TMIBA7iD
        Gm4L2yoJ3wTNMKR4gf5QEwFd2LEEvxmN2yhKG4bIReuLUUnZkr6DIOJtC0Uo0Asz7cF4faz0CcEDPl8IMc6C7mRhGjSALPBz
        DUFwfh5rVJe0Fig2USdGqQriPrQHicqM9pKoJGwM4GqIiP7Xh/qk8Z/kfRgnC3SlNSv8nb2i6FxYhHh+blje5SYSQMuNJBIH
        upLk/vkohwB95x4Bzar3lQEAAQA=
        """.replacingOccurrences(of: "\n", with: "")

        for key in [pkcs1, spki] {
            let payload = try AdbPublicKeyEncoder.adbPublicKeyPayload(derPublicKey: key, comment: "test@host")
            try expect(payload == Data("\(expected) test@host\0".utf8), "Expected the adb public key encoding")
        }
    }

    func testNativeAdbInterfaceFilter() throws {
        try expect(AdbUsbBridge.isAdbInterface(interfaceClass: 0xff, subclass: 0x42, interfaceProtocol: 0x01),
                   "Expected the ADB interface to match")
        try expect(!AdbUsbBridge.isAdbInterface(interfaceClass: 0xff, subclass: 0x42, interfaceProtocol: 0x03),
                   "Expected fastboot to be rejected")
        try expect(!AdbUsbBridge.isAdbInterface(interfaceClass: 0x02, subclass: 0x0d, interfaceProtocol: 0x00),
                   "Expected the NCM control interface to be rejected")
        try expect(!AdbUsbBridge.isAdbInterface(interfaceClass: nil, subclass: 0x42, interfaceProtocol: 0x01),
                   "Expected a missing class to be rejected")
    }

    func testQuestUsbAdbCandidatePaths() throws {
        let candidates = QuestUsbBridge.adbCandidatePaths(
            environment: [
                "ANDROID_HOME": "/tmp/android-home",
                "ANDROID_SDK_ROOT": "/tmp/android-root",
                "PATH": "/custom/bin:/usr/bin",
            ],
            homeDirectory: "/Users/tester"
        )

        try expect(candidates.contains("/tmp/android-home/platform-tools/adb"), "Expected ANDROID_HOME adb path")
        try expect(candidates.contains("/tmp/android-root/platform-tools/adb"), "Expected ANDROID_SDK_ROOT adb path")
        try expect(candidates.contains("/Users/tester/Library/Android/sdk/platform-tools/adb"), "Expected default Android SDK adb path")
        try expect(candidates.contains("/opt/homebrew/bin/adb"), "Expected Homebrew adb path")
        try expect(candidates.contains("/custom/bin/adb"), "Expected PATH adb path")
    }

    func testPackagedRuntimeManifestDefault() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let packageRoot = root.appendingPathComponent("Package", isDirectory: true)
        let appURL = packageRoot.appendingPathComponent("OXRSys Home.app", isDirectory: true)
        let runtimeURL = packageRoot
            .appendingPathComponent("runtime", isDirectory: true)
            .appendingPathComponent("oxrsys-runtime.json")
        try FileManager.default.createDirectory(
            at: runtimeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: runtimeURL)

        let selected = SourceDefaults.defaultRuntimeManifestPath(
            sourceFilePath: root.appendingPathComponent("Sources/HomeSupport.swift").path,
            bundleURL: appURL
        )
        try expect(selected == runtimeURL.path, "Expected packaged runtime manifest to be preferred")
    }

    func testQuestUsbAdbCustomPathOrdering() throws {
        let candidates = QuestUsbBridge.adbCandidatePaths(
            customPath: "/custom/adb",
            environment: [
                "ANDROID_HOME": "/tmp/android-home",
                "PATH": "/custom/bin:/usr/bin",
            ],
            homeDirectory: "/Users/tester"
        )

        try expect(candidates.first == "/custom/adb", "Expected custom adb path first")
        try expect(candidates.contains("/custom/bin/adb"), "Expected automatic PATH candidate after custom path")
    }

    func testQuestUsbAdbCustomResolution() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let customAdb = root.appendingPathComponent("adb")
        try makeExecutableScript(
            at: customAdb,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            exit 0
            """
        )

        let resolved = QuestUsbBridge.resolveAdbExecutablePath(
            customPath: customAdb.path,
            environment: ["PATH": "/usr/bin"],
            homeDirectory: root.path,
            includeShellLookup: false
        )
        try expect(resolved == customAdb.path, "Expected valid custom adb to be preferred")
        try expect(QuestUsbBridge.status(customPath: customAdb.path).isAvailable,
                   "Expected valid custom adb status")
    }

    func testQuestUsbAdbInvalidCustomStatus() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let invalidAdb = root.appendingPathComponent("adb")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: invalidAdb)

        let status = QuestUsbBridge.status(customPath: invalidAdb.path)
        try expect(!status.isAvailable, "Expected invalid custom adb to be unavailable")
        try expect(status.message.contains(invalidAdb.path), "Expected invalid custom adb path in status")

        let resolved = QuestUsbBridge.resolveAdbExecutablePath(
            customPath: invalidAdb.path,
            environment: ["PATH": "/usr/bin"],
            homeDirectory: root.path,
            includeShellLookup: false
        )
        try expect(resolved == nil, "Expected invalid custom adb to block automatic fallback")
    }

    func testQuestUsbAdbClearRestoresAutoDetection() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let platformTools = root
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Android", isDirectory: true)
            .appendingPathComponent("sdk", isDirectory: true)
            .appendingPathComponent("platform-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: platformTools, withIntermediateDirectories: true)
        let autoAdb = platformTools.appendingPathComponent("adb")
        try makeExecutableScript(at: autoAdb, contents: "#!/bin/sh\nexit 0\n")

        let resolved = QuestUsbBridge.resolveAdbExecutablePath(
            customPath: "",
            environment: [:],
            homeDirectory: root.path,
            includeShellLookup: false
        )
        try expect(resolved == autoAdb.path, "Expected empty custom adb path to restore automatic detection")
    }

    func testApplicationLogFilterDropsAppleShortcutNoise() throws {
        let filtered = HomeApplicationLogFilter.filtered("""
        boot ok
        Unable to get synchronousRemoteObjectProxy, error: Error Domain=NSCocoaErrorDomain Code=4097 "connection to service named com.apple.linkd.autoShortcut"
        Error registering app with intents framework: Error Domain=NSCocoaErrorDomain Code=4097 "connection to service named com.apple.linkd.autoShortcut"
        Will NOT re-try to establish the connection
        Unable to obtain a task name port right for pid 409: (os/kern) failure (0x5)
        real runtime error
        """)

        try expect(filtered.contains("boot ok"), "Expected ordinary application log line to remain")
        try expect(filtered.contains("real runtime error"), "Expected real application error to remain")
        try expect(!filtered.contains("autoShortcut"), "Expected Apple shortcut service noise to be dropped")
        try expect(!filtered.contains("intents framework"), "Expected App Intents registration noise to be dropped")
        try expect(!filtered.contains("Will NOT re-try"), "Expected retry footer noise to be dropped")
        try expect(!filtered.contains("task name port"), "Expected task-port diagnostic noise to be dropped")
    }

    func testHomeAdbModeDisplay() throws {
        try expect(HomeAdbMode.internalAutomatic.rawValue == "internal", "Expected internal ADB mode raw value")
        try expect(HomeAdbMode.internalAutomatic.displayName == "Internal", "Expected internal ADB mode display")
        try expect(HomeAdbMode.custom.displayName == "Custom", "Expected custom ADB mode display")
        try expect(!HomeAdbStatus.emptyCustomPath.isAvailable, "Expected empty custom path to be unavailable")
        try expect(
            HomeAdbStatus.emptyCustomPath.message.contains("custom ADB executable path"),
            "Expected empty custom path guidance"
        )
    }

    func testServerConfigTransportRoundTrip() throws {
        let parsed = OXRSysServerConfig.parse(from: """
        [streaming]
        transport = "usb_adb"
        refresh_rate_hz = 120
        video_codec = "h264"
        encoder_10bit = true
        foveated_encoding_preset = "medium"
        client_foveation_preset = "high"
        client_upscaling = true
        client_reprojection = "pose_warp"
        abr_mode = "full"
        dynamic_resolution_min_scale = 0.55
        passthrough_enabled = true
        app_alpha_blend_passthrough = true
        occlusion_mode = "environment_depth"
        headset_audio = true

        [spatial]
        enabled = true
        anchors = true
        scene = true
        persistence = true
        """)
        try expect(parsed.transport == .usbAdb, "Expected USB ADB transport parse")
        try expect(parsed.refreshRateHz == 120, "Expected refresh parse")
        try expect(parsed.videoCodec == .h264, "Expected codec parse")
        try expect(parsed.encoder10Bit, "Expected 10-bit encoder parse")
        try expect(parsed.foveatedEncodingPreset == .medium, "Expected foveated encoding parse")
        try expect(parsed.clientFoveationPreset == .high, "Expected client foveation parse")
        try expect(parsed.clientUpscaling == true, "Expected client upscaling parse")
        try expect(parsed.clientReprojection == .poseWarp, "Expected client reprojection parse")
        try expect(parsed.abrMode == .full, "Expected ABR parse")
        try expect(parsed.dynamicResolutionMinScale == 0.55, "Expected dynamic resolution parse")
        try expect(parsed.passthroughEnabled == true, "Expected passthrough parse")
        try expect(parsed.appAlphaBlendPassthrough == true, "Expected app alpha blend parse")
        try expect(parsed.occlusionMode == .environmentDepth, "Expected occlusion parse")
        try expect(parsed.headsetAudio == true, "Expected headset audio parse")
        try expect(parsed.spatialEnabled == true, "Expected spatial enabled parse")
        try expect(parsed.spatialAnchors == true, "Expected spatial anchors parse")
        try expect(parsed.spatialScene == true, "Expected spatial scene parse")
        try expect(parsed.spatialPersistence == true, "Expected spatial persistence parse")

        let merged = parsed.merged(into: OXRSysServerConfig.defaultText)
        try expect(merged.contains("transport = \"usb_adb\""), "Expected USB ADB transport serialization")
        try expect(merged.contains("refresh_rate_hz = 120"), "Expected refresh serialization")
        try expect(merged.contains("video_codec = \"h264\""), "Expected codec serialization")
        try expect(merged.contains("encoder_10bit = true"), "Expected 10-bit encoder serialization")
        try expect(merged.contains("foveated_encoding_preset = \"medium\""), "Expected FFE serialization")
        try expect(merged.contains("client_foveation_preset = \"high\""), "Expected FFR serialization")
        try expect(merged.contains("client_upscaling = true"), "Expected upscaling serialization")
        try expect(merged.contains("client_reprojection = \"pose_warp\""), "Expected reprojection serialization")
        try expect(merged.contains("abr_mode = \"full\""), "Expected ABR serialization")
        try expect(merged.contains("dynamic_resolution_min_scale = 0.55"), "Expected dynamic resolution serialization")
        try expect(merged.contains("passthrough_enabled = true"), "Expected passthrough serialization")
        try expect(merged.contains("app_alpha_blend_passthrough = true"), "Expected app alpha blend serialization")
        try expect(!merged.contains("mixed_reality_mode"), "Expected legacy MR mode to be removed")
        try expect(merged.contains("occlusion_mode = \"environment_depth\""), "Expected occlusion serialization")
        try expect(merged.contains("headset_audio = true"), "Expected audio serialization")
        try expect(merged.contains("[spatial]"), "Expected spatial section serialization")
        try expect(merged.contains("anchors = true"), "Expected spatial anchor serialization")
    }

    func testStreamingProtocolIsIndependentOfTransport() {
        XCTAssertEqual(OXRSysServerConfig.parse(from: "[streaming]\ntransport = \"usb_adb\"").streamingProtocol, .oxrsys)
        XCTAssertEqual(OXRSysServerConfig.parse(from: "[streaming]\nprotocol = \"unknown\"").streamingProtocol, .oxrsys)
        for transport in StreamingTransportSetting.allCases {
            let original = """
            [general]
            protocol = "foreign"
            [streaming]
            protocol = "link_emulation"
            transport = "\(transport.rawValue)"
            wifi_peer_to_peer = true
            """
            var parsed = OXRSysServerConfig.parse(from: original)
            XCTAssertEqual(parsed.streamingProtocol, .linkEmulation)
            XCTAssertEqual(parsed.transport, transport)
            let merged = parsed.merged(into: original)
            XCTAssertTrue(merged.contains("protocol = \"foreign\""))
            XCTAssertEqual(OXRSysServerConfig.parse(from: merged), parsed)
            parsed.streamingProtocol = .oxrsys
            let restored = OXRSysServerConfig.parse(from: parsed.merged(into: merged))
            XCTAssertEqual(restored.streamingProtocol, .oxrsys)
            XCTAssertEqual(restored.transport, transport)
            XCTAssertTrue(restored.wifiPeerToPeer)
        }
    }

    func testServerConfigMediumPlusFoveationRoundTrip() throws {
        let original = """
        [streaming]
        foveated_encoding_preset = "medium_plus"
        """
        let parsed = OXRSysServerConfig.parse(from: original)
        try expect(parsed.foveatedEncodingPreset == .mediumPlus, "Expected medium_plus FFE parse, not off")

        let merged = parsed.merged(into: original)
        try expect(merged.contains("foveated_encoding_preset = \"medium_plus\""), "Expected medium_plus FFE serialization")
        try expect(!merged.contains("foveated_encoding_preset = \"off\""), "Expected medium_plus not to be saved as off")

        let reparsed = OXRSysServerConfig.parse(from: merged)
        try expect(reparsed.foveatedEncodingPreset == .mediumPlus, "Expected medium_plus FFE after save and reload")
    }

    func testServerConfigDefaultSerialization() throws {
        let merged = OXRSysServerConfig().merged(into: """
        [general]
        runtime_enabled = false

        [streaming]
        bitrate_mbps = 85
        # Rendering FOV in degrees (symmetric). Must match Quest client's kMacHalfFov.
        fov_degrees = 120
        transport = "usb_adb"

        [logging]
        file_logging = false
        quest_logcat = true
        """)

        try expect(merged.contains("runtime_enabled = true"), "Expected default runtime serialization")
        try expect(merged.contains("bitrate_mbps = 50"), "Expected default bitrate serialization")
        try expect(merged.contains("transport = \"wifi\""), "Expected default transport serialization")
        try expect(merged.contains("refresh_rate_hz = 72"), "Expected default refresh serialization")
        try expect(merged.contains("video_codec = \"h265\""), "Expected default codec serialization")
        try expect(!merged.contains("fov_degrees"), "Expected simulator FOV to stay out of Home config")
        try expect(!merged.contains("Rendering FOV"), "Expected legacy simulator FOV comment removal")
        try expect(merged.contains("foveated_encoding_preset = \"off\""), "Expected default FFE serialization")
        try expect(merged.contains("client_foveation_preset = \"auto\""), "Expected default client foveation serialization")
        try expect(merged.contains("client_upscaling = false"), "Expected default upscaling serialization")
        try expect(merged.contains("client_reprojection = \"pose\""), "Expected default reprojection serialization")
        try expect(merged.contains("abr_mode = \"bitrate\""), "Expected default ABR serialization")
        try expect(merged.contains("dynamic_resolution_min_scale = 0.50"), "Expected default dynamic resolution serialization")
        try expect(merged.contains("passthrough_enabled = true"), "Expected default passthrough serialization")
        try expect(merged.contains("app_alpha_blend_passthrough = true"), "Expected default app alpha blend serialization")
        try expect(merged.contains("occlusion_mode = \"off\""), "Expected default occlusion serialization")
        try expect(merged.contains("headset_audio = false"), "Expected default audio serialization")
        try expect(merged.contains("enabled = false"), "Expected default spatial serialization")
        try expect(merged.contains("file_logging = true"), "Expected default file logging serialization")
        try expect(merged.contains("quest_logcat = false"), "Expected default quest logcat serialization")
    }

    func testRuntimeActivityParsing() throws {
        let status = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "usb_adb",
          "device_type": "quest",
          "client_name": "Quest",
          "application_name": "Unity",
          "process_id": 42,
          "updated_at_unix_ms": 1800000000000
        }
        """.utf8))

        try expect(status?.state == .streaming, "Expected streaming state")
        try expect(status?.transport == .usbAdb, "Expected USB ADB transport")
        try expect(status?.deviceType == .quest, "Expected Quest device type")
        try expect(status?.stateDisplayName == "Streaming (USB)", "Expected USB display state")
        try expect(status?.deviceDisplayName == "Quest", "Expected Quest display name")
        try expect(status?.applicationName == "Unity", "Expected application name")
        try expect(status?.streamingStats == nil, "Expected legacy runtime status to omit stats")

        let statusWithStats = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "simulator",
          "client_name": "OXRSys Simulator",
          "application_name": "Godot",
          "process_id": 43,
          "updated_at_unix_ms": 1800000001000,
          "streaming_stats": {
            "sample_unix_ms": 1800000001000,
            "refresh_rate_hz": 90,
            "current_bitrate_mbps": 42,
            "max_bitrate_mbps": 50,
            "configured_bitrate_mbps": 80,
            "render_width": 3664,
            "render_height": 1920,
            "encoded_width": 2752,
            "encoded_height": 1440,
            "video_codec": "h264",
            "encoder_preset": "quality",
            "foveated_encoding_preset": "medium",
            "foveated_encoding_requested_preset": "medium",
            "foveated_encoding_status": "active",
            "foveated_encoding_active": true,
            "client_foveation_preset": "high",
            "client_upscaling": true,
            "client_reprojection_mode": "pose_warp",
            "abr_mode": "full",
            "abr_state": "constrained",
            "abr_profile": "smooth",
            "resolution_scale": 0.68,
            "dynamic_resolution_min_scale": 0.50,
            "stream_reconfigure": true,
            "stream_config_sequence": 7,
            "passthrough_enabled": true,
            "passthrough_supported": false,
            "passthrough_ready": false,
            "occlusion_mode": "scene_mesh",
            "spatial_enabled": true,
            "headset_audio": false,
            "latency_ms": {
              "server_pipeline": 12.5,
              "client_pipeline": 18.25,
              "client_receive_to_submit": 1.5,
              "client_decode": 6.75,
              "client_compositor": 11.0,
              "prediction_horizon": 30.75,
              "displayed_frame_age": 24.5
            },
            "encode_ms": {
              "queue_avg": 0.5,
              "queue_p95": 1.25,
              "gpu_avg": 2.0,
              "gpu_p95": 3.5,
              "submit_avg": 0.1,
              "submit_p95": 0.2,
              "callback_avg": 4.0,
              "callback_p95": 5.5,
              "total_avg": 8.0,
              "total_p95": 9.5
            },
            "counters": {
              "encoded_frames_total": 120,
              "encoder_dropped_frames_total": 2,
              "replaced_frames_delta": 3,
              "keyframe_requests_delta": 1,
              "pending_depth_max": 1,
              "reprojected_frames_delta": 5,
              "stale_frame_reuses_delta": 6,
              "render_pose_fallbacks_delta": 2
            }
          }
        }
        """.utf8))

        let stats = statusWithStats?.streamingStats
        try expect(stats?.refreshRateHz == 90, "Expected runtime stats refresh rate")
        try expect(stats?.currentBitrateMbps == 42, "Expected runtime stats bitrate")
        try expect(stats?.maxBitrateMbps == 50, "Expected runtime stats effective max bitrate")
        try expect(stats?.configuredBitrateMbps == 80, "Expected runtime stats configured bitrate")
        try expect(stats?.encodedWidth == 2752, "Expected runtime stats encoded width")
        try expect(stats?.videoCodec == "h264", "Expected runtime stats codec")
        try expect(stats?.encoderPreset == "quality", "Expected runtime stats encoder preset")
        try expect(stats?.foveatedEncodingPreset == "medium", "Expected runtime stats FFE preset")
        try expect(stats?.foveatedEncodingRequestedPreset == "medium", "Expected runtime stats requested FFE preset")
        try expect(stats?.foveatedEncodingStatus == "active", "Expected runtime stats FFE status")
        try expect(stats?.foveatedEncodingActive == true, "Expected runtime stats FFE active flag")
        try expect(stats?.clientFoveationPreset == "high", "Expected runtime stats FFR preset")
        try expect(stats?.clientUpscaling == true, "Expected runtime stats upscaling")
        try expect(stats?.clientReprojectionMode == "pose_warp", "Expected runtime stats reprojection")
        try expect(stats?.abrState == "constrained", "Expected runtime stats ABR state")
        try expect(stats?.abrProfile == "smooth", "Expected runtime stats ABR profile")
        try expect(stats?.resolutionScale == 0.68, "Expected runtime stats resolution scale")
        try expect(stats?.dynamicResolutionMinScale == 0.50, "Expected runtime stats dynamic min scale")
        try expect(stats?.streamReconfigure == true, "Expected runtime stats stream reconfigure")
        try expect(stats?.streamConfigSequence == 7, "Expected runtime stats stream config sequence")
        try expect(stats?.passthroughEnabled == true, "Expected runtime stats passthrough flag")
        try expect(stats?.passthroughSupported == false, "Expected runtime stats passthrough support")
        try expect(stats?.passthroughReady == false, "Expected runtime stats passthrough readiness")
        try expect(stats?.occlusionMode == "scene_mesh", "Expected runtime stats occlusion mode")
        try expect(stats?.spatialEnabled == true, "Expected runtime stats spatial flag")
        try expect(stats?.headsetAudio == false, "Expected runtime stats audio")
        try expect(stats?.latency.serverPipelineMs == 12.5, "Expected server latency parse")
        try expect(stats?.latency.predictionHorizonMs == 30.75, "Expected prediction horizon parse")
        try expect(stats?.latency.displayedFrameAgeMs == 24.5, "Expected displayed frame age parse")
        try expect(stats?.encode.totalP95Ms == 9.5, "Expected encode p95 parse")
        try expect(stats?.counters.encodedFramesTotal == 120, "Expected encoded frame counter parse")
        try expect(stats?.counters.keyframeRequestsDelta == 1, "Expected keyframe counter parse")
        try expect(stats?.counters.reprojectedFramesDelta == 5, "Expected reprojection counter parse")
        try expect(stats?.counters.staleFrameReusesDelta == 6, "Expected stale reuse counter parse")
    }

    func testMacWifiParsing() throws {
        let device = MacWifiBridge.wifiDevice(from: """
        Hardware Port: Ethernet
        Device: en3

        Hardware Port: Wi-Fi
        Device: en0
        Ethernet Address: aa:bb:cc:dd:ee:ff
        """)
        try expect(device == "en0", "Expected WiFi device parsing")
        try expect(MacWifiBridge.parsePowerOutput("Wi-Fi Power (en0): On") == true, "Expected WiFi on parsing")
        try expect(MacWifiBridge.parsePowerOutput("Wi-Fi Power (en0): Off") == false, "Expected WiFi off parsing")
    }

    func testUsbNetworkTransportSelection() throws {
        let parsed = OXRSysServerConfig.parse(from: """
        [streaming]
        transport = "usb_ncm"
        """)
        try expect(parsed.transport == .usbNcm, "Expected USB network transport parse")
        try expect(
            parsed.merged(into: OXRSysServerConfig.defaultText).contains("transport = \"usb_ncm\""),
            "Expected USB network transport serialization"
        )
        try expect(HomePrimaryTransport.usbNetwork.configTransport == .usbNcm, "Expected USB network config mapping")

        let activity = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "usb_ncm",
          "device_type": "quest",
          "client_name": "Quest"
        }
        """.utf8))
        try expect(activity?.transport == .usbNcm, "Expected USB network activity transport")
        try expect(activity?.stateDisplayName == "Streaming (USB Network)", "Expected USB network display state")
    }

    func testAvpUsbSelectionPreservesPeerToPeerOptIn() throws {
        try expect(
            OXRSysServerConfig.defaultText.contains("wifi_peer_to_peer = false"),
            "Expected default TOML template to include wifi_peer_to_peer = false"
        )
        let defaultParsed = OXRSysServerConfig.parse(from: OXRSysServerConfig.defaultText)
        try expect(!defaultParsed.wifiPeerToPeer, "Expected wifi_peer_to_peer to default to false")

        let original = """
        [streaming]
        transport = "wifi"
        wifi_peer_to_peer = true
        """
        var config = OXRSysServerConfig.parse(from: original)
        try expect(config.wifiPeerToPeer, "Expected wifi_peer_to_peer = true to parse")
        config.transport = HomePrimaryTransport.avpUsb.configTransport

        let updated = config.merged(into: original)
        let reparsed = OXRSysServerConfig.parse(from: updated)
        try expect(reparsed.transport == .wifi, "Expected AVP USB to use Wi-Fi transport")
        try expect(reparsed.wifiPeerToPeer, "Expected wifi_peer_to_peer = true to round-trip")
        try expect(updated.contains("wifi_peer_to_peer = true"), "Expected the peer-to-peer setting to survive the save")

        config.wifiPeerToPeer = false
        let disabled = config.merged(into: updated)
        try expect(disabled.contains("wifi_peer_to_peer = false"), "Expected disabling wifi_peer_to_peer to serialize false")
        try expect(!OXRSysServerConfig.parse(from: disabled).wifiPeerToPeer, "Expected disabled wifi_peer_to_peer to round-trip")

        let generatedFromEmpty = OXRSysServerConfig().merged(into: "")
        try expect(generatedFromEmpty.contains("wifi_peer_to_peer = false"), "Expected fresh merged config to include wifi_peer_to_peer = false")
    }

    func testRuntimePeerToPeerLinkParsingAndDisplayState() throws {
        let awdlStreaming = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "vision_pro",
          "client_name": "Vision Pro",
          "peer_to_peer_link": "connected:awdl0"
        }
        """.utf8))
        try expect(awdlStreaming?.peerToPeerLink == "connected:awdl0", "Expected peer_to_peer_link to parse")
        try expect(awdlStreaming?.peerToPeerInterfaceName == "awdl0", "Expected connected AWDL interface name")
        try expect(awdlStreaming?.isPeerToPeerConnected == true, "Expected connected peer-to-peer link to be active")
        try expect(awdlStreaming?.stateDisplayName == "Streaming (WiFi · AWDL)", "Expected active AWDL link in WiFi state display")

        let advertising = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "vision_pro",
          "client_name": "Vision Pro",
          "peer_to_peer_link": "advertising"
        }
        """.utf8))
        try expect(advertising?.peerToPeerLink == "advertising", "Expected advertising state to parse")
        try expect(advertising?.isPeerToPeerConnected == false, "Expected advertising not to count as connected")
        try expect(advertising?.stateDisplayName == "Streaming (WiFi)", "Expected advertising not to alter WiFi display state")

        let off = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "quest",
          "client_name": "Quest 3",
          "peer_to_peer_link": "off"
        }
        """.utf8))
        try expect(off?.peerToPeerLink == "off", "Expected off state to parse")
        try expect(off?.isPeerToPeerConnected == false, "Expected off not to count as connected")
        try expect(off?.stateDisplayName == "Streaming (WiFi)", "Expected off not to alter WiFi display state")

        let omitted = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "quest",
          "client_name": "Quest 3"
        }
        """.utf8))
        try expect(omitted?.peerToPeerLink == nil, "Expected absent peer_to_peer_link to parse as nil")
        try expect(omitted?.stateDisplayName == "Streaming (WiFi)", "Expected omitted peer_to_peer_link to keep WiFi display state")

        let usbActivity = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "usb_adb",
          "device_type": "quest",
          "client_name": "Quest 3",
          "peer_to_peer_link": "connected:awdl0"
        }
        """.utf8))
        try expect(usbActivity?.stateDisplayName == "Streaming (USB)", "Expected non-WiFi transport display to stay unchanged")

        let idleActivity = HomeRuntimeActivity.parse(Data("""
        {
          "state": "idle",
          "peer_to_peer_link": "connected:awdl0"
        }
        """.utf8))
        try expect(idleActivity?.stateDisplayName == "Idle", "Expected idle state display to stay Idle")
    }

    func testAvpUsbConnectionPhase() throws {
        let reachable = AVPUSBLinkStatus(
            isReachable: true,
            hostAddress: "169.254.34.86",
            interfaceName: "en17",
            message: "reachable"
        )
        let unreachable = AVPUSBLinkStatus.disconnected("169.254.34.86", message: "unreachable")
        let streaming = HomeRuntimeActivity(state: .streaming, deviceType: .visionPro)

        try expect(
            AVPUSBStatus.resolve(isTesting: false, linkStatus: reachable, runtimeActivity: .idle).linkPhase
                == .linkReachable,
            "Expected a successful ping to be only 'USB link reachable'"
        )
        try expect(
            AVPUSBConnectionPhase.linkReachable.pillTitle == "USB link reachable"
                && AVPUSBStatus.resolve(isTesting: false, linkStatus: reachable, runtimeActivity: .idle)
                    .isVisionProStreaming == false,
            "Expected a reachable link alone not to count as Vision Pro streaming"
        )
        try expect(
            AVPUSBStatus.resolve(isTesting: false, linkStatus: unreachable, runtimeActivity: .idle).linkPhase
                == .linkUnreachable,
            "Expected a failed ping to be 'USB link unreachable'"
        )
        try expect(
            AVPUSBConnectionPhase.linkUnreachable.pillTitle == "USB link unreachable",
            "Expected 'USB link unreachable' title"
        )
        try expect(
            AVPUSBStatus.resolve(isTesting: true, linkStatus: unreachable, runtimeActivity: .idle).linkPhase
                == .testing,
            "Expected an active test to show Testing"
        )

        // Vision Pro streaming is shown separately from USB link health.
        let streamingWithCable = AVPUSBStatus.resolve(isTesting: false, linkStatus: reachable, runtimeActivity: streaming)
        try expect(
            streamingWithCable.isVisionProStreaming && streamingWithCable.linkPhase == .linkReachable,
            "Expected Vision Pro streaming shown alongside USB link reachable"
        )

        // Streaming over Wi-Fi with the cable unplugged shows both 'Vision Pro streaming' and 'USB link unreachable'.
        let wifiStreaming = HomeRuntimeActivity(state: .streaming, transport: .wifi, deviceType: .visionPro)
        let unplugged = AVPUSBStatus.resolve(isTesting: false, linkStatus: unreachable, runtimeActivity: wifiStreaming)
        try expect(unplugged.isVisionProStreaming, "Expected Vision Pro streaming over Wi-Fi to be reported")
        try expect(unplugged.streamingPillTitle == "Vision Pro streaming", "Expected 'Vision Pro streaming' title")
        try expect(unplugged.linkPhase == .linkUnreachable, "Expected 'USB link unreachable' to be reported separately")
        try expect(unplugged.linkPhase.pillTitle == "USB link unreachable", "Expected 'USB link unreachable' title")
        try expect(
            AVPUSBStatus.visionProStreamingPillTitle == "Vision Pro streaming",
            "Expected 'Vision Pro streaming' title"
        )

        // Only show 'Vision Pro streaming' when the runtime identifies the device as a Vision Pro.
        let questStreaming = HomeRuntimeActivity(state: .streaming, deviceType: .quest)
        let quest = AVPUSBStatus.resolve(isTesting: false, linkStatus: reachable, runtimeActivity: questStreaming)
        try expect(!quest.isVisionProStreaming, "Expected a Quest session not to count as Vision Pro streaming")
        try expect(quest.streamingPillTitle == nil, "Expected no streaming pill for a Quest session")
        try expect(quest.linkPhase == .linkReachable, "Expected Quest streaming not to affect USB link health")
        let unknownDevice = AVPUSBStatus.resolve(
            isTesting: false,
            linkStatus: reachable,
            runtimeActivity: HomeRuntimeActivity(state: .streaming, deviceType: .unknown)
        )
        try expect(!unknownDevice.isVisionProStreaming, "Expected an unknown device not to count as Vision Pro streaming")
        let noDeviceType = AVPUSBStatus.resolve(
            isTesting: false,
            linkStatus: reachable,
            runtimeActivity: HomeRuntimeActivity(state: .streaming)
        )
        try expect(!noDeviceType.isVisionProStreaming, "Expected a missing device type not to count as Vision Pro streaming")
        let idleStatus = AVPUSBStatus.resolve(isTesting: false, linkStatus: unreachable, runtimeActivity: .idle)
        try expect(!idleStatus.isVisionProStreaming && idleStatus.streamingPillTitle == nil, "Expected no streaming pill when idle")
    }

    func testAvpUsbNetworkStatusParsing() throws {
        let route = """
        route to: 169.254.34.86
        destination: 169.254.0.0
        interface: en17
        """
        try expect(
            AVPUSBEthernetLink.interfaceName(fromRoute: route) == "en17",
            "Expected route interface parsing"
        )

        let hardwarePorts = """
        Hardware Port: Wi-Fi
        Device: en0
        Ethernet Address: aa:bb:cc:dd:ee:ff

        Hardware Port: Vision Pro
        Device: en17
        Ethernet Address: 12:f9:c3:45:1c:9d
        """
        let hardwarePort = AVPUSBEthernetLink.hardwarePortName(for: "en17", in: hardwarePorts)
        try expect(hardwarePort == "Vision Pro", "Expected Vision Pro USB Ethernet interface lookup")
        try expect(
            AVPUSBEthernetLink.isUsbEthernetPort(hardwarePort ?? ""),
            "Expected Vision Pro interface to be identified as USB Ethernet"
        )
        try expect(
            !AVPUSBEthernetLink.isUsbEthernetPort("Wi-Fi"),
            "Expected Wi-Fi not to be identified as USB Ethernet"
        )

        try expect(
            AVPUSBEthernetLink.hardwarePortName(for: "en99", in: hardwarePorts) == nil,
            "Expected unknown device to have no hardware port"
        )
        try expect(
            AVPUSBEthernetLink.hardwarePortName(for: "lo0", in: hardwarePorts) == nil,
            "Expected loopback to be missing from the hardware port inventory"
        )
        try expect(
            AVPUSBEthernetLink.interfaceName(
                fromRoute: "route to: 169.254.34.86\ndestination: 169.254.0.0"
            ) == nil,
            "Expected missing interface line to yield nil"
        )
        try expect(
            AVPUSBEthernetLink.isUsbEthernetPort("USB 10/100/1000 LAN"),
            "Expected generic USB LAN adapter to be identified as USB Ethernet"
        )
    }

    func testUsbNetworkMacConfigurationParsing() throws {
        let serviceOrder = """
        An asterisk (*) denotes that a network service is disabled.
        (1) Wi-Fi
        (Hardware Port: Wi-Fi, Device: en0)

        (2) Quest 3
        (Hardware Port: Quest 3, Device: en16)

        (*) Old Quest
        (Hardware Port: Old Quest, Device: en9)
        """
        try expect(
            QuestUsbNetworkLink.serviceName(forDevice: "en16", serviceOrder: serviceOrder) == "Quest 3",
            "Expected service lookup by device"
        )
        try expect(
            QuestUsbNetworkLink.serviceName(forDevice: "en9", serviceOrder: serviceOrder) == "Old Quest",
            "Expected disabled service lookup"
        )
        try expect(
            QuestUsbNetworkLink.serviceName(forDevice: "en1", serviceOrder: serviceOrder) == nil,
            "Expected missing service"
        )
        try expect(
            QuestUsbNetworkLink.serviceName(forDevice: "en1", serviceOrder: "(1) Thunderbolt\n(Hardware Port: Thunderbolt Bridge, Device: en10)") == nil,
            "Expected device prefix not to match"
        )

        try expect(
            QuestUsbNetworkLink.hardwarePort(forDevice: "en16", hardwarePorts: """
            Hardware Port: Wi-Fi
            Device: en0
            Ethernet Address: aa:bb:cc:dd:ee:ff

            Hardware Port: Quest 3
            Device: en16
            Ethernet Address: 32:8f:01:44:3f:4a
            """) == "Quest 3",
            "Expected hardware port lookup"
        )

        let configured = """
        Manual Configuration
        IP address: 192.168.42.1
        Subnet mask: 255.255.255.0
        Router: (null)
        """
        try expect(QuestUsbNetworkLink.serviceInfoIsConfigured(configured), "Expected configured service")
        try expect(
            !QuestUsbNetworkLink.serviceInfoIsConfigured(configured.replacingOccurrences(of: "(null)", with: "192.168.42.254")),
            "Expected a router to need reconfiguration"
        )
        try expect(
            !QuestUsbNetworkLink.serviceInfoIsConfigured("DHCP Configuration\nIP address: 169.254.10.2\nRouter: (null)"),
            "Expected DHCP service to need reconfiguration"
        )

        let ifconfig = """
        en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
        \tinet 192.168.1.138 netmask 0xffffff00 broadcast 192.168.1.255
        en16: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
        \tinet 192.168.42.1 netmask 0xffffff00 broadcast 192.168.42.255
        """
        try expect(
            QuestUsbNetworkLink.interfaceUsingSubnet(ifconfig: ifconfig, except: "en16") == nil,
            "Expected the link interface itself to be allowed"
        )
        try expect(
            QuestUsbNetworkLink.interfaceUsingSubnet(ifconfig: ifconfig, except: "en17") == "en16",
            "Expected another interface in the subnet to be reported"
        )
    }

    func testUsbNetworkQuestConfigurationParsing() throws {
        try expect(QuestUsbNetworkLink.questStaticConfigurationApplied("""
        Ethernet IP configuration generated as:
        usb0:
        IP assignment: STATIC
        Static configuration: IP address 192.168.42.2/24 Gateway  DNS servers: [ ] Domains
        Proxy settings: NONE

        Above configuration has been written to file.
        """), "Expected applied static configuration")
        try expect(
            !QuestUsbNetworkLink.questStaticConfigurationApplied("cmd: Can't find service: ethernet"),
            "Expected missing ethernet service to fail"
        )
        try expect(
            !QuestUsbNetworkLink.questStaticConfigurationApplied("IP assignment: STATIC\nStatic configuration: IP address 10.86.13.37/29"),
            "Expected a different static address to fail"
        )
        try expect(QuestUsbNetworkLink.questPingSucceeded("""
        PING 192.168.42.1 (192.168.42.1) from 192.168.42.2 usb0: 56(84) bytes of data.
        64 bytes from 192.168.42.1: icmp_seq=1 ttl=64 time=0.548 ms

        --- 192.168.42.1 ping statistics ---
        1 packets transmitted, 1 received, 0% packet loss, time 0ms
        """), "Expected a ping reply to succeed")
        try expect(
            !QuestUsbNetworkLink.questPingSucceeded("1 packets transmitted, 0 received, 100% packet loss, time 0ms"),
            "Expected a lost ping to fail"
        )
    }

    func testAdbStatusDisplay() throws {
        try expect(!HomeAdbStatus.missing.isAvailable, "Expected missing ADB to be unavailable")
        try expect(
            HomeAdbStatus.available(at: "/opt/homebrew/bin/adb").isAvailable,
            "Expected detected ADB to be available"
        )
        let adbNotFound = QuestUsbBridgeError.adbNotFound.errorDescription ?? ""
        for message in [HomeAdbStatus.missing.message, HomeAdbStatus.nativeUsb.message, HomeAdbInstallGuidance.message, adbNotFound] {
            try expect(
                message.contains("USB Net") && message.contains("USB reverse") &&
                    message.contains("ADB server") && message.contains("adb"),
                "Expected native USB ADB to cover USB Net and USB reverse to need an ADB server or adb"
            )
        }
        try expect(
            !adbNotFound.contains("optional") && !adbNotFound.contains("No native USB ADB headset") &&
                !HomeAdbStatus.missing.message.contains("fallback"),
            "Expected adb not to be offered as an optional fallback for USB reverse"
        )
        try expect(
            HomeAdbInstallGuidance.message.contains("brew install --cask android-platform-tools") &&
                HomeAdbInstallGuidance.homebrewURL.absoluteString.hasSuffix("/cask/android-platform-tools"),
            "Expected the Homebrew guidance to install adb"
        )
    }

    func testRetryBackoffDoublesToCapAndResets() throws {
        var backoff = HomeRetryBackoff(initialDelay: 2, maxDelay: 30)
        let start = Date(timeIntervalSince1970: 1_000)
        try expect(backoff.canAttempt(at: start), "Expected a fresh backoff to allow an attempt")

        let delays = (0..<6).map { _ in backoff.recordFailure(at: start) }
        try expect(delays == [2, 4, 8, 16, 30, 30], "Expected doubling delays capped at 30 s, got \(delays)")
        try expect(!backoff.canAttempt(at: start.addingTimeInterval(29)), "Expected the capped delay to block retries")
        try expect(backoff.remainingDelaySeconds(at: start) == 30, "Expected full 30 s remaining right after failure")
        try expect(backoff.remainingDelaySeconds(at: start.addingTimeInterval(24.2)) == 6, "Expected fractional remaining seconds to round up")
        try expect(backoff.remainingDelaySeconds(at: start.addingTimeInterval(29.8)) == 1, "Expected sub-second remaining delay to report 1 s")
        try expect(backoff.canAttempt(at: start.addingTimeInterval(30)), "Expected a retry once the delay elapsed")
        try expect(backoff.remainingDelaySeconds(at: start.addingTimeInterval(30)) == nil, "Expected nil remaining seconds once ready")

        backoff.reset()
        try expect(backoff.canAttempt(at: start), "Expected reset to allow an immediate attempt")
        try expect(backoff.remainingDelaySeconds(at: start) == nil, "Expected nil remaining seconds after reset")
        try expect(backoff.recordFailure(at: start) == 2, "Expected reset to restart from the initial delay")
    }

    func testUsbReverseAutoRestoreDecision() throws {
        let quest = QuestUsbDevice(serial: "Q1", state: "device", details: "")
        let unauthorized = QuestUsbDevice(serial: "Q2", state: "unauthorized", details: "")
        let partialPorts: Set<Int> = [9944]
        let allPorts = Set(QuestUsbBridge.reversePorts)

        func decide(
            transport: StreamingTransportSetting = .usbAdb,
            selection: HomePrimaryTransport = .usbAdb,
            selected: String? = "Q1",
            devices: [QuestUsbDevice] = [quest, unauthorized],
            ports: Set<Int> = partialPorts,
            readFailed: Bool = false
        ) -> Bool {
            HomeUsbAutoSetup.shouldRestoreReverse(
                persistedTransport: transport,
                selectedTransport: selection,
                selectedSerial: selected,
                devices: devices,
                reversePorts: ports,
                reverseReadFailed: readFailed
            )
        }

        try expect(decide(), "Expected usb_adb to restore missing ports for the selected device")
        try expect(decide(ports: []), "Expected usb_adb to restore after an ADB server restart cleared every port")
        try expect(!decide(ports: allPorts), "Expected no restore when every port is mapped")
        try expect(!decide(readFailed: true), "Expected no restore when mappings could not be read")
        try expect(!decide(selected: nil), "Expected no restore without a selected device")
        try expect(!decide(selected: "Q2"), "Expected no restore for an unauthorized device")
        try expect(!decide(devices: [unauthorized]), "Expected no restore once the selected device is gone")
        try expect(!decide(selection: .wifi), "Expected no restore while WiFi is selected")
        try expect(!decide(transport: .wifi), "Expected no restore for a persisted WiFi transport")
        try expect(!decide(transport: .usbNcm), "Expected no restore for a persisted USB network transport")
    }

    func testUsbNetworkAutoRestoreDecision() throws {
        let quest = QuestUsbDevice(serial: "Q1", state: "device", details: "")
        let defaultMode = QuestUsbNetworkStatus(
            interfaceName: nil,
            isReady: false,
            message: "USB network is not set up.",
            isHeadsetInDefaultUsbMode: true
        )

        func decide(
            transport: StreamingTransportSetting = .usbNcm,
            selection: HomePrimaryTransport = .usbNetwork,
            status: QuestUsbNetworkStatus = defaultMode,
            selected: String? = "Q1",
            devices: [QuestUsbDevice] = [quest]
        ) -> Bool {
            HomeUsbAutoSetup.shouldRestoreUsbNetwork(
                persistedTransport: transport,
                selectedTransport: selection,
                status: status,
                selectedSerial: selected,
                devices: devices
            )
        }

        try expect(decide(), "Expected a replugged headset in default USB mode to be restored")
        try expect(!decide(transport: .usbAdb), "Expected no restore unless usb_ncm is persisted")
        try expect(!decide(selection: .usbAdb), "Expected no restore while another transport is selected")
        try expect(!decide(selected: nil), "Expected no restore without a selected device")
        try expect(!decide(devices: []), "Expected no restore before ADB sees the headset")
        try expect(
            !decide(devices: [QuestUsbDevice(serial: "Q1", state: "unauthorized", details: "")]),
            "Expected no restore for an unauthorized headset"
        )
        try expect(!decide(status: .unknown), "Expected no restore when no headset is in default USB mode")
        var accessoryBlocked = defaultMode
        accessoryBlocked.isHeadsetInDefaultUsbMode = false
        try expect(!decide(status: accessoryBlocked), "Expected no restore while macOS is blocking the accessory")
        var ready = defaultMode
        ready.isReady = true
        try expect(!decide(status: ready), "Expected no restore when the USB network is ready")
    }

    func testMacNetworkAddressClassification() throws {
        let addresses = MacNetworkAddresses.addresses(
            from: [
                (interfaceName: "utun3", address: "10.8.0.2"),
                (interfaceName: "en7", address: "192.168.42.1"),
                (interfaceName: "en5", address: "10.0.0.20"),
                (interfaceName: "en0", address: "192.168.1.20"),
                (interfaceName: "en8", address: "169.254.10.4"),
                (interfaceName: "bridge100", address: "192.168.64.1"),
            ],
            wifiInterface: "en0"
        )
        try expect(
            addresses.map(\.address) == ["192.168.1.20", "10.0.0.20", "192.168.42.1", "10.8.0.2", "192.168.64.1"],
            "Expected link-local addresses dropped and Wi-Fi listed first, got \(addresses.map(\.address))"
        )
        try expect(
            addresses.map(\.kind) == [.wifi, .ethernet, .usbNetwork, .vpn, .other],
            "Expected Wi-Fi, Ethernet, USB Net, VPN, and other labels"
        )
        try expect(
            MacNetworkAddresses.kind(interfaceName: "en0", address: "192.168.1.20", wifiInterface: nil) == .ethernet,
            "Expected an unknown Wi-Fi interface to fall back to Ethernet"
        )
    }

    func testRuntimeConnectionDiagnosticsParsing() throws {
        let status = HomeRuntimeActivity.parse(Data("""
        {
          "state": "idle",
          "application_name": "Unity",
          "process_id": 42,
          "waiting_for_client": true,
          "last_refused_client": "Quest 3 (192.168.1.31)",
          "last_disconnect_reason": "video stalled",
          "last_error": "",
          "local_network_error": "No route to host"
        }
        """.utf8))
        try expect(status?.waitingForClient == true, "Expected waiting_for_client parse")
        try expect(status?.lastRefusedClient == "Quest 3 (192.168.1.31)", "Expected last_refused_client parse")
        try expect(status?.lastDisconnectReason == "video stalled", "Expected last_disconnect_reason parse")
        try expect(status?.lastError == nil, "Expected an empty last_error to be absent")
        try expect(status?.localNetworkError == "No route to host", "Expected local_network_error parse")

        let legacy = HomeRuntimeActivity.parse(Data("""
        {"state": "idle", "application_name": "Unity", "process_id": 42}
        """.utf8))
        try expect(legacy?.waitingForClient == false, "Expected older runtimes not to report waiting")
        try expect(
            legacy?.lastRefusedClient == nil && legacy?.lastDisconnectReason == nil &&
                legacy?.lastError == nil && legacy?.localNetworkError == nil,
            "Expected older runtimes to omit diagnostics"
        )
        try expect(legacy?.guidance(hasLaunchedApp: false) == nil, "Expected no guidance for an older runtime with an app")
    }

    func testRuntimeGuidanceMessages() throws {
        try expect(
            HomeRuntimeActivity.idle.guidance(hasLaunchedApp: false) ==
                HomeRuntimeGuidance(severity: .info, message: "No OpenXR app is running. Start one to stream."),
            "Expected idle guidance to ask for an OpenXR app"
        )
        try expect(
            HomeRuntimeActivity.idle.guidance(hasLaunchedApp: true) == nil,
            "Expected no app guidance while a Home-launched app is starting"
        )

        var waiting = HomeRuntimeActivity(applicationName: "Unity", waitingForClient: true)
        try expect(
            waiting.guidance(hasLaunchedApp: false) ==
                HomeRuntimeGuidance(severity: .info, message: "Waiting for headset. Open OXRSys on the headset."),
            "Expected waiting guidance"
        )
        waiting.lastDisconnectReason = "video stalled"
        try expect(
            waiting.guidance(hasLaunchedApp: false)?.message ==
                "Headset disconnected: video stalled. Waiting for headset. Open OXRSys on the headset.",
            "Expected the disconnect reason with waiting guidance"
        )
        waiting.lastError = "Encoder failed"
        try expect(
            waiting.guidance(hasLaunchedApp: false) ==
                HomeRuntimeGuidance(severity: .error, message: "Runtime error: Encoder failed"),
            "Expected the runtime error to outrank waiting"
        )
        waiting.localNetworkError = "No route to host"
        try expect(
            waiting.guidance(hasLaunchedApp: false) == HomeRuntimeGuidance(
                severity: .error,
                message: "macOS blocked local network access for Unity. Allow it in System Settings › Privacy & Security › Local Network."
            ),
            "Expected the local network error to outrank other guidance"
        )

        var streaming = HomeRuntimeActivity(state: .streaming, applicationName: "Unity", lastError: "old error")
        try expect(streaming.guidance(hasLaunchedApp: false) == nil, "Expected no guidance while streaming")
        streaming.lastRefusedClient = "Quest Pro"
        try expect(
            streaming.guidance(hasLaunchedApp: false) == HomeRuntimeGuidance(
                severity: .warning,
                message: "Refused Quest Pro: already streaming to another headset."
            ),
            "Expected refused-client guidance while streaming"
        )
    }

    func testUsbReverseRefreshMessage() throws {
        try expect(
            HomeAppModel.usbReverseRefreshMessage(
                selectedSerial: "Q1",
                reversePorts: Set(QuestUsbBridge.reversePorts),
                usableDeviceCount: 1
            ) == "USB reverse active for Q1 on ports 9944, 9945, 9946, 9948.",
            "Expected a fully mapped device to report active reverse"
        )
        try expect(
            HomeAppModel.usbReverseRefreshMessage(selectedSerial: "Q1", reversePorts: [9944], usableDeviceCount: 1) ==
                "Ready to configure USB ADB reverse for 1 authorized device. Active reverse ports: 9944.",
            "Expected partial mappings to ask for configuration"
        )
        try expect(
            HomeAppModel.usbReverseRefreshMessage(selectedSerial: nil, reversePorts: [], usableDeviceCount: 2) ==
                "Ready to configure USB ADB reverse for 2 authorized devices.",
            "Expected unmapped devices to ask for configuration"
        )
    }

    func testDeveloperModePreferencePersistence() throws {
        let suiteName = "oxrsys-home-preferences-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw HomeLauncherTestFailure(description: "Expected isolated user defaults")
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }
        defaults.removePersistentDomain(forName: suiteName)

        let preferences = HomePreferences(defaults: defaults)
        try expect(!preferences.developerModeEnabled, "Expected developer mode to default off")

        preferences.developerModeEnabled = true
        try expect(defaults.bool(forKey: HomePreferences.developerModeEnabledKey), "Expected developer mode to persist")

        let reloaded = HomePreferences(defaults: defaults)
        try expect(reloaded.developerModeEnabled, "Expected developer mode to reload from defaults")

        reloaded.developerModeEnabled = false
        try expect(!defaults.bool(forKey: HomePreferences.developerModeEnabledKey), "Expected developer mode to clear")
    }

    func testDynamicResolutionMinScaleInvariantClamping() throws {
        // Parse must clamp dynamic_resolution_min_scale <= resolution_scale.
        let parsed = OXRSysServerConfig.parse(from: """
        [streaming]
        resolution_scale = 0.50
        dynamic_resolution_min_scale = 0.85
        """)
        try expect(parsed.resolutionScale == 0.50, "Expected resolution scale 0.50")
        try expect(parsed.dynamicResolutionMinScale == 0.50, "Expected dynamic min scale to clamp to resolution_scale on parse")

        // Serialize (merged) must also enforce the invariant if mutated directly.
        var direct = OXRSysServerConfig()
        direct.resolutionScale = 0.45
        direct.dynamicResolutionMinScale = 0.70
        let serialized = direct.merged(into: OXRSysServerConfig.defaultText)
        try expect(serialized.contains("resolution_scale = 0.45"), "Expected resolution_scale 0.45")
        try expect(serialized.contains("dynamic_resolution_min_scale = 0.45"), "Expected merged config to clamp dynamic_resolution_min_scale <= resolution_scale")

        // HomeAppModel edits must clamp automatically whenever resolutionScale drops below dynamicResolutionMinScale.
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "oxrsys-home-scale-invariant-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: root.appendingPathComponent("oxrsys-runtime.toml").path,
            startBackgroundTasks: false
        )
        model.updateStreamingConfig {
            $0.resolutionScale = 0.80
            $0.dynamicResolutionMinScale = 0.65
        }
        try expect(model.serverConfig.dynamicResolutionMinScale == 0.65, "Expected dynamic floor below scale to remain unchanged")

        model.updateStreamingConfig {
            $0.resolutionScale = 0.50
        }
        try expect(model.serverConfig.resolutionScale == 0.50, "Expected resolution scale update to 0.50")
        try expect(model.serverConfig.dynamicResolutionMinScale == 0.50, "Expected dynamic floor to clamp automatically when resolution scale decreases")

        model.updateStreamingConfig {
            $0.dynamicResolutionMinScale = 0.90
        }
        try expect(model.serverConfig.dynamicResolutionMinScale == 0.50, "Expected dynamic floor not to exceed resolution scale")
    }

    func testServerConfigRuntimeKeyRoundTrip() throws {
        // defaultText should carry all runtime keys to avoid drift.
        for key in [
            "send_pacing_ms",
            "send_pacing_keyframe_ms",
            "pacing_thread",
            "stage_height_offset_m",
            "app_alpha_blend_passthrough",
            "encoder_helper",
            "encoder_helper_path",
        ] {
            try expect(OXRSysServerConfig.defaultText.contains(key), "Expected defaultText to include \(key)")
        }

        let source = """
        [streaming]
        send_pacing_ms = 3.50 # ms
        send_pacing_keyframe_ms = 7.25
        pacing_thread = "realtime"
        stage_height_offset_m = -0.15
        app_alpha_blend_passthrough = true
        encoder_helper = "true"
        encoder_helper_path = "/opt/oxrsys/oxrsys-encoder-helper"
        """
        let parsed = OXRSysServerConfig.parse(from: source)
        try expect(abs(parsed.sendPacingMs - 3.50) < 0.001, "Expected send_pacing_ms parse")
        try expect(abs(parsed.sendPacingKeyframeMs - 7.25) < 0.001, "Expected send_pacing_keyframe_ms parse")
        try expect(parsed.pacingThread == .realtime, "Expected pacing_thread parse")
        try expect(abs(parsed.stageHeightOffsetM - (-0.15)) < 0.001, "Expected stage_height_offset_m parse")
        try expect(parsed.appAlphaBlendPassthrough == true, "Expected app_alpha_blend_passthrough parse")
        try expect(parsed.encoderHelper == .enabled, "Expected encoder_helper parse")
        try expect(parsed.encoderHelperPath == "/opt/oxrsys/oxrsys-encoder-helper", "Expected encoder_helper_path parse")

        let merged = parsed.merged(into: OXRSysServerConfig.defaultText)
        try expect(merged.contains("send_pacing_ms = 3.50"), "Expected send_pacing_ms serialization")
        try expect(merged.contains("send_pacing_keyframe_ms = 7.25"), "Expected send_pacing_keyframe_ms serialization")
        try expect(merged.contains("pacing_thread = \"realtime\""), "Expected pacing_thread serialization")
        try expect(merged.contains("stage_height_offset_m = -0.15"), "Expected stage_height_offset_m serialization")
        try expect(merged.contains("app_alpha_blend_passthrough = true"), "Expected app_alpha_blend_passthrough serialization")
        try expect(merged.contains("encoder_helper = \"true\""), "Expected encoder_helper serialization")
        try expect(
            merged.contains("encoder_helper_path = \"/opt/oxrsys/oxrsys-encoder-helper\""),
            "Expected encoder_helper_path serialization"
        )

        let reparsed = OXRSysServerConfig.parse(from: merged)
        try expect(reparsed == parsed, "Expected lossless round-trip of all runtime keys")

        // Verify pacing clamps match Config.cpp bounds.
        let outOfRange = OXRSysServerConfig.parse(from: """
        [streaming]
        send_pacing_ms = 25.0
        send_pacing_keyframe_ms = 99.0
        encoder_helper = "no"
        """)
        try expect(outOfRange.sendPacingMs == 10.0, "Expected send_pacing_ms clamped to 10.0")
        try expect(outOfRange.sendPacingKeyframeMs == 20.0, "Expected send_pacing_keyframe_ms clamped to 20.0")
        try expect(outOfRange.encoderHelper == .disabled, "Expected encoder_helper alias parsing")
    }

    func testRuntimeStatsEncoder10BitActiveParsing() throws {
        let tenBit = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "vision_pro",
          "client_name": "OXRSys visionOS",
          "streaming_stats": {
            "video_codec": "h265",
            "encoder_10bit_active": true
          }
        }
        """.utf8))
        try expect(tenBit?.streamingStats?.encoder10BitActive == true, "Expected encoder_10bit_active true")
        try expect(tenBit?.streamingStats?.codecDisplayName == "HEVC 10-bit", "Expected HEVC 10-bit display name")

        let eightBit = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "quest",
          "client_name": "Meta Quest 3",
          "streaming_stats": {
            "video_codec": "h265",
            "encoder_10bit_active": false
          }
        }
        """.utf8))
        try expect(eightBit?.streamingStats?.encoder10BitActive == false, "Expected encoder_10bit_active false")
        try expect(eightBit?.streamingStats?.codecDisplayName == "HEVC 8-bit", "Expected HEVC 8-bit display name")

        let absent = HomeRuntimeActivity.parse(Data("""
        {
          "state": "streaming",
          "transport": "wifi",
          "device_type": "quest",
          "client_name": "Meta Quest 3",
          "streaming_stats": {
            "video_codec": "h265"
          }
        }
        """.utf8))
        try expect(absent?.streamingStats?.encoder10BitActive == nil, "Expected missing encoder_10bit_active to parse as nil")
        try expect(absent?.streamingStats?.codecDisplayName == "H265 stream", "Expected graceful fallback when encoder_10bit_active is absent")
    }

    func testThreeModeTransportDefaultsReadinessAndWifiFallback() throws {
        // StreamingTransportSetting has ONLY the 3 real modes; default is .wifi; old "auto"/unknown -> .wifi.
        try expect(
            StreamingTransportSetting.allCases == [.wifi, .usbAdb, .usbNcm],
            "Expected StreamingTransportSetting to expose exactly wifi, usb_adb, usb_ncm"
        )
        try expect(OXRSysServerConfig().transport == .wifi, "Expected default transport to be .wifi")
        try expect(
            OXRSysServerConfig.parse(from: "[streaming]\ntransport = \"auto\"\n").transport == .wifi,
            "Expected legacy transport = auto to fall back cleanly to .wifi"
        )
        try expect(
            OXRSysServerConfig.parse(from: "[streaming]\ntransport = \"unknown_mode\"\n").transport == .wifi,
            "Expected unknown transport to fall back cleanly to .wifi"
        )

        // HomePrimaryTransport has NO .auto case and maps 1-to-1 with EffectiveTransportKind.
        try expect(
            HomePrimaryTransport.allCases == [.wifi, .usbAdb, .usbNetwork, .avpUsb],
            "Expected HomePrimaryTransport to contain only wifi, usbAdb, usbNetwork, avpUsb"
        )
        try expect(HomePrimaryTransport.wifi.effectiveTransportKind == .wifi, "Expected 1-to-1 wifi mapping")
        try expect(HomePrimaryTransport.usbAdb.effectiveTransportKind == .usbAdb, "Expected 1-to-1 usb_adb mapping")
        try expect(HomePrimaryTransport.usbNetwork.effectiveTransportKind == .usbNcm, "Expected 1-to-1 usb_ncm mapping")
        try expect(HomePrimaryTransport.avpUsb.effectiveTransportKind == .avpUsb, "Expected 1-to-1 avp_usb mapping")

        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let wifiOff = MacWifiStatus(interfaceName: "en0", isPoweredOn: false, message: "WiFi is off on en0.")
        let usbNetDisconnected = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "No Quest is connected over USB.")
        let usbNetReady = QuestUsbNetworkStatus(
            interfaceName: "en16",
            isReady: true,
            message: "USB network ready on en16: Mac 192.168.42.1, headset 192.168.42.2."
        )

        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "oxrsys-home-three-mode-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: root.appendingPathComponent("oxrsys-runtime.toml").path,
            startBackgroundTasks: false
        )
        model.wifiStatus = wifiOn
        model.adbStatus = .missing
        model.questUsbDevices = []
        model.usbNetworkStatus = usbNetDisconnected

        // Unplugged default is Wi-Fi, green Ready when Wi-Fi is on.
        try expect(model.mainTransportSelection == .wifi, "Expected default unplugged transport to be .wifi")
        try expect(model.effectiveTransport == .wifi, "Expected effectiveTransport == .wifi")
        try expect(model.mainTransportReadiness.isReady && model.mainTransportReadiness.tone == .ready,
                   "Expected green Ready in Wi-Fi when Wi-Fi is powered on")

        model.wifiStatus = wifiOff
        try expect(!model.mainTransportReadiness.isReady && model.mainTransportReadiness.tone == .actionNeeded,
                   "Expected Action needed in Wi-Fi when Wi-Fi is powered off")

        // Cable disconnect while in .usbAdb shows calm Wi-Fi fallback (NOT red error) when Wi-Fi is up.
        model.wifiStatus = wifiOn
        model.serverConfig.transport = .usbAdb
        try expect(model.mainTransportSelection == .usbAdb && model.effectiveTransport == .usbAdb,
                   "Expected 1-to-1 USB ADB selection")
        let usbAdbDisconnected = model.mainTransportReadiness
        try expect(usbAdbDisconnected.isReady && usbAdbDisconnected.tone == .wifiFallback,
                   "Expected calm Wi-Fi fallback when cable is disconnected in USB ADB")
        try expect(usbAdbDisconnected.pillTitle == "Wi-Fi fallback", "Expected Wi-Fi fallback pill title")
        try expect(usbAdbDisconnected.message.contains("falls back to Wi-Fi"),
                   "Expected calm Wi-Fi fallback message for disconnected USB ADB")

        // When Wi-Fi is ALSO off while disconnected in .usbAdb, show red Action needed.
        model.wifiStatus = wifiOff
        try expect(!model.mainTransportReadiness.isReady && model.mainTransportReadiness.tone == .actionNeeded,
                   "Expected Action needed in USB ADB when both USB and Wi-Fi are unavailable")

        // Connected & ready in .usbAdb shows Ready + positive Wi-Fi fallback & auto-reconnect caption.
        model.wifiStatus = wifiOn
        let quest2 = QuestUsbDevice(serial: "Q2-READY", state: "device", details: "product:hollywood model:Quest_2 device:hollywood")
        model.questUsbDevices = [quest2]
        model.selectedQuestUsbSerial = quest2.serial
        model.selectedQuestUsbReversePorts = Set(QuestUsbBridge.reversePorts)
        model.adbStatus = .nativeServer
        let usbAdbReady = model.mainTransportReadiness
        try expect(usbAdbReady.isReady && usbAdbReady.tone == .ready, "Expected green Ready when USB ADB reverse is active")
        try expect(usbAdbReady.secondaryCaption == "Wi-Fi fallback & auto-reconnect active",
                   "Expected positive Wi-Fi fallback & auto-reconnect caption when USB ADB is ready")

        // Cable disconnect while in .usbNetwork shows calm Wi-Fi fallback when Wi-Fi is up.
        model.questUsbDevices = []
        model.selectedQuestUsbSerial = nil
        model.selectedQuestUsbReversePorts = []
        model.serverConfig.transport = .usbNcm
        model.usbNetworkStatus = usbNetDisconnected
        try expect(model.mainTransportSelection == .usbNetwork && model.effectiveTransport == .usbNcm,
                   "Expected 1-to-1 USB Net selection")
        let usbNetFallback = model.mainTransportReadiness
        try expect(usbNetFallback.isReady && usbNetFallback.tone == .wifiFallback,
                   "Expected calm Wi-Fi fallback when cable is disconnected in USB Net")
        try expect(usbNetFallback.pillTitle == "Wi-Fi fallback", "Expected Wi-Fi fallback pill in USB Net")

        // Connected & ready in .usbNetwork shows Ready + positive caption.
        model.usbNetworkStatus = usbNetReady
        let usbNetReadyReadiness = model.mainTransportReadiness
        try expect(usbNetReadyReadiness.isReady && usbNetReadyReadiness.tone == .ready,
                   "Expected green Ready when USB Net is active")
        try expect(usbNetReadyReadiness.secondaryCaption == "Wi-Fi fallback & auto-reconnect active",
                   "Expected positive Wi-Fi fallback & auto-reconnect caption when USB Net is ready")

        // Cable disconnect while in .avpUsb shows calm Wi-Fi fallback when Wi-Fi is up, red when Wi-Fi is off.
        model.selectHeadset(.avp)
        model.avpUsbLink.setSelected(true)
        model.isAvpUsbInterfaceDetected = false
        try expect(model.mainTransportSelection == .avpUsb && model.effectiveTransport == .avpUsb,
                   "Expected 1-to-1 AVP USB selection")
        let avpFallback = model.mainTransportReadiness
        try expect(avpFallback.isReady && avpFallback.tone == .wifiFallback && avpFallback.pillTitle == "Wi-Fi fallback",
                   "Expected calm Wi-Fi fallback in AVP USB when cable is disconnected and Wi-Fi is on")
        model.wifiStatus = wifiOff
        try expect(!model.mainTransportReadiness.isReady && model.mainTransportReadiness.tone == .actionNeeded,
                   "Expected Action needed in AVP USB when both cable and Wi-Fi are down")

        // Dynamic Resolution Floor is available ONLY when activeHeadset.supportsDynamicResolution && mainTransportSelection == .usbAdb.
        model.wifiStatus = wifiOn
        model.selectHeadset(.quest3)
        model.serverConfig.transport = .wifi
        try expect(!model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor unavailable on Wi-Fi")
        model.serverConfig.transport = .usbNcm
        try expect(!model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor unavailable on USB Net")
        model.serverConfig.transport = .usbAdb
        try expect(model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor available on USB ADB")
        model.selectHeadset(.avp)
        try expect(!model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor unavailable for Vision Pro")
    }

    func testNonWifiInterfaceFilteringAndHeaderDevicePresentation() throws {
        // On a Mac Studio where en0 is wired Ethernet and en1 is Wi-Fi, en0 must be classified as Ethernet
        // (not Wi-Fi) while loopback is excluded and en17 link-local is included only for AVP USB.
        let entries = [
            (interfaceName: "lo0", address: "127.0.0.1"),
            (interfaceName: "en0", address: "192.168.1.50"),
            (interfaceName: "en1", address: "192.168.1.51"),
            (interfaceName: "en17", address: "169.254.34.12"),
        ]
        let avpAddresses = MacNetworkAddresses.addresses(from: entries, wifiInterface: "en1", includeLinkLocal: true)
        try expect(
            avpAddresses.map(\.interfaceName) == ["en17", "en0", "en1"],
            "Expected loopback excluded, USB-Ethernet en17 first, wired en0 as Ethernet, and Wi-Fi en1 preserved"
        )
        try expect(
            avpAddresses.first(where: { $0.interfaceName == "en0" })?.kind == .ethernet
                && avpAddresses.first(where: { $0.interfaceName == "en1" })?.kind == .wifi,
            "Expected en0 classified as Ethernet and en1 as Wi-Fi on a Mac Studio layout"
        )
        let standardAddresses = MacNetworkAddresses.addresses(from: entries, wifiInterface: "en1", includeLinkLocal: false)
        try expect(
            standardAddresses.map(\.interfaceName) == ["en1", "en0"],
            "Expected standard Mac addresses to exclude loopback and link-local while keeping Wi-Fi en1 and wired en0"
        )

        let visionProDevice = MacWifiBridge.visionProUsbDevice(from: """
        Hardware Port: Wi-Fi
        Device: en1

        Hardware Port: Vision Pro
        Device: en17
        Ethernet Address: 12:f9:c3:45:1c:9d
        """)
        try expect(visionProDevice == "en17", "Expected Vision Pro USB device detection from hardware ports")

        let quest3Activity = HomeRuntimeActivity(
            state: .streaming,
            transport: .usbNcm,
            deviceType: .quest,
            clientName: "Meta Quest 3"
        )
        try expect(quest3Activity.deviceDisplayName == "Quest (Meta Quest 3)", "Expected clientName alongside deviceDisplayName")
        try expect(quest3Activity.deviceSymbolName != "visionpro", "Expected Quest not to use visionpro SF Symbol")

        let avpActivity = HomeRuntimeActivity(
            state: .streaming,
            transport: .wifi,
            deviceType: .visionPro,
            clientName: "OXRSys visionOS"
        )
        try expect(avpActivity.deviceDisplayName == "Vision Pro (OXRSys visionOS)", "Expected Vision Pro clientName")
        try expect(avpActivity.deviceSymbolName == "visionpro", "Expected Vision Pro SF Symbol")

        try expect(
            RenderDeviceSetting.quest3.formattedScaleReadout(0.75) == "75% (1136×1264 / eye)",
            "Expected Quest 3 75% encoded eye resolution readout to match runtime 16px alignment"
        )
        try expect(
            RenderDeviceSetting.avp.formattedScaleReadout(1.0) == "100% (3024×3360 / eye)",
            "Expected Vision Pro 100% encoded eye resolution readout"
        )
        try expect(AbrModeSetting.off.displayName == "Off (Fixed)", "Expected Adaptive Quality Off label")
        try expect(AbrModeSetting.bitrate.displayName == "Adaptive Bitrate", "Expected Adaptive Bitrate label")
        try expect(
            AbrModeSetting.full.displayName == "Adaptive Bitrate + Resolution (Quest USB ADB)",
            "Expected Adaptive Bitrate + Resolution label"
        )
    }

    func testLinkHomeModeIsGlobalAndDefaultsToDirect() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "link-session-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = root.appendingPathComponent("config.toml")
        try "[streaming]\nprotocol = \"link_emulation\"\ntransport = \"usb_adb\"\n"
            .write(to: config, atomically: true, encoding: .utf8)
        func load() -> HomeAppModel {
            HomeAppModel(defaults: defaults, configFilePath: config.path, startBackgroundTasks: false)
        }
        let model = load()
        let original = try Data(contentsOf: config)
        XCTAssertEqual(model.linkLaunchMode, .direct)
        XCTAssertFalse(model.usesLinkHome)
        model.setLinkLaunchMode(.home)
        XCTAssertTrue(model.usesLinkHome)
        XCTAssertFalse(model.isLinkHomeRunning)
        XCTAssertEqual(try Data(contentsOf: config), original)
        let restored = load()
        XCTAssertEqual(restored.linkLaunchMode, .home)
        XCTAssertEqual(restored.serverConfig.transport, .usbAdb)
        restored.serverConfig.streamingProtocol = .oxrsys
        XCTAssertFalse(restored.usesLinkHome)
        restored.startLinkHome()
        XCTAssertNil(restored.errorMessage)
        XCTAssertFalse(restored.isLinkHomeRunning)
        restored.setLinkLaunchMode(.direct)
        XCTAssertEqual(load().linkLaunchMode, .direct)
        defaults.set("unknown", forKey: "linkLaunchMode")
        XCTAssertEqual(load().linkLaunchMode, .direct)
    }

    func testLinkHomeSupervisesOneGameAndRoutesPrivateSocket() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "link-session-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let runtime = root.appendingPathComponent("Runtime Folder")
        let files = FileManager.default
        try files.createDirectory(at: runtime, withIntermediateDirectories: false)
        let manifest = runtime.appendingPathComponent("runtime.json")
        try Data("{}".utf8).write(to: manifest)
        let alias = root.appendingPathComponent("manifest.json")
        try files.createSymbolicLink(at: alias, withDestinationURL: manifest)
        let model = HomeAppModel(defaults: defaults, configFilePath: root.appendingPathComponent("config.toml").path,
                                 startBackgroundTasks: false)
        model.runtimeManifestPath = alias.path
        model.serverConfig.streamingProtocol = .linkEmulation
        let helper = runtime.appendingPathComponent("oxrsys-link-home")
        let game = root.appendingPathComponent("game")
        let hostReport = helper.appendingPathExtension("env")
        let gameReport = game.appendingPathExtension("env")
        let script = """
        #!/bin/sh
        trap 'exit 0' TERM
        echo "$$" > "$0.pid"
        printf '%s\\n' "$XR_RUNTIME_JSON" "${OXRSYS_LINK_HOME_HOST-unset}" "${OXRSYS_LINK_HOME_CLIENT-unset}" "$#" > "$0.tmp"
        /bin/mv "$0.tmp" "$0.env"
        while [ -e "$0" ]; do /bin/sleep 0.05; done
        """
        try makeExecutableScript(at: game, contents: script)
        let app = LauncherApp(name: "First", bundleIdentifier: nil, bundlePath: root.appendingPathComponent("A.app").path,
                              executablePath: game.path, kind: .custom, source: .manual, lastSeen: Date())
        let other = LauncherApp(name: "Second", bundleIdentifier: nil, bundlePath: root.appendingPathComponent("B.app").path,
                                executablePath: game.path, kind: .custom, source: .manual, lastSeen: Date())
        model.launcherApps = [app, other]
        defer {
            model.stopApp(app)
            model.stopApp(other)
            model.stopLinkHome()
        }
        func report(_ url: URL) async throws -> [String] {
            try await waitUntil("Expected child environment at \(url.path)") { files.fileExists(atPath: url.path) }
            let result = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
            try files.removeItem(at: url)
            return result
        }
        func publishActivity(_ executable: URL, name: String) throws {
            let pid = try String(contentsOf: executable.appendingPathExtension("pid"), encoding: .utf8)
            model.runtimeActivity = HomeRuntimeActivity(
                state: .streaming, transport: .linkUsb, applicationName: name,
                processID: try XCTUnwrap(Int(pid.trimmingCharacters(in: .whitespacesAndNewlines))),
                linkPhase: .streaming
            )
        }

        model.launchApp(app)
        let direct = try await report(gameReport)
        XCTAssertEqual(direct, [model.activeLaunchRuntimeManifestPath, "unset", "unset", "0"])
        XCTAssertTrue(model.linkLaunchBlocked)
        XCTAssertTrue(model.terminalLaunchBlocked)
        model.launchApp(other)
        XCTAssertFalse(model.isAppRunning(other))
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("Close the current Link app"))
        model.errorMessage = nil
        model.runAppInTerminal(other)
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("Close the current Link app"))
        model.errorMessage = nil
        try publishActivity(game, name: "Direct runtime name")
        XCTAssertEqual(model.currentProfileAppDisplayName, "Direct runtime name")
        model.stopApp(app)
        try await waitUntil("Direct game should exit") { !model.hasRunningLinkApp }
        XCTAssertFalse(model.linkHomeBusy)
        XCTAssertFalse(model.linkLaunchBlocked)
        XCTAssertFalse(model.terminalLaunchBlocked)
        XCTAssertEqual(model.runtimeActivity, .idle)
        model.setLinkLaunchMode(.home)
        model.launchApp(app)
        XCTAssertFalse(model.isAppRunning(app))
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("oxrsys-link-home"))
        model.errorMessage = nil
        try makeExecutableScript(at: helper, contents: script)
        model.launchApp(app)
        let host = try await report(hostReport)
        let socket = try XCTUnwrap(host.dropFirst().first)
        XCTAssertEqual(host, [manifest.resolvingSymlinksInPath().path, socket, "unset", "0"])
        XCTAssertTrue(socket.hasPrefix("/tmp/oxrsys-link-"))
        XCTAssertTrue(socket.hasSuffix("/session.sock"))
        XCTAssertLessThan(socket.utf8.count, 104)
        let directory = (socket as NSString).deletingLastPathComponent
        let attributes = try files.attributesOfItem(atPath: directory)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        let first = try await report(gameReport)
        XCTAssertEqual(first, [model.activeLaunchRuntimeManifestPath, "unset", socket, "0"])
        try publishActivity(helper, name: "OXRSys Home")
        XCTAssertEqual(model.currentProfileAppDisplayName, app.name)
        XCTAssertTrue(model.terminalLaunchBlocked)
        model.launchApp(other)
        XCTAssertFalse(model.isAppRunning(other))
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("Close the current Link app"))
        model.errorMessage = nil
        model.stopApp(app)
        try await waitUntil("First game should exit") { !model.hasRunningLinkApp }
        XCTAssertTrue(model.isLinkHomeRunning)
        XCTAssertFalse(model.linkHomeBusy)
        XCTAssertFalse(model.linkLaunchBlocked)
        XCTAssertEqual(model.currentProfileAppDisplayName, "OXRSys Home")
        model.launchApp(other)
        let second = try await report(gameReport)
        XCTAssertEqual(second, first)
        XCTAssertEqual(model.currentProfileAppDisplayName, other.name)
        XCTAssertFalse(files.fileExists(atPath: hostReport.path))
        model.setLinkLaunchMode(.direct)
        XCTAssertTrue(model.isLinkHomeRunning)
        XCTAssertFalse(model.isLinkHomeStopping)
        XCTAssertTrue(model.linkLaunchBlocked)
        model.stopApp(other)
        try await waitUntil("Home should exit after the final game") { !model.terminalLaunchBlocked }
        XCTAssertFalse(files.fileExists(atPath: directory))
        XCTAssertFalse(model.isLinkHomeRunning)
        XCTAssertEqual(model.runtimeActivity, .idle)
        XCTAssertEqual(model.currentProfileAppDisplayName, "None")

        model.setLinkLaunchMode(.home)
        model.startLinkHome()
        let restarted = try await report(hostReport)
        XCTAssertNotEqual(restarted, host)
        model.stopLinkHome()
        model.startLinkHome()
        try await waitUntil("Manual stop should win") { !model.terminalLaunchBlocked }
        XCTAssertFalse(model.isLinkHomeRunning)
        XCTAssertFalse(files.fileExists(atPath: hostReport.path))
        XCTAssertNil(model.errorMessage)

        model.launchApp(app)
        _ = try await report(hostReport)
        _ = try await report(gameReport)
        try publishActivity(helper, name: "OXRSys Home")
        try files.removeItem(at: helper) // The fake host exits, while the game stays open.
        try await waitUntil("Unexpected exit during a game should be reported") { model.errorMessage != nil }
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("Close the running Link app"))
        XCTAssertTrue(model.isAppRunning(app))
        XCTAssertEqual(model.currentProfileAppDisplayName, app.name)
        XCTAssertEqual(model.runtimeActivity, .idle)
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        XCTAssertTrue(model.linkLaunchBlocked)
        model.stopApp(app)
        try await waitUntil("Home should be available again after the game exits") { !model.linkHomeBusy }
        XCTAssertEqual(model.currentProfileAppDisplayName, "None")
    }

    func testLinkHomeRespectsExternalUSBSessionAndUnexpectedHelperExit() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "link-session-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manifest = root.appendingPathComponent("runtime.json")
        try Data("{}".utf8).write(to: manifest)
        let model = HomeAppModel(defaults: defaults, configFilePath: root.appendingPathComponent("config.toml").path,
                                 startBackgroundTasks: false)
        model.runtimeManifestPath = manifest.path
        model.serverConfig.streamingProtocol = .linkEmulation
        model.setLinkLaunchMode(.home)
        let helper = root.appendingPathComponent("oxrsys-link-home")
        try makeExecutableScript(at: helper, contents: "#!/bin/sh\nexec /bin/sleep 15\n")
        defer { model.stopLinkHome() }
        model.runtimeActivity.linkPhase = .ready
        model.startLinkHome()
        XCTAssertFalse(model.isLinkHomeRunning)
        XCTAssertTrue(model.linkLaunchBlocked)
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("Close the current Link app"))
        model.runtimeActivity = .idle
        model.errorMessage = nil
        model.startLinkHome()
        XCTAssertTrue(model.isLinkHomeRunning)
        model.serverConfig.streamingProtocol = .oxrsys
        try await waitUntil("Leaving Link should release USB") { !model.terminalLaunchBlocked }
        XCTAssertNil(model.errorMessage)
        model.serverConfig.streamingProtocol = .linkEmulation
        XCTAssertFalse(model.isLinkHomeRunning)

        try makeExecutableScript(at: helper, contents: "#!/bin/sh\nexit 0\n")
        model.startLinkHome()
        try await waitUntil("Exit Link in the headset should stop the room normally") { !model.terminalLaunchBlocked }
        XCTAssertEqual(model.statusMessage, "Link Home stopped.")
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.linkLaunchBlocked)

        try makeExecutableScript(at: helper, contents: "#!/bin/sh\necho \"$OXRSYS_LINK_HOME_HOST\" > \"$0.socket\"\nexit 29\n")
        model.startLinkHome()
        try await waitUntil("An unexpected helper exit should be visible") { model.errorMessage != nil }
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("29"))
        let socket = try String(contentsOf: helper.appendingPathExtension("socket"), encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: (socket as NSString).deletingLastPathComponent))
        XCTAssertFalse(model.isLinkHomeRunning)
        XCTAssertFalse(model.linkLaunchBlocked)
    }

    func testDirectLinkBlockingTerminationCleanupAndResetFromLinkEmulation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "link-cleanup-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = FileManager.default
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let manifest = root.appendingPathComponent("runtime.json")
        try Data("{}".utf8).write(to: manifest)

        let model = HomeAppModel(defaults: defaults, configFilePath: configURL.path, startBackgroundTasks: false)
        model.runtimeManifestPath = manifest.path
        model.serverConfig.streamingProtocol = .linkEmulation

        let game = root.appendingPathComponent("game")
        try makeExecutableScript(at: game, contents: "#!/bin/sh\nexec /bin/sleep 15\n")
        let app = LauncherApp(
            name: "Direct App",
            bundleIdentifier: nil,
            bundlePath: root.appendingPathComponent("Direct.app").path,
            executablePath: game.path,
            kind: .custom,
            source: .manual,
            lastSeen: Date()
        )
        defer {
            model.stopApp(app)
            model.stopLinkHome()
        }

        // 1) An external Direct Link session blocks both Launch and Terminal in Direct mode.
        XCTAssertEqual(model.linkLaunchMode, .direct)
        model.runtimeActivity.linkPhase = .ready
        XCTAssertTrue(model.linkLaunchBlocked)
        XCTAssertTrue(model.terminalLaunchBlocked)
        model.launchApp(app)
        XCTAssertFalse(model.isAppRunning(app))
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("Close the current Link app"))
        model.errorMessage = nil
        model.runAppInTerminal(app)
        XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("Close the current Link app"))
        model.errorMessage = nil

        model.runtimeActivity = HomeRuntimeActivity(state: .streaming, transport: .linkUsb)
        XCTAssertTrue(model.linkLaunchBlocked)
        XCTAssertTrue(model.terminalLaunchBlocked)

        model.runtimeActivity = .idle
        XCTAssertFalse(model.linkLaunchBlocked)
        XCTAssertFalse(model.terminalLaunchBlocked)

        // 2) applicationWillTerminate terminates Link Home and removes /tmp/oxrsys-link-<UUID>
        // synchronously (both when running and when already stopping).
        let helper = root.appendingPathComponent("oxrsys-link-home")
        let socketFile = helper.appendingPathExtension("socket")
        try makeExecutableScript(at: helper, contents: """
        #!/bin/sh
        trap 'exit 0' TERM
        printf '%s' "$OXRSYS_LINK_HOME_HOST" > "$0.tmp"
        /bin/mv "$0.tmp" "$0.socket"
        while true; do /bin/sleep 0.02; done
        """)
        model.setLinkLaunchMode(.home)

        model.startLinkHome()
        try await waitUntil("Expected Link Home helper to publish its socket path") {
            files.fileExists(atPath: socketFile.path)
        }
        let runningSocket = try String(contentsOf: socketFile, encoding: .utf8)
        try files.removeItem(at: socketFile)
        let runningDirectory = (runningSocket as NSString).deletingLastPathComponent
        XCTAssertTrue(files.fileExists(atPath: runningDirectory))

        model.applicationWillTerminate()
        XCTAssertFalse(model.isLinkHomeRunning)
        XCTAssertFalse(files.fileExists(atPath: runningDirectory))
        try await waitUntil("Expected Link Home session state to clear after termination") {
            !model.terminalLaunchBlocked
        }
        XCTAssertNil(model.errorMessage)

        // Already stopping when applicationWillTerminate fires: directory is still cleaned up synchronously.
        try makeExecutableScript(at: helper, contents: """
        #!/bin/sh
        trap '/bin/sleep 0.05; exit 0' TERM
        printf '%s' "$OXRSYS_LINK_HOME_HOST" > "$0.tmp"
        /bin/mv "$0.tmp" "$0.socket"
        while true; do /bin/sleep 0.02; done
        """)
        model.startLinkHome()
        try await waitUntil("Expected second Link Home helper to publish its socket path") {
            files.fileExists(atPath: socketFile.path)
        }
        let stoppingSocket = try String(contentsOf: socketFile, encoding: .utf8)
        try files.removeItem(at: socketFile)
        let stoppingDirectory = (stoppingSocket as NSString).deletingLastPathComponent
        XCTAssertTrue(files.fileExists(atPath: stoppingDirectory))

        model.stopLinkHome()
        XCTAssertTrue(model.isLinkHomeStopping)
        model.applicationWillTerminate()
        XCTAssertFalse(model.isLinkHomeRunning)
        XCTAssertFalse(files.fileExists(atPath: stoppingDirectory))
        try await waitUntil("Expected stopping Link Home session state to clear after termination") {
            !model.terminalLaunchBlocked
        }
        XCTAssertNil(model.errorMessage)

        // 3) resetStreamingConfigToDefaults while leaving Link Emulation invalidates pending protocol work.
        let detectEntered = DispatchSemaphore(value: 0)
        let detectRelease = DispatchSemaphore(value: 0)
        let detectCompleted = DispatchSemaphore(value: 0)
        let networkProbe = DispatchSemaphore(value: 0)
        defer { detectRelease.signal() }
        model.adbExecutableDetectOperation = {
            detectEntered.signal()
            _ = detectRelease.wait(timeout: .now() + 5)
            defer { detectCompleted.signal() }
            return "/opt/homebrew/bin/adb"
        }
        model.networkProbeOperation = {
            networkProbe.signal()
            return (.unknown, false)
        }
        model.macNetworkAddressesOperation = { _ in [] }
        model.avpHostAddressesOperation = { _ in [] }
        model.passiveUsbProbeOperation = { [] }

        model.isAdbInstallGuidancePresented = true
        model.prefillCustomAdbPathFromDetectedExecutable()
        try await waitForSemaphore(detectEntered, message: "Expected ADB detection to enter before reset")

        model.resetStreamingConfigToDefaults()
        XCTAssertEqual(model.serverConfig.streamingProtocol, .oxrsys)
        XCTAssertEqual(model.serverConfig.transport, .wifi)
        XCTAssertFalse(model.isAdbInstallGuidancePresented)

        detectRelease.signal()
        try await waitForSemaphore(detectCompleted, message: "Expected stale ADB detection to exit")
        try await waitForSemaphore(networkProbe, message: "Expected transport probing to resume after reset")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.customAdbPath, "")
    }

    func testLinkEmulationSkipsTransportWorkAndKeepsOXRSysProfile() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let suiteName = "oxrsys-home-link-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(HomeAdbMode.custom.rawValue, forKey: "adbMode")
        defaults.set(root.appendingPathComponent("missing-adb").path, forKey: "customAdbPath")
        try """
        [streaming]
        protocol = "link_emulation"
        transport = "usb_adb"
        render_device = "quest2"
        bitrate_mbps = 87
        wifi_peer_to_peer = true
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let model = HomeAppModel(defaults: defaults, configFilePath: configURL.path, startBackgroundTasks: false)
        let savedProfile = model.profileStore
        let networkProbe = DispatchSemaphore(value: 0)
        model.networkProbeOperation = {
            networkProbe.signal()
            return (.unknown, false)
        }
        model.macNetworkAddressesOperation = { _ in [] }
        model.avpHostAddressesOperation = { _ in [] }
        model.passiveUsbProbeOperation = { [] }
        model.configureUsbOnStartupIfNeeded()
        model.refreshTransportHealth(force: true)
        model.setMainTransportSelection(.wifi)
        model.applyDetectedUsbState(adbDevices: [
            QuestUsbDevice(serial: "LINK", state: "device", details: "product:eureka model:Quest_3 device:eureka")
        ], adbStatus: .nativeServer)
        XCTAssertTrue(model.allowedMainTransports.isEmpty)
        XCTAssertFalse(model.isUsbSetupInProgress)
        XCTAssertFalse(model.isUsbNetworkSetupInProgress)
        XCTAssertEqual(model.activeHeadset, .quest2)
        XCTAssertEqual(model.serverConfig.transport, .usbAdb)
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        XCTAssertFalse(model.mainTransportReadiness.canConfigureUsb)
        XCTAssertTrue(model.mainTransportReadiness.message.contains("launch Link"))
        XCTAssertEqual(model.mainTransportReadiness.pillTitle, "Link USB · Experimental")
        XCTAssertTrue(try XCTUnwrap(model.mainTransportReadiness.secondaryCaption).contains("remember this Mac"))
        model.runtimeActivity = HomeRuntimeActivity(applicationName: "Godot", waitingForClient: true)
        XCTAssertNil(model.runtimeGuidance)
        model.runtimeActivity = try XCTUnwrap(HomeRuntimeActivity.parse(Data("""
        {"state":"streaming", "transport":"link_usb", "device_type":"quest"}
        """.utf8)))
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Streaming (Link USB)")
        XCTAssertTrue(model.mainTransportReadiness.isReady)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(networkProbe.wait(timeout: .now()), .timedOut)
        model.setStreamingProtocol(.oxrsys)
        XCTAssertEqual(model.allowedMainTransports, [.wifi, .usbAdb, .usbNetwork])
        XCTAssertEqual(model.mainTransportSelection, .usbAdb)
        XCTAssertEqual(model.profileStore, savedProfile)
        let restored = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        XCTAssertEqual(restored.streamingProtocol, .oxrsys)
        XCTAssertEqual(restored.transport, .usbAdb)
        XCTAssertEqual(restored.bitrateMbps, 87)
        XCTAssertTrue(restored.wifiPeerToPeer)
        try await waitForSemaphore(networkProbe, message: "Expected transport polling to resume")
    }

    func testLinkProgressTracksHeadsetApprovalAndFirstVideoFrame() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        try """
        [streaming]
        protocol = "link_emulation"
        transport = "usb_ncm"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let suiteName = "oxrsys-home-link-progress-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = HomeAppModel(defaults: defaults, configFilePath: configURL.path, startBackgroundTasks: false)
        let statusURL = root.appendingPathComponent("runtime_status.json")
        func update(_ phase: String, streaming: Bool = false, error: String = "") throws {
            try Data("""
            {
              "state": "\(streaming ? "streaming" : "idle")",
              "transport": "\(streaming ? "link_usb" : "")",
              "waiting_for_client": \(!streaming),
              "process_id": \(ProcessInfo.processInfo.processIdentifier),
              "link_phase": "\(phase)",
              "last_disconnect_reason": "Previous session ended",
              "last_error": "\(error)"
            }
            """.utf8).write(to: statusURL)
            model.runtimeActivity = HomeRuntimeActivity.read(from: statusURL.path)
        }

        try update("waiting_usb")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Waiting for USB")
        XCTAssertNotNil(model.mainTransportReadiness.secondaryCaption)
        XCTAssertEqual(model.runtimeGuidance?.severity, .warning)
        try update("handshake")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Connecting to Quest")
        XCTAssertEqual(model.runtimeActivity.deviceDisplayName, "None")
        XCTAssertNil(model.mainTransportReadiness.secondaryCaption)
        XCTAssertNil(model.runtimeGuidance)
        try update("ready")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Quest detected")
        XCTAssertEqual(model.runtimeActivity.deviceDisplayName, "Quest")
        XCTAssertEqual(model.runtimeActivity.deviceSymbolName, RuntimeDeviceType.quest.systemImageName)
        XCTAssertEqual(model.mainTransportReadiness.message, "USB detected. If the wired PC appears in Quest Link, select it and press Launch.")
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        let hint = try XCTUnwrap(model.mainTransportReadiness.secondaryCaption)
        XCTAssertTrue(hint.contains("If no PC appears"))
        XCTAssertFalse(hint.contains("reconnect"))
        XCTAssertNil(model.runtimeGuidance)
        try update("disco")
        XCTAssertEqual(model.runtimeActivity.deviceDisplayName, "Quest")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Quest detected")
        XCTAssertFalse(model.runtimeActivity.isStreamingVideo)
        XCTAssertNil(model.runtimeGuidance)
        let disco = model.mainTransportReadiness
        XCTAssertFalse(disco.isReady)
        XCTAssertEqual(disco.tone, .actionNeeded)
        XCTAssertEqual(disco.pillTitle, "Video unavailable")
        XCTAssertTrue(disco.message.contains("Quest detected over USB"))
        XCTAssertFalse(disco.message.contains("Launch"))
        let fallback = try XCTUnwrap(disco.secondaryCaption)
        XCTAssertTrue(fallback.contains("USB ADB or USB Net"))
        XCTAssertTrue(fallback.contains("OXRSys app on your Quest"))
        XCTAssertFalse(fallback.contains("reconnect"))
        XCTAssertTrue(model.usesLinkEmulation)
        try update("disco_pairing")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Pairing Quest")
        XCTAssertEqual(model.runtimeActivity.deviceDisplayName, "Quest")
        XCTAssertFalse(model.runtimeActivity.isStreamingVideo)
        XCTAssertNil(model.runtimeGuidance)
        let pairing = model.mainTransportReadiness
        XCTAssertFalse(pairing.isReady)
        XCTAssertEqual(pairing.tone, .configuring)
        XCTAssertEqual(pairing.message, "Setting up Quest Link over USB.")
        XCTAssertTrue(try XCTUnwrap(pairing.secondaryCaption).contains("OXRSys USB"))
        XCTAssertTrue(try XCTUnwrap(pairing.secondaryCaption).contains("remember this Mac"))
        try update("disco_connected")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "USB control connected")
        XCTAssertEqual(model.runtimeActivity.deviceDisplayName, "Quest")
        XCTAssertEqual(model.runtimeActivity.deviceSymbolName, RuntimeDeviceType.quest.systemImageName)
        XCTAssertFalse(model.runtimeActivity.isStreamingVideo)
        XCTAssertNil(model.runtimeGuidance)
        let connected = model.mainTransportReadiness
        XCTAssertFalse(connected.isReady)
        XCTAssertEqual(connected.pillTitle, "Video unavailable")
        XCTAssertTrue(connected.message.contains("OXRSys is connected in Quest Link"))
        XCTAssertTrue(connected.message.contains("not available yet"))
        XCTAssertTrue(try XCTUnwrap(connected.secondaryCaption).contains("USB ADB or USB Net"))
        try update("disco_connected", streaming: true)
        XCTAssertFalse(model.runtimeActivity.isStreamingVideo)
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        try update("disco_launching")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Video requested")
        XCTAssertEqual(model.runtimeActivity.deviceDisplayName, "Quest")
        XCTAssertFalse(model.runtimeActivity.isStreamingVideo)
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        XCTAssertEqual(model.mainTransportReadiness.pillTitle, "Waiting for video")
        XCTAssertTrue(model.mainTransportReadiness.message.contains("10 seconds"))
        try update("disco", error: "Quest Link did not start video. Exit Link in the headset.")
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        XCTAssertTrue(try XCTUnwrap(model.runtimeGuidance).message.contains("Exit Link in the headset"))
        try update("starting")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Starting Link")
        XCTAssertNil(model.mainTransportReadiness.secondaryCaption)
        try update("waiting_frame", streaming: true, error: "Encoder failed")
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Waiting for video")
        XCTAssertEqual(model.runtimeGuidance?.message, "Runtime error: Encoder failed")
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        XCTAssertNil(model.mainTransportReadiness.secondaryCaption)
        try update("streaming", streaming: true)
        XCTAssertEqual(model.runtimeActivity.stateDisplayName, "Streaming (Link USB)")
        XCTAssertTrue(model.mainTransportReadiness.isReady)
        XCTAssertNil(model.runtimeGuidance)
        XCTAssertNil(model.mainTransportReadiness.secondaryCaption)

        model.runtimeActivity = HomeRuntimeActivity(state: .streaming, transport: .usbNcm)
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        XCTAssertTrue(model.mainTransportReadiness.message.contains("Restart"))
    }

    func testLinkProgressIgnoresStaleOrUnrelatedRuntimeStatus() throws {
        let stale = HomeRuntimeActivity.parse(Data("""
        {"state":"idle","process_id":2147483647,"waiting_for_client":true,"link_phase":"ready"}
        """.utf8), validateProcess: true)
        XCTAssertEqual(stale, .idle)
        for json in [
            #"{"state":"idle","waiting_for_client":false,"link_phase":"ready"}"#,
            #"{"state":"idle","waiting_for_client":true,"link_phase":"streaming"}"#,
            #"{"state":"idle","waiting_for_client":true,"link_phase":"unknown"}"#,
            #"{"state":"streaming","transport":"wifi","link_phase":"ready"}"#
        ] {
            let activity = try XCTUnwrap(HomeRuntimeActivity.parse(Data(json.utf8)))
            XCTAssertNil(activity.linkPhase)
        }
    }

    func testLinkEmulationRejectsPendingUsbNetworkSetup() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "oxrsys-home-link-ncm-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let model = HomeAppModel(defaults: defaults, configFilePath: configURL.path, startBackgroundTasks: false)
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        model.usbNetworkSetupOperation = { _, _ in
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
            defer { finished.signal() }
            return (QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready."), true)
        }
        model.setMainTransportSelection(.usbNetwork)
        try await waitForSemaphore(entered, message: "Expected USB Net setup to begin")
        model.setStreamingProtocol(.linkEmulation)
        XCTAssertFalse(model.isUsbNetworkSetupInProgress)
        XCTAssertTrue(model.mainTransportReadiness.secondaryCaption?.contains("reconnect") == true)
        release.signal()
        try await waitForSemaphore(finished, message: "Expected USB Net setup to finish")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(model.usbNetworkStatus.isReady)
        XCTAssertFalse(model.mainTransportReadiness.isReady)
        let saved = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        XCTAssertEqual(saved.streamingProtocol, .linkEmulation)
        XCTAssertEqual(saved.transport, .usbNcm)
        model.loadConfigFromDisk()
        model.configureUsbOnStartupIfNeeded()
        XCTAssertTrue(model.usesLinkEmulation)
        XCTAssertFalse(model.isUsbNetworkSetupInProgress)
    }

    func testUsbNetworkSetupRejectsStaleResultsOnTransportChangeAndReset() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let suiteName = "oxrsys-home-usb-net-stale-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            startBackgroundTasks: false
        )
        let readyStatus = QuestUsbNetworkStatus(
            interfaceName: "en16",
            isReady: true,
            message: "USB network ready on en16."
        )
        let failedStatus = QuestUsbNetworkStatus(
            interfaceName: nil,
            isReady: false,
            message: "CDC-NCM unavailable."
        )

        // 1) Switching USB Net -> Wi-Fi while setup is in flight must immediately invalidate
        // the in-flight request and reject its completion without mutating usbNetworkStatus or config.
        let enteredSwitch = DispatchSemaphore(value: 0)
        let releaseSwitch = DispatchSemaphore(value: 0)
        let completedSwitch = DispatchSemaphore(value: 0)
        defer { releaseSwitch.signal() }
        model.usbNetworkSetupOperation = { _, _ in
            enteredSwitch.signal()
            _ = releaseSwitch.wait(timeout: .now() + 5)
            defer { completedSwitch.signal() }
            return (readyStatus, true)
        }

        model.setMainTransportSelection(.usbNetwork)
        try expect(model.isUsbNetworkSetupInProgress, "Expected USB Network setup to start")
        try expect(model.mainTransportSelection == .usbNetwork, "Expected USB Network selection while setting up")
        try await waitForSemaphore(enteredSwitch, message: "Expected USB Network setup task to enter")

        model.setMainTransportSelection(.wifi)
        try expect(!model.isUsbNetworkSetupInProgress, "Expected switching to Wi-Fi to invalidate in-flight USB Network setup")
        try expect(model.mainTransportSelection == .wifi, "Expected Wi-Fi transport selection")
        try expect(model.serverConfig.transport == .wifi, "Expected Wi-Fi transport in config")

        releaseSwitch.signal()
        try await waitForSemaphore(completedSwitch, message: "Expected stale USB Network setup task to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.mainTransportSelection == .wifi, "Expected stale USB Network result not to change selection")
        try expect(model.serverConfig.transport == .wifi, "Expected stale USB Network result not to overwrite serverConfig.transport")
        try expect(!model.usbNetworkStatus.isReady, "Expected stale USB Network result not to mutate usbNetworkStatus")
        let diskAfterWifi = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterWifi.transport == .wifi, "Expected stale USB Network result not to persist usb_ncm on disk")

        // 2) Starting Configure in USB Net and then re-triggering USB Net while #1 is in flight must
        // invalidate #1 (so even a stale #1 failure does NOT trigger USB ADB fallback!) and apply #2.
        let quest3Device = QuestUsbDevice(
            serial: "2G0YC1ZF000001",
            state: "device",
            details: "usb:336592896X product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        model.questUsbDevices = [quest3Device]
        model.selectedQuestUsbSerial = quest3Device.serial
        model.adbStatus = .nativeUsb
        model.usbNetworkStatus = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "Not configured")
        model.serverConfig.transport = .usbNcm

        final class TwoCallGate: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var callCount = 0
            let enteredFirst = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)
            let completedFirst = DispatchSemaphore(value: 0)
            let enteredSecond = DispatchSemaphore(value: 0)
            let releaseSecond = DispatchSemaphore(value: 0)

            nonisolated func run(
                firstResult: (QuestUsbNetworkStatus, Bool),
                secondResult: (QuestUsbNetworkStatus, Bool)
            ) -> (QuestUsbNetworkStatus, Bool) {
                lock.lock()
                callCount += 1
                let index = callCount
                lock.unlock()
                if index == 1 {
                    enteredFirst.signal()
                    _ = releaseFirst.wait(timeout: .now() + 5)
                    completedFirst.signal()
                    return firstResult
                }
                enteredSecond.signal()
                _ = releaseSecond.wait(timeout: .now() + 5)
                return secondResult
            }

            nonisolated func releaseAll() {
                releaseFirst.signal()
                releaseSecond.signal()
            }
        }

        let twoCallGate = TwoCallGate()
        defer { twoCallGate.releaseAll() }
        model.usbNetworkSetupOperation = { _, _ in
            twoCallGate.run(firstResult: (failedStatus, false), secondResult: (readyStatus, true))
        }

        model.configurePreferredUsbTransport()
        try expect(model.isUsbNetworkSetupInProgress, "Expected Configure to start USB Network setup #1")
        try await waitForSemaphore(twoCallGate.enteredFirst, message: "Expected USB Network setup #1 to start")

        model.setMainTransportSelection(.usbNetwork)
        try expect(model.mainTransportSelection == .usbNetwork, "Expected explicit USB Network selection")
        try expect(model.isUsbNetworkSetupInProgress, "Expected USB Network setup #2 to run")
        try await waitForSemaphore(twoCallGate.enteredSecond, message: "Expected explicit USB Network setup #2 not to be dropped while #1 was in flight")

        twoCallGate.releaseFirst.signal()
        try await waitForSemaphore(twoCallGate.completedFirst, message: "Expected stale USB Network setup #1 to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.isUsbNetworkSetupInProgress, "Expected stale #1 failure not to clear active USB Network setup #2")
        try expect(model.serverConfig.transport == .usbNcm && model.mainTransportSelection == .usbNetwork,
                   "Expected stale #1 failure not to trigger USB ADB fallback while #2 is in flight")

        twoCallGate.releaseSecond.signal()
        try await waitUntil("Expected explicit USB Network setup #2 to finish") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected USB Network selection after #2 completion")
        let diskAfterUsbNet = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterUsbNet.transport == .usbNcm, "Expected USB Network setup to persist usb_ncm on disk")

        // 3) Resetting defaults while USB Network setup is in flight must invalidate the setup
        // and keep the default Wi-Fi transport on disk (even when the stale setup fails).
        let enteredReset = DispatchSemaphore(value: 0)
        let releaseReset = DispatchSemaphore(value: 0)
        let completedReset = DispatchSemaphore(value: 0)
        defer { releaseReset.signal() }
        model.usbNetworkSetupOperation = { _, _ in
            enteredReset.signal()
            _ = releaseReset.wait(timeout: .now() + 5)
            defer { completedReset.signal() }
            return (failedStatus, false)
        }

        model.setMainTransportSelection(.usbNetwork)
        try await waitForSemaphore(enteredReset, message: "Expected USB Network setup before reset to start")

        model.resetStreamingConfigToDefaults()
        try expect(!model.isUsbNetworkSetupInProgress, "Expected reset to defaults to invalidate in-flight USB Network setup")
        try expect(model.mainTransportSelection == .wifi, "Expected reset to defaults to restore Wi-Fi selection")
        try expect(model.serverConfig.transport == .wifi, "Expected reset to defaults to restore Wi-Fi transport")

        releaseReset.signal()
        try await waitForSemaphore(completedReset, message: "Expected stale reset USB Network task to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.serverConfig.transport == .wifi && model.mainTransportSelection == .wifi,
                   "Expected stale USB Network failure not to override reset defaults or trigger ADB fallback")
        let diskAfterReset = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterReset.transport == .wifi, "Expected reset defaults to remain Wi-Fi on disk")
    }

    func testUsbAdbSetupRejectsStaleResultsOnTransportChangeAndReset() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let suiteName = "oxrsys-home-usb-adb-stale-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb")
        let counterFile = root.appendingPathComponent("reverse-count")
        let enteredPrefix = root.appendingPathComponent("entered-").path
        let gatePrefix = root.appendingPathComponent("gate-").path
        let finishedPrefix = root.appendingPathComponent("finished-").path
        try Data("0\n".utf8).write(to: counterFile)

        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              echo "1WMHH000000001 device usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              n=$(cat "\(counterFile.path)")
              n=$((n + 1))
              echo "$n" > "\(counterFile.path)"
              touch "\(enteredPrefix)$n"
              tries=0
              while [ -f "\(gatePrefix)$n" ] && [ "$tries" -lt 250 ]; do
                sleep 0.02
                tries=$((tries + 1))
              done
              echo "UsbFfs tcp:9944 tcp:9944"
              echo "UsbFfs tcp:9945 tcp:9945"
              echo "UsbFfs tcp:9946 tcp:9946"
              echo "UsbFfs tcp:9948 tcp:9948"
              touch "\(finishedPrefix)$n"
              exit 0
            fi
            exit 0
            """
        )

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            startBackgroundTasks: false
        )
        model.setCustomAdbPathText(adbURL.path)

        let gate1 = URL(fileURLWithPath: "\(gatePrefix)1")
        let entered1 = URL(fileURLWithPath: "\(enteredPrefix)1")
        let finished1 = URL(fileURLWithPath: "\(finishedPrefix)1")
        try Data().write(to: gate1)
        defer { try? FileManager.default.removeItem(at: gate1) }

        // 1) Switching USB ADB -> Wi-Fi while setup is in flight must invalidate the request
        // and keep serverConfig.transport = .wifi on memory and disk.
        model.setMainTransportSelection(.usbAdb)
        try expect(model.isUsbSetupInProgress, "Expected USB ADB setup to start")
        try expect(model.mainTransportSelection == .usbAdb, "Expected USB ADB selection while setting up")
        try await waitUntil("Expected USB ADB setup #1 to enter reverse --list") {
            FileManager.default.fileExists(atPath: entered1.path)
        }

        model.setMainTransportSelection(.wifi)
        try expect(!model.isUsbSetupInProgress, "Expected switching to Wi-Fi to invalidate in-flight USB ADB setup")
        try expect(model.mainTransportSelection == .wifi, "Expected Wi-Fi selection")
        try expect(model.serverConfig.transport == .wifi, "Expected Wi-Fi transport in config")

        try? FileManager.default.removeItem(at: gate1)
        try await waitUntil("Expected stale USB ADB setup #1 to finish") {
            FileManager.default.fileExists(atPath: finished1.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.mainTransportSelection == .wifi, "Expected stale USB ADB result not to change selection")
        try expect(model.serverConfig.transport == .wifi, "Expected stale USB ADB result not to overwrite serverConfig.transport")
        let diskAfterWifi = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterWifi.transport == .wifi, "Expected stale USB ADB result not to persist usb_adb on disk")

        // Wait for the background refresh kicked off by switching to Wi-Fi so the counter is quiet.
        try await waitUntil("Expected Wi-Fi transport refresh to settle") {
            model.questUsbDevices.count == 1
        }
        // Refresh adopted the already-attached Quest 2 as a manual Wi-Fi override so Wi-Fi stays active.
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected immediate Wi-Fi refresh not to override user's manual Wi-Fi selection")
        let baselineCount = Int((try String(contentsOf: counterFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        // 2) Starting Configure in USB ADB and re-selecting USB ADB while #1 is in flight must launch #2,
        // ignore stale #1, and populate reverse ports from #2.
        let firstIndex = baselineCount + 1
        let secondIndex = baselineCount + 2
        let gateFirst = URL(fileURLWithPath: "\(gatePrefix)\(firstIndex)")
        let enteredFirst = URL(fileURLWithPath: "\(enteredPrefix)\(firstIndex)")
        let finishedFirst = URL(fileURLWithPath: "\(finishedPrefix)\(firstIndex)")
        let gateSecond = URL(fileURLWithPath: "\(gatePrefix)\(secondIndex)")
        let enteredSecond = URL(fileURLWithPath: "\(enteredPrefix)\(secondIndex)")
        try Data().write(to: gateFirst)
        try Data().write(to: gateSecond)
        defer {
            try? FileManager.default.removeItem(at: gateFirst)
            try? FileManager.default.removeItem(at: gateSecond)
        }

        model.serverConfig.transport = .usbAdb
        model.selectedQuestUsbReversePorts = []
        model.configurePreferredUsbTransport()
        try expect(model.isUsbSetupInProgress, "Expected Configure to start USB ADB setup #1")
        try await waitUntil("Expected USB ADB setup #1 to enter") {
            FileManager.default.fileExists(atPath: enteredFirst.path)
        }

        model.setMainTransportSelection(.usbAdb)
        try expect(model.mainTransportSelection == .usbAdb, "Expected explicit USB ADB selection")
        try expect(model.isUsbSetupInProgress, "Expected USB ADB setup #2 to be in progress")
        try await waitUntil("Expected explicit USB ADB setup #2 not to be dropped while #1 was in flight") {
            FileManager.default.fileExists(atPath: enteredSecond.path)
        }

        try? FileManager.default.removeItem(at: gateFirst)
        try await waitUntil("Expected stale USB ADB setup #1 to exit") {
            FileManager.default.fileExists(atPath: finishedFirst.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.isUsbSetupInProgress, "Expected stale #1 completion not to clear active USB ADB setup #2")
        try expect(model.selectedQuestUsbReversePorts.isEmpty, "Expected stale #1 completion not to populate reverse ports prematurely")

        try? FileManager.default.removeItem(at: gateSecond)
        try await waitUntil("Expected explicit USB ADB setup #2 to finish") {
            !model.isUsbSetupInProgress && !model.selectedQuestUsbReversePorts.isEmpty
        }
        try expect(model.mainTransportSelection == .usbAdb && model.serverConfig.transport == .usbAdb,
                   "Expected USB ADB selection after completion")
        let diskAfterUsbAdb = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterUsbAdb.transport == .usbAdb, "Expected explicit USB ADB setup to persist usb_adb on disk")

        // 3) Resetting to defaults while USB ADB setup is in flight must invalidate the setup
        // and keep Wi-Fi on disk.
        let resetIndex = (Int((try String(contentsOf: counterFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) + 1
        let gateReset = URL(fileURLWithPath: "\(gatePrefix)\(resetIndex)")
        let enteredReset = URL(fileURLWithPath: "\(enteredPrefix)\(resetIndex)")
        let finishedReset = URL(fileURLWithPath: "\(finishedPrefix)\(resetIndex)")
        try Data().write(to: gateReset)
        defer { try? FileManager.default.removeItem(at: gateReset) }

        model.setMainTransportSelection(.usbAdb)
        try await waitUntil("Expected USB ADB setup before reset to enter") {
            FileManager.default.fileExists(atPath: enteredReset.path)
        }

        model.resetStreamingConfigToDefaults()
        try expect(!model.isUsbSetupInProgress, "Expected reset to defaults to invalidate in-flight USB ADB setup")
        try expect(model.mainTransportSelection == .wifi, "Expected reset to defaults to restore Wi-Fi selection")
        try expect(model.serverConfig.transport == .wifi, "Expected reset to defaults to restore Wi-Fi transport")

        try? FileManager.default.removeItem(at: gateReset)
        try await waitUntil("Expected stale reset USB ADB setup to finish") {
            FileManager.default.fileExists(atPath: finishedReset.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.serverConfig.transport == .wifi, "Expected stale USB ADB setup not to override reset defaults")
        let diskAfterReset = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterReset.transport == .wifi, "Expected reset defaults to remain Wi-Fi on disk")
    }

    func testRenderDevicePresetsAndCustomDimensionsRoundTrip() throws {
        // Exact 8 supported headsets, no legacy quest3_native.
        let expected: [(RenderDeviceSetting, String, Int, Int, [Int])] = [
            (.quest1, "quest1", 1440, 1600, [72]),
            (.quest2, "quest2", 1440, 1584, [72, 80, 90, 120]),
            (.quest3, "quest3", 1512, 1680, [72, 80, 90, 120]),
            (.quest3s, "quest3s", 1440, 1584, [72, 80, 90, 120]),
            (.questPro, "quest_pro", 1800, 1920, [72, 90]),
            (.pico4, "pico4", 1512, 1512, [72, 90]),
            (.avp, "avp", 3024, 3360, [90]),
            (.custom, "custom", 1512, 1680, [60, 72, 80, 90, 120]),
        ]
        try expect(RenderDeviceSetting.allCases.count == 8, "Expected exactly 8 RenderDeviceSetting cases")
        try expect(RenderDeviceSetting(rawValue: "quest3_native") == nil, "Expected legacy quest3_native to be removed")

        for (device, raw, width, height, rates) in expected {
            try expect(device.rawValue == raw, "Expected raw value \(raw)")
            try expect(device.baseEyeResolution.width == width && device.baseEyeResolution.height == height,
                       "Expected \(width)x\(height) for \(raw)")
            try expect(device.supportedRefreshRates == rates, "Expected refresh rates \(rates) for \(raw)")

            let parsed = OXRSysServerConfig.parse(from: "[streaming]\nrender_device = \"\(raw)\"\n")
            try expect(parsed.renderDevice == device, "Expected render_device \(raw) to parse")
            let merged = parsed.merged(into: OXRSysServerConfig.defaultText)
            try expect(merged.contains("render_device = \"\(raw)\""), "Expected render_device \(raw) serialization")
        }

        // Unknown / removed render_device falls back cleanly to quest3.
        let fallback = OXRSysServerConfig.parse(from: "[streaming]\nrender_device = \"quest3_native\"\n")
        try expect(fallback.renderDevice == .quest3, "Expected unknown render_device to fall back to quest3")

        // Custom render dimensions: defaultText, clamping [512, 4096], nearest 8-px alignment, round-trip.
        try expect(OXRSysServerConfig.defaultText.contains("custom_render_width = 1512"), "Expected custom_render_width in defaultText")
        try expect(OXRSysServerConfig.defaultText.contains("custom_render_height = 1680"), "Expected custom_render_height in defaultText")
        try expect(OXRSysServerConfig.normalizedCustomDimension(1512) == 1512, "Expected 1512 to stay 1512 (8-px aligned)")
        try expect(OXRSysServerConfig.normalizedCustomDimension(1515) == 1512, "Expected 1515 to round to 1512")
        try expect(OXRSysServerConfig.normalizedCustomDimension(1516) == 1520, "Expected 1516 to round to 1520")
        try expect(OXRSysServerConfig.normalizedCustomDimension(100) == 512, "Expected low dimension clamped to 512")
        try expect(OXRSysServerConfig.normalizedCustomDimension(9000) == 4096, "Expected high dimension clamped to 4096")

        let customParsed = OXRSysServerConfig.parse(from: """
        [streaming]
        render_device = "custom"
        custom_render_width = 2003
        custom_render_height = 5000
        resolution_scale = 0.50
        """)
        try expect(customParsed.renderDevice == .custom, "Expected custom render device")
        try expect(customParsed.customRenderWidth == 2000, "Expected 2003 aligned to 2000")
        try expect(customParsed.customRenderHeight == 4096, "Expected 5000 clamped to 4096")
        try expect(customParsed.effectiveEyeResolution.width == 2000 && customParsed.effectiveEyeResolution.height == 4096,
                   "Expected effectiveEyeResolution to use custom dimensions")
        try expect(customParsed.formattedScaleReadout(0.50) == "50% (1008×2048 / eye)",
                   "Expected formattedScaleReadout to use custom dimensions with 16-px encode alignment")

        let customSerialized = customParsed.merged(into: OXRSysServerConfig.defaultText)
        try expect(customSerialized.contains("custom_render_width = 2000"), "Expected custom_render_width serialization")
        try expect(customSerialized.contains("custom_render_height = 4096"), "Expected custom_render_height serialization")
        try expect(OXRSysServerConfig.parse(from: customSerialized) == customParsed, "Expected lossless custom dimension round-trip")
    }

    func testHeadsetDetectorAllSignalsAndPriority() throws {
        // ADB details / banners: Quest 3S MUST NOT be misclassified as Quest 3.
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "usb:1-1 product:panther model:Quest_3S device:panther") == .quest3s,
            "Expected panther / Quest_3S to detect as quest3s"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "ro.product.model=Meta Quest 3S;ro.product.device=panther") == .quest3s,
            "Expected Meta Quest 3S banner to detect as quest3s"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "model:Quest3S") == .quest3s,
            "Expected Quest3S without space to detect as quest3s"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "usb:1-1 product:eureka model:Quest_3 device:eureka") == .quest3,
            "Expected eureka / Quest_3 to detect as quest3"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "usb:1-1 product:seacliff model:Quest_Pro device:seacliff") == .questPro,
            "Expected seacliff / Quest_Pro to detect as questPro"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "usb:1-1 product:hollywood model:Quest_2 device:hollywood") == .quest2,
            "Expected hollywood / Quest_2 to detect as quest2"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "ro.product.model=Oculus Quest 2") == .quest2,
            "Expected Oculus Quest 2 to detect as quest2 rather than quest1"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "usb:1-1 product:monterey model:Quest device:monterey") == .quest1,
            "Expected monterey to detect as quest1"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "ro.product.model=Oculus Quest") == .quest1,
            "Expected Oculus Quest to detect as quest1"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "usb:1-1 product:PICO_4 model:A8110 device:phoenix") == .pico4,
            "Expected PICO_4 / phoenix / A8110 to detect as pico4"
        )
        try expect(
            HeadsetDetector.detect(fromAdbDetails: "model:A8150") == .pico4,
            "Expected Pico 4 model A8150 to detect as pico4"
        )

        // Both Quest 3 (eureka) and Quest 3S (panther) prefer USB Network; Quest 1/2/Pro/Pico 4 prefer USB ADB.
        let quest3Device = QuestUsbDevice(serial: "Q3", state: "device", details: "product:eureka model:Quest_3 device:eureka")
        let quest3sDevice = QuestUsbDevice(serial: "Q3S", state: "device", details: "product:panther model:Quest_3S device:panther")
        let quest2Device = QuestUsbDevice(serial: "Q2", state: "device", details: "product:hollywood model:Quest_2 device:hollywood")
        let pico4Device = QuestUsbDevice(serial: "P4", state: "device", details: "product:PICO_4 model:A8110 device:phoenix")
        try expect(quest3Device.detectedHeadset == .quest3 && quest3Device.prefersUsbNetwork && quest3Device.preferredUsbTransport == .usbNetwork,
                   "Expected Quest 3 to prefer USB Network")
        try expect(quest3sDevice.detectedHeadset == .quest3s && quest3sDevice.prefersUsbNetwork && quest3sDevice.preferredUsbTransport == .usbNetwork,
                   "Expected Quest 3S to prefer USB Network")
        try expect(quest2Device.detectedHeadset == .quest2 && !quest2Device.prefersUsbNetwork && quest2Device.preferredUsbTransport == .usbAdb,
                   "Expected Quest 2 to prefer USB ADB")
        try expect(pico4Device.detectedHeadset == .pico4 && !pico4Device.prefersUsbNetwork && pico4Device.preferredUsbTransport == .usbAdb,
                   "Expected Pico 4 to prefer USB ADB")

        // Passive IOKit USB descriptors (pre-ADB authorization).
        try expect(
            HeadsetDetector.detect(fromPassiveUsbDescriptor: PassiveUsbDeviceDescriptor(
                vendorID: HeadsetDetector.metaVendorID, productID: nil, productName: "Quest 3S", serialNumber: "S1"
            )) == .quest3s,
            "Expected passive Meta Quest 3S descriptor"
        )
        try expect(
            HeadsetDetector.detect(fromPassiveUsbDescriptor: PassiveUsbDeviceDescriptor(
                vendorID: HeadsetDetector.metaVendorID, productID: nil, productName: "Quest 3", serialNumber: "S2"
            )) == .quest3,
            "Expected passive Meta Quest 3 descriptor"
        )
        try expect(
            HeadsetDetector.detect(fromPassiveUsbDescriptor: PassiveUsbDeviceDescriptor(
                vendorID: HeadsetDetector.metaVendorID, productID: nil, productName: "Quest", serialNumber: "S3"
            )) == .quest1,
            "Expected passive Meta Quest 1 descriptor"
        )
        try expect(
            HeadsetDetector.detect(fromPassiveUsbDescriptor: PassiveUsbDeviceDescriptor(
                vendorID: HeadsetDetector.picoVendorID, productID: nil, productName: "PICO 4", serialNumber: "S4"
            )) == .pico4,
            "Expected passive Pico 4 descriptor"
        )
        try expect(
            HeadsetDetector.detect(fromPassiveUsbDescriptor: PassiveUsbDeviceDescriptor(
                vendorID: 0x05ac, productID: nil, productName: "Quest 3", serialNumber: nil
            )) == nil,
            "Expected non-Meta/Pico vendor ID to be ignored"
        )

        // Combined USB detection including Vision Pro USB Ethernet.
        let avpUsb = HeadsetDetector.detect(
            adbDevices: [],
            selectedSerial: nil,
            passiveUsbDevices: [],
            avpUsbDetected: true
        )
        try expect(avpUsb?.headset == .avp && avpUsb?.source == .avpUsbEthernet,
                   "Expected Vision Pro USB Ethernet to detect as .avp")

        // Live streaming mismatch classifier.
        try expect(HeadsetDetector.detect(fromClientName: "Meta Quest 3S", deviceType: .quest) == .quest3s,
                   "Expected live Meta Quest 3S classification")
        try expect(HeadsetDetector.detect(fromClientName: "Meta Quest 3", deviceType: .quest) == .quest3,
                   "Expected live Meta Quest 3 classification")
        try expect(HeadsetDetector.detect(fromClientName: "Quest", deviceType: .quest) == nil,
                   "Expected generic Quest client name not to cause false mismatch")
        try expect(HeadsetDetector.detect(fromClientName: "OXRSys Simulator", deviceType: .simulator) == nil,
                   "Expected simulator not to cause false mismatch")
        try expect(HeadsetDetector.detect(fromClientName: "OXRSys visionOS", deviceType: .visionPro) == .avp,
                   "Expected visionOS client to classify as .avp")
        try expect(HeadsetDetector.detect(fromClientName: "PICO 4", deviceType: .pico) == .pico4,
                   "Expected PICO 4 client to classify as .pico4")
    }

    func testUsbAutoDetectionNeverOverridesCustomAndLiveMismatchBanner() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-autodetect-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.wifiStatus = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")

        // Start on Quest 2 -> plug in Quest 3S -> auto-selects Quest 3S + USB Net and applies Quest 3S USB Net preset.
        model.selectHeadset(.quest2)
        try expect(model.activeHeadset == .quest2, "Expected initial Quest 2 selection")

        let quest3s = QuestUsbDevice(serial: "PANTHER1", state: "device", details: "product:panther model:Quest_3S device:panther")
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            adbStatus: .nativeServer,
            autoConfigureUsb: false
        )
        try expect(model.activeHeadset == .quest3s, "Expected Quest 3S USB plug-in to auto-select .quest3s")
        try expect(model.detectedUsbHeadset?.headset == .quest3s, "Expected detectedUsbHeadset == .quest3s")
        try expect(model.mainTransportSelection == .usbNetwork && model.effectiveTransport == .usbNcm,
                   "Expected Quest 3S attach to auto-select USB Net (usb_ncm)")
        try expect(model.serverConfig.renderDevice == .quest3s, "Expected renderDevice materialized to quest3s")
        try expect(model.serverConfig.bitrateMbps == 150, "Expected Quest 3S USB Net bitrate preset (150 Mbps)")
        try expect(model.serverConfig.transport == .usbNcm, "Expected transport = usb_ncm in TOML")

        let diskQuest3s = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskQuest3s.renderDevice == .quest3s && diskQuest3s.transport == .usbNcm && diskQuest3s.bitrateMbps == 150,
                   "Expected Quest 3S USB Net profile materialized on disk")

        // Unplug -> preserves usb_ncm for Wi-Fi failover + auto-reconnect and shows calm Wi-Fi fallback (NOT red error).
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        try expect(model.activeHeadset == .quest3s, "Expected unplugging cable to keep active headset")
        try expect(model.detectedUsbHeadset == nil, "Expected detectedUsbHeadset cleared on unplug")
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected unplug to preserve usb_ncm for Wi-Fi failover and automatic USB reconnection")
        try expect(model.mainTransportReadiness.isReady && model.mainTransportReadiness.tone == .wifiFallback,
                   "Expected calm Wi-Fi fallback on unplug")
        try expect(model.mainTransportReadiness.pillTitle == "Wi-Fi fallback", "Expected Wi-Fi fallback badge on unplug")

        // Plug in Apple Vision Pro USB Ethernet -> auto-selects .avp and .avpUsb preset.
        model.applyDetectedUsbState(adbDevices: [], avpUsbDetected: true, autoConfigureUsb: false)
        try expect(model.activeHeadset == .avp, "Expected Vision Pro USB Ethernet to auto-select .avp")
        try expect(model.mainTransportSelection == .avpUsb && model.effectiveTransport == .avpUsb,
                   "Expected Vision Pro USB to auto-select .avpUsb")
        try expect(model.serverConfig.bitrateMbps == 150 && model.serverConfig.encoder10Bit && abs(model.serverConfig.clientSharpening - 0.30) < 0.001,
                   "Expected Vision Pro AVP USB preset applied")

        // Switch to Custom -> plugging in Quest 3 or Pico 4 MUST NEVER overwrite .custom!
        model.selectHeadset(.custom)
        model.updateCustomRenderDimensions(width: 2048, height: 2048)
        let quest3 = QuestUsbDevice(serial: "EUREKA1", state: "device", details: "product:eureka model:Quest_3 device:eureka")
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: .nativeUsb, autoConfigureUsb: false)
        try expect(model.activeHeadset == .custom, "Expected Custom headset NEVER to be overwritten by USB auto-detection")
        try expect(model.serverConfig.renderDevice == .custom, "Expected renderDevice to stay .custom")
        try expect(model.serverConfig.customRenderWidth == 2048 && model.serverConfig.customRenderHeight == 2048,
                   "Expected custom dimensions preserved")
        try expect(model.detectedUsbHeadset?.headset == .quest3,
                   "Expected detected USB headset still displayed in status while Custom stays active")
        try expect(model.mainTransportSelection == .usbNetwork,
                   "Expected Quest 3 attach under Custom to select preferred USB Net transport")

        // Live streaming mismatch warning: active when streaming headset != activeHeadset (and activeHeadset != .custom).
        model.runtimeActivity = HomeRuntimeActivity(
            state: .streaming,
            transport: .wifi,
            deviceType: .quest,
            clientName: "Meta Quest 3"
        )
        try expect(model.streamingHeadsetMismatch == nil, "Expected no mismatch warning when activeHeadset == .custom")

        model.selectHeadset(.quest2)
        try expect(model.streamingHeadsetMismatch == .quest3, "Expected mismatch warning detecting Meta Quest 3 vs Quest 2 profile")

        model.selectHeadset(.quest3)
        try expect(model.streamingHeadsetMismatch == nil, "Expected mismatch warning cleared after switching to Meta Quest 3")
    }

    func testAutomaticUsbRoutingManualOverrideAndAutoReconnect() async throws {
        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let usbNetDisconnected = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "Not set up.")
        let readyNcm = QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16.")

        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-auto-routing-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.wifiStatus = wifiOn
        model.networkProbeOperation = { (wifiOn, false) }

        // 1) Quest 3 (eureka) AND Quest 3S (panther) both auto-select .usbNetwork and auto-trigger USB Net setup.
        for (label, expectedHeadset, serial, details) in [
            ("Quest 3", RenderDeviceSetting.quest3, "Q3-ROUTE", "product:eureka model:Quest_3 device:eureka"),
            ("Quest 3S", RenderDeviceSetting.quest3s, "Q3S-ROUTE", "product:panther model:Quest_3S device:panther"),
        ] {
            model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, usbNetworkStatus: usbNetDisconnected, autoConfigureUsb: false)
            model.serverConfig.transport = .wifi

            let setupEntered = DispatchSemaphore(value: 0)
            model.usbNetworkSetupOperation = { _, _ in
                setupEntered.signal()
                return (readyNcm, true)
            }
            let device = QuestUsbDevice(serial: serial, state: "device", details: details)
            model.applyDetectedUsbState(
                adbDevices: [device],
                adbStatus: .nativeUsb,
                usbNetworkStatus: usbNetDisconnected,
                autoConfigureUsb: true
            )
            try expect(model.activeHeadset == expectedHeadset, "Expected \(label) auto-selected")
            try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                       "Expected \(label) to auto-select USB Net")
            try await waitForSemaphore(setupEntered, message: "Expected \(label) attach to trigger USB Net setup")
            try await waitUntil("Expected \(label) USB Net setup to complete") {
                !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
            }
            try expect(model.mainTransportReadiness.secondaryCaption == "Wi-Fi fallback & auto-reconnect active",
                       "Expected positive fallback caption for \(label) when USB Net is ready")
        }

        // 2) Manual transport override to Wi-Fi while cable stays plugged in is respected across 5s polls,
        // and cleared on unplug so replug auto-selects USB Net again.
        let quest3s = QuestUsbDevice(serial: "Q3S-OVERRIDE", state: "device", details: "product:panther model:Quest_3S device:panther")
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, usbNetworkStatus: usbNetDisconnected, autoConfigureUsb: false)
        model.applyDetectedUsbState(adbDevices: [quest3s], adbStatus: .nativeUsb, usbNetworkStatus: readyNcm, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .usbNetwork, "Expected Quest 3S attached on USB Net")

        model.setMainTransportSelection(.wifi)
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected manual override to Wi-Fi")

        // Subsequent polls with the same attached cable MUST NOT fight the user.
        model.applyDetectedUsbState(adbDevices: [quest3s], adbStatus: .nativeUsb, usbNetworkStatus: usbNetDisconnected, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected 5s poll to respect manual Wi-Fi override while cable stays plugged in")

        // Manual override to USB ADB on Quest 3S while plugged in is also respected across 5s polls.
        model.setMainTransportSelection(.usbAdb)
        try expect(model.mainTransportSelection == .usbAdb && model.serverConfig.transport == .usbAdb,
                   "Expected manual override to USB ADB on Quest 3S")
        model.applyDetectedUsbState(adbDevices: [quest3s], adbStatus: .nativeUsb, usbNetworkStatus: usbNetDisconnected, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .usbAdb && model.serverConfig.transport == .usbAdb,
                   "Expected 5s poll to respect manual USB ADB override on Quest 3S while cable stays plugged in")

        // Unplug clears the manual override; replug auto-selects USB Net and runs USB setup again!
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, usbNetworkStatus: usbNetDisconnected, autoConfigureUsb: false)
        let replugEntered = DispatchSemaphore(value: 0)
        model.usbNetworkSetupOperation = { _, _ in
            replugEntered.signal()
            return (readyNcm, true)
        }
        model.applyDetectedUsbState(adbDevices: [quest3s], adbStatus: .nativeUsb, usbNetworkStatus: usbNetDisconnected, autoConfigureUsb: true)
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected replug after unplug to re-enable automatic USB Net selection")
        try await waitForSemaphore(replugEntered, message: "Expected replug to auto-trigger USB Net setup")
        try await waitUntil("Expected replug USB Net setup to finish") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }

        // 3) Cable disconnect while in USB Net shows calm Wi-Fi fallback and preserves usb_ncm,
        // then replugging automatically reconnects USB Net.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected usb_ncm preserved across cable disconnect")
        try expect(model.mainTransportReadiness.isReady && model.mainTransportReadiness.tone == .wifiFallback,
                   "Expected calm Wi-Fi fallback on disconnect")

        let reconnectEntered = DispatchSemaphore(value: 0)
        model.usbNetworkSetupOperation = { _, _ in
            reconnectEntered.signal()
            return (readyNcm, true)
        }
        model.applyDetectedUsbState(adbDevices: [quest3s], adbStatus: .nativeUsb, autoConfigureUsb: true)
        try await waitForSemaphore(reconnectEntered, message: "Expected cable replug to automatically re-run USB Net setup")
        try await waitUntil("Expected automatic USB Net reconnection to complete") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }

        // 4) Quest 1, Quest 2, Quest Pro, Pico 4 all auto-select .usbAdb on attach.
        let adbHeadsets: [(String, RenderDeviceSetting, String)] = [
            ("Quest 1", .quest1, "product:monterey model:Quest device:monterey"),
            ("Quest 2", .quest2, "product:hollywood model:Quest_2 device:hollywood"),
            ("Quest Pro", .questPro, "product:seacliff model:Quest_Pro device:seacliff"),
            ("Pico 4", .pico4, "product:PICO_4 model:A8110 device:phoenix"),
        ]
        for (label, expectedHeadset, details) in adbHeadsets {
            model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
            model.serverConfig.transport = .wifi
            let device = QuestUsbDevice(serial: "SER-\(label)", state: "device", details: details)
            model.applyDetectedUsbState(adbDevices: [device], adbStatus: .nativeServer, autoConfigureUsb: false)
            try expect(model.activeHeadset == expectedHeadset, "Expected \(label) auto-selected")
            try expect(model.mainTransportSelection == .usbAdb && model.serverConfig.transport == .usbAdb,
                       "Expected \(label) to auto-select USB ADB")
        }

        // 5) Vision Pro USB Ethernet auto-selects .avpUsb; switching to unsupported headset resets to .wifi.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        model.applyDetectedUsbState(adbDevices: [], avpUsbDetected: true, autoConfigureUsb: false)
        try expect(model.activeHeadset == .avp && model.mainTransportSelection == .avpUsb,
                   "Expected Vision Pro USB Ethernet to auto-select AVP + AVP USB")

        model.selectHeadset(.quest3)
        try expect(model.mainTransportSelection == .wifi && !model.avpUsbLink.isSelected,
                   "Expected switching AVP (AVP USB) -> Quest 3 to reset unsupported transport to Wi-Fi")

        model.serverConfig.transport = .usbNcm
        try expect(model.mainTransportSelection == .usbNetwork, "Expected Quest 3 on USB Net")
        model.selectHeadset(.pico4)
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected switching Quest 3 (USB Net) -> Pico 4 to reset unsupported transport to Wi-Fi")
    }

    func testUsbNetworkFailureFallsBackToUsbAdbWithoutLoopAndRejectsStaleResults() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-ncm-fallback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-fallback")
        let adbCounterFile = root.appendingPathComponent("adb-fallback-count")
        let enteredPrefix = root.appendingPathComponent("fb-adb-entered-").path
        let gatePrefix = root.appendingPathComponent("fb-adb-gate-").path
        let finishedPrefix = root.appendingPathComponent("fb-adb-finished-").path
        try Data("0\n".utf8).write(to: adbCounterFile)
        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              echo "PANTHER-FB device usb:1-1 product:panther model:Quest_3S device:panther transport_id:4"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              n=$(cat "\(adbCounterFile.path)")
              n=$((n + 1))
              echo "$n" > "\(adbCounterFile.path)"
              touch "\(enteredPrefix)$n"
              tries=0
              while [ -f "\(gatePrefix)$n" ] && [ "$tries" -lt 250 ]; do
                sleep 0.02
                tries=$((tries + 1))
              done
              echo "UsbFfs tcp:9944 tcp:9944"
              echo "UsbFfs tcp:9945 tcp:9945"
              echo "UsbFfs tcp:9946 tcp:9946"
              echo "UsbFfs tcp:9948 tcp:9948"
              touch "\(finishedPrefix)$n"
              exit 0
            fi
            exit 0
            """
        )

        final class CountingNcmOp: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var count = 0
            nonisolated(unsafe) var shouldSucceed = false
            nonisolated(unsafe) var enteredGate: DispatchSemaphore?
            nonisolated(unsafe) var releaseGate: DispatchSemaphore?
            nonisolated(unsafe) var completedGate: DispatchSemaphore?

            nonisolated var callCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }

            nonisolated func run() -> (QuestUsbNetworkStatus, Bool) {
                lock.lock()
                count += 1
                let succeed = shouldSucceed
                let entered = enteredGate
                let release = releaseGate
                let completed = completedGate
                lock.unlock()

                entered?.signal()
                if let release {
                    _ = release.wait(timeout: .now() + 5)
                }
                defer { completed?.signal() }
                if succeed {
                    return (
                        QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16."),
                        true
                    )
                }
                return (
                    QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "CDC-NCM interface unavailable."),
                    false
                )
            }
        }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        model.wifiStatus = wifiOn
        model.setCustomAdbPathText(adbURL.path)

        let ncmOp = CountingNcmOp()
        model.usbNetworkSetupOperation = { _, _ in ncmOp.run() }

        let quest3s = QuestUsbDevice(
            serial: "PANTHER-FB",
            state: "device",
            details: "usb:1-1 product:panther model:Quest_3S device:panther transport_id:4"
        )
        let customAdbStatus = HomeAdbStatus.available(at: adbURL.path, isCustom: true)

        // 1) Quest 3S attaches -> auto-selects USB Net -> NCM fails -> automatically falls back to USB ADB,
        // materializes (quest3s, usb_adb) profile (120 Mbps), runs ADB reverse setup, and shows informative status.
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            adbStatus: customAdbStatus,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected USB Net failure to automatically fall back to USB ADB and finish reverse setup") {
            model.mainTransportSelection == .usbAdb
                && model.serverConfig.transport == .usbAdb
                && !model.isUsbSetupInProgress
                && Set(QuestUsbBridge.reversePorts).isSubset(of: model.selectedQuestUsbReversePorts)
        }
        try expect(ncmOp.callCount == 1, "Expected exactly 1 NCM attempt before fallback")
        try expect(model.activeHeadset == .quest3s, "Expected active headset to stay Quest 3S")
        try expect(model.serverConfig.bitrateMbps == 120, "Expected (quest3s, usb_adb) profile materialized (120 Mbps)")
        try expect(model.statusMessage.contains("USB Network unavailable") && model.statusMessage.contains("USB ADB"),
                   "Expected clear informative fallback status message, got: \(model.statusMessage)")
        try expect(model.errorMessage == nil, "Expected automatic fallback not to trigger a modal error alert")
        let diskFallback = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskFallback.transport == .usbAdb && diskFallback.bitrateMbps == 120,
                   "Expected fallback usb_adb transport and profile persisted on disk")

        // 2) Subsequent 5s polls with the same attached Quest 3S MUST NOT retry USB Net (zero infinite loop!).
        for _ in 0..<3 {
            model.applyDetectedUsbState(
                adbDevices: [quest3s],
                reversePorts: Set(QuestUsbBridge.reversePorts),
                adbStatus: customAdbStatus,
                autoConfigureUsb: true
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        try expect(ncmOp.callCount == 1, "Expected zero infinite NCM retries on the same attached device")
        try expect(model.mainTransportSelection == .usbAdb && model.serverConfig.transport == .usbAdb,
                   "Expected transport to remain USB ADB after fallback")

        // 3) Explicit user click on USB Net retries NCM once and falls back again cleanly without looping.
        model.setMainTransportSelection(.usbNetwork)
        try await waitUntil("Expected manual USB Net retry to fall back cleanly to USB ADB") {
            ncmOp.callCount == 2 && model.mainTransportSelection == .usbAdb && !model.isUsbSetupInProgress
        }
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            reversePorts: Set(QuestUsbBridge.reversePorts),
            adbStatus: customAdbStatus,
            autoConfigureUsb: true
        )
        try expect(ncmOp.callCount == 2, "Expected fallback guard re-armed after manual retry")

        // 4) Unplug clears fallback guard -> replug tries USB Net fresh and succeeds when NCM is available.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        try expect(model.mainTransportReadiness.isReady && model.mainTransportReadiness.tone == .wifiFallback,
                   "Expected calm Wi-Fi fallback after unplug")

        ncmOp.shouldSucceed = true
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            adbStatus: customAdbStatus,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected replug to try USB Net fresh and succeed") {
            ncmOp.callCount == 3 && !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected USB Net active after successful replug")

        // 5) Stale-result rejection: if user switches to Wi-Fi while NCM setup is in flight and NCM fails,
        // the stale failure MUST NOT trigger fallback to USB ADB!
        ncmOp.shouldSucceed = false
        let enteredStaleNcm = DispatchSemaphore(value: 0)
        let releaseStaleNcm = DispatchSemaphore(value: 0)
        let completedStaleNcm = DispatchSemaphore(value: 0)
        defer { releaseStaleNcm.signal() }
        ncmOp.enteredGate = enteredStaleNcm
        ncmOp.releaseGate = releaseStaleNcm
        ncmOp.completedGate = completedStaleNcm

        model.setMainTransportSelection(.usbNetwork)
        try await waitForSemaphore(enteredStaleNcm, message: "Expected gated NCM setup to enter")
        model.setMainTransportSelection(.wifi)
        try expect(!model.isUsbNetworkSetupInProgress && model.mainTransportSelection == .wifi,
                   "Expected switching to Wi-Fi to invalidate in-flight NCM setup")

        releaseStaleNcm.signal()
        try await waitForSemaphore(completedStaleNcm, message: "Expected stale NCM setup to exit")
        try await Task.sleep(for: .milliseconds(100))
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi && !model.isUsbSetupInProgress,
                   "Expected stale NCM failure NOT to trigger USB ADB fallback")

        // 5b) Changing USB serial mid-flight while NCM setup is running also rejects stale failure without fallback.
        let enteredSerialStale = DispatchSemaphore(value: 0)
        let releaseSerialStale = DispatchSemaphore(value: 0)
        let completedSerialStale = DispatchSemaphore(value: 0)
        defer { releaseSerialStale.signal() }
        ncmOp.enteredGate = enteredSerialStale
        ncmOp.releaseGate = releaseSerialStale
        ncmOp.completedGate = completedSerialStale

        model.setMainTransportSelection(.usbNetwork)
        try await waitForSemaphore(enteredSerialStale, message: "Expected serial-stale NCM setup to enter")
        model.setSelectedQuestUsbSerial("PANTHER-OTHER")
        try expect(!model.isUsbNetworkSetupInProgress && model.mainTransportSelection == .usbNetwork,
                   "Expected serial change to invalidate in-flight NCM setup")

        releaseSerialStale.signal()
        try await waitForSemaphore(completedSerialStale, message: "Expected serial-stale NCM setup to exit")
        try await Task.sleep(for: .milliseconds(100))
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm && !model.isUsbSetupInProgress,
                   "Expected stale NCM failure after serial change NOT to trigger USB ADB fallback")
        model.applyDetectedUsbState(adbDevices: [quest3s], adbStatus: customAdbStatus, autoConfigureUsb: false)
        model.setMainTransportSelection(.wifi)

        // Wait for the Wi-Fi refresh kicked off in step 5 to finish so the fake-adb counter is quiet.
        try await waitUntil("Expected Wi-Fi refresh after step 5 to settle") {
            let count = Int((try? String(contentsOf: adbCounterFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            return count >= 3 && !model.selectedQuestUsbReversePorts.isEmpty
        }

        // 6) Stale-result rejection during fallback ADB setup:
        // (a) Switching headset Quest 3S -> AVP while fallback ADB setup is in flight rejects stale ports & status.
        ncmOp.enteredGate = nil
        ncmOp.releaseGate = nil
        ncmOp.completedGate = nil
        let nextAdbIndexA = (Int((try String(contentsOf: adbCounterFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) + 1
        let gateFallbackAdbA = URL(fileURLWithPath: "\(gatePrefix)\(nextAdbIndexA)")
        let enteredFallbackAdbA = URL(fileURLWithPath: "\(enteredPrefix)\(nextAdbIndexA)")
        let finishedFallbackAdbA = URL(fileURLWithPath: "\(finishedPrefix)\(nextAdbIndexA)")
        try Data().write(to: gateFallbackAdbA)
        defer { try? FileManager.default.removeItem(at: gateFallbackAdbA) }

        model.selectedQuestUsbReversePorts = []
        model.setMainTransportSelection(.usbNetwork)
        try await waitUntil("Expected fallback ADB setup (headset switch) to enter") {
            FileManager.default.fileExists(atPath: enteredFallbackAdbA.path)
        }
        try expect(model.mainTransportSelection == .usbAdb && model.isUsbSetupInProgress,
                   "Expected fallback ADB setup in flight")

        model.selectHeadset(.avp)
        try expect(!model.isUsbSetupInProgress && model.activeHeadset == .avp && model.mainTransportSelection == .wifi,
                   "Expected switching to AVP to cancel in-flight fallback ADB setup and reset to Wi-Fi")
        let avpStatusAfterCancel = model.statusMessage

        try? FileManager.default.removeItem(at: gateFallbackAdbA)
        try await waitUntil("Expected stale fallback ADB setup (headset switch) to exit") {
            FileManager.default.fileExists(atPath: finishedFallbackAdbA.path)
        }
        try await Task.sleep(for: .milliseconds(100))
        try expect(model.activeHeadset == .avp && model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected stale fallback ADB completion not to alter AVP or transport")
        try expect(model.selectedQuestUsbReversePorts.isEmpty,
                   "Expected stale fallback ADB completion not to mutate reverse ports")
        try expect(model.statusMessage == avpStatusAfterCancel,
                   "Expected stale fallback ADB completion not to overwrite statusMessage")

        // (b) Switching USB ADB -> Wi-Fi while fallback ADB setup is in flight keeps Wi-Fi on disk and rejects stale status.
        model.selectHeadset(.quest3s)
        let nextAdbIndexB = (Int((try String(contentsOf: adbCounterFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) + 1
        let gateFallbackAdbB = URL(fileURLWithPath: "\(gatePrefix)\(nextAdbIndexB)")
        let enteredFallbackAdbB = URL(fileURLWithPath: "\(enteredPrefix)\(nextAdbIndexB)")
        let finishedFallbackAdbB = URL(fileURLWithPath: "\(finishedPrefix)\(nextAdbIndexB)")
        try Data().write(to: gateFallbackAdbB)
        defer { try? FileManager.default.removeItem(at: gateFallbackAdbB) }

        model.setMainTransportSelection(.usbNetwork)
        try await waitUntil("Expected fallback ADB setup (transport switch) to enter") {
            FileManager.default.fileExists(atPath: enteredFallbackAdbB.path)
        }
        try expect(model.mainTransportSelection == .usbAdb && model.isUsbSetupInProgress,
                   "Expected second fallback ADB setup in flight")

        model.setMainTransportSelection(.wifi)
        try expect(!model.isUsbSetupInProgress && model.mainTransportSelection == .wifi,
                   "Expected switching to Wi-Fi to cancel in-flight fallback ADB setup")
        let wifiStatusAfterCancel = model.statusMessage

        try? FileManager.default.removeItem(at: gateFallbackAdbB)
        try await waitUntil("Expected stale fallback ADB setup (transport switch) to exit") {
            FileManager.default.fileExists(atPath: finishedFallbackAdbB.path)
        }
        try await Task.sleep(for: .milliseconds(100))
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected stale fallback ADB completion not to revert Wi-Fi selection")
        try expect(model.statusMessage == wifiStatusAfterCancel,
                   "Expected stale fallback ADB completion not to overwrite Wi-Fi statusMessage")
        let diskAfterWifiCancel = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterWifiCancel.transport == .wifi,
                   "Expected Wi-Fi transport preserved on disk after cancelling fallback ADB setup")
    }

    func testPerHeadsetTransportProfileDefaultsPersistenceAndReset() throws {
        // Verify curated built-in defaults for all 8 headsets x transports.
        let q1Wifi = HeadsetProfilePresets.defaults(for: .quest1, transport: .wifi)
        try expect(q1Wifi.refreshRateHz == 72 && q1Wifi.bitrateMbps == 40 && q1Wifi.resolutionScale == 0.85
            && q1Wifi.foveatedEncodingPreset == .off && q1Wifi.keyframeIntervalSec == 2
            && q1Wifi.sendPacingMs == 3.0 && q1Wifi.sendPacingKeyframeMs == 6.0, "Expected Quest 1 Wi-Fi preset")
        let q1Adb = HeadsetProfilePresets.defaults(for: .quest1, transport: .usbAdb)
        try expect(q1Adb.refreshRateHz == 72 && q1Adb.bitrateMbps == 80 && q1Adb.resolutionScale == 1.0
            && q1Adb.foveatedEncodingPreset == .off && q1Adb.keyframeIntervalSec == 5
            && q1Adb.sendPacingMs == 0.0 && q1Adb.sendPacingKeyframeMs == 0.0, "Expected Quest 1 USB ADB preset")
        for profile in [q1Wifi, q1Adb] {
            XCTAssertFalse(profile.passthroughEnabled)
            XCTAssertFalse(profile.appAlphaBlendPassthrough)
            var saved = profile
            saved.passthroughEnabled = true
            saved.appAlphaBlendPassthrough = true
            XCTAssertEqual(saved.normalized(for: .quest1), profile)
        }

        let q2Wifi = HeadsetProfilePresets.defaults(for: .quest2, transport: .wifi)
        try expect(q2Wifi.refreshRateHz == 72 && q2Wifi.bitrateMbps == 50 && q2Wifi.foveatedEncodingPreset == .medium, "Expected Quest 2 Wi-Fi preset")
        let q2Adb = HeadsetProfilePresets.defaults(for: .quest2, transport: .usbAdb)
        try expect(q2Adb.bitrateMbps == 100 && q2Adb.foveatedEncodingPreset == .light, "Expected Quest 2 USB ADB preset")
        let q2Ncm = HeadsetProfilePresets.defaults(for: .quest2, transport: .usbNcm)
        try expect(q2Ncm.bitrateMbps == 120 && q2Ncm.foveatedEncodingPreset == .light, "Expected Quest 2 USB Net preset")

        let q3Wifi = HeadsetProfilePresets.defaults(for: .quest3, transport: .wifi)
        try expect(q3Wifi.refreshRateHz == 90 && q3Wifi.bitrateMbps == 70 && q3Wifi.foveatedEncodingPreset == .medium, "Expected Quest 3 Wi-Fi preset")
        let q3Adb = HeadsetProfilePresets.defaults(for: .quest3, transport: .usbAdb)
        try expect(q3Adb.bitrateMbps == 120 && q3Adb.foveatedEncodingPreset == .light, "Expected Quest 3 USB ADB preset")
        let q3Ncm = HeadsetProfilePresets.defaults(for: .quest3, transport: .usbNcm)
        try expect(q3Ncm.bitrateMbps == 150 && q3Ncm.foveatedEncodingPreset == .light && q3Ncm.keyframeIntervalSec == 5 && q3Ncm.sendPacingMs == 0.0,
                   "Expected Quest 3 USB Net preset")

        let q3sWifi = HeadsetProfilePresets.defaults(for: .quest3s, transport: .wifi)
        try expect(q3sWifi.refreshRateHz == 90 && q3sWifi.bitrateMbps == 65 && q3sWifi.foveatedEncodingPreset == .medium, "Expected Quest 3S Wi-Fi preset")
        let q3sNcm = HeadsetProfilePresets.defaults(for: .quest3s, transport: .usbNcm)
        try expect(q3sNcm.bitrateMbps == 150 && q3sNcm.foveatedEncodingPreset == .light, "Expected Quest 3S USB Net preset")

        let qProWifi = HeadsetProfilePresets.defaults(for: .questPro, transport: .wifi)
        try expect(qProWifi.refreshRateHz == 90 && qProWifi.bitrateMbps == 70 && qProWifi.foveatedEncodingPreset == .medium, "Expected Quest Pro Wi-Fi preset")
        let picoWifi = HeadsetProfilePresets.defaults(for: .pico4, transport: .wifi)
        try expect(picoWifi.refreshRateHz == 90 && picoWifi.bitrateMbps == 70 && picoWifi.foveatedEncodingPreset == .medium, "Expected Pico 4 Wi-Fi preset")
        let picoAdb = HeadsetProfilePresets.defaults(for: .pico4, transport: .usbAdb)
        try expect(picoAdb.bitrateMbps == 120 && picoAdb.foveatedEncodingPreset == .light, "Expected Pico 4 USB ADB preset")

        let avpWifi = HeadsetProfilePresets.defaults(for: .avp, transport: .wifi)
        try expect(avpWifi.refreshRateHz == 90 && avpWifi.bitrateMbps == 100 && avpWifi.foveatedEncodingPreset == .mediumPlus
            && avpWifi.encoder10Bit && abs(avpWifi.clientSharpening - 0.30) < 0.001, "Expected AVP Wi-Fi preset")
        let avpUsb = HeadsetProfilePresets.defaults(for: .avp, transport: .avpUsb)
        try expect(avpUsb.refreshRateHz == 90 && avpUsb.bitrateMbps == 150 && avpUsb.foveatedEncodingPreset == .light
            && avpUsb.encoder10Bit && abs(avpUsb.clientSharpening - 0.30) < 0.001 && avpUsb.keyframeIntervalSec == 5 && avpUsb.sendPacingMs == 0.0,
            "Expected AVP USB preset")

        let customWifi = HeadsetProfilePresets.defaults(for: .custom, transport: .wifi)
        let customAdb = HeadsetProfilePresets.defaults(for: .custom, transport: .usbAdb)
        let customNcm = HeadsetProfilePresets.defaults(for: .custom, transport: .usbNcm)
        let customAvpUsb = HeadsetProfilePresets.defaults(for: .custom, transport: .avpUsb)
        try expect(customWifi.bitrateMbps == 70 && customAdb.bitrateMbps == 120 && customNcm.bitrateMbps == 150 && customAvpUsb.bitrateMbps == 150,
                   "Expected Custom per-transport bitrate presets")

        // Test persistence, profile switching, TOML materialization, global settings isolation, and Reset Profile.
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-profiles-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )

        // Set global settings that must remain isolated from per-headset profile switches and resets.
        model.updateGlobalConfig {
            $0.fileLogging = false
            $0.questLogcat = true
        }
        try expect(!model.isActiveProfileCustomized, "Expected global edits not to mark headset profile as customized")

        // Customize Quest 3 Wi-Fi profile.
        model.selectHeadset(.quest3)
        model.setMainTransportSelection(.wifi)
        try expect(model.serverConfig.passthroughEnabled && model.serverConfig.appAlphaBlendPassthrough,
                   "Expected Quest 3 Wi-Fi preset to enable passthrough by default")
        model.updateStreamingConfig {
            $0.bitrateMbps = 88
            $0.refreshRateHz = 120
            $0.passthroughEnabled = false
        }
        try expect(!model.serverConfig.passthroughEnabled && !model.serverConfig.appAlphaBlendPassthrough,
                   "Expected disabling passthrough to keep app alpha blend synced")
        model.saveStructuredConfig()
        try expect(model.isActiveProfileCustomized, "Expected Quest 3 Wi-Fi to be customized")

        // Switch to Vision Pro Wi-Fi, customize it separately.
        model.selectHeadset(.avp)
        try expect(model.serverConfig.bitrateMbps == 100 && model.serverConfig.refreshRateHz == 90
            && model.serverConfig.encoder10Bit && !model.serverConfig.passthroughEnabled
            && !model.serverConfig.appAlphaBlendPassthrough,
            "Expected AVP Wi-Fi preset on switch")
        model.updateStreamingConfig {
            $0.bitrateMbps = 135
            $0.clientSharpening = 0.45
        }
        model.saveStructuredConfig()

        // Switch back to Quest 3 Wi-Fi -> custom overrides restored!
        model.selectHeadset(.quest3)
        try expect(model.serverConfig.bitrateMbps == 88 && model.serverConfig.refreshRateHz == 120
            && !model.serverConfig.passthroughEnabled && !model.serverConfig.appAlphaBlendPassthrough,
            "Expected Quest 3 Wi-Fi overrides preserved across headset switch")
        try expect(!model.serverConfig.fileLogging && model.serverConfig.questLogcat,
                   "Expected global settings preserved across headset switches")

        // Reload a fresh model from disk -> both headset profiles and activeHeadset survive!
        let reloaded = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        try expect(reloaded.activeHeadset == .quest3, "Expected activeHeadset reloaded from headset_profiles.json")
        try expect(reloaded.serverConfig.bitrateMbps == 88 && reloaded.serverConfig.refreshRateHz == 120,
                   "Expected Quest 3 Wi-Fi overrides reloaded from headset_profiles.json")

        // Reset ONLY active profile (Quest 3 Wi-Fi) -> AVP Wi-Fi override & global settings MUST remain untouched!
        reloaded.resetActiveHeadsetProfile()
        try expect(!reloaded.isActiveProfileCustomized, "Expected Quest 3 Wi-Fi reset back to preset")
        try expect(reloaded.serverConfig.bitrateMbps == 70 && reloaded.serverConfig.refreshRateHz == 90
            && reloaded.serverConfig.passthroughEnabled && reloaded.serverConfig.appAlphaBlendPassthrough,
            "Expected Quest 3 Wi-Fi values restored to built-in preset")
        try expect(!reloaded.serverConfig.fileLogging && reloaded.serverConfig.questLogcat,
                   "Expected Reset Profile not to alter global settings")

        let tomlAfterReset = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(tomlAfterReset.bitrateMbps == 70 && tomlAfterReset.refreshRateHz == 90,
                   "Expected Reset Profile materialized to oxrsys-runtime.toml")

        reloaded.selectHeadset(.avp)
        try expect(reloaded.serverConfig.bitrateMbps == 135 && abs(reloaded.serverConfig.clientSharpening - 0.45) < 0.001,
                   "Expected Reset Profile on Quest 3 not to wipe Vision Pro Wi-Fi overrides")
    }

    func testHeadsetCapabilityFilteringAndScopedTransports() throws {
        // Vision Pro hides all Quest / ADB / USB Net / Passthrough features and keeps AVP-only features.
        let avp = RenderDeviceSetting.avp
        try expect(avp.supportsTenBitHEVC && avp.supportsVisionProSharpening && avp.supportsAvpUsb,
                   "Expected AVP to support 10-bit HEVC, sharpening, and AVP USB")
        try expect(!avp.supportsUsbAdb && !avp.supportsUsbNetwork && !avp.supportsQuestPassthrough
            && !avp.supportsAppAlphaBlendPassthrough && !avp.supportsClientFoveation
            && !avp.supportsClientUpscaling && !avp.supportsPoseWarpReprojection
            && !avp.hasQuestWifiBitrateCap,
            "Expected AVP to hide all Quest/ADB/Passthrough capabilities")
        try expect(avp.availableAbrModes == [.off, .bitrate], "Expected AVP ABR modes to exclude Quest USB ADB full mode")
        try expect(!avp.supportsDynamicResolution, "Expected AVP not to support dynamic resolution")
        try expect(avp.allowedPrimaryTransports == [.wifi, .avpUsb], "Expected AVP scoped transports (no Auto)")
        try expect(avp.preferredUsbTransport == .avpUsb, "Expected AVP preferred USB transport == .avpUsb")

        // Quest family hides all AVP-only features.
        for quest in [RenderDeviceSetting.quest1, .quest2, .quest3, .quest3s, .questPro] {
            try expect(!quest.supportsTenBitHEVC && !quest.supportsVisionProSharpening && !quest.supportsAvpUsb,
                       "Expected \(quest.rawValue) to hide AVP-only features")
            XCTAssertEqual(quest.supportsQuestPassthrough, quest != .quest1)
            XCTAssertEqual(quest.supportsAppAlphaBlendPassthrough, quest != .quest1)
            try expect(quest.supportsClientFoveation && quest.supportsClientUpscaling
                && quest.supportsPoseWarpReprojection && quest.hasQuestWifiBitrateCap
                && quest.supportsDynamicResolution,
                "Expected \(quest.rawValue) to expose Quest capabilities")
        }
        for threeModeQuest in [RenderDeviceSetting.quest2, .quest3, .quest3s, .questPro] {
            try expect(threeModeQuest.allowedPrimaryTransports == [.wifi, .usbAdb, .usbNetwork],
                       "Expected \(threeModeQuest.rawValue) to expose exact 3 transport modes")
        }
        try expect(RenderDeviceSetting.quest3.preferredUsbTransport == .usbNetwork, "Expected Quest 3 preferred USB == .usbNetwork")
        try expect(RenderDeviceSetting.quest3s.preferredUsbTransport == .usbNetwork, "Expected Quest 3S preferred USB == .usbNetwork")
        try expect(RenderDeviceSetting.quest2.preferredUsbTransport == .usbAdb, "Expected Quest 2 preferred USB == .usbAdb")
        try expect(RenderDeviceSetting.questPro.preferredUsbTransport == .usbAdb, "Expected Quest Pro preferred USB == .usbAdb")
        try expect(RenderDeviceSetting.quest1.preferredUsbTransport == .usbAdb, "Expected Quest 1 preferred USB == .usbAdb")
        try expect(RenderDeviceSetting.quest1.allowedPrimaryTransports == [.wifi, .usbAdb],
                   "Expected Quest 1 to expose Wi-Fi + USB ADB only")
        try expect(!RenderDeviceSetting.quest1.supportsUsbNetwork, "Expected Quest 1 not to support USB Net")

        // Pico 4 hides USB Net, AVP, and Quest passthrough.
        let pico = RenderDeviceSetting.pico4
        try expect(!pico.supportsUsbNetwork && !pico.supportsAvpUsb && !pico.supportsTenBitHEVC
            && !pico.supportsVisionProSharpening && !pico.supportsQuestPassthrough
            && !pico.supportsAppAlphaBlendPassthrough && !pico.hasQuestWifiBitrateCap,
            "Expected Pico 4 to hide USB Net, AVP, and Quest passthrough features")
        try expect(pico.supportsUsbAdb && pico.supportsDynamicResolution && pico.supportsClientFoveation && pico.supportsClientUpscaling,
                   "Expected Pico 4 to support USB ADB and client processing")
        try expect(pico.allowedPrimaryTransports == [.wifi, .usbAdb], "Expected Pico 4 scoped transports")
        try expect(pico.preferredUsbTransport == .usbAdb, "Expected Pico 4 preferred USB == .usbAdb")

        // Custom exposes all 4 transports and all refresh rates.
        try expect(RenderDeviceSetting.custom.allowedPrimaryTransports == [.wifi, .usbAdb, .usbNetwork, .avpUsb],
                   "Expected Custom to expose all 4 transports (no Auto)")
        try expect(RenderDeviceSetting.custom.supportedRefreshRates == [60, 72, 80, 90, 120],
                   "Expected Custom to expose all refresh rates")
    }

    func testHeadsetSwitchRejectsStaleUsbNetworkAndUsbAdbSetup() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-headset-switch-stale-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        let readyNcm = QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16.")
        let idleNcm = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "Not configured")
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-STALE",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )

        // 1) Auto-triggered USB Network setup in flight on Quest 3 -> switch to AVP (disallows .usbNetwork).
        let enteredAutoNcm = DispatchSemaphore(value: 0)
        let releaseAutoNcm = DispatchSemaphore(value: 0)
        let completedAutoNcm = DispatchSemaphore(value: 0)
        defer { releaseAutoNcm.signal() }
        model.usbNetworkSetupOperation = { _, _ in
            enteredAutoNcm.signal()
            _ = releaseAutoNcm.wait(timeout: .now() + 5)
            defer { completedAutoNcm.signal() }
            return (readyNcm, true)
        }

        model.applyDetectedUsbState(
            adbDevices: [quest3],
            adbStatus: .nativeUsb,
            usbNetworkStatus: idleNcm,
            autoConfigureUsb: true
        )
        try expect(model.activeHeadset == .quest3, "Expected Quest 3 active before switch")
        try expect(model.isUsbNetworkSetupInProgress, "Expected auto USB Network setup to start")
        try await waitForSemaphore(enteredAutoNcm, message: "Expected auto USB Network setup to enter")

        model.selectHeadset(.avp)
        try expect(!model.isUsbNetworkSetupInProgress, "Expected headset switch to invalidate USB Network setup")
        try expect(model.activeHeadset == .avp && model.mainTransportSelection == .wifi,
                   "Expected AVP to reset unsupported USB Net to Wi-Fi")
        let avpStatusMessage = model.statusMessage

        releaseAutoNcm.signal()
        try await waitForSemaphore(completedAutoNcm, message: "Expected stale USB Network task to finish")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.activeHeadset == .avp, "Expected activeHeadset to stay AVP")
        try expect(!model.usbNetworkStatus.isReady, "Expected stale USB Network result not to mutate usbNetworkStatus")
        try expect(model.serverConfig.transport == .wifi, "Expected transport to remain Wi-Fi")
        try expect(model.statusMessage == avpStatusMessage, "Expected stale USB Network result not to overwrite statusMessage")

        // 2) Explicit USB Network setup in flight on Quest 3 -> switch to Quest 2 (both allow .usbNetwork).
        model.selectHeadset(.quest3)
        let enteredExplicitNcm = DispatchSemaphore(value: 0)
        let releaseExplicitNcm = DispatchSemaphore(value: 0)
        let completedExplicitNcm = DispatchSemaphore(value: 0)
        defer { releaseExplicitNcm.signal() }
        model.usbNetworkSetupOperation = { _, _ in
            enteredExplicitNcm.signal()
            _ = releaseExplicitNcm.wait(timeout: .now() + 5)
            defer { completedExplicitNcm.signal() }
            return (readyNcm, true)
        }

        model.setMainTransportSelection(.usbNetwork)
        try expect(model.isUsbNetworkSetupInProgress && model.mainTransportSelection == .usbNetwork,
                   "Expected explicit USB Network setup on Quest 3")
        try await waitForSemaphore(enteredExplicitNcm, message: "Expected explicit USB Network setup to enter")

        model.selectHeadset(.quest2)
        try expect(!model.isUsbNetworkSetupInProgress, "Expected Quest 3 -> Quest 2 switch to invalidate USB Network setup")
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected Quest 2 to keep allowed USB Network transport")
        let quest2StatusMessage = model.statusMessage

        releaseExplicitNcm.signal()
        try await waitForSemaphore(completedExplicitNcm, message: "Expected stale explicit USB Network task to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.activeHeadset == .quest2, "Expected activeHeadset to remain Quest 2")
        try expect(!model.usbNetworkStatus.isReady, "Expected stale explicit USB Network result not to mutate usbNetworkStatus")
        try expect(model.statusMessage == quest2StatusMessage,
                   "Expected stale explicit USB Network result not to overwrite Quest 2 statusMessage")
        let diskAfterQuest2 = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterQuest2.renderDevice == .quest2 && diskAfterQuest2.transport == .usbNcm,
                   "Expected disk config to stay Quest 2 + usb_ncm")

        // 3) Explicit and auto USB ADB setup in flight on Quest 2 -> switch to Pico 4 / AVP.
        let adbURL = root.appendingPathComponent("fake-adb-headset-switch")
        let counterFile = root.appendingPathComponent("adb-switch-count")
        let enteredPrefix = root.appendingPathComponent("adb-entered-").path
        let gatePrefix = root.appendingPathComponent("adb-gate-").path
        let finishedPrefix = root.appendingPathComponent("adb-finished-").path
        try Data("0\n".utf8).write(to: counterFile)
        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              echo "1WMHH000000002 device usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              n=$(cat "\(counterFile.path)")
              n=$((n + 1))
              echo "$n" > "\(counterFile.path)"
              touch "\(enteredPrefix)$n"
              tries=0
              while [ -f "\(gatePrefix)$n" ] && [ "$tries" -lt 250 ]; do
                sleep 0.02
                tries=$((tries + 1))
              done
              echo "UsbFfs tcp:9944 tcp:9944"
              echo "UsbFfs tcp:9945 tcp:9945"
              echo "UsbFfs tcp:9946 tcp:9946"
              echo "UsbFfs tcp:9948 tcp:9948"
              touch "\(finishedPrefix)$n"
              exit 0
            fi
            exit 0
            """
        )

        model.setCustomAdbPathText(adbURL.path)
        let gate1 = URL(fileURLWithPath: "\(gatePrefix)1")
        let entered1 = URL(fileURLWithPath: "\(enteredPrefix)1")
        let finished1 = URL(fileURLWithPath: "\(finishedPrefix)1")
        try Data().write(to: gate1)
        defer { try? FileManager.default.removeItem(at: gate1) }

        model.selectHeadset(.quest2)
        model.setMainTransportSelection(.usbAdb)
        try expect(model.isUsbSetupInProgress && model.mainTransportSelection == .usbAdb,
                   "Expected explicit USB ADB setup on Quest 2")
        try await waitUntil("Expected explicit USB ADB setup to enter") {
            FileManager.default.fileExists(atPath: entered1.path)
        }

        // Switch Quest 2 -> Pico 4 (both allow .usbAdb).
        model.selectHeadset(.pico4)
        try expect(!model.isUsbSetupInProgress, "Expected Quest 2 -> Pico 4 switch to invalidate USB ADB setup")
        try expect(model.mainTransportSelection == .usbAdb && model.serverConfig.transport == .usbAdb,
                   "Expected Pico 4 to keep allowed USB ADB transport")
        let picoStatusMessage = model.statusMessage

        try? FileManager.default.removeItem(at: gate1)
        try await waitUntil("Expected stale explicit USB ADB setup to exit") {
            FileManager.default.fileExists(atPath: finished1.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.activeHeadset == .pico4, "Expected activeHeadset to remain Pico 4")
        try expect(model.selectedQuestUsbReversePorts.isEmpty, "Expected stale USB ADB setup not to apply reverse ports")
        try expect(model.statusMessage == picoStatusMessage, "Expected stale USB ADB setup not to overwrite statusMessage")
        let diskAfterPico = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterPico.renderDevice == .pico4 && diskAfterPico.transport == .usbAdb,
                   "Expected disk config to stay Pico 4 + usb_adb")

        // 4) Auto-triggered USB ADB setup in flight on Quest 2 -> switch to AVP (disallows .usbAdb).
        let gate2 = URL(fileURLWithPath: "\(gatePrefix)2")
        let entered2 = URL(fileURLWithPath: "\(enteredPrefix)2")
        let finished2 = URL(fileURLWithPath: "\(finishedPrefix)2")
        try Data().write(to: gate2)
        defer { try? FileManager.default.removeItem(at: gate2) }

        let quest2 = QuestUsbDevice(
            serial: "1WMHH000000002",
            state: "device",
            details: "usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        )
        model.applyDetectedUsbState(
            adbDevices: [quest2],
            adbStatus: HomeAdbStatus(executablePath: adbURL.path, message: "Using custom ADB"),
            autoConfigureUsb: true
        )
        try expect(model.activeHeadset == .quest2 && model.isUsbSetupInProgress,
                   "Expected auto USB ADB setup on Quest 2")
        try await waitUntil("Expected auto USB ADB setup to enter") {
            FileManager.default.fileExists(atPath: entered2.path)
        }

        model.selectHeadset(.avp)
        try expect(!model.isUsbSetupInProgress, "Expected Quest 2 -> AVP switch to invalidate auto USB ADB setup")
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected AVP to reset unsupported USB ADB to Wi-Fi")
        let avpAfterAdbMessage = model.statusMessage

        try? FileManager.default.removeItem(at: gate2)
        try await waitUntil("Expected stale auto USB ADB setup to exit") {
            FileManager.default.fileExists(atPath: finished2.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.activeHeadset == .avp, "Expected activeHeadset to remain AVP")
        try expect(model.selectedQuestUsbReversePorts.isEmpty, "Expected stale auto USB ADB result ignored")
        try expect(model.statusMessage == avpAfterAdbMessage, "Expected stale auto USB ADB result not to overwrite statusMessage")
    }

    func testUsbAutoDetectionPreservesManualSelectionAcrossCustomExitAndSourceTransition() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-autodetect-manual-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )

        // 1) Plugging in a USB headset while Custom is active acknowledges the device without switching,
        // so manually leaving Custom -> AVP is NOT hijacked back to the USB headset on subsequent polls.
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-CUSTOM-EXIT",
            state: "device",
            details: "product:eureka model:Quest_3 device:eureka"
        )
        model.selectHeadset(.custom)
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: .nativeUsb, autoConfigureUsb: false)
        try expect(model.activeHeadset == .custom, "Expected Custom preserved when USB headset attaches")
        try expect(model.detectedUsbHeadset?.headset == .quest3, "Expected Quest 3 detected while Custom active")

        model.selectHeadset(.avp)
        try expect(model.activeHeadset == .avp, "Expected manual switch from Custom -> AVP")

        // Next 5s poll still sees the same Quest 3 plugged in -> must keep AVP.
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: .nativeUsb, autoConfigureUsb: false)
        try expect(model.activeHeadset == .avp,
                   "Expected subsequent USB poll not to hijack manual AVP choice after leaving Custom")

        // Unplug clears acknowledged state -> replug re-enables auto-select.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        try expect(model.detectedUsbHeadset == nil && model.activeHeadset == .avp, "Expected unplug to keep AVP")

        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: .nativeUsb, autoConfigureUsb: false)
        try expect(model.activeHeadset == .quest3, "Expected replugging Quest 3 to re-enable auto-select")

        // 2) Passive IOKit (.usbDescriptor, nil serial) -> ADB (.adb, real serial) transition on the same
        // continuously attached headset must NOT override the user's manual headset selection.
        model.applyDetectedUsbState(adbDevices: [], passiveUsbDescriptors: [], autoConfigureUsb: false)
        let passiveQuest3s = PassiveUsbDeviceDescriptor(
            vendorID: HeadsetDetector.metaVendorID,
            productID: nil,
            productName: "Quest 3S",
            serialNumber: nil
        )
        model.applyDetectedUsbState(
            adbDevices: [],
            passiveUsbDescriptors: [passiveQuest3s],
            autoConfigureUsb: false
        )
        try expect(model.activeHeadset == .quest3s && model.detectedUsbHeadset?.source == .usbDescriptor,
                   "Expected passive Quest 3S USB descriptor to auto-select Quest 3S")

        model.selectHeadset(.avp)
        try expect(model.activeHeadset == .avp, "Expected manual switch to AVP while Quest 3S attached")

        // ADB authorizes and reports the same physical Quest 3S with a serial and .adb source.
        let adbQuest3s = QuestUsbDevice(
            serial: "PANTHER-UNIT-1",
            state: "device",
            details: "product:panther model:Quest_3S device:panther"
        )
        model.applyDetectedUsbState(
            adbDevices: [adbQuest3s],
            adbStatus: .nativeServer,
            passiveUsbDescriptors: [passiveQuest3s],
            autoConfigureUsb: false
        )
        try expect(model.activeHeadset == .avp,
                   "Expected .usbDescriptor -> .adb transition not to override manual AVP choice")
        try expect(model.detectedUsbHeadset?.source == .adb, "Expected detection source upgraded to .adb")

        // Momentary ADB drop back to passive descriptor (nil serial) also must NOT hijack manual choice.
        model.applyDetectedUsbState(
            adbDevices: [],
            adbStatus: .missing,
            passiveUsbDescriptors: [passiveQuest3s],
            autoConfigureUsb: false
        )
        try expect(model.activeHeadset == .avp,
                   "Expected .adb -> .usbDescriptor fallback not to override manual AVP choice")

        // Reconnecting a DIFFERENT physical serial of the same model re-enables auto-select.
        let secondQuest3s = QuestUsbDevice(
            serial: "PANTHER-UNIT-2",
            state: "device",
            details: "product:panther model:Quest_3S device:panther"
        )
        model.applyDetectedUsbState(
            adbDevices: [secondQuest3s],
            adbStatus: .nativeServer,
            autoConfigureUsb: false
        )
        try expect(model.activeHeadset == .quest3s,
                   "Expected a different physical serial to trigger auto-select")

        // Unplug and replug re-enables auto-select after another manual override.
        model.selectHeadset(.pico4)
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        model.applyDetectedUsbState(adbDevices: [secondQuest3s], adbStatus: .nativeServer, autoConfigureUsb: false)
        try expect(model.activeHeadset == .quest3s,
                   "Expected unplug + replug to re-enable auto-select")
    }

    func testExternalTomlAdoptionAndFirstRunSeedingNormalizeServerConfigAndCancelAutosave() async throws {
        // Direct normalization check for Vision Pro capability stripping (zero Quest leakage).
        let unnormalized = HeadsetProfileSettings(
            bitrateMbps: 120,
            refreshRateHz: 72,
            resolutionScale: 0.60,
            dynamicResolutionMinScale: 0.90,
            foveatedEncodingPreset: .medium,
            videoCodec: .h265,
            encoderPreset: .balanced,
            encoder10Bit: true,
            keyframeIntervalSec: 2,
            sendPacingMs: 3.0,
            sendPacingKeyframeMs: 6.0,
            pacingThread: .defaultPolicy,
            stageHeightOffsetM: 0.0,
            clientFoveationPreset: .high,
            clientUpscaling: true,
            clientSharpening: 0.40,
            clientReprojection: .poseWarp,
            abrMode: .full,
            passthroughEnabled: true,
            appAlphaBlendPassthrough: true
        )
        let avpNormalized = unnormalized.normalized(for: .avp)
        try expect(avpNormalized.refreshRateHz == 90, "Expected AVP refresh rate clamped to 90 Hz")
        try expect(avpNormalized.dynamicResolutionMinScale == 0.60, "Expected dynamic min clamped to resolutionScale")
        try expect(avpNormalized.abrMode == .bitrate, "Expected AVP ABR mode normalized from full to bitrate")
        try expect(!avpNormalized.passthroughEnabled && !avpNormalized.appAlphaBlendPassthrough,
                   "Expected Quest passthrough flags cleared for AVP")
        try expect(avpNormalized.clientFoveationPreset == .auto && !avpNormalized.clientUpscaling,
                   "Expected Quest client foveation and upscaling cleared for AVP")
        try expect(avpNormalized.clientReprojection == .pose,
                   "Expected pose_warp normalized to pose for AVP")

        let questNormalized = unnormalized.normalized(for: .quest3)
        try expect(questNormalized.clientFoveationPreset == .high && questNormalized.clientUpscaling,
                   "Expected Quest 3 to preserve client foveation and upscaling")

        // 1) First-run TOML seeding (no headset_profiles.json) must immediately normalize serverConfig.
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-toml-normalize-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initialToml = """
        [streaming]
        render_device = "avp"
        bitrate_mbps = 130
        refresh_rate_hz = 72
        abr_mode = "full"
        passthrough_enabled = true
        app_alpha_blend_passthrough = true
        client_foveation_preset = "high"
        client_upscaling = true
        client_reprojection = "pose_warp"
        """
        try initialToml.write(to: configURL, atomically: true, encoding: .utf8)

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        try expect(model.activeHeadset == .avp, "Expected first-run seeding to adopt render_device = avp")
        try expect(model.serverConfig.bitrateMbps == 130, "Expected valid bitrate adopted on first-run seeding")
        try expect(model.serverConfig.refreshRateHz == 90, "Expected first-run seeding to normalize AVP refresh rate")
        try expect(model.serverConfig.abrMode == .bitrate, "Expected first-run seeding to normalize AVP abr_mode")
        try expect(!model.serverConfig.passthroughEnabled && !model.serverConfig.appAlphaBlendPassthrough,
                   "Expected first-run seeding to normalize Quest passthrough flags")
        try expect(model.serverConfig.clientFoveationPreset == .auto && !model.serverConfig.clientUpscaling,
                   "Expected first-run seeding to normalize Quest client foveation/upscaling")
        try expect(model.serverConfig.clientReprojection == .pose,
                   "Expected first-run seeding to normalize AVP client_reprojection")

        // 2) External TOML reload (resetToDisk) must normalize serverConfig immediately AND cancel any
        // pending 600ms debounced autosave so stale in-memory edits do not overwrite disk.
        let externalToml = """
        [streaming]
        render_device = "avp"
        bitrate_mbps = 115
        refresh_rate_hz = 72
        abr_mode = "full"
        passthrough_enabled = true
        client_foveation_preset = "medium"
        client_upscaling = true
        client_reprojection = "pose_warp"
        """
        try externalToml.write(to: configURL, atomically: true, encoding: .utf8)

        model.updateStreamingConfig {
            $0.bitrateMbps = 199
        }
        model.resetToDisk()

        try expect(model.serverConfig.bitrateMbps == 115, "Expected resetToDisk to reload bitrate from disk")
        try expect(model.serverConfig.refreshRateHz == 90, "Expected resetToDisk to normalize AVP refresh rate")
        try expect(model.serverConfig.abrMode == .bitrate, "Expected resetToDisk to normalize AVP abr_mode")
        try expect(!model.serverConfig.passthroughEnabled, "Expected resetToDisk to clear passthrough for AVP")
        try expect(model.serverConfig.clientFoveationPreset == .auto && !model.serverConfig.clientUpscaling,
                   "Expected resetToDisk to clear Quest client foveation/upscaling for AVP")
        try expect(model.serverConfig.clientReprojection == .pose,
                   "Expected resetToDisk to normalize AVP client_reprojection")

        // Wait past the 600ms autosave debounce to ensure the cancelled autosave never fires.
        try await Task.sleep(for: .milliseconds(750))
        try expect(model.serverConfig.bitrateMbps == 115, "Expected cancelled autosave not to change in-memory bitrate")
        let diskAfterWait = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterWait.bitrateMbps == 115,
                   "Expected cancelled autosave not to overwrite disk with discarded edit")
    }

    func testUnifiedQuestPassthroughSyncsLegacySplitTomlOnLaunch() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-passthrough-sync-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let legacySplitToml = """
        [streaming]
        render_device = "quest3s"
        passthrough_enabled = true
        app_alpha_blend_passthrough = false
        """
        try legacySplitToml.write(to: configURL, atomically: true, encoding: .utf8)

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        try expect(model.serverConfig.passthroughEnabled && model.serverConfig.appAlphaBlendPassthrough,
                   "Expected legacy Quest passthrough_enabled=true to sync app_alpha_blend_passthrough=true")

        let persisted = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(persisted.passthroughEnabled && persisted.appAlphaBlendPassthrough,
                   "Expected synced passthrough flags to be persisted to oxrsys-runtime.toml")

        model.updateStreamingConfig {
            $0.passthroughEnabled = false
        }
        try expect(!model.serverConfig.passthroughEnabled && !model.serverConfig.appAlphaBlendPassthrough,
                   "Expected single passthrough toggle off to clear both flags")
    }

    func testHomeAdbStatusResolutionPrefersReverseCapableBackends() throws {
        // Server and executable backends support ADB reverse and take priority over native USB.
        let serverWithNativeAndExe = HomeAdbStatus.resolve(
            nativeUsbAvailable: true,
            serverAvailable: true,
            executablePath: "/opt/homebrew/bin/adb"
        )
        try expect(serverWithNativeAndExe == .nativeServer, "Expected ADB server to take priority over native USB and adb executable")
        try expect(serverWithNativeAndExe.isAvailable && serverWithNativeAndExe.supportsReverse,
                   "Expected .nativeServer to be available and support reverse")

        let serverWithNativeOnly = HomeAdbStatus.resolve(
            nativeUsbAvailable: true,
            serverAvailable: true,
            executablePath: nil
        )
        try expect(serverWithNativeOnly == .nativeServer && serverWithNativeOnly.supportsReverse,
                   "Expected .nativeServer when server and native USB are both available")

        let exeWithNative = HomeAdbStatus.resolve(
            nativeUsbAvailable: true,
            serverAvailable: false,
            executablePath: "/opt/homebrew/bin/adb"
        )
        try expect(exeWithNative == .available(at: "/opt/homebrew/bin/adb"),
                   "Expected external adb executable to take priority over native USB when no server is running")
        try expect(exeWithNative.isAvailable && exeWithNative.supportsReverse,
                   "Expected external adb executable to support reverse even when native USB interface is present")

        let exeOnly = HomeAdbStatus.resolve(
            nativeUsbAvailable: false,
            serverAvailable: false,
            executablePath: "/usr/local/bin/adb"
        )
        try expect(exeOnly == .available(at: "/usr/local/bin/adb") && exeOnly.supportsReverse,
                   "Expected external adb executable when only executable is present")

        // Native USB (supportsReverse == false) is returned only when no reverse-capable backend exists.
        let nativeOnlyNilExe = HomeAdbStatus.resolve(
            nativeUsbAvailable: true,
            serverAvailable: false,
            executablePath: nil
        )
        try expect(nativeOnlyNilExe == .nativeUsb && nativeOnlyNilExe.isAvailable && !nativeOnlyNilExe.supportsReverse,
                   "Expected .nativeUsb only when neither server nor adb executable is available")

        let nativeOnlyEmptyExe = HomeAdbStatus.resolve(
            nativeUsbAvailable: true,
            serverAvailable: false,
            executablePath: ""
        )
        try expect(nativeOnlyEmptyExe == .nativeUsb && !nativeOnlyEmptyExe.supportsReverse,
                   "Expected empty executable path to fall back to .nativeUsb")

        let noneAvailable = HomeAdbStatus.resolve(
            nativeUsbAvailable: false,
            serverAvailable: false,
            executablePath: nil
        )
        try expect(noneAvailable == .missing && !noneAvailable.isAvailable && !noneAvailable.supportsReverse,
                   "Expected .missing when no ADB backend exists")

        // Verify HomeAppModel readiness uses the reverse-capable status rather than false "USB ADB unavailable".
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "oxrsys-home-adb-resolve-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: root.appendingPathComponent("oxrsys-runtime.toml").path,
            profilesFilePath: root.appendingPathComponent("headset_profiles.json").path,
            startBackgroundTasks: false
        )
        model.wifiStatus = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let quest2 = QuestUsbDevice(
            serial: "1WMHH-RESOLVE",
            state: "device",
            details: "usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        )
        model.applyDetectedUsbState(
            adbDevices: [quest2],
            reversePorts: [],
            adbStatus: exeWithNative,
            autoConfigureUsb: false
        )
        try expect(model.mainTransportSelection == .usbAdb, "Expected Quest 2 to select USB ADB")
        try expect(model.mainTransportReadiness.canConfigureUsb,
                   "Expected Configure button to remain enabled when adb executable is available alongside native USB")
        try expect(!model.mainTransportReadiness.message.contains("USB ADB unavailable"),
                   "Expected readiness not to report USB ADB unavailable when adb executable supports reverse")
    }

    func testUnplugVsUsbNetworkRefreshRaceAndPreAttachNcmFailureRace() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-ncm-races-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-ncm-race")
        let devicesStateFile = root.appendingPathComponent("devices-state.txt")
        let quest3sLine = "PANTHER-RACE device usb:1-1 product:panther model:Quest_3S device:panther transport_id:4"
        try Data("\(quest3sLine)\n".utf8).write(to: devicesStateFile)

        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              cat "\(devicesStateFile.path)"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              echo "UsbFfs tcp:9944 tcp:9944"
              echo "UsbFfs tcp:9945 tcp:9945"
              echo "UsbFfs tcp:9946 tcp:9946"
              echo "UsbFfs tcp:9948 tcp:9948"
              exit 0
            fi
            exit 0
            """
        )

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let readyNcm = QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16.")
        let failedNcm = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "No Quest is connected over USB.")
        let quest3s = QuestUsbDevice(
            serial: "PANTHER-RACE",
            state: "device",
            details: "usb:1-1 product:panther model:Quest_3S device:panther transport_id:4"
        )
        let customAdbStatus = HomeAdbStatus.available(at: adbURL.path, isCustom: true)
        model.setCustomAdbPathText(adbURL.path)
        model.passiveUsbProbeOperation = { [] }
        model.networkProbeOperation = { (wifiOn, false) }
        model.wifiStatus = wifiOn

        // 1) Unplug-vs-network-refresh race: transport refresh sees cable unplug and clears usbNetworkStatus
        // while an in-flight startUsbNetworkRefresh() returns stale isReady = true.
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            adbStatus: customAdbStatus,
            usbNetworkStatus: readyNcm,
            autoConfigureUsb: false
        )
        try expect(model.mainTransportSelection == .usbNetwork && model.usbNetworkStatus.isReady,
                   "Expected Quest 3S ready on USB Net before unplug race")

        let enteredNetRefresh = DispatchSemaphore(value: 0)
        let releaseNetRefresh = DispatchSemaphore(value: 0)
        let completedNetRefresh = DispatchSemaphore(value: 0)
        defer { releaseNetRefresh.signal() }
        model.usbNetworkStatusOperation = {
            enteredNetRefresh.signal()
            _ = releaseNetRefresh.wait(timeout: .now() + 5)
            defer { completedNetRefresh.signal() }
            return readyNcm
        }

        // Unplug cable and kick off concurrent transport + network refresh.
        try Data().write(to: devicesStateFile)
        model.refreshTransportHealth(force: true)
        model.wifiStatus = wifiOn

        try await waitForSemaphore(enteredNetRefresh, message: "Expected startUsbNetworkRefresh to enter")
        try await waitUntil("Expected transport refresh to observe unplug and clear usbNetworkStatus") {
            model.questUsbDevices.isEmpty && model.selectedQuestUsbSerial == nil && !model.usbNetworkStatus.isReady
        }
        try expect(model.mainTransportReadiness.tone == .wifiFallback,
                   "Expected calm Wi-Fi fallback after unplug")

        releaseNetRefresh.signal()
        try await waitForSemaphore(completedNetRefresh, message: "Expected stale startUsbNetworkRefresh to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(!model.usbNetworkStatus.isReady && model.usbNetworkStatus.interfaceName == nil,
                   "Expected stale startUsbNetworkRefresh result not to restore isReady = true after unplug")
        try expect(model.mainTransportReadiness.tone == .wifiFallback,
                   "Expected Wi-Fi fallback preserved after stale network refresh exit")

        // Verify replug still auto-triggers USB Net setup (not blocked by stale isReady = true).
        let replugSetupEntered = DispatchSemaphore(value: 0)
        model.usbNetworkSetupOperation = { _, _ in
            replugSetupEntered.signal()
            return (readyNcm, true)
        }
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            adbStatus: customAdbStatus,
            autoConfigureUsb: true
        )
        try await waitForSemaphore(replugSetupEntered, message: "Expected replug to trigger USB Net setup after clean unplug")
        try await waitUntil("Expected replug USB Net setup to finish") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }

        // 2) Pre-attach requestedSerial == nil NCM failure race:
        // Start NCM setup while no device is attached (requestedSerial == nil), then attach Quest 3S mid-flight.
        // The stale pre-attach noHeadset failure must NOT trigger USB ADB fallback or lock ncmFallbackUsbIdentity.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)
        try expect(model.selectedQuestUsbSerial == nil, "Expected nil serial before pre-attach NCM setup")

        let enteredPreAttach = DispatchSemaphore(value: 0)
        let releasePreAttach = DispatchSemaphore(value: 0)
        let completedPreAttach = DispatchSemaphore(value: 0)
        defer { releasePreAttach.signal() }

        final class PreAttachNcmGate: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var callCount = 0
            let enteredFirst: DispatchSemaphore
            let releaseFirst: DispatchSemaphore
            let completedFirst: DispatchSemaphore
            let failedStatus: QuestUsbNetworkStatus
            let readyStatus: QuestUsbNetworkStatus

            init(
                enteredFirst: DispatchSemaphore,
                releaseFirst: DispatchSemaphore,
                completedFirst: DispatchSemaphore,
                failedStatus: QuestUsbNetworkStatus,
                readyStatus: QuestUsbNetworkStatus
            ) {
                self.enteredFirst = enteredFirst
                self.releaseFirst = releaseFirst
                self.completedFirst = completedFirst
                self.failedStatus = failedStatus
                self.readyStatus = readyStatus
            }

            nonisolated var calls: Int {
                lock.lock()
                defer { lock.unlock() }
                return callCount
            }

            nonisolated func run() -> (QuestUsbNetworkStatus, Bool) {
                lock.lock()
                callCount += 1
                let index = callCount
                lock.unlock()
                if index == 1 {
                    enteredFirst.signal()
                    _ = releaseFirst.wait(timeout: .now() + 5)
                    completedFirst.signal()
                    return (failedStatus, false)
                }
                return (readyStatus, true)
            }
        }

        let preAttachGate = PreAttachNcmGate(
            enteredFirst: enteredPreAttach,
            releaseFirst: releasePreAttach,
            completedFirst: completedPreAttach,
            failedStatus: failedNcm,
            readyStatus: readyNcm
        )
        model.usbNetworkSetupOperation = { _, _ in preAttachGate.run() }

        model.setMainTransportSelection(.usbNetwork)
        try await waitForSemaphore(enteredPreAttach, message: "Expected pre-attach NCM setup to enter")

        // Attach Quest 3S (nil -> "PANTHER-RACE") while pre-attach NCM setup is still in flight.
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            adbStatus: customAdbStatus,
            autoConfigureUsb: false
        )
        try expect(!model.isUsbNetworkSetupInProgress && model.selectedQuestUsbSerial == quest3s.serial,
                   "Expected nil -> non-nil attach to invalidate pre-attach NCM setup")

        releasePreAttach.signal()
        try await waitForSemaphore(completedPreAttach, message: "Expected stale pre-attach NCM setup to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected stale pre-attach NCM failure NOT to fall back to USB ADB")
        try expect(!model.isUsbSetupInProgress, "Expected stale pre-attach NCM failure NOT to launch USB ADB setup")

        // Next auto-configure attempt MUST still try USB Net for this newly attached Quest 3S (no bogus fallback lock).
        model.applyDetectedUsbState(
            adbDevices: [quest3s],
            adbStatus: customAdbStatus,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected fresh NCM attempt on attached Quest 3S to succeed") {
            preAttachGate.calls == 2 && !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected Quest 3S to succeed on USB Net without being locked into USB ADB fallback")
    }

    func testUsbTransportSetupRefreshesDetectedHeadsetOnConnectAndUnplug() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-adb-setup-detect-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-setup-detect")
        let devicesStateFile = root.appendingPathComponent("setup-devices.txt")
        let quest2Line = "1WMHH-SETUP device usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        try Data("\(quest2Line)\n".utf8).write(to: devicesStateFile)

        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              cat "\(devicesStateFile.path)"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              echo "UsbFfs tcp:9944 tcp:9944"
              echo "UsbFfs tcp:9945 tcp:9945"
              echo "UsbFfs tcp:9946 tcp:9946"
              echo "UsbFfs tcp:9948 tcp:9948"
              exit 0
            fi
            exit 0
            """
        )

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let customAdbStatus = HomeAdbStatus.available(at: adbURL.path, isCustom: true)
        model.wifiStatus = wifiOn
        model.setCustomAdbPathText(adbURL.path)
        model.passiveUsbProbeOperation = { [] }

        // 1) Initial USB ADB setup discovers Quest 2 and immediately populates detectedUsbHeadset.
        try expect(model.detectedUsbHeadset == nil, "Expected nil detectedUsbHeadset before initial setup")
        model.setMainTransportSelection(.usbAdb)
        try await waitUntil("Expected initial USB ADB setup to finish and populate reverse ports") {
            !model.isUsbSetupInProgress && Set(QuestUsbBridge.reversePorts).isSubset(of: model.selectedQuestUsbReversePorts)
        }
        try expect(model.detectedUsbHeadset?.headset == .quest2 && model.detectedUsbHeadset?.serial == "1WMHH-SETUP",
                   "Expected applyUsbTransportSetupResult to populate detectedUsbHeadset immediately")

        // 2) If Quest 3 was detected, then unplugged before USB ADB setup completes,
        // applyUsbTransportSetupResult must clear detectedUsbHeadset and attached-device tracking
        // so readiness says "USB cable disconnected" (not "Authorize USB debugging") and replug is not overridden.
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-UNPLUG",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        model.applyDetectedUsbState(
            adbDevices: [quest3],
            adbStatus: customAdbStatus,
            autoConfigureUsb: false
        )
        try expect(model.detectedUsbHeadset?.headset == .quest3 && model.mainTransportSelection == .usbNetwork,
                   "Expected Quest 3 detected before unplug")

        try Data().write(to: devicesStateFile)
        model.setMainTransportSelection(.usbAdb)
        try await waitUntil("Expected USB ADB setup after unplug to finish") {
            !model.isUsbSetupInProgress
        }
        try expect(model.questUsbDevices.isEmpty, "Expected empty ADB device list after unplug")
        try expect(model.detectedUsbHeadset == nil, "Expected stale detectedUsbHeadset cleared on unplug during setup")
        try expect(model.mainTransportReadiness.tone == .wifiFallback,
                   "Expected calm Wi-Fi fallback after unplug during setup")
        try expect(model.mainTransportReadiness.message.contains("USB cable disconnected"),
                   "Expected disconnected message rather than 'Authorize USB debugging', got: \(model.mainTransportReadiness.message)")

        // Replugging Quest 3 must auto-select USB Net again (proving the unplugged Quest 3 was NOT adopted as manual override).
        model.applyDetectedUsbState(
            adbDevices: [quest3],
            adbStatus: customAdbStatus,
            autoConfigureUsb: false
        )
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected replugging Quest 3 after setup-time unplug to auto-select USB Net again")
    }

    func testUnauthorizedAdbDeviceDoesNotTriggerSpuriousUsbNetworkFallback() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-unauth-ncm-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let readyNcm = QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16.")
        let failedNcm = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "Authorize USB debugging first.")
        model.wifiStatus = wifiOn
        model.passiveUsbProbeOperation = { [] }

        let unauthorizedQuest3s = QuestUsbDevice(
            serial: "PANTHER-UNAUTH",
            state: "unauthorized",
            details: "usb:1-1 product:panther model:Quest_3S device:panther transport_id:4"
        )
        let authorizedQuest3s = QuestUsbDevice(
            serial: "PANTHER-UNAUTH",
            state: "device",
            details: "usb:1-1 product:panther model:Quest_3S device:panther transport_id:4"
        )

        model.applyDetectedUsbState(
            adbDevices: [unauthorizedQuest3s],
            adbStatus: .nativeServer,
            autoConfigureUsb: false
        )
        try expect(model.activeHeadset == .quest3s && model.detectedUsbHeadset?.source == .adb,
                   "Expected unauthorized Quest 3S detected via ADB")

        // Clicking USB Net while unauthorized fails setup, but MUST NOT fall back to USB ADB or lock ncmFallbackUsbIdentity.
        model.usbNetworkSetupOperation = { _, _ in (failedNcm, false) }
        model.setMainTransportSelection(.usbNetwork)
        try await waitUntil("Expected unauthorized USB Net setup to fail and finish") {
            !model.isUsbNetworkSetupInProgress
        }
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected unauthorized ADB device NOT to trigger USB Net -> USB ADB fallback")
        try expect(!model.isUsbSetupInProgress, "Expected unauthorized ADB device NOT to start USB ADB setup")

        // Once authorized, Quest 3S must retry USB Net cleanly and succeed instead of being stuck on USB ADB.
        model.usbNetworkSetupOperation = { _, _ in (readyNcm, true) }
        model.applyDetectedUsbState(
            adbDevices: [authorizedQuest3s],
            adbStatus: .nativeServer,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected authorized Quest 3S to succeed on USB Net") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected Quest 3S to run USB Net once authorized")
    }

    func testManualOverrideSurvivesUnauthorizedToAuthorizedUpgradeAndAvpUsbSelection() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-identity-upgrade-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-avp-custom")
        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              echo "EUREKA-CUSTOM-AVP device usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              exit 0
            fi
            exit 0
            """
        )

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.passiveUsbProbeOperation = { [] }

        // 1) Unauthorized device starts as (headset: nil, serial: "PANTHER-UPG").
        // User manually picks Wi-Fi; authorizing to (headset: .quest3s, serial: "PANTHER-UPG")
        // must preserve the manual Wi-Fi override AND upgrade the tracked identity's headset to .quest3s.
        let unauthorizedUnknown = QuestUsbDevice(serial: "PANTHER-UPG", state: "unauthorized", details: "")
        let authorizedQuest3s = QuestUsbDevice(
            serial: "PANTHER-UPG",
            state: "device",
            details: "usb:1-1 product:panther model:Quest_3S device:panther transport_id:4"
        )
        let passiveQuest3s = PassiveUsbDeviceDescriptor(
            vendorID: HeadsetDetector.metaVendorID,
            productID: nil,
            productName: "Quest 3S",
            serialNumber: nil
        )

        model.applyDetectedUsbState(adbDevices: [unauthorizedUnknown], adbStatus: .nativeServer, autoConfigureUsb: false)
        try expect(model.detectedUsbHeadset == nil, "Expected nil headset while unauthorized device lacks model details")

        model.setMainTransportSelection(.wifi)
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected manual Wi-Fi override on unauthorized serial")

        model.applyDetectedUsbState(adbDevices: [authorizedQuest3s], adbStatus: .nativeServer, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected manual Wi-Fi override to survive (nil, serial) -> (.quest3s, serial) authorization upgrade")

        // Momentary ADB drop to passive descriptor (.quest3s, nil) must still match the upgraded override.
        model.applyDetectedUsbState(
            adbDevices: [],
            adbStatus: .missing,
            passiveUsbDescriptors: [passiveQuest3s],
            autoConfigureUsb: false
        )
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected upgraded tracked identity headset to match passive (.quest3s, nil) descriptor")

        // A different physical serial must clear the manual override and auto-select USB Net.
        let otherQuest3s = QuestUsbDevice(
            serial: "PANTHER-OTHER-UNIT",
            state: "device",
            details: "usb:1-1 product:panther model:Quest_3S device:panther transport_id:5"
        )
        model.applyDetectedUsbState(adbDevices: [otherQuest3s], adbStatus: .nativeServer, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected a different physical serial to clear the previous manual override")

        // 2) On Custom with an undiscovered attached Quest, clicking AVP USB must adopt the discovered
        // device as a manual override so the immediate refresh does not yank transport back to USB Net.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        model.selectHeadset(.custom)
        model.setCustomAdbPathText(adbURL.path)
        model.setMainTransportSelection(.avpUsb)
        try expect(model.mainTransportSelection == .avpUsb && model.avpUsbLink.isSelected,
                   "Expected explicit AVP USB selection on Custom")

        try await waitUntil("Expected immediate refresh after AVP USB click to discover attached Quest 3") {
            model.questUsbDevices.count == 1
        }
        try expect(model.activeHeadset == .custom, "Expected Custom headset preserved")
        try expect(model.mainTransportSelection == .avpUsb && model.avpUsbLink.isSelected,
                   "Expected immediate refresh not to override user's explicit AVP USB selection on Custom")
    }

    func testStartupUsbNcmOrderingAndRefreshVsSetupInvalidation() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-startup-ncm-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-startup-ncm")
        let refreshEntered = root.appendingPathComponent("refresh-entered")
        let refreshGate = root.appendingPathComponent("refresh-gate")
        let refreshFinished = root.appendingPathComponent("refresh-finished")
        let devicesCountFile = root.appendingPathComponent("devices-count")
        try Data("0\n".utf8).write(to: devicesCountFile)
        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              n=$(cat "\(devicesCountFile.path)")
              n=$((n + 1))
              echo "$n" > "\(devicesCountFile.path)"
              echo "List of devices attached"
              echo "EUREKA-STARTUP device usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              touch "\(refreshEntered.path)"
              tries=0
              while [ -f "\(refreshGate.path)" ] && [ "$tries" -lt 250 ]; do
                sleep 0.02
                tries=$((tries + 1))
              done
              touch "\(refreshFinished.path)"
              exit 0
            fi
            exit 0
            """
        )

        let persistedToml = """
        [streaming]
        render_device = "quest3"
        transport = "usb_ncm"
        """
        try persistedToml.write(to: configURL, atomically: true, encoding: .utf8)

        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let readyNcm = QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16.")
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-STARTUP",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )

        final class CountingSetupGate: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var count = 0
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)

            nonisolated var calls: Int {
                lock.lock()
                defer { lock.unlock() }
                return count
            }

            nonisolated func run(_ result: UsbNetworkSetupExecutionResult) -> UsbNetworkSetupExecutionResult {
                lock.lock()
                count += 1
                lock.unlock()
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
                return result
            }
        }

        // 1) Startup with persisted usb_ncm must launch exactly one USB Network setup and must NOT
        // allow a concurrent refresh or refreshQuestUsbDevices() call to clobber or double-start it.
        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.setCustomAdbPathText(adbURL.path)
        model.passiveUsbProbeOperation = { [] }
        model.networkProbeOperation = { (wifiOn, false) }
        let quest3Serial = quest3.serial
        let startupGate = CountingSetupGate()
        defer { startupGate.release.signal() }
        model.usbNetworkSetupDeviceOperation = { _, _ in
            startupGate.run(
                UsbNetworkSetupExecutionResult(
                    status: readyNcm,
                    succeeded: true,
                    devices: [quest3],
                    resolvedSerial: quest3Serial
                )
            )
        }

        model.performStartupLoad()
        try expect(model.isUsbNetworkSetupInProgress, "Expected startup load to start USB Network setup")
        try await waitForSemaphore(startupGate.entered, message: "Expected startup USB Network setup to enter")

        // Clicking Refresh Devices while USB Network setup is in flight must be ignored.
        model.refreshQuestUsbDevices()
        try await Task.sleep(for: .milliseconds(100))
        try expect(model.isUsbNetworkSetupInProgress, "Expected refreshQuestUsbDevices not to invalidate in-flight USB Network setup")
        try expect(startupGate.calls == 1, "Expected exactly one USB Network setup during startup, got \(startupGate.calls)")
        let deviceListCalls = Int((try String(contentsOf: devicesCountFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        try expect(deviceListCalls == 0, "Expected no competing ADB refresh to launch during startup USB Network setup")

        startupGate.release.signal()
        try await waitUntil("Expected startup USB Network setup to complete") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }
        try expect(startupGate.calls == 1, "Expected zero duplicate USB Network setup invocations on startup")
        try expect(model.selectedQuestUsbSerial == quest3.serial && model.detectedUsbHeadset?.headset == .quest3,
                   "Expected startup USB Network setup to populate device serial and detected headset")

        // 2) Calling configureQuestUsbNetwork() while an ADB refresh is already in flight must invalidate
        // that refresh so its completion cannot kill the in-flight USB Network setup or double-start it.
        model.questUsbDevices = []
        model.selectedQuestUsbSerial = nil
        model.usbNetworkStatus = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "Not set up.")
        try Data().write(to: refreshGate)
        defer { try? FileManager.default.removeItem(at: refreshGate) }

        model.refreshQuestUsbDevices()
        try await waitUntil("Expected in-flight ADB refresh to enter reverse --list") {
            FileManager.default.fileExists(atPath: refreshEntered.path)
        }

        let configureGate = CountingSetupGate()
        defer { configureGate.release.signal() }
        model.usbNetworkSetupDeviceOperation = { _, _ in
            configureGate.run(
                UsbNetworkSetupExecutionResult(
                    status: readyNcm,
                    succeeded: true,
                    devices: [quest3],
                    resolvedSerial: quest3Serial
                )
            )
        }

        model.configureQuestUsbNetwork()
        try expect(model.isUsbNetworkSetupInProgress, "Expected configureQuestUsbNetwork to start setup")
        try await waitForSemaphore(configureGate.entered, message: "Expected configureQuestUsbNetwork setup to enter")

        try? FileManager.default.removeItem(at: refreshGate)
        try await waitUntil("Expected stale ADB refresh to exit") {
            FileManager.default.fileExists(atPath: refreshFinished.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.isUsbNetworkSetupInProgress, "Expected stale ADB refresh completion not to kill in-flight configureQuestUsbNetwork")
        try expect(configureGate.calls == 1, "Expected stale ADB refresh not to double-start USB Network setup")

        configureGate.release.signal()
        try await waitUntil("Expected configureQuestUsbNetwork setup to finish") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }
        try expect(configureGate.calls == 1, "Expected single USB Network setup execution")
    }

    func testRestoreQuestUsbModeSuppressionFailureUnplugResetAndReplugBackoff() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-restore-suppress-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-restore-suppress")
        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              echo "EUREKA-SUPPRESS device usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              exit 0
            fi
            exit 0
            """
        )

        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let readyNcm = QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16.")
        let defaultUsbMode = QuestUsbNetworkStatus(
            interfaceName: nil,
            isReady: false,
            message: "USB network is not set up.",
            isHeadsetInDefaultUsbMode: true
        )
        let failedNcm = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "Temporary NCM failure.")
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-SUPPRESS",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        let customAdbStatus = HomeAdbStatus.available(at: adbURL.path, isCustom: true)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var value = 0
            nonisolated var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            nonisolated func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
        }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.setCustomAdbPathText(adbURL.path)
        model.wifiStatus = wifiOn
        model.networkProbeOperation = { (wifiOn, false) }
        model.passiveUsbProbeOperation = { [] }

        // Restore USB Mode button must be disabled when no usable Quest is attached.
        try expect(!model.canRestoreQuestUsbMode, "Expected canRestoreQuestUsbMode false with no Quest attached")

        model.applyDetectedUsbState(
            adbDevices: [quest3],
            adbStatus: customAdbStatus,
            usbNetworkStatus: readyNcm,
            autoConfigureUsb: false
        )
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected Quest 3 attached on USB Net")
        try expect(model.canRestoreQuestUsbMode, "Expected canRestoreQuestUsbMode true when usable Quest is attached")

        // 1) A FAILED restoreQuestUsbMode() must NOT leave auto-restore suppressed.
        let setupAfterFailedRestore = Counter()
        model.usbNetworkStatusOperation = { defaultUsbMode }
        model.usbNetworkRestoreOperation = { _, _ in "Simulated restore failure" }
        model.usbNetworkSetupOperation = { _, _ in
            setupAfterFailedRestore.increment()
            return (readyNcm, true)
        }
        model.restoreQuestUsbMode()
        try await waitUntil("Expected failed restore to surface error and still allow auto-restore") {
            model.errorMessage?.contains("Simulated restore failure") == true
                && setupAfterFailedRestore.count == 1
                && !model.isUsbNetworkSetupInProgress
                && model.usbNetworkStatus.isReady
        }
        model.errorMessage = nil

        // 2) A SUCCESSFUL restoreQuestUsbMode() suppresses auto-restore while the same headset stays plugged in.
        let setupWhileSuppressed = Counter()
        model.usbNetworkStatusOperation = { defaultUsbMode }
        model.usbNetworkRestoreOperation = { _, _ in nil }
        model.usbNetworkSetupOperation = { _, _ in
            setupWhileSuppressed.increment()
            return (readyNcm, true)
        }
        model.restoreQuestUsbMode()
        try await waitUntil("Expected successful restore to finish and observe default USB mode") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isHeadsetInDefaultUsbMode
        }
        try await Task.sleep(for: .milliseconds(150))
        try expect(setupWhileSuppressed.count == 0,
                   "Expected successful restoreQuestUsbMode to suppress automatic USB Net restore while headset stays attached")

        // 3) Unplugging and replugging clears suppression so USB Net restores automatically again.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)
        model.applyDetectedUsbState(
            adbDevices: [quest3],
            adbStatus: customAdbStatus,
            usbNetworkStatus: defaultUsbMode,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected unplug + replug to clear suppression and auto-restore USB Net") {
            setupWhileSuppressed.count == 1 && !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }

        // 4) A transient replug failure when usb_ncm was ALREADY persisted must NOT flip persisted usb_ncm -> usb_adb.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)
        try expect(model.serverConfig.transport == .usbNcm, "Expected usb_ncm preserved across unplug")
        let failedReplugCounter = Counter()
        model.usbNetworkSetupOperation = { _, _ in
            failedReplugCounter.increment()
            return (failedNcm, false)
        }
        model.applyDetectedUsbState(
            adbDevices: [quest3],
            adbStatus: customAdbStatus,
            usbNetworkStatus: defaultUsbMode,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected replug NCM attempt to run and finish") {
            failedReplugCounter.count == 1 && !model.isUsbNetworkSetupInProgress
        }
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected transient replug failure on already-persisted usb_ncm NOT to flip to usb_adb")
        try expect(model.usbNetworkStatus.message.contains("Retrying automatically"),
                   "Expected automatic retry backoff message, got: \(model.usbNetworkStatus.message)")
        try expect(!model.isUsbSetupInProgress, "Expected no fallback USB ADB setup started")
    }

    func testPersistedUsbAdbOnQuest3AndPreRefreshQuest2UsbNetSurvivePoll() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-persist-override-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-quest3-adb")
        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              echo "EUREKA-ADB device usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              echo "UsbFfs tcp:9944 tcp:9944"
              echo "UsbFfs tcp:9945 tcp:9945"
              echo "UsbFfs tcp:9946 tcp:9946"
              echo "UsbFfs tcp:9948 tcp:9948"
              exit 0
            fi
            exit 0
            """
        )

        let persistedToml = """
        [streaming]
        render_device = "quest3"
        transport = "usb_adb"
        """
        try persistedToml.write(to: configURL, atomically: true, encoding: .utf8)

        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let readyNcm = QuestUsbNetworkStatus(interfaceName: "en16", isReady: true, message: "USB network ready on en16.")
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-ADB",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        let quest2 = QuestUsbDevice(
            serial: "HOLLYWOOD-NCM",
            state: "device",
            details: "usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        )
        let customAdbStatus = HomeAdbStatus.available(at: adbURL.path, isCustom: true)

        // 1) Startup persisted usb_adb on Quest 3 must survive subsequent 5 s polls (not yanked to usb_ncm).
        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.setCustomAdbPathText(adbURL.path)
        model.wifiStatus = wifiOn
        model.networkProbeOperation = { (wifiOn, false) }
        model.passiveUsbProbeOperation = { [] }

        try expect(model.activeHeadset == .quest3 && model.serverConfig.transport == .usbAdb,
                   "Expected persisted Quest 3 + usb_adb loaded from disk")
        model.configureUsbOnStartupIfNeeded()
        try await waitUntil("Expected startup USB ADB setup to finish") {
            !model.isUsbSetupInProgress && Set(QuestUsbBridge.reversePorts).isSubset(of: model.selectedQuestUsbReversePorts)
        }

        // Subsequent poll sees the same Quest 3 -> persisted usb_adb must remain intact.
        model.applyDetectedUsbState(
            adbDevices: [quest3],
            reversePorts: Set(QuestUsbBridge.reversePorts),
            adbStatus: customAdbStatus,
            autoConfigureUsb: true
        )
        try expect(model.mainTransportSelection == .usbAdb && model.serverConfig.transport == .usbAdb,
                   "Expected persisted usb_adb on Quest 3 to survive subsequent polls")

        // Unplug + replug clears the startup override and allows Quest 3's default USB Net routing again.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: customAdbStatus, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected unplug + replug to clear startup override and resume Quest 3 auto-routing")

        // 2) Pre-refresh explicit USB Net selection on Quest 2 (whose preferred USB transport is usb_adb)
        // must adopt the discovered Quest 2 serial as manual override so the next 5 s poll keeps USB Net.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)
        model.selectHeadset(.quest2)
        let quest2Serial = quest2.serial
        model.usbNetworkSetupDeviceOperation = { _, _ in
            UsbNetworkSetupExecutionResult(
                status: readyNcm,
                succeeded: true,
                devices: [quest2],
                resolvedSerial: quest2Serial
            )
        }
        try expect(model.questUsbDevices.isEmpty && model.selectedQuestUsbSerial == nil,
                   "Expected empty USB device list before pre-refresh click")

        model.setMainTransportSelection(.usbNetwork)
        try await waitUntil("Expected pre-refresh USB Net setup on Quest 2 to succeed") {
            !model.isUsbNetworkSetupInProgress && model.usbNetworkStatus.isReady
        }
        try expect(model.selectedQuestUsbSerial == quest2.serial && model.detectedUsbHeadset?.headset == .quest2,
                   "Expected USB Net setup to populate discovered Quest 2 serial")

        // Next 5 s poll discovers Quest 2 -> must respect manual USB Net override instead of yanking to USB ADB.
        model.applyDetectedUsbState(
            adbDevices: [quest2],
            adbStatus: customAdbStatus,
            usbNetworkStatus: readyNcm,
            autoConfigureUsb: false
        )
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected pre-refresh Quest 2 USB Net selection to survive subsequent polls")
    }

    func testMismatchedHeadsetAndReverseReadFailedGuardsAndAutoReverseUnplug() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-guards-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let adbURL = root.appendingPathComponent("fake-adb-guards")
        let devicesFile = root.appendingPathComponent("guard-devices.txt")
        let reverseModeFile = root.appendingPathComponent("reverse-mode.txt")
        let reverseConfigCountFile = root.appendingPathComponent("reverse-config-count.txt")
        let quest2Line = "Q2-GUARD device usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        try Data("\(quest2Line)\n".utf8).write(to: devicesFile)
        try Data("empty\n".utf8).write(to: reverseModeFile)
        try Data("0\n".utf8).write(to: reverseConfigCountFile)

        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              cat "\(devicesFile.path)"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              mode=$(cat "\(reverseModeFile.path)")
              if [ "$mode" = "fail" ]; then
                echo "error: closed" >&2
                exit 1
              fi
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" != "--remove" ]; then
              n=$(cat "\(reverseConfigCountFile.path)")
              n=$((n + 1))
              echo "$n" > "\(reverseConfigCountFile.path)"
              exit 0
            fi
            exit 0
            """
        )

        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let defaultUsbMode = QuestUsbNetworkStatus(
            interfaceName: nil,
            isReady: false,
            message: "USB network is not set up.",
            isHeadsetInDefaultUsbMode: true
        )
        let quest2 = QuestUsbDevice(
            serial: "Q2-GUARD",
            state: "device",
            details: "usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        )
        let quest3 = QuestUsbDevice(
            serial: "Q3-GUARD",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        let customAdbStatus = HomeAdbStatus.available(at: adbURL.path, isCustom: true)

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.setCustomAdbPathText(adbURL.path)
        model.wifiStatus = wifiOn
        model.networkProbeOperation = { (wifiOn, false) }
        model.passiveUsbProbeOperation = { [] }

        // 1) Mismatched-headset guard in restoreUsbReverseIfNeeded:
        // Quest 2 attached, user selects Pico 4 (also allows usb_adb) -> must NOT auto-configure reverse on Quest 2.
        model.applyDetectedUsbState(adbDevices: [quest2], adbStatus: customAdbStatus, autoConfigureUsb: false)
        model.selectHeadset(.pico4)
        model.serverConfig.transport = .usbAdb
        model.selectedQuestUsbReversePorts = []
        model.refreshTransportHealth(force: true)
        try await waitUntil("Expected refresh to settle for mismatched Pico 4 vs Quest 2") {
            model.questUsbStatus.contains("Ready to configure")
        }
        try await Task.sleep(for: .milliseconds(150))
        let configCountAfterMismatch = Int((try String(contentsOf: reverseConfigCountFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        try expect(configCountAfterMismatch == 0 && !model.isUsbSetupInProgress,
                   "Expected mismatched active headset (Pico 4) not to auto-restore USB ADB reverse on Quest 2")

        // 2) Mismatched-headset guard in restoreUsbNetworkIfNeeded:
        // Quest 3 attached in default USB mode, user selects Quest 2 (also allows usb_ncm) -> must NOT switch Quest 3 to NCM.
        final class NcmCounter: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var value = 0
            nonisolated var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            nonisolated func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
        }
        let mismatchedNcmCounter = NcmCounter()
        let quest3Line = "Q3-GUARD device usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        try Data("\(quest3Line)\n".utf8).write(to: devicesFile)
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: customAdbStatus, usbNetworkStatus: defaultUsbMode, autoConfigureUsb: false)
        model.selectHeadset(.quest2)
        model.serverConfig.transport = .usbNcm
        model.usbNetworkStatusOperation = { defaultUsbMode }
        model.usbNetworkSetupOperation = { _, _ in
            mismatchedNcmCounter.increment()
            return (defaultUsbMode, false)
        }
        model.refreshTransportHealth(force: true)
        try await waitUntil("Expected network refresh to observe default USB mode") {
            model.usbNetworkStatus.isHeadsetInDefaultUsbMode
        }
        try await Task.sleep(for: .milliseconds(150))
        try expect(mismatchedNcmCounter.count == 0 && !model.isUsbNetworkSetupInProgress,
                   "Expected mismatched active headset (Quest 2) not to auto-restore USB Network on Quest 3")

        // 3) reverseReadFailed guard: when `adb reverse --list` fails with empty previousPorts,
        // neither triggerAutoUsbSetupIfNeeded nor restoreUsbReverseIfNeeded may fire reverse setup.
        try Data("\(quest2Line)\n".utf8).write(to: devicesFile)
        try Data("fail\n".utf8).write(to: reverseModeFile)
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)
        model.selectHeadset(.quest2)
        model.serverConfig.transport = .usbAdb
        model.selectedQuestUsbReversePorts = []
        model.refreshTransportHealth(force: true)
        try await waitUntil("Expected reverse read error to be reported") {
            model.questUsbStatus.contains("Failed to read USB reverse mappings")
        }
        try await Task.sleep(for: .milliseconds(150))
        let configCountAfterReadFailure = Int((try String(contentsOf: reverseConfigCountFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        try expect(configCountAfterReadFailure == 0 && !model.isUsbSetupInProgress,
                   "Expected reverseReadFailed to prevent both triggerAutoUsbSetupIfNeeded and restoreUsbReverseIfNeeded from running setup")

        // 4) Mid-flight unplug during automatic USB reverse restore clears stale device/detected state without backoff retry text.
        try Data("empty\n".utf8).write(to: reverseModeFile)
        // Make `devices` return empty when setup runs so collectUsbTransportSetup returns .needsDeviceSelection with devices = [].
        try Data().write(to: devicesFile)
        model.applyDetectedUsbState(
            adbDevices: [quest2],
            reversePorts: [],
            adbStatus: customAdbStatus,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected automatic reverse restore on unplugged device to finish") {
            !model.isUsbSetupInProgress && model.questUsbDevices.isEmpty
        }
        try expect(model.selectedQuestUsbSerial == nil && model.detectedUsbHeadset == nil,
                   "Expected mid-flight unplug during automatic reverse restore to clear serial and detected headset")
        try expect(!model.questUsbStatus.contains("Retrying automatically"),
                   "Expected mid-flight unplug not to schedule backoff retry message, got: \(model.questUsbStatus)")
    }

    func testExternalTomlTransportAdoptionAsyncAdbDetectAndAvpLinkLocalAddresses() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-toml-async-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-TOML",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.wifiStatus = wifiOn
        model.networkProbeOperation = { (wifiOn, false) }
        model.passiveUsbProbeOperation = { [] }

        // 1) External TOML edit changing transport while Quest 3 is attached must survive subsequent 5 s polls.
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: .nativeServer, autoConfigureUsb: false)
        try expect(model.activeHeadset == .quest3 && model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected Quest 3 attached on USB Net")

        let externalWifiToml = """
        [streaming]
        render_device = "quest3"
        transport = "wifi"
        """
        try externalWifiToml.write(to: configURL, atomically: true, encoding: .utf8)
        model.resetToDisk()
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected external TOML transport = wifi adopted")

        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: .nativeServer, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .wifi && model.serverConfig.transport == .wifi,
                   "Expected subsequent poll NOT to revert external TOML transport edit back to usb_ncm")

        // Unplug + replug clears the manual override and restores normal auto-routing.
        model.applyDetectedUsbState(adbDevices: [], adbStatus: .missing, autoConfigureUsb: false)
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: .nativeServer, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected unplug + replug after external TOML override to resume auto-routing")

        // 2) MacNetworkAddresses deduplicates and exposes non-Wi-Fi en* link-local IPv4 first for AVP USB.
        let avpAddresses = MacNetworkAddresses.addresses(
            from: [
                (interfaceName: "en0", address: "192.168.1.20"),
                (interfaceName: "en0", address: "169.254.1.2"),
                (interfaceName: "awdl0", address: "169.254.99.1"),
                (interfaceName: "en5", address: "10.0.0.20"),
                (interfaceName: "en17", address: "169.254.34.12"),
                (interfaceName: "en17", address: "169.254.34.12"),
            ],
            wifiInterface: "en0",
            includeLinkLocal: true
        )
        try expect(avpAddresses.map(\.address) == ["169.254.34.12", "10.0.0.20", "192.168.1.20"],
                   "Expected AVP USB list to prioritize non-Wi-Fi en* link-local, drop awdl0/Wi-Fi link-local, and deduplicate; got \(avpAddresses.map(\.address))")
        try expect(avpAddresses.first?.displayLabel(forAvpUsb: true) == "USB-Ethernet · en17",
                   "Expected clear USB-Ethernet interface label for Vision Pro link-local address")

        // 3) Async ADB executable detection rejects stale results after mode switch or manual edit.
        let detectEntered = DispatchSemaphore(value: 0)
        let detectRelease = DispatchSemaphore(value: 0)
        let detectCompleted = DispatchSemaphore(value: 0)
        defer { detectRelease.signal() }
        model.adbExecutableDetectOperation = {
            detectEntered.signal()
            _ = detectRelease.wait(timeout: .now() + 5)
            defer { detectCompleted.signal() }
            return "/opt/homebrew/bin/adb"
        }

        model.prefillCustomAdbPathFromDetectedExecutable()
        try await waitForSemaphore(detectEntered, message: "Expected async ADB executable detection to enter")
        model.setCustomAdbPathText("/custom/user/adb")
        detectRelease.signal()
        try await waitForSemaphore(detectCompleted, message: "Expected stale async ADB detection to exit")
        try await Task.sleep(for: .milliseconds(100))
        try expect(model.customAdbPath == "/custom/user/adb",
                   "Expected stale async ADB detection not to overwrite user-entered custom ADB path")
    }

    func testAutoRetryCountdownPreservedAcrossRefreshTicks() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let configURL = root.appendingPathComponent("oxrsys-runtime.toml")
        let profilesURL = root.appendingPathComponent("headset_profiles.json")
        let suiteName = "oxrsys-home-retry-countdown-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var value: Date
            init(_ initial: Date) { self.value = initial }
            nonisolated var now: Date {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            nonisolated func advance(by seconds: TimeInterval) {
                lock.lock()
                value = value.addingTimeInterval(seconds)
                lock.unlock()
            }
        }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var value = 0
            nonisolated var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
            nonisolated func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
        }

        let adbURL = root.appendingPathComponent("fake-adb-countdown")
        let reverseModeFile = root.appendingPathComponent("reverse-mode.txt")
        let reverseListFile = root.appendingPathComponent("reverse-list.txt")
        let reverseAttemptCountFile = root.appendingPathComponent("reverse-attempts.txt")
        let deviceLineFile = root.appendingPathComponent("device-line.txt")
        let quest3Line = "EUREKA-CD device usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        let quest2Line = "Q2-CD device usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        try Data("\(quest3Line)\n".utf8).write(to: deviceLineFile)
        try Data("fail\n".utf8).write(to: reverseModeFile)
        try Data().write(to: reverseListFile)
        try Data("0\n".utf8).write(to: reverseAttemptCountFile)

        try makeExecutableScript(
            at: adbURL,
            contents: """
            #!/bin/sh
            if [ "$1" = "version" ]; then
              echo "Android Debug Bridge version 1.0.41"
              exit 0
            fi
            if [ "$1" = "devices" ]; then
              echo "List of devices attached"
              cat "\(deviceLineFile.path)"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" = "--list" ]; then
              cat "\(reverseListFile.path)"
              exit 0
            fi
            if [ "$3" = "reverse" ] && [ "$4" != "--remove" ]; then
              n=$(cat "\(reverseAttemptCountFile.path)")
              n=$((n + 1))
              echo "$n" > "\(reverseAttemptCountFile.path)"
              mode=$(cat "\(reverseModeFile.path)")
              if [ "$mode" = "fail" ]; then
                echo "error: closed" >&2
                exit 1
              fi
              cat <<'EOF' > "\(reverseListFile.path)"
            UsbFfs tcp:9944 tcp:9944
            UsbFfs tcp:9945 tcp:9945
            UsbFfs tcp:9946 tcp:9946
            UsbFfs tcp:9948 tcp:9948
            EOF
              exit 0
            fi
            exit 0
            """
        )

        let clock = ClockBox(Date(timeIntervalSince1970: 1_700_000_000))
        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let defaultUsbMode = QuestUsbNetworkStatus(
            interfaceName: nil,
            isReady: false,
            message: "USB network is not set up.",
            isHeadsetInDefaultUsbMode: true
        )
        let failedNcm = QuestUsbNetworkStatus(
            interfaceName: nil,
            isReady: false,
            message: "Failed to switch Quest to NCM."
        )
        let readyNcm = QuestUsbNetworkStatus(
            interfaceName: "en16",
            isReady: true,
            message: "USB network ready on en16."
        )
        let quest3 = QuestUsbDevice(
            serial: "EUREKA-CD",
            state: "device",
            details: "usb:1-1 product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        let customAdbStatus = HomeAdbStatus.available(at: adbURL.path, isCustom: true)

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: configURL.path,
            profilesFilePath: profilesURL.path,
            startBackgroundTasks: false
        )
        model.currentDate = { clock.now }
        model.setCustomAdbPathText(adbURL.path)
        model.wifiStatus = wifiOn
        model.networkProbeOperation = { (wifiOn, false) }
        model.passiveUsbProbeOperation = { [] }

        // 1) USB Network auto-retry countdown survives 5 s refresh ticks and counts down.
        let ncmAttempts = Counter()
        let ncmRefreshCalls = Counter()
        model.applyDetectedUsbState(adbDevices: [quest3], adbStatus: customAdbStatus, autoConfigureUsb: false)
        try expect(model.mainTransportSelection == .usbNetwork && model.serverConfig.transport == .usbNcm,
                   "Expected Quest 3 attached on USB Network")
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)

        model.usbNetworkStatusOperation = {
            ncmRefreshCalls.increment()
            return defaultUsbMode
        }
        model.usbNetworkSetupOperation = { _, _ in
            ncmAttempts.increment()
            return ncmAttempts.count == 1 ? (failedNcm, false) : (readyNcm, true)
        }

        // Replug triggers automatic USB Net restore -> first attempt fails with 10 s backoff.
        model.applyDetectedUsbState(
            adbDevices: [quest3],
            adbStatus: customAdbStatus,
            usbNetworkStatus: defaultUsbMode,
            autoConfigureUsb: true
        )
        try await waitUntil("Expected first automatic USB Net restore attempt to fail with 10 s countdown") {
            ncmAttempts.count == 1
                && !model.isUsbNetworkSetupInProgress
                && model.usbNetworkStatus.message == "Failed to switch Quest to NCM. Retrying automatically in 10 s."
        }

        // 5 s poll tick while cooling down: must NOT retry yet AND must show remaining 5 s countdown.
        clock.advance(by: 5)
        model.refreshTransportHealth(force: false)
        try await waitUntil("Expected 5 s USB Network refresh to run and preserve 5 s countdown") {
            ncmRefreshCalls.count == 1
                && model.usbNetworkStatus.message == "Failed to switch Quest to NCM. Retrying automatically in 5 s."
        }
        try await Task.sleep(for: .milliseconds(100))
        try expect(ncmAttempts.count == 1, "Expected USB Network backoff not to retry before 10 s elapsed")

        // Another 5 s (total 10 s elapsed): poll tick triggers retry, succeeds, and clears countdown.
        clock.advance(by: 5)
        model.refreshTransportHealth(force: false)
        try await waitUntil("Expected USB Network retry after 10 s to succeed and clear countdown") {
            ncmAttempts.count == 2
                && !model.isUsbNetworkSetupInProgress
                && model.usbNetworkStatus.isReady
                && !model.usbNetworkStatus.message.contains("Retrying automatically")
        }

        // 2) USB ADB reverse auto-retry countdown survives 5 s refresh ticks and counts down.
        try Data("\(quest2Line)\n".utf8).write(to: deviceLineFile)
        model.applyDetectedUsbState(adbDevices: [], adbStatus: customAdbStatus, autoConfigureUsb: false)
        model.selectHeadset(.quest2)
        model.serverConfig.transport = .usbAdb
        model.saveStructuredConfig()

        // First failure (2 s backoff), second failure (4 s backoff), third failure (8 s backoff).
        model.refreshTransportHealth(force: true)
        try await waitUntil("Expected 1st USB reverse failure with 2 s countdown") {
            !model.isUsbSetupInProgress && model.questUsbStatus.contains("Retrying automatically in 2 s.")
        }
        clock.advance(by: 5)
        model.refreshTransportHealth(force: false)
        try await waitUntil("Expected 2nd USB reverse failure with 4 s countdown") {
            !model.isUsbSetupInProgress && model.questUsbStatus.contains("Retrying automatically in 4 s.")
        }
        clock.advance(by: 5)
        model.refreshTransportHealth(force: false)
        try await waitUntil("Expected 3rd USB reverse failure with 8 s countdown") {
            !model.isUsbSetupInProgress && model.questUsbStatus.contains("Retrying automatically in 8 s.")
        }
        let attemptsAtThirdFailure = Int(
            (try String(contentsOf: reverseAttemptCountFile, encoding: .utf8))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        ) ?? -1
        try expect(attemptsAtThirdFailure == 3, "Expected 3 USB reverse setup attempts, got \(attemptsAtThirdFailure)")

        // 5 s poll tick while 8 s backoff is cooling down (3 s remaining):
        // must NOT start a 4th attempt AND must preserve failure message with 3 s countdown.
        clock.advance(by: 5)
        model.refreshTransportHealth(force: false)
        try await waitUntil("Expected 5 s USB reverse refresh to preserve 3 s countdown") {
            model.questUsbStatus.contains("Failed to configure USB reverse")
                && model.questUsbStatus.contains("Retrying automatically in 3 s.")
        }
        try await Task.sleep(for: .milliseconds(100))
        let attemptsWhileCoolingDown = Int(
            (try String(contentsOf: reverseAttemptCountFile, encoding: .utf8))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        ) ?? -1
        try expect(attemptsWhileCoolingDown == 3, "Expected USB reverse backoff not to retry during cooldown")

        // Advance another 5 s (10 s since 3rd failure >= 8 s) and allow reverse to succeed.
        try Data("ok\n".utf8).write(to: reverseModeFile)
        clock.advance(by: 5)
        model.refreshTransportHealth(force: false)
        try await waitUntil("Expected USB reverse retry after cooldown to succeed and clear countdown") {
            !model.isUsbSetupInProgress
                && Set(QuestUsbBridge.reversePorts).isSubset(of: model.selectedQuestUsbReversePorts)
                && !model.questUsbStatus.contains("Retrying automatically")
        }
    }

    func testShellRunCapturesLargeStdoutAndStderrWithoutDeadlock() throws {
        let expectedBytes = 160 * 1024
        let successOutput = try Shell.run(
            "/bin/sh",
            [
                "-c",
                "dd if=/dev/zero bs=1024 count=160 2>/dev/null | tr '\\0' 'E' >&2; dd if=/dev/zero bs=1024 count=160 2>/dev/null | tr '\\0' 'O'",
            ],
            timeout: 10
        )
        try expect(
            successOutput.utf8.count == expectedBytes,
            "Expected \(expectedBytes) stdout bytes, got \(successOutput.utf8.count)"
        )
        try expect(
            successOutput.allSatisfy { $0 == "O" },
            "Expected stdout payload to contain only 'O' bytes"
        )

        do {
            _ = try Shell.run(
                "/bin/sh",
                [
                    "-c",
                    "dd if=/dev/zero bs=1024 count=160 2>/dev/null | tr '\\0' 'O'; dd if=/dev/zero bs=1024 count=160 2>/dev/null | tr '\\0' 'E' >&2; exit 7",
                ],
                timeout: 10
            )
            try expect(false, "Expected non-zero command to throw ShellCommandError.commandFailed")
        } catch let ShellCommandError.commandFailed(_, stderr, exitCode) {
            try expect(exitCode == 7, "Expected exit code 7, got \(exitCode)")
            try expect(
                stderr.utf8.count == expectedBytes,
                "Expected \(expectedBytes) stderr bytes, got \(stderr.utf8.count)"
            )
            try expect(
                stderr.allSatisfy { $0 == "E" },
                "Expected stderr payload to contain only 'E' bytes"
            )
        }
    }

    func testShellRunTimesOutHangingProcess() throws {
        let start = Date()
        do {
            _ = try Shell.run("/bin/sleep", ["10"], timeout: 0.2)
            try expect(false, "Expected hanging process to throw ShellCommandError.timedOut")
        } catch ShellCommandError.timedOut {
            let elapsed = Date().timeIntervalSince(start)
            try expect(elapsed < 3.0, "Expected timed-out command to abort promptly, took \(elapsed) s")
        }
    }

    func testLaunchAgentPlistEscapesXmlSpecialCharacters() throws {
        let manifestPath = "/Users/test/a&b/<c>\"d'/oxrsys-runtime.json"
        let plistData = try HomeAppModel.launchAgentPlistData(manifestPath: manifestPath)
        let xmlText = String(decoding: plistData, as: UTF8.self)
        try expect(xmlText.contains("&amp;"), "Expected LaunchAgent plist XML to escape '&'")
        try expect(xmlText.contains("&lt;"), "Expected LaunchAgent plist XML to escape '<'")

        var format = PropertyListSerialization.PropertyListFormat.binary
        let parsed = try PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: &format
        ) as? [String: Any]
        try expect(format == .xml, "Expected XML plist format")
        try expect(
            parsed?["Label"] as? String == "net.demonixis.oxrsys.runtime-env",
            "Expected LaunchAgent Label"
        )
        try expect(parsed?["RunAtLoad"] as? Bool == true, "Expected RunAtLoad = true")
        let programArguments = parsed?["ProgramArguments"] as? [String]
        try expect(
            programArguments == ["/bin/launchctl", "setenv", "XR_RUNTIME_JSON", manifestPath],
            "Expected ProgramArguments to round-trip special characters verbatim, got \(String(describing: programArguments))"
        )
    }

    func testLogHandlerClearsReadabilityHandlerOnEOFAndPreservesSplitUTF8() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "oxrsys-home-log-handler-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = HomeAppModel(
            defaults: defaults,
            configFilePath: root.appendingPathComponent("oxrsys-runtime.toml").path,
            profilesFilePath: root.appendingPathComponent("headset_profiles.json").path,
            startBackgroundTasks: false
        )

        let pipe = Pipe()
        let appID = "log-handler-test-app"
        pipe.fileHandleForReading.readabilityHandler = model.logHandler(for: appID)

        // Write valid ASCII followed by the first two bytes of a 4-byte UTF-8 sequence, then close.
        var splitChunk = Data("split-utf8-prefix ".utf8)
        splitChunk.append(contentsOf: [0xF0, 0x9F])
        try pipe.fileHandleForWriting.write(contentsOf: splitChunk)
        try pipe.fileHandleForWriting.close()

        try await waitUntil("Expected logHandler to decode split UTF-8 chunk and clear readabilityHandler on EOF") {
            pipe.fileHandleForReading.readabilityHandler == nil
                && model.appLogs[appID]?.contains("split-utf8-prefix ") == true
        }
    }

    private func waitForSemaphore(_ semaphore: DispatchSemaphore, message: String) async throws {
        let signaled = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + 5) == .success)
            }
        }
        try expect(signaled, message)
    }

    private func waitUntil(_ message: String, timeoutSeconds: TimeInterval = 5, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                try expect(false, message)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func makeAppBundle(
        at appURL: URL,
        bundleIdentifier: String,
        bundleName: String,
        executableName: String
    ) throws {
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let info: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleName": bundleName,
            "CFBundleExecutable": executableName,
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contentsURL.appendingPathComponent("Info.plist"))

        let executableURL = macOSURL.appendingPathComponent(executableName)
        try Data("#!/bin/zsh\n".utf8).write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
    }

    private func makeExecutableScript(at url: URL, contents: String) throws {
        try Data(contents.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("oxrsys-home-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() {
            XCTFail(message)
            throw HomeLauncherTestFailure(description: message)
        }
    }
}
