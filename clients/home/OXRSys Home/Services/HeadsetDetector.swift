// SPDX-License-Identifier: MPL-2.0

import Foundation
import IOKit
import IOKit.usb

nonisolated struct PassiveUsbDeviceDescriptor: Equatable, Sendable {
    var vendorID: Int
    var productID: Int?
    var productName: String?
    var serialNumber: String?
}

nonisolated enum UsbHeadsetDetectionSource: String, Equatable, Sendable {
    case adb
    case usbDescriptor
    case avpUsbEthernet
}

nonisolated struct DetectedUsbHeadset: Equatable, Sendable {
    var headset: RenderDeviceSetting
    var source: UsbHeadsetDetectionSource
    var serial: String?
    var hardwareName: String?

    var displayName: String {
        headset.shortName
    }
}

/// Pure, unit-testable classifier for headset identity across ADB metadata, passive USB descriptors,
/// Vision Pro USB Ethernet presence, and runtime streaming status.
nonisolated enum HeadsetDetector {
    static let metaVendorID = 0x2833
    static let picoVendorID = 0x2d40

    /// Classifies an ADB `devices -l` or native ADB banner details string into a supported headset.
    /// Checks Quest 3S (`panther` / `Quest 3S`) strictly before Quest 3 (`eureka` / `Quest 3`).
    static func detect(fromAdbDetails details: String) -> RenderDeviceSetting? {
        classifyModelIdentifier(details, allowGenericOculusQuest: true, allowGenericPico: false)
    }

    /// Classifies a passive IOKit `IOUSBHostDevice` descriptor (works before ADB authorization).
    static func detect(fromPassiveUsbDescriptor descriptor: PassiveUsbDeviceDescriptor) -> RenderDeviceSetting? {
        switch descriptor.vendorID {
        case metaVendorID:
            guard let productName = descriptor.productName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !productName.isEmpty else {
                return nil
            }
            if let specific = classifyModelIdentifier(
                productName,
                allowGenericOculusQuest: true,
                allowGenericPico: false
            ) {
                return specific
            }
            // Original Quest 1 reports USB product name "Quest" under Meta vendor ID 0x2833.
            let lower = productName.lowercased()
            if lower == "quest" || lower == "oculus quest" {
                return .quest1
            }
            return nil

        case picoVendorID:
            guard let productName = descriptor.productName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !productName.isEmpty else {
                return nil
            }
            let lower = productName.lowercased()
            if lower.contains("neo") {
                return nil
            }
            return classifyModelIdentifier(
                productName,
                allowGenericOculusQuest: false,
                allowGenericPico: true
            )

        default:
            return nil
        }
    }

    /// Classifies a live streaming client reported by `runtime_status.json` for mismatch detection.
    /// Returns `nil` for simulators or generic/ambiguous client names (e.g. plain "Quest").
    static func detect(
        fromClientName clientName: String?,
        deviceType: RuntimeDeviceType?
    ) -> RenderDeviceSetting? {
        if deviceType == .simulator {
            return nil
        }
        if deviceType == .visionPro {
            return .avp
        }

        if let trimmed = clientName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            let lower = trimmed.lowercased()
            if lower.contains("vision pro") || lower.contains("visionos") {
                return .avp
            }
            if let classified = classifyModelIdentifier(
                trimmed,
                allowGenericOculusQuest: true,
                allowGenericPico: deviceType == .pico
            ) {
                return classified
            }
        }

        if deviceType == .pico {
            return .pico4
        }

        return nil
    }

    /// Combines all USB signals in priority order:
    /// 1. Selected authorized ADB device
    /// 2. Any authorized ADB device
    /// 3. Any ADB device (including unauthorized if details identify a model)
    /// 4. Passive IOKit USB descriptors (Meta / Pico, pre-authorization)
    /// 5. Vision Pro USB Ethernet hardware port
    static func detect(
        adbDevices: [QuestUsbDevice],
        selectedSerial: String?,
        passiveUsbDevices: [PassiveUsbDeviceDescriptor],
        avpUsbDetected: Bool
    ) -> DetectedUsbHeadset? {
        let usableDevices = adbDevices.filter(\.isUsable)

        if let selectedSerial,
           let selected = usableDevices.first(where: { $0.serial == selectedSerial }),
           let headset = detect(fromAdbDetails: selected.details) {
            return DetectedUsbHeadset(
                headset: headset,
                source: .adb,
                serial: selected.serial,
                hardwareName: headset.shortName
            )
        }

        for device in usableDevices {
            if let headset = detect(fromAdbDetails: device.details) {
                return DetectedUsbHeadset(
                    headset: headset,
                    source: .adb,
                    serial: device.serial,
                    hardwareName: headset.shortName
                )
            }
        }

        for device in adbDevices {
            if let headset = detect(fromAdbDetails: device.details) {
                return DetectedUsbHeadset(
                    headset: headset,
                    source: .adb,
                    serial: device.serial,
                    hardwareName: headset.shortName
                )
            }
        }

        for descriptor in passiveUsbDevices {
            if let headset = detect(fromPassiveUsbDescriptor: descriptor) {
                return DetectedUsbHeadset(
                    headset: headset,
                    source: .usbDescriptor,
                    serial: descriptor.serialNumber,
                    hardwareName: descriptor.productName ?? headset.shortName
                )
            }
        }

        if avpUsbDetected {
            return DetectedUsbHeadset(
                headset: .avp,
                source: .avpUsbEthernet,
                serial: nil,
                hardwareName: RenderDeviceSetting.avp.shortName
            )
        }

        return nil
    }

    /// Queries macOS IOKit for connected Meta (`0x2833`) and Pico (`0x2d40`) USB devices without claiming them.
    static func connectedPassiveUsbDescriptors() -> [PassiveUsbDeviceDescriptor] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else {
            return []
        }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var descriptors: [PassiveUsbDeviceDescriptor] = []
        while case let device = IOIteratorNext(iterator), device != 0 {
            defer { IOObjectRelease(device) }
            guard let vendorID = registryInt(device, key: "idVendor"),
                  vendorID == metaVendorID || vendorID == picoVendorID else {
                continue
            }

            let productID = registryInt(device, key: "idProduct")
            let productName = registryString(device, key: "USB Product Name")
                ?? registryString(device, key: kUSBProductString)
            let serialNumber = registryString(device, key: "USB Serial Number")
                ?? registryString(device, key: kUSBSerialNumberString)

            descriptors.append(
                PassiveUsbDeviceDescriptor(
                    vendorID: vendorID,
                    productID: productID,
                    productName: productName,
                    serialNumber: serialNumber
                )
            )
        }
        return descriptors
    }

    private static func classifyModelIdentifier(
        _ raw: String,
        allowGenericOculusQuest: Bool,
        allowGenericPico: Bool
    ) -> RenderDeviceSetting? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let lower = trimmed.lowercased()
        let spaced = lower
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        // 1. Quest 3S MUST be checked before Quest 3 so "Quest 3S" never matches "Quest 3".
        if containsToken(lower, "panther")
            || containsPhrase(spaced, "quest 3s")
            || lower.contains("quest3s") {
            return .quest3s
        }

        // 2. Quest 3
        if containsToken(lower, "eureka")
            || containsPhrase(spaced, "quest 3")
            || lower.contains("quest3") {
            return .quest3
        }

        // 3. Quest Pro
        if containsToken(lower, "seacliff")
            || containsPhrase(spaced, "quest pro")
            || lower.contains("questpro") {
            return .questPro
        }

        // 4. Pico 4
        if containsToken(lower, "phoenix")
            || containsToken(lower, "a8110")
            || containsToken(lower, "a8150")
            || containsPhrase(spaced, "pico 4")
            || lower.contains("pico4") {
            return .pico4
        }
        if allowGenericPico && containsToken(spaced, "pico") {
            return .pico4
        }

        // 5. Quest 2 (checked before generic "Oculus Quest" so "Oculus Quest 2" maps to Quest 2).
        if containsToken(lower, "hollywood")
            || containsPhrase(spaced, "quest 2")
            || lower.contains("quest2") {
            return .quest2
        }

        // 6. Quest 1
        if containsToken(lower, "monterey")
            || containsPhrase(spaced, "quest 1")
            || lower.contains("quest1") {
            return .quest1
        }
        if allowGenericOculusQuest && containsPhrase(spaced, "oculus quest") {
            return .quest1
        }

        return nil
    }

    private static func containsToken(_ text: String, _ token: String) -> Bool {
        let tokens = text.split { character in
            !(character.isLetter || character.isNumber)
        }
        return tokens.contains { $0 == token }
    }

    private static func containsPhrase(_ spacedText: String, _ phrase: String) -> Bool {
        let words = spacedText.split { character in
            !(character.isLetter || character.isNumber)
        }
        let targetWords = phrase.split(separator: " ")
        guard !targetWords.isEmpty, words.count >= targetWords.count else {
            return false
        }
        for startIndex in 0...(words.count - targetWords.count) {
            var matched = true
            for offset in 0..<targetWords.count where words[startIndex + offset] != targetWords[offset] {
                matched = false
                break
            }
            if matched {
                return true
            }
        }
        return false
    }

    private static func registryInt(_ entry: io_registry_entry_t, key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber)?.intValue
    }

    private static func registryString(_ entry: io_registry_entry_t, key: String) -> String? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }
}
