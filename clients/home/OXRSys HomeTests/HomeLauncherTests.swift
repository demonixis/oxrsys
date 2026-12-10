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

    func testSmartAutoTransportReadiness() throws {
        let wifiOn = MacWifiStatus(interfaceName: "en0", isPoweredOn: true, message: "WiFi is on on en0.")
        let wifiOff = MacWifiStatus(interfaceName: "en0", isPoweredOn: false, message: "WiFi is off on en0.")
        let usbNetDisconnected = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "No Quest is connected over USB.")
        let usbNetReady = QuestUsbNetworkStatus(
            interfaceName: "en16",
            isReady: true,
            message: "USB network ready on en16: Mac 192.168.42.1, headset 192.168.42.2."
        )
        let avpDisconnected = AVPUSBLinkStatus.disconnected("", message: AVPUSBEthernetLink.emptyAddressMessage)

        // First launch: Wi-Fi on, no USB cable, no adb -> green Ready on Wi-Fi, never red "Action needed".
        let wifiFallback = SmartTransportPolicy.resolve(
            questUsbDevices: [],
            selectedQuestUsbSerial: nil,
            selectedQuestUsbReversePorts: [],
            adbStatus: .missing,
            isUsbSetupInProgress: false,
            usbNetworkStatus: usbNetDisconnected,
            isUsbNetworkSetupInProgress: false,
            avpUsbDetected: false,
            avpUsbLinkStatus: avpDisconnected,
            wifiStatus: wifiOn,
            runtimeActivity: .idle
        )
        try expect(wifiFallback.preferredTransport == .wifi, "Expected Wi-Fi fallback when no USB headset is connected")
        try expect(wifiFallback.readiness.isReady, "Expected green Ready when Wi-Fi is on and no USB cable is plugged")
        try expect(!wifiFallback.readiness.canConfigureUsb, "Expected no Configure button when no USB cable is plugged")

        // No USB cable and Wi-Fi off -> not ready.
        let offline = SmartTransportPolicy.resolve(
            questUsbDevices: [],
            selectedQuestUsbSerial: nil,
            selectedQuestUsbReversePorts: [],
            adbStatus: .missing,
            isUsbSetupInProgress: false,
            usbNetworkStatus: usbNetDisconnected,
            isUsbNetworkSetupInProgress: false,
            avpUsbDetected: false,
            avpUsbLinkStatus: avpDisconnected,
            wifiStatus: wifiOff,
            runtimeActivity: .idle
        )
        try expect(!offline.readiness.isReady, "Expected not ready when both USB and Wi-Fi are unavailable")

        // Quest 3 connected over USB -> prefers USB Network (usb_ncm).
        let quest3Device = QuestUsbDevice(
            serial: "2G0YC1ZF000001",
            state: "device",
            details: "usb:336592896X product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        try expect(quest3Device.isQuest3, "Expected Quest 3 detection")

        let quest3NeedsSetup = SmartTransportPolicy.resolve(
            questUsbDevices: [quest3Device],
            selectedQuestUsbSerial: quest3Device.serial,
            selectedQuestUsbReversePorts: [],
            adbStatus: .nativeUsb,
            isUsbSetupInProgress: false,
            usbNetworkStatus: usbNetDisconnected,
            isUsbNetworkSetupInProgress: false,
            avpUsbDetected: false,
            avpUsbLinkStatus: avpDisconnected,
            wifiStatus: wifiOn,
            runtimeActivity: .idle
        )
        try expect(quest3NeedsSetup.preferredTransport == .usbNetwork, "Expected Quest 3 USB to prefer USB Network (usb_ncm)")
        try expect(quest3NeedsSetup.usbSetupTarget == .usbNetwork, "Expected Configure target to be USB Network")
        try expect(quest3NeedsSetup.readiness.canConfigureUsb, "Expected Configure action for Quest 3 USB Net")
        try expect(quest3NeedsSetup.readiness.isReady, "Expected Wi-Fi failover to keep Auto Ready while USB Net is unconfigured")

        let quest3Ready = SmartTransportPolicy.resolve(
            questUsbDevices: [quest3Device],
            selectedQuestUsbSerial: quest3Device.serial,
            selectedQuestUsbReversePorts: [],
            adbStatus: .nativeUsb,
            isUsbSetupInProgress: false,
            usbNetworkStatus: usbNetReady,
            isUsbNetworkSetupInProgress: false,
            avpUsbDetected: false,
            avpUsbLinkStatus: avpDisconnected,
            wifiStatus: wifiOn,
            runtimeActivity: .idle
        )
        try expect(quest3Ready.preferredTransport == .usbNetwork, "Expected Quest 3 USB Net ready preference")
        try expect(quest3Ready.readiness.isReady, "Expected Ready when Quest 3 USB Net is configured")
        try expect(!quest3Ready.readiness.canConfigureUsb, "Expected no Configure button when Quest 3 USB Net is already ready")

        // Quest 2 / Pico connected over USB -> prefers USB ADB (usb_adb).
        let quest2Device = QuestUsbDevice(
            serial: "1WMHH000000001",
            state: "device",
            details: "usb:1-1 product:hollywood model:Quest_2 device:hollywood transport_id:2"
        )
        try expect(!quest2Device.isQuest3, "Expected Quest 2 not to match Quest 3")

        let quest2NeedsReverse = SmartTransportPolicy.resolve(
            questUsbDevices: [quest2Device],
            selectedQuestUsbSerial: quest2Device.serial,
            selectedQuestUsbReversePorts: [],
            adbStatus: .nativeServer,
            isUsbSetupInProgress: false,
            usbNetworkStatus: usbNetDisconnected,
            isUsbNetworkSetupInProgress: false,
            avpUsbDetected: false,
            avpUsbLinkStatus: avpDisconnected,
            wifiStatus: wifiOn,
            runtimeActivity: .idle
        )
        try expect(quest2NeedsReverse.preferredTransport == .usbAdb, "Expected non-Quest-3 USB headset to prefer USB ADB")
        try expect(quest2NeedsReverse.usbSetupTarget == .usbAdb, "Expected Configure target to be USB ADB")
        try expect(quest2NeedsReverse.readiness.canConfigureUsb, "Expected Configure action for Quest 2 USB ADB")
        try expect(quest2NeedsReverse.readiness.isReady, "Expected Wi-Fi failover to keep Auto Ready while USB reverse is unconfigured")

        let quest2Ready = SmartTransportPolicy.resolve(
            questUsbDevices: [quest2Device],
            selectedQuestUsbSerial: quest2Device.serial,
            selectedQuestUsbReversePorts: Set(QuestUsbBridge.reversePorts),
            adbStatus: .nativeServer,
            isUsbSetupInProgress: false,
            usbNetworkStatus: usbNetDisconnected,
            isUsbNetworkSetupInProgress: false,
            avpUsbDetected: false,
            avpUsbLinkStatus: avpDisconnected,
            wifiStatus: wifiOn,
            runtimeActivity: .idle
        )
        try expect(quest2Ready.preferredTransport == .usbAdb, "Expected Quest 2 USB ADB ready preference")
        try expect(quest2Ready.readiness.isReady, "Expected Ready when Quest 2 USB reverse ports are active")
        try expect(!quest2Ready.readiness.canConfigureUsb, "Expected no Configure button when USB reverse is already configured")

        // Vision Pro USB Ethernet detected -> prefers AVP USB.
        let avpDetected = SmartTransportPolicy.resolve(
            questUsbDevices: [],
            selectedQuestUsbSerial: nil,
            selectedQuestUsbReversePorts: [],
            adbStatus: .missing,
            isUsbSetupInProgress: false,
            usbNetworkStatus: usbNetDisconnected,
            isUsbNetworkSetupInProgress: false,
            avpUsbDetected: true,
            avpUsbLinkStatus: avpDisconnected,
            wifiStatus: wifiOn,
            runtimeActivity: .idle
        )
        try expect(avpDetected.preferredTransport == .avpUsb, "Expected Vision Pro USB Ethernet to prefer AVP USB")
        try expect(avpDetected.readiness.isReady, "Expected Vision Pro USB Ethernet to be Ready")

        // Verify HomeAppModel default .auto state uses Smart Auto instead of forcing .usbAdb red error.
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "oxrsys-home-smart-auto-\(UUID().uuidString)"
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
        try expect(model.mainTransportSelection == .auto, "Expected default transport selection to be .auto, not forced .usbAdb")
        try expect(model.mainTransportReadiness.isReady, "Expected default .auto launch with Wi-Fi on to be Ready")

        // Verify Dynamic Resolution USB ADB applicability helper.
        model.serverConfig.renderDevice = .quest3
        model.serverConfig.transport = .wifi
        try expect(!model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor unavailable on Wi-Fi")
        model.serverConfig.transport = .usbNcm
        try expect(!model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor unavailable on USB Network")
        model.serverConfig.transport = .usbAdb
        try expect(model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor available on USB ADB")
        model.serverConfig.renderDevice = .avp
        try expect(!model.isUsbAdbApplicableForDynamicResolution, "Expected Dynamic Resolution Floor unavailable for Vision Pro")
    }

    func testNonWifiInterfaceFilteringAndHeaderDevicePresentation() throws {
        // On a Mac Studio where en0 is wired Ethernet and en1 is Wi-Fi, en0 must NOT be dropped.
        let candidates = [
            MacNetworkInterfaceAddress(interface: "lo0", address: "127.0.0.1"),
            MacNetworkInterfaceAddress(interface: "en0", address: "192.168.1.50"),
            MacNetworkInterfaceAddress(interface: "en1", address: "192.168.1.51"),
            MacNetworkInterfaceAddress(interface: "en17", address: "169.254.34.12"),
        ]
        let filtered = HomeNetworkInterfaces.filterNonWifiIPv4Addresses(candidates, wifiInterfaceName: "en1")
        try expect(filtered.map(\.interface) == ["en0", "en17"], "Expected loopback and Wi-Fi (en1) excluded while preserving wired en0 and USB en17")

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

        // 1) Switching USB Net -> Auto while setup is in flight must immediately invalidate
        // the in-flight request and reject its completion without overwriting config to usb_ncm.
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

        model.setMainTransportSelection(.auto)
        try expect(!model.isUsbNetworkSetupInProgress, "Expected switching to Auto to invalidate in-flight USB Network setup")
        try expect(model.mainTransportSelection == .auto, "Expected Auto transport selection")
        try expect(model.serverConfig.transport == .auto, "Expected Auto transport in config")

        releaseSwitch.signal()
        try await waitForSemaphore(completedSwitch, message: "Expected stale USB Network setup task to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.mainTransportSelection == .auto, "Expected stale USB Network result not to change selection")
        try expect(model.serverConfig.transport == .auto, "Expected stale USB Network result not to overwrite serverConfig.transport")
        let diskAfterAuto = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterAuto.transport == .auto, "Expected stale USB Network result not to persist usb_ncm on disk")

        // 2) Starting Configure in Auto and then switching to USB Net while in flight must not
        // drop the new USB Net setup, must ignore the stale Auto result, and must persist usb_ncm
        // when the new USB Net setup completes.
        let quest3Device = QuestUsbDevice(
            serial: "2G0YC1ZF000001",
            state: "device",
            details: "usb:336592896X product:eureka model:Quest_3 device:eureka transport_id:4"
        )
        model.questUsbDevices = [quest3Device]
        model.selectedQuestUsbSerial = quest3Device.serial
        model.adbStatus = .nativeUsb
        model.usbNetworkStatus = QuestUsbNetworkStatus(interfaceName: nil, isReady: false, message: "Not configured")

        final class TwoCallGate: @unchecked Sendable {
            private let lock = NSLock()
            private nonisolated(unsafe) var callCount = 0
            let enteredFirst = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)
            let completedFirst = DispatchSemaphore(value: 0)
            let enteredSecond = DispatchSemaphore(value: 0)
            let releaseSecond = DispatchSemaphore(value: 0)

            nonisolated func run(status: QuestUsbNetworkStatus) -> (QuestUsbNetworkStatus, Bool) {
                lock.lock()
                callCount += 1
                let index = callCount
                lock.unlock()
                if index == 1 {
                    enteredFirst.signal()
                    _ = releaseFirst.wait(timeout: .now() + 5)
                    completedFirst.signal()
                    return (status, true)
                }
                enteredSecond.signal()
                _ = releaseSecond.wait(timeout: .now() + 5)
                return (status, true)
            }

            nonisolated func releaseAll() {
                releaseFirst.signal()
                releaseSecond.signal()
            }
        }

        let twoCallGate = TwoCallGate()
        defer { twoCallGate.releaseAll() }
        model.usbNetworkSetupOperation = { _, _ in
            twoCallGate.run(status: readyStatus)
        }

        model.configurePreferredUsbTransport()
        try expect(model.isUsbNetworkSetupInProgress, "Expected Auto Configure to start USB Network setup")
        try await waitForSemaphore(twoCallGate.enteredFirst, message: "Expected Auto USB Network setup to start")

        model.setMainTransportSelection(.usbNetwork)
        try expect(model.mainTransportSelection == .usbNetwork, "Expected explicit USB Network selection")
        try expect(model.isUsbNetworkSetupInProgress, "Expected new USB Network setup to run")
        try await waitForSemaphore(twoCallGate.enteredSecond, message: "Expected explicit USB Network setup not to be dropped while Auto setup was in flight")

        twoCallGate.releaseFirst.signal()
        try await waitForSemaphore(twoCallGate.completedFirst, message: "Expected stale Auto USB Network task to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.isUsbNetworkSetupInProgress, "Expected stale Auto completion not to clear active USB Network setup")
        try expect(model.serverConfig.transport == .auto, "Expected stale Auto completion not to persist usb_ncm prematurely")

        twoCallGate.releaseSecond.signal()
        try await waitUntil("Expected explicit USB Network setup to finish and persist usb_ncm") {
            !model.isUsbNetworkSetupInProgress && model.serverConfig.transport == .usbNcm
        }
        try expect(model.mainTransportSelection == .usbNetwork, "Expected USB Network selection after completion")
        let diskAfterUsbNet = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterUsbNet.transport == .usbNcm, "Expected explicit USB Network setup to persist usb_ncm on disk")

        // 3) Resetting defaults while USB Network setup is in flight must invalidate the setup
        // and keep the default Auto transport on disk.
        let enteredReset = DispatchSemaphore(value: 0)
        let releaseReset = DispatchSemaphore(value: 0)
        let completedReset = DispatchSemaphore(value: 0)
        defer { releaseReset.signal() }
        model.usbNetworkSetupOperation = { _, _ in
            enteredReset.signal()
            _ = releaseReset.wait(timeout: .now() + 5)
            defer { completedReset.signal() }
            return (readyStatus, true)
        }

        model.setMainTransportSelection(.usbNetwork)
        try await waitForSemaphore(enteredReset, message: "Expected USB Network setup before reset to start")

        model.resetStreamingConfigToDefaults()
        try expect(!model.isUsbNetworkSetupInProgress, "Expected reset to defaults to invalidate in-flight USB Network setup")
        try expect(model.mainTransportSelection == .auto, "Expected reset to defaults to restore Auto selection")
        try expect(model.serverConfig.transport == .auto, "Expected reset to defaults to restore Auto transport")

        releaseReset.signal()
        try await waitForSemaphore(completedReset, message: "Expected stale reset USB Network task to exit")
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.serverConfig.transport == .auto, "Expected stale USB Network setup not to override reset defaults")
        let diskAfterReset = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterReset.transport == .auto, "Expected reset defaults to remain Auto on disk")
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

        // 1) Switching USB ADB -> Auto while setup is in flight must invalidate the request
        // and prevent the stale setup from overwriting serverConfig.transport to usb_adb.
        model.setMainTransportSelection(.usbAdb)
        try expect(model.isUsbSetupInProgress, "Expected USB ADB setup to start")
        try expect(model.mainTransportSelection == .usbAdb, "Expected USB ADB selection while setting up")
        try await waitUntil("Expected USB ADB setup #1 to enter reverse --list") {
            FileManager.default.fileExists(atPath: entered1.path)
        }

        model.setMainTransportSelection(.auto)
        try expect(!model.isUsbSetupInProgress, "Expected switching to Auto to invalidate in-flight USB ADB setup")
        try expect(model.mainTransportSelection == .auto, "Expected Auto selection")
        try expect(model.serverConfig.transport == .auto, "Expected Auto transport in config")

        try? FileManager.default.removeItem(at: gate1)
        try await waitUntil("Expected stale USB ADB setup #1 to finish") {
            FileManager.default.fileExists(atPath: finished1.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.mainTransportSelection == .auto, "Expected stale USB ADB result not to change selection")
        try expect(model.serverConfig.transport == .auto, "Expected stale USB ADB result not to overwrite serverConfig.transport")
        let diskAfterAuto = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterAuto.transport == .auto, "Expected stale USB ADB result not to persist usb_adb on disk")

        // Wait for the background refresh kicked off by switching to Auto so the counter is quiet.
        try await waitUntil("Expected Auto transport refresh to settle") {
            model.questUsbDevices.count == 1
        }
        let baselineCount = Int((try String(contentsOf: counterFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        // 2) Starting Configure in Auto and switching to USB ADB while in flight must launch the
        // new USB ADB setup, ignore the stale Auto result, and persist usb_adb from the new setup.
        let autoIndex = baselineCount + 1
        let usbAdbIndex = baselineCount + 2
        let gateAuto = URL(fileURLWithPath: "\(gatePrefix)\(autoIndex)")
        let enteredAuto = URL(fileURLWithPath: "\(enteredPrefix)\(autoIndex)")
        let finishedAuto = URL(fileURLWithPath: "\(finishedPrefix)\(autoIndex)")
        let gateUsbAdb = URL(fileURLWithPath: "\(gatePrefix)\(usbAdbIndex)")
        let enteredUsbAdb = URL(fileURLWithPath: "\(enteredPrefix)\(usbAdbIndex)")
        try Data().write(to: gateAuto)
        try Data().write(to: gateUsbAdb)
        defer {
            try? FileManager.default.removeItem(at: gateAuto)
            try? FileManager.default.removeItem(at: gateUsbAdb)
        }

        model.selectedQuestUsbReversePorts = []
        model.configurePreferredUsbTransport()
        try expect(model.isUsbSetupInProgress, "Expected Auto Configure to start USB ADB setup")
        try await waitUntil("Expected Auto USB ADB setup to enter") {
            FileManager.default.fileExists(atPath: enteredAuto.path)
        }

        model.setMainTransportSelection(.usbAdb)
        try expect(model.mainTransportSelection == .usbAdb, "Expected explicit USB ADB selection")
        try expect(model.isUsbSetupInProgress, "Expected new USB ADB setup to be in progress")
        try await waitUntil("Expected explicit USB ADB setup not to be dropped while Auto setup was in flight") {
            FileManager.default.fileExists(atPath: enteredUsbAdb.path)
        }

        try? FileManager.default.removeItem(at: gateAuto)
        try await waitUntil("Expected stale Auto USB ADB setup to exit") {
            FileManager.default.fileExists(atPath: finishedAuto.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.isUsbSetupInProgress, "Expected stale Auto completion not to clear active USB ADB setup")
        try expect(model.serverConfig.transport == .auto, "Expected stale Auto completion not to persist usb_adb prematurely")

        try? FileManager.default.removeItem(at: gateUsbAdb)
        try await waitUntil("Expected explicit USB ADB setup to finish and persist usb_adb") {
            !model.isUsbSetupInProgress && model.serverConfig.transport == .usbAdb
        }
        try expect(model.mainTransportSelection == .usbAdb, "Expected USB ADB selection after completion")
        let diskAfterUsbAdb = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterUsbAdb.transport == .usbAdb, "Expected explicit USB ADB setup to persist usb_adb on disk")

        // 3) Resetting to defaults while USB ADB setup is in flight must invalidate the setup
        // and keep Auto on disk.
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
        try expect(model.mainTransportSelection == .auto, "Expected reset to defaults to restore Auto selection")
        try expect(model.serverConfig.transport == .auto, "Expected reset to defaults to restore Auto transport")

        try? FileManager.default.removeItem(at: gateReset)
        try await waitUntil("Expected stale reset USB ADB setup to finish") {
            FileManager.default.fileExists(atPath: finishedReset.path)
        }
        try await Task.sleep(for: .milliseconds(100))

        try expect(model.serverConfig.transport == .auto, "Expected stale USB ADB setup not to override reset defaults")
        let diskAfterReset = OXRSysServerConfig.parse(from: try String(contentsOf: configURL, encoding: .utf8))
        try expect(diskAfterReset.transport == .auto, "Expected reset defaults to remain Auto on disk")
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
