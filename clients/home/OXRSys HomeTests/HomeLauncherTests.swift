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
        try expect(merged.contains("transport = \"auto\""), "Expected default transport serialization")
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
        try expect(merged.contains("passthrough_enabled = false"), "Expected default passthrough serialization")
        try expect(merged.contains("app_alpha_blend_passthrough = false"), "Expected default app alpha blend serialization")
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
        let original = """
        [streaming]
        transport = "wifi"
        wifi_peer_to_peer = true
        """
        var config = OXRSysServerConfig.parse(from: original)
        config.transport = HomePrimaryTransport.avpUsb.configTransport

        let updated = config.merged(into: original)
        try expect(OXRSysServerConfig.parse(from: updated).transport == .auto, "Expected AVP USB to use automatic transport")
        try expect(updated.contains("wifi_peer_to_peer = true"), "Expected the peer-to-peer setting to survive the save")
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
        try expect(backoff.canAttempt(at: start.addingTimeInterval(30)), "Expected a retry once the delay elapsed")

        backoff.reset()
        try expect(backoff.canAttempt(at: start), "Expected reset to allow an immediate attempt")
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
            armed: String? = nil,
            selected: String? = "Q1",
            devices: [QuestUsbDevice] = [quest, unauthorized],
            ports: Set<Int> = partialPorts,
            readFailed: Bool = false
        ) -> Bool {
            HomeUsbAutoSetup.shouldRestoreReverse(
                persistedTransport: transport,
                selectedTransport: selection,
                armedSerial: armed,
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
        try expect(!decide(transport: .auto), "Expected auto not to start USB reverse on its own")
        try expect(!decide(transport: .auto, armed: "Q2"), "Expected auto not to restore for another device")
        try expect(decide(transport: .auto, armed: "Q1"), "Expected auto to restore mappings it saw on this device")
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
