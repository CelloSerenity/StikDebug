//
//  IdeviceFFIBridge.swift
//  StikDebug
//
//  Created by Stephen on 2026/3/30.
//

import Foundation
import UIKit
import idevice

private enum IdeviceBridge {
    static let processQueue = DispatchQueue(label: "com.stikdebug.processInspector", qos: .userInitiated)

    static func makeError(
        domain: String = "StikDebug",
        code: Int = -1,
        message: String
    ) -> NSError {
        NSError(
            domain: domain,
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    static func string(from cString: UnsafePointer<CChar>?) -> String? {
        guard let cString else { return nil }
        return String(validatingUTF8: cString)
    }

    static func consumeFFIError(
        _ ffiError: UnsafeMutablePointer<IdeviceFfiError>?,
        fallback: String,
        domain: String = "StikDebug"
    ) -> NSError {
        guard let ffiError else {
            return makeError(domain: domain, message: fallback)
        }

        let code = Int(ffiError.pointee.code)
        let detail = string(from: ffiError.pointee.message) ?? fallback
        let message = detail == fallback ? fallback : "\(fallback): \(detail)"
        idevice_error_free(ffiError)
        return makeError(domain: domain, code: code, message: message)
    }

    static func mappedFileData(atPath path: String, description: String) throws -> Data {
        let url = URL(fileURLWithPath: path)

        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard !data.isEmpty else {
                throw makeError(message: "\(description) is empty")
            }
            return data
        } catch let error as NSError {
            throw makeError(code: error.code, message: "Failed to read \(description): \(error.localizedDescription)")
        }
    }

    static func uint64Value(from plist: plist_t?, fieldName: String) throws -> UInt64 {
        guard let plist else {
            throw makeError(message: "\(fieldName) was not returned by lockdownd")
        }

        var value: UInt64 = 0
        plist_get_uint_val(plist, &value)

        guard value != 0 else {
            throw makeError(message: "Failed to decode \(fieldName)")
        }

        return value
    }

    static func withTunnelHandles<T>(
        for context: JITEnableContext,
        _ body: (OpaquePointer, OpaquePointer) throws -> T
    ) throws -> T {
        let handles = try activeTunnelHandles(for: context)
        return try body(handles.adapter, handles.handshake)
    }

    static func connectClient(
        fallback: String,
        missingClientMessage: String,
        domain: String = "StikDebug",
        connect: (UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    ) throws -> OpaquePointer {
        var client: OpaquePointer?
        if let ffiError = connect(&client) {
            throw consumeFFIError(ffiError, fallback: fallback, domain: domain)
        }

        guard let client else {
            throw makeError(domain: domain, message: missingClientMessage)
        }

        return client
    }

    static func withConnectedClient<T>(
        fallback: String,
        missingClientMessage: String,
        domain: String = "StikDebug",
        connect: (UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?,
        cleanup: (OpaquePointer) -> Void,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        let client = try connectClient(
            fallback: fallback,
            missingClientMessage: missingClientMessage,
            domain: domain,
            connect: connect
        )
        defer { cleanup(client) }
        return try body(client)
    }

    static func plistDictionaries(adapter: OpaquePointer, handshake: OpaquePointer, applicationType: String? = nil) throws -> [[String: Any]] {
        try withConnectedClient(
            fallback: "Failed to connect to installation proxy",
            missingClientMessage: "Installation proxy client was not created",
            connect: { installation_proxy_connect_rsd(adapter, handshake, $0) },
            cleanup: { installation_proxy_client_free($0) }
        ) { client in
            var rawApps: UnsafeMutableRawPointer?
            var count = 0
            let ffiError: UnsafeMutablePointer<IdeviceFfiError>?
            if let applicationType {
                ffiError = applicationType.withCString {
                    installation_proxy_get_apps(client, $0, nil, 0, &rawApps, &count)
                }
            } else {
                ffiError = installation_proxy_get_apps(client, nil, nil, 0, &rawApps, &count)
            }
            if let ffiError {
                throw consumeFFIError(ffiError, fallback: "Failed to fetch installed apps")
            }

            guard let rawApps, count > 0 else { return [] }

            let apps = rawApps.assumingMemoryBound(to: plist_t?.self)
            defer {
                for index in 0..<count {
                    plist_free(apps[index])
                }
                idevice_data_free(
                    rawApps.assumingMemoryBound(to: UInt8.self),
                    UInt(count * MemoryLayout<plist_t?>.stride)
                )
            }

            var dictionaries: [[String: Any]] = []
            dictionaries.reserveCapacity(count)

            for index in 0..<count {
                var binaryPlist: UnsafeMutablePointer<CChar>?
                var binaryLength: UInt32 = 0
                let app = apps[index]

                guard plist_to_bin(app, &binaryPlist, &binaryLength) == PLIST_ERR_SUCCESS,
                      let binaryPlist,
                      binaryLength > 0 else {
                    continue
                }

                let data = Data(bytes: binaryPlist, count: Int(binaryLength))
                plist_mem_free(binaryPlist)

                guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                      let dictionary = plist as? [String: Any] else {
                    continue
                }

                dictionaries.append(dictionary)
            }

            return dictionaries
        }
    }

    static func appName(from dictionary: [String: Any]) -> String {
        if let displayName = dictionary["CFBundleDisplayName"] as? String, !displayName.isEmpty {
            return displayName
        }
        if let name = dictionary["CFBundleName"] as? String, !name.isEmpty {
            return name
        }
        return "Unknown"
    }

    static func hasGetTaskAllow(_ dictionary: [String: Any]) -> Bool {
        guard let entitlements = dictionary["Entitlements"] as? [String: Any] else {
            return false
        }

        if let flag = entitlements["get-task-allow"] as? Bool {
            return flag
        }

        if let flag = entitlements["get-task-allow"] as? NSNumber {
            return flag.boolValue
        }

        return false
    }

    static func isHiddenSystemApp(_ dictionary: [String: Any]) -> Bool {
        guard let applicationType = dictionary["ApplicationType"] as? String,
              applicationType == "System" || applicationType == "HiddenSystemApp" else {
            return false
        }

        if let isHidden = dictionary["IsHidden"] as? Bool, isHidden {
            return true
        }

        if let isHidden = dictionary["IsHidden"] as? NSNumber, isHidden.boolValue {
            return true
        }

        guard let tags = dictionary["SBAppTags"] as? [String] else {
            return false
        }

        return tags.contains("hidden") || tags.contains("hidden-system-app")
    }

    static func appDictionary(
        adapter: OpaquePointer,
        handshake: OpaquePointer,
        requireGetTaskAllow: Bool,
        filter: (([String: Any]) -> Bool)? = nil
    ) throws -> [String: String] {
        let dictionaries = try plistDictionaries(adapter: adapter, handshake: handshake)
        var result: [String: String] = [:]
        result.reserveCapacity(dictionaries.count)

        for dictionary in dictionaries {
            if requireGetTaskAllow && !hasGetTaskAllow(dictionary) {
                continue
            }

            if let filter, !filter(dictionary) {
                continue
            }

            guard let bundleID = dictionary["CFBundleIdentifier"] as? String,
                  !bundleID.isEmpty else {
                continue
            }

            result[bundleID] = appName(from: dictionary)
        }

        return result
    }

    static func activeTunnelHandles(for context: JITEnableContext) throws -> (adapter: OpaquePointer, handshake: OpaquePointer) {
        try context.ensureTunnel()

        guard let adapterHandle = context.adapterHandle,
              let handshakeHandle = context.handshakeHandle else {
            throw makeError(message: "Tunnel is not connected")
        }

        return (adapterHandle, handshakeHandle)
    }
}

extension JITEnableContext {
    func developerDiskImage(for configuration: DeviceConnectionContext.Configuration) throws -> DeveloperDiskImage {
        try cachedDeveloperDiskImage(for: configuration) { adapter, handshake in
            try IdeviceBridge.withConnectedClient(
                fallback: "Failed to connect to lockdownd",
                missingClientMessage: "Lockdownd client was not created",
                connect: { lockdownd_connect_rsd(adapter, handshake, $0) },
                cleanup: { lockdownd_client_free($0) }
            ) { client in
                func value(for key: String) throws -> String? {
                    var plist: plist_t?
                    defer { plist_free(plist) }
                    if let error = lockdownd_get_value(client, key, nil, &plist) {
                        throw IdeviceBridge.consumeFFIError(error, fallback: "Failed to query \(key)")
                    }
                    guard let plist else { return nil }
                    return IdeviceBridge.string(from: plist_get_string_ptr(plist, nil))
                }

                guard let productType = try value(for: "ProductType") else {
                    throw DDIDownloadError.unsupportedDevice
                }
                let version = try value(for: "ProductVersion")?.split(separator: ".", omittingEmptySubsequences: false)
                guard let version, let major = version.first.flatMap({ Int($0) }),
                      let minor = Int(version.dropFirst().first ?? "0") else {
                    throw DDIDownloadError.invalidDeviceVersion
                }
                return try DeveloperDiskImage(productType: productType, majorVersion: major, minorVersion: minor)
            }
        }
    }

    func isDeveloperDiskImageMounted(
        _ image: DeveloperDiskImage, configuration: DeviceConnectionContext.Configuration
    ) throws -> Bool {
        try withConnectedTunnel(configuration: configuration) { adapter, handshake in
            var cryptexQuerySucceeded = false
            var cryptexQueryError: NSError?
            if image.usesCryptex {
                var installed: UnsafeMutablePointer<InstalledCryptexC>?
                defer { cryptexd_free_installed_cryptex(installed) }
                if let ffiError = cryptexd_installed_ddi(adapter, handshake, &installed) {
                    cryptexQueryError = IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to query installed DDI cryptex")
                } else {
                    cryptexQuerySucceeded = true
                    if installed != nil {
                        return true
                    }
                }
            }

            do {
                return try IdeviceBridge.withConnectedClient(
                    fallback: "Failed to connect to image mounter",
                    missingClientMessage: "Image mounter client was not created",
                    connect: { image_mounter_connect_rsd(adapter, handshake, $0) },
                    cleanup: { image_mounter_free($0) }
                ) { client in
                    var devices: UnsafeMutablePointer<plist_t?>?
                    var deviceCount = 0
                    if let error = image_mounter_copy_devices(client, &devices, &deviceCount) {
                        let error = IdeviceBridge.consumeFFIError(error, fallback: "Failed to fetch mounted devices")
                        // The image mounter can return GetProhibited or ImageNotMounted with no image mounted.
                        if error.code == 14 || error.code == 29 {
                            return false
                        }
                        throw error
                    }
                    if let devices {
                        for index in 0..<deviceCount {
                            plist_free(devices[index])
                        }
                        idevice_data_free(
                            UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                            UInt(deviceCount * MemoryLayout<plist_t?>.stride)
                        )
                    }
                    return deviceCount > 0
                }
            } catch {
                if cryptexQuerySucceeded {
                    return false
                }
                throw cryptexQueryError ?? (error as NSError)
            }
        }
    }

    func mountDeveloperDiskImage(
        _ image: DeveloperDiskImage, from directory: URL, configuration: DeviceConnectionContext.Configuration
    ) throws {
        guard configuration == .init() else { throw CancellationError() }
        try withFreshDebugTunnel(hostname: "StikDebug", configuration: configuration) { adapter, handshake in
            if image.usesCryptex {
                try installCryptexDDI(from: directory.path, adapter: adapter, handshake: handshake)
            } else {
                try mountPersonalDDI(from: directory, adapter: adapter, handshake: handshake)
            }
        }
    }

    private func installCryptexDDI(from directoryPath: String, adapter: OpaquePointer, handshake: OpaquePointer) throws {
        var assets: OpaquePointer?
        if let ffiError = cryptex1_assets_load(directoryPath, &assets) {
            throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to load DDI cryptex assets")
        }

        guard let assets else {
            throw IdeviceBridge.makeError(message: "DDI cryptex assets were not loaded")
        }
        defer { cryptex1_assets_free(assets) }

        if let ffiError = cryptexd_install_ddi(adapter, handshake, assets, nil) {
            throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to install DDI cryptex")
        }
    }

    private func mountPersonalDDI(from directory: URL, adapter: OpaquePointer, handshake: OpaquePointer) throws {
        let imageData = try IdeviceBridge.mappedFileData(atPath: directory.appendingPathComponent("Image.dmg").path, description: "developer disk image")
        let trustcacheData = try IdeviceBridge.mappedFileData(atPath: directory.appendingPathComponent("Image.dmg.trustcache").path, description: "developer disk image trust cache")
        let manifestData = try IdeviceBridge.mappedFileData(atPath: directory.appendingPathComponent("BuildManifest.plist").path, description: "developer disk image manifest")

        let uniqueChipID = try IdeviceBridge.withConnectedClient(
            fallback: "Failed to connect to lockdownd",
            missingClientMessage: "Lockdownd client was not created",
            connect: { lockdownd_connect_rsd(adapter, handshake, $0) },
            cleanup: { lockdownd_client_free($0) }
        ) { lockdownClient in
            var uniqueChipIDPlist: plist_t?
            if let ffiError = lockdownd_get_value(lockdownClient, "UniqueChipID", nil, &uniqueChipIDPlist) {
                throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to query UniqueChipID")
            }
            defer { plist_free(uniqueChipIDPlist) }
            return try IdeviceBridge.uint64Value(from: uniqueChipIDPlist, fieldName: "UniqueChipID")
        }

        try IdeviceBridge.withConnectedClient(
            fallback: "Failed to connect to image mounter",
            missingClientMessage: "Image mounter client was not created",
            connect: { image_mounter_connect_rsd(adapter, handshake, $0) },
            cleanup: { image_mounter_free($0) }
        ) { imageMounterClient in
            let ffiError = imageData.withUnsafeBytes { imageBuffer in
                trustcacheData.withUnsafeBytes { trustcacheBuffer in
                    manifestData.withUnsafeBytes { manifestBuffer in
                        image_mounter_mount_personalized_rsd(
                            imageMounterClient,
                            adapter,
                            handshake,
                            imageBuffer.bindMemory(to: UInt8.self).baseAddress,
                            imageData.count,
                            trustcacheBuffer.bindMemory(to: UInt8.self).baseAddress,
                            trustcacheData.count,
                            manifestBuffer.bindMemory(to: UInt8.self).baseAddress,
                            manifestData.count,
                            nil,
                            uniqueChipID
                        )
                    }
                }
            }

            if let ffiError {
                throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to mount personalized DDI")
            }
        }
    }

    func fetchAllProfiles() throws -> [Data] {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.withConnectedClient(
                fallback: "Failed to connect to misagent",
                missingClientMessage: "Misagent client was not created",
                domain: "profiles",
                connect: { misagent_connect_rsd(adapter, handshake, $0) },
                cleanup: { misagent_client_free($0) }
            ) { misagentClient in
                var profilePointers: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
                var profileLengths: UnsafeMutablePointer<Int>?
                var profileCount = 0

                if let ffiError = misagent_copy_all(misagentClient, &profilePointers, &profileLengths, &profileCount) {
                    throw IdeviceBridge.consumeFFIError(
                        ffiError,
                        fallback: "Failed to fetch provisioning profiles",
                        domain: "profiles"
                    )
                }

                defer {
                    if let profilePointers, let profileLengths {
                        misagent_free_profiles(profilePointers, profileLengths, profileCount)
                    }
                }

                guard let profilePointers, let profileLengths else { return [] }

                var result: [Data] = []
                result.reserveCapacity(profileCount)

                for index in 0..<profileCount {
                    guard let bytes = profilePointers[index] else { continue }
                    result.append(Data(bytes: bytes, count: profileLengths[index]))
                }

                return result
            }
        }
    }

    func removeProfile(withUUID uuid: String) throws {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.withConnectedClient(
                fallback: "Failed to connect to misagent",
                missingClientMessage: "Misagent client was not created",
                domain: "profiles",
                connect: { misagent_connect_rsd(adapter, handshake, $0) },
                cleanup: { misagent_client_free($0) }
            ) { misagentClient in
                if let ffiError = misagent_remove(misagentClient, uuid) {
                    throw IdeviceBridge.consumeFFIError(
                        ffiError,
                        fallback: "Failed to remove provisioning profile",
                        domain: "profiles"
                    )
                }
            }
        }
    }

    func addProfile(_ profile: Data) throws {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.withConnectedClient(
                fallback: "Failed to connect to misagent",
                missingClientMessage: "Misagent client was not created",
                domain: "profiles",
                connect: { misagent_connect_rsd(adapter, handshake, $0) },
                cleanup: { misagent_client_free($0) }
            ) { misagentClient in
                let ffiError = profile.withUnsafeBytes { rawBuffer in
                    misagent_install(
                        misagentClient,
                        rawBuffer.bindMemory(to: UInt8.self).baseAddress,
                        profile.count
                    )
                }

                if let ffiError {
                    throw IdeviceBridge.consumeFFIError(
                        ffiError,
                        fallback: "Failed to add provisioning profile",
                        domain: "profiles"
                    )
                }
            }
        }
    }

    func fetchProcessList() throws -> [NSDictionary] {
        try IdeviceBridge.processQueue.sync {
            try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
                try IdeviceBridge.withConnectedClient(
                    fallback: "Unable to open AppService",
                    missingClientMessage: "AppService client was not created",
                    connect: { app_service_connect_rsd(adapter, handshake, $0) },
                    cleanup: { app_service_free($0) }
                ) { appService in
                    var processes: UnsafeMutablePointer<ProcessTokenC>?
                    var count = UInt(0)
                    if let ffiError = app_service_list_processes(appService, &processes, &count) {
                        throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to list processes")
                    }

                    defer {
                        if let processes {
                            app_service_free_process_list(processes, count)
                        }
                    }

                    guard let processes else { return [] }

                    var result: [NSDictionary] = []
                    result.reserveCapacity(Int(count))

                    for index in 0..<Int(count) {
                        let process = processes[index]
                        var dictionary: [String: Any] = ["pid": NSNumber(value: process.pid)]
                        if let executableURL = IdeviceBridge.string(from: process.executable_url) {
                            dictionary["path"] = executableURL
                        }
                        result.append(dictionary as NSDictionary)
                    }

                    return result
                }
            }
        }
    }

    func sendSignal(_ signal: Int32, toProcessWithPID pid: Int32) throws {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.withConnectedClient(
                fallback: "Unable to open AppService",
                missingClientMessage: "AppService client was not created",
                connect: { app_service_connect_rsd(adapter, handshake, $0) },
                cleanup: { app_service_free($0) }
            ) { appService in
                var response: UnsafeMutablePointer<SignalResponseC>?
                let ffiError = app_service_send_signal(appService, UInt32(pid), UInt32(signal), &response)
                defer {
                    if let response {
                        app_service_free_signal_response(response)
                    }
                }

                if let ffiError {
                    throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to send signal \(signal) to process")
                }
            }
        }
    }

    func killProcess(withPID pid: Int32) throws {
        try sendSignal(Int32(SIGKILL), toProcessWithPID: pid)
    }

    func killProcess(withName name: String) throws {
        let entries = try fetchProcessList().compactMap(ProcessInfoEntry.init(dictionary:))
        let pid = try ProcessInfoEntry.pid(named: name, in: entries)
        try killProcess(withPID: pid)
    }

    func getAppList() throws -> [String: String] {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.appDictionary(
                adapter: adapter,
                handshake: handshake,
                requireGetTaskAllow: true
            )
        }
    }

    func getAllApps() throws -> [String: String] {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.appDictionary(
                adapter: adapter,
                handshake: handshake,
                requireGetTaskAllow: false
            )
        }
    }

    func getDebuggableAppProcessNames() throws -> [(bundleID: String, name: String, executable: String?, path: String?)] {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.plistDictionaries(adapter: adapter, handshake: handshake).compactMap { app in
                guard IdeviceBridge.hasGetTaskAllow(app),
                      let bundleID = app["CFBundleIdentifier"] as? String, !bundleID.isEmpty else { return nil }
                return (bundleID, IdeviceBridge.appName(from: app), app["CFBundleExecutable"] as? String, app["Path"] as? String)
            }
        }
    }

    func getHiddenSystemApps() throws -> [String: String] {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.appDictionary(
                adapter: adapter,
                handshake: handshake,
                requireGetTaskAllow: false,
                filter: IdeviceBridge.isHiddenSystemApp
            )
        }
    }

    func getSideloadedApps() throws -> [NSDictionary] {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.plistDictionaries(adapter: adapter, handshake: handshake)
                .filter { $0["ProfileValidated"] != nil }
                .map { $0 as NSDictionary }
        }
    }

    func getAppIcon(withBundleId bundleID: String, configuration: DeviceConnectionContext.Configuration) throws -> UIImage {
        guard configuration == .init() else { throw CancellationError() }
        try ensureTunnel()

        if (try? developerDiskImage(for: configuration))?.isAppleTV == true {
            return try withConnectedTunnel(configuration: configuration) { adapter, handshake in
                try IdeviceBridge.withConnectedClient(
                    fallback: "Failed to connect to CoreDevice Icon Service",
                    missingClientMessage: "CoreDevice Icon Service client was not created",
                    connect: { icon_service_connect_rsd(adapter, handshake, $0) },
                    cleanup: { icon_service_free($0) }
                ) { client in
                    var icon: UnsafeMutablePointer<AppIconC>?
                    defer { icon_service_free_icon(icon) }
                    if let error = icon_service_fetch_icon(client, bundleID, nil, 160, 90, 2, 0, &icon) {
                        throw IdeviceBridge.consumeFFIError(error, fallback: "Failed to fetch CoreDevice app icon")
                    }

                    guard let icon, icon.pointee.is_placeholder == 0,
                          let bytes = icon.pointee.png_data,
                          let length = Int(exactly: icon.pointee.png_data_len), length > 0,
                          let image = UIImage(data: Data(bytes: bytes, count: length)) else {
                        throw IdeviceBridge.makeError(message: "CoreDevice Icon Service returned no usable artwork")
                    }
                    return image
                }
            }
        }

        guard configuration == .init() else { throw CancellationError() }
        return try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.withConnectedClient(
                fallback: "Failed to connect to SpringBoard Services",
                missingClientMessage: "SpringBoard Services client was not created",
                connect: { springboard_services_connect_rsd(adapter, handshake, $0) },
                cleanup: { springboard_services_free($0) }
            ) { client in
                var rawIconData: UnsafeMutableRawPointer?
                var rawIconLength = 0
                if let ffiError = springboard_services_get_icon(client, bundleID, &rawIconData, &rawIconLength) {
                    throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to get app icon")
                }

                guard let rawIconData, rawIconLength > 0 else {
                    throw IdeviceBridge.makeError(message: "App icon data was empty")
                }

                defer { free(rawIconData) }

                let data = Data(bytes: rawIconData, count: rawIconLength)
                guard let image = UIImage(data: data) else {
                    throw IdeviceBridge.makeError(message: "Failed to decode app icon image")
                }

                return image
            }
        }
    }

    func ideviceInfoInit() throws -> OpaquePointer {
        try IdeviceBridge.withTunnelHandles(for: self) { adapter, handshake in
            try IdeviceBridge.connectClient(
                fallback: "Failed to connect to lockdownd",
                missingClientMessage: "Lockdownd client was not created",
                domain: "profiles",
                connect: { lockdownd_connect_rsd(adapter, handshake, $0) }
            )
        }
    }

    func ideviceInfoGetXML(withLockdownClient lockdownClient: OpaquePointer?) throws -> UnsafeMutablePointer<CChar>? {
        guard let lockdownClient else { return nil }

        var plistObject: plist_t?
        if let ffiError = lockdownd_get_value(lockdownClient, nil, nil, &plistObject) {
            throw IdeviceBridge.consumeFFIError(ffiError, fallback: "Failed to fetch device info")
        }

        guard let plistObject else {
            return nil
        }

        defer { plist_free(plistObject) }

        var xml: UnsafeMutablePointer<CChar>?
        var xmlLength: UInt32 = 0
        guard plist_to_xml(plistObject, &xml, &xmlLength) == PLIST_ERR_SUCCESS,
              let xml,
              xmlLength > 0 else {
            throw IdeviceBridge.makeError(message: "Failed to serialize device info plist")
        }

        return xml
    }
}

func FetchDeviceProcessList(_ error: NSErrorPointer) -> [NSDictionary]? {
    do {
        return try JITEnableContext.shared.fetchProcessList()
    } catch let nsError as NSError {
        error?.pointee = nsError
        return nil
    }
}

func KillDeviceProcess(_ pid: Int32, _ error: NSErrorPointer) -> Bool {
    do {
        try JITEnableContext.shared.killProcess(withPID: pid)
        return true
    } catch let nsError as NSError {
        error?.pointee = nsError
        return false
    }
}

struct ProcessInfoEntry: Identifiable {
    let pid: Int
    private let rawPath: String
    let bundleID: String?
    let name: String?

    init?(dictionary: NSDictionary) {
        guard let pidNumber = dictionary["pid"] as? NSNumber else { return nil }
        pid = pidNumber.intValue
        rawPath = dictionary["path"] as? String ?? "Unknown"
        bundleID = dictionary["bundleID"] as? String
        name = dictionary["name"] as? String
    }

    static func currentEntries(_ error: NSErrorPointer = nil) -> [ProcessInfoEntry] {
        let entries = FetchDeviceProcessList(error) ?? []
        return entries.compactMap(Self.init(dictionary:))
    }

    static func pid(named name: String, in entries: [ProcessInfoEntry]) throws -> Int32 {
        guard !name.isEmpty else {
            throw IdeviceBridge.makeError(message: "A process name is required.")
        }
        let matches = entries.filter { $0.processName == name }
        guard let match = matches.first else {
            throw IdeviceBridge.makeError(message: "No running process named \(name) was found.")
        }
        guard matches.count == 1 else {
            throw IdeviceBridge.makeError(message: "More than one process is named \(name). Use a PID to select the process.")
        }
        guard let pid = Int32(exactly: match.pid), pid > 0 else {
            throw IdeviceBridge.makeError(message: "The process has an invalid PID.")
        }
        return pid
    }

    var processName: String {
        URL(string: rawPath)?.lastPathComponent ?? (executablePath as NSString).lastPathComponent
    }

    var id: Int { pid }

    var pidLabel: String {
        String(format: "PID %lld".localized, Int64(pid))
    }

    var executablePath: String {
        rawPath.replacingOccurrences(of: "file://", with: "")
    }

    var displayName: String {
        if let name, !name.isEmpty {
            return name
        }
        if let bundleID, !bundleID.isEmpty {
            return bundleID
        }
        if let component = executablePath.split(separator: "/").last {
            return String(component)
        }
        return "Process \(pid)"
    }

    var stableIdentifier: String {
        if let bundleID, !bundleID.isEmpty {
            return bundleID
        }
        return displayName
    }
}

@objcMembers
final class CMSDecoderHelper: NSObject {
    static func decodeCMSData(_ cmsData: Data) throws -> Data {
        guard !cmsData.isEmpty else {
            throw IdeviceBridge.makeError(
                domain: NSCocoaErrorDomain,
                code: NSURLErrorBadURL,
                message: "Invalid or empty CMS payload"
            )
        }

        let xmlStart = Data("<?xml".utf8)
        let plistEnd = Data("</plist>".utf8)
        let binaryMagic = Data("bplist00".utf8)

        if let startRange = cmsData.range(of: xmlStart),
           let endRange = cmsData.range(of: plistEnd, options: [], in: startRange.lowerBound..<cmsData.endIndex) {
            return cmsData[startRange.lowerBound..<endRange.upperBound]
        }

        if let binaryRange = cmsData.range(of: binaryMagic) {
            return cmsData[binaryRange.lowerBound..<cmsData.endIndex]
        }

        throw IdeviceBridge.makeError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadUnknownError,
            message: "Unable to extract plist from CMS payload"
        )
    }
}

private enum LocationSimulationStatus {
    static let ok: Int32 = 0
    static let invalidIP: Int32 = 1
    static let pairingRead: Int32 = 2
    static let providerCreate: Int32 = 3
    static let remoteServer: Int32 = 9
    static let locationSimulation: Int32 = 10
    static let locationSet: Int32 = 11
    static let locationClear: Int32 = 12
}

private enum LocationSimulationState {
    static var adapter: OpaquePointer?
    static var handshake: OpaquePointer?
    static var remoteServer: OpaquePointer?
    static var locationSimulation: OpaquePointer?

    static func cleanup() {
        if let locationSimulation {
            location_simulation_free(locationSimulation)
            self.locationSimulation = nil
        }
        if let remoteServer {
            remote_server_free(remoteServer)
            self.remoteServer = nil
        }
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
    }
}

enum LocationSimulationCommandQueue {
    static let shared = DispatchQueue(label: "com.stik.location-sim", qos: .userInitiated)
}

func simulate_location(_ deviceIP: String, _ latitude: Double, _ longitude: Double, _ pairingFile: String) -> Int32 {
    guard FileManager.default.fileExists(atPath: pairingFile) else {
        _ = clear_simulated_location()
        DispatchQueue.main.async {
            LocationSimulationSession.shared.stop()
        }
        return LocationSimulationStatus.pairingRead
    }

    if let locationSimulation = LocationSimulationState.locationSimulation {
        if let ffiError = location_simulation_set(locationSimulation, latitude, longitude) {
            idevice_error_free(ffiError)
            LocationSimulationState.cleanup()
        } else {
            return LocationSimulationStatus.ok
        }
    }

    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(RemotePairingPortResolver.resolve(targetIPAddress: deviceIP)).bigEndian

    let inetResult = deviceIP.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
    guard inetResult == 1 else {
        return LocationSimulationStatus.invalidIP
    }

    var pairingHandle: OpaquePointer?
    let pairingError = pairingFile.withCString { rp_pairing_file_read($0, &pairingHandle) }
    if let pairingError {
        idevice_error_free(pairingError)
        return LocationSimulationStatus.pairingRead
    }

    guard let pairingHandle else {
        return LocationSimulationStatus.pairingRead
    }

    defer { rp_pairing_file_free(pairingHandle) }

    let providerError = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            tunnel_create_rppairing(
                $0,
                socklen_t(MemoryLayout<sockaddr_in>.stride),
                "StikDebugLocation",
                pairingHandle,
                nil,
                nil,
                &LocationSimulationState.adapter,
                &LocationSimulationState.handshake
            )
        }
    }

    if let providerError {
        idevice_error_free(providerError)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.providerCreate
    }

    let remoteServerError = remote_server_connect_rsd(
        LocationSimulationState.adapter,
        LocationSimulationState.handshake,
        &LocationSimulationState.remoteServer
    )
    if let remoteServerError {
        idevice_error_free(remoteServerError)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.remoteServer
    }

    let locationSimulationError = location_simulation_new(
        LocationSimulationState.remoteServer,
        &LocationSimulationState.locationSimulation
    )
    if let locationSimulationError {
        idevice_error_free(locationSimulationError)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.locationSimulation
    }

    LocationSimulationState.remoteServer = nil

    let locationSetError = location_simulation_set(
        LocationSimulationState.locationSimulation,
        latitude,
        longitude
    )
    if let locationSetError {
        idevice_error_free(locationSetError)
        LocationSimulationState.cleanup()
        return LocationSimulationStatus.locationSet
    }

    DeviceConnectionContext.recordSuccessfulLoopbackConnection(to: deviceIP)
    let conditions = deviceIP == DeviceConnectionContext.defaultTargetIPAddress ? ConnectionDiagnostics.networkConditions() : nil
    let notice = ConnectionDiagnostics.connectedNotice(targetIP: deviceIP, conditions: conditions)
    NotificationCenter.default.post(name: .locationTunnelConnected, object: notice)
    return LocationSimulationStatus.ok
}

func clear_simulated_location() -> Int32 {
    guard let locationSimulation = LocationSimulationState.locationSimulation else {
        return LocationSimulationStatus.locationClear
    }

    let ffiError = location_simulation_clear(locationSimulation)
    LocationSimulationState.cleanup()

    if let ffiError {
        idevice_error_free(ffiError)
        return LocationSimulationStatus.locationClear
    }

    return LocationSimulationStatus.ok
}

struct PairingDestinationApp: Identifiable, Sendable {
    let bundleID: String
    let name: String
    let path: String
    var id: String { bundleID }

    static func isLiveContainer(bundleID: String, names: [String]) -> Bool {
        if bundleID.lowercased().hasPrefix("com.kdt.livecontainer") {
            return true
        }
        return names.contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .range(of: "^LiveContainer(?:[0-9]+|[ ]+[0-9]+|[ ]*\\([^)]*\\))?$", options: [.regularExpression, .caseInsensitive]) != nil
        }
    }
}

extension JITEnableContext {
    func pairingDestinationApps(target: PairingPlacementTarget? = nil) throws -> [PairingDestinationApp] {
        try withFreshDebugTunnel(hostname: "StikDebugPairingApps", target: target) { adapter, handshake in
            let paths = [
                "Antrag": "pairingFile.plist",
                "Auto Capture": "rpPairingFile.plist",
                "Feather": "pairingFile.plist",
                "Ksign": "pairingFile.plist",
                "LiveContainer": "SideStore/Documents/ALTPairingFile.mobiledevicepairing",
                "Protokolle": "pairingFile.plist",
                "Reynard": "pairingFile.plist",
                "SideStore": "ALTPairingFile.mobiledevicepairing",
                "StikDebug": "pairingFile.plist",
                "StosDebug": "pairingFile.plist"
            ]
            let installed = try IdeviceBridge.plistDictionaries(adapter: adapter, handshake: handshake)
            let supported = installed.compactMap { app -> PairingDestinationApp? in
                guard let bundleID = app["CFBundleIdentifier"] as? String else { return nil }
                let name = IdeviceBridge.appName(from: app)
                let names = [name, app["CFBundleName"] as? String ?? ""]
                let isLiveContainer = PairingDestinationApp.isLiveContainer(bundleID: bundleID, names: names)
                let path = isLiveContainer ? paths["LiveContainer"] : paths.first { entry in
                    names.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .localizedCaseInsensitiveCompare(entry.key) == .orderedSame }
                }?.value
                guard let path, bundleID != "com.stik.sj",
                      target != nil || isLiveContainer || bundleID != Bundle.main.bundleIdentifier else { return nil }
                return PairingDestinationApp(bundleID: bundleID, name: name, path: path)
            }
            LogManager.shared.addInfoLog("Pairing destinations: \(installed.count) installed app records, \(supported.count) supported apps")
            return supported.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    func placePairingFile(_ data: Data, in app: PairingDestinationApp, target: PairingPlacementTarget? = nil) throws {
        try withFreshDebugTunnel(hostname: "StikDebugPairingPlacement", target: target) { adapter, handshake in
            let client = try IdeviceBridge.connectClient(
                fallback: "Failed to connect to app Documents",
                missingClientMessage: "House Arrest client was not created",
                connect: { house_arrest_client_connect_rsd(adapter, handshake, $0) }
            )
            var afc: OpaquePointer?
            // Vend consumes the House Arrest handle, including when it fails.
            if let error = house_arrest_vend_documents(client, app.bundleID, &afc) {
                throw IdeviceBridge.consumeFFIError(error, fallback: "Failed to open \(app.name)'s Documents folder")
            }
            guard let afc else {
                throw IdeviceBridge.makeError(message: "App Documents connection was not created")
            }
            defer { afc_client_free(afc) }
            var file: OpaquePointer?
            if let error = afc_file_open(afc, "/Documents/\(app.path)", AfcWr, &file) {
                throw IdeviceBridge.consumeFFIError(error, fallback: "Failed to open the pairing file in \(app.name)")
            }
            guard let file else {
                throw IdeviceBridge.makeError(message: "Pairing file handle was not created")
            }
            let writeError = data.withUnsafeBytes {
                afc_file_write(file, $0.bindMemory(to: UInt8.self).baseAddress, data.count)
            }
            let closeError = afc_file_close(file)
            if let writeError {
                if let closeError { idevice_error_free(closeError) }
                throw IdeviceBridge.consumeFFIError(writeError, fallback: "Failed to write the pairing file to \(app.name)")
            }
            if let closeError {
                throw IdeviceBridge.consumeFFIError(closeError, fallback: "Failed to close the pairing file in \(app.name)")
            }
        }
    }
}

struct LiveContainerGuest: Identifiable {
    let hostBundleID: String
    let hostName: String
    let folder: String
    let bundleID: String
    let name: String
    let icon: Data?
    let iconHasRenderedBorder: Bool
    let configuration: DeviceConnectionContext.Configuration

    var id: String { "\(hostBundleID)/\(folder)" }
}

extension JITEnableContext {
    func liveContainerGuests(
        in hosts: [String: String], configuration: DeviceConnectionContext.Configuration, loadIcons: Bool
    ) throws -> [LiveContainerGuest] {
        guard !hosts.isEmpty else { return [] }
        return try withFreshDebugTunnel(hostname: "StikDebug", configuration: configuration) { adapter, handshake in
            var guests: [LiveContainerGuest] = []
            for (hostBundleID, hostName) in hosts {
                let hostGuests = try? IdeviceBridge.withAppDocuments(
                    bundleID: hostBundleID, adapter: adapter, handshake: handshake
                ) { afc -> [LiveContainerGuest] in
                    let folders = try IdeviceBridge.afcDirectory(afc, at: "/Documents/Applications")
                    return folders.compactMap { folder in
                        guard let (_, info, settings) = try? IdeviceBridge.liveContainerGuestInfo(afc, folder: folder),
                              let bundleID = IdeviceBridge.liveContainerGuestBundleID(info, settings: settings),
                              !bundleID.isEmpty else { return nil }
                        let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
                            ?? info["CFBundleExecutable"] as? String ?? folder
                        let icon = loadIcons ? IdeviceBridge.liveContainerIcon(afc, folder: folder, info: info) : nil
                        return LiveContainerGuest(hostBundleID: hostBundleID, hostName: hostName, folder: folder,
                                                  bundleID: bundleID, name: name, icon: icon?.data,
                                                  iconHasRenderedBorder: icon?.hasRenderedBorder ?? false, configuration: configuration)
                    }
                }
                guests.append(contentsOf: hostGuests ?? [])
            }
            return guests.sorted {
                let order = $0.name.localizedCaseInsensitiveCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }
    }

    func prepareLiveContainerGuest(
        _ guest: LiveContainerGuest, configuration: DeviceConnectionContext.Configuration
    ) throws -> (arguments: [String], script: (data: Data, name: String)?) {
        guard guest.configuration == configuration, configuration == .init() else { throw CancellationError() }
        return try withFreshDebugTunnel(hostname: "StikDebug", configuration: configuration) { adapter, handshake in
            if configuration.targetIPAddress == DeviceConnectionContext.defaultTargetIPAddress,
               let home = ProcessInfo.processInfo.environment["LC_HOME_PATH"] {
                let apps = try IdeviceBridge.plistDictionaries(adapter: adapter, handshake: handshake)
                let host = apps.first { ($0["CFBundleIdentifier"] as? String) == guest.hostBundleID }
                guard let container = host?["Container"] as? String,
                      URL(fileURLWithPath: container).lastPathComponent != URL(fileURLWithPath: home).lastPathComponent else {
                    throw IdeviceBridge.makeError(message: "Open StikDebug outside this LiveContainer to launch its apps.")
                }
            }
            return try IdeviceBridge.withAppDocuments(bundleID: guest.hostBundleID, adapter: adapter, handshake: handshake) { afc in
                let (data, info, settings) = try IdeviceBridge.liveContainerGuestInfo(afc, folder: guest.folder)
                guard IdeviceBridge.liveContainerGuestBundleID(info, settings: settings) == guest.bundleID else {
                    throw IdeviceBridge.makeError(message: "This LiveContainer app has changed. Refresh the app list and try again.")
                }

                var script: (data: Data, name: String)?
                if let encoded = settings["jitLaunchScriptJs"] as? String,
                   let scriptData = Data(base64Encoded: encoded), !scriptData.isEmpty {
                    script = (scriptData, guest.name)
                }
                let container = try IdeviceBridge.liveContainerDataFolder(afc, guest: guest, settings: settings, original: data)
                return (["-selected", guest.folder, "-selectedContainer", container], script)
            }
        }
    }
}

private extension IdeviceBridge {
    static func withAppDocuments<T>(bundleID: String, adapter: OpaquePointer, handshake: OpaquePointer,
                                    _ body: (OpaquePointer) throws -> T) throws -> T {
        let client = try connectClient(
            fallback: "Failed to connect to app Documents",
            missingClientMessage: "House Arrest client was not created",
            connect: { house_arrest_client_connect_rsd(adapter, handshake, $0) }
        )
        var afc: OpaquePointer?
        if let error = house_arrest_vend_container(client, bundleID, &afc) {
            throw consumeFFIError(error, fallback: "Failed to open LiveContainer Documents")
        }
        guard let afc else { throw makeError(message: "App Documents connection was not created") }
        defer { afc_client_free(afc) }
        return try body(afc)
    }

    static func afcDirectory(_ client: OpaquePointer, at path: String) throws -> [String] {
        var entries: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
        var count = 0
        if let error = afc_list_directory(client, path, &entries, &count) {
            throw consumeFFIError(error, fallback: "Failed to list LiveContainer directory")
        }
        guard let entries else { return [] }
        defer {
            for index in 0..<count { idevice_string_free(entries[index]) }
            free(entries)
        }
        return (0..<count).compactMap { string(from: entries[$0]) }
    }

    static func afcData(_ client: OpaquePointer, at path: String) throws -> Data {
        var info = AfcFileInfo()
        if let error = afc_get_file_info(client, path, &info) {
            throw consumeFFIError(error, fallback: "Failed to inspect LiveContainer file")
        }
        defer { afc_file_info_free(&info) }
        guard info.size <= 4 * 1024 * 1024 else {
            throw makeError(message: "LiveContainer file is too large")
        }
        var file: OpaquePointer?
        if let error = afc_file_open(client, path, AfcRdOnly, &file) {
            throw consumeFFIError(error, fallback: "Failed to open LiveContainer file")
        }
        guard let file else { throw makeError(message: "LiveContainer file handle was not created") }
        defer { if let error = afc_file_close(file) { idevice_error_free(error) } }

        var result = Data()
        while result.count < info.size {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            let remaining = min(info.size - result.count, 64 * 1024)
            if let error = afc_file_read(file, &bytes, UInt(remaining), &length) {
                throw consumeFFIError(error, fallback: "Failed to read LiveContainer file")
            }
            defer { if let bytes { afc_file_read_data_free(bytes, length) } }
            guard length > 0, let bytes else {
                throw makeError(message: "LiveContainer file ended unexpectedly")
            }
            result.append(bytes, count: length)
        }
        return result
    }

    static func liveContainerGuestInfo(_ afc: OpaquePointer, folder: String) throws -> (Data, [String: Any], [String: Any]) {
        guard isLiveContainerPathComponent(folder), folder.hasSuffix(".app") else {
            throw makeError(message: "Invalid LiveContainer app folder")
        }
        let base = "/Documents/Applications/\(folder)"
        let infoData = try afcData(afc, at: base + "/Info.plist")
        let settingsData = try afcData(afc, at: base + "/LCAppInfo.plist")
        guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              let settings = try PropertyListSerialization.propertyList(from: settingsData, format: nil) as? [String: Any],
              settings["isHidden"] as? Bool != true, settings["isLocked"] as? Bool != true else {
            throw makeError(message: "This LiveContainer app is hidden, locked or unavailable.")
        }
        return (settingsData, info, settings)
    }

    static func liveContainerGuestBundleID(_ info: [String: Any], settings: [String: Any]) -> String? {
        if settings["doUseLCBundleId"] as? Bool == true,
           let original = settings["LCOrignalBundleIdentifier"] as? String, !original.isEmpty {
            return original
        }
        return info["CFBundleIdentifier"] as? String
    }

    static func liveContainerIcon(_ afc: OpaquePointer, folder: String, info: [String: Any])
        -> (data: Data, hasRenderedBorder: Bool)? {
        let base = "/Documents/Applications/\(folder)"
        var iconNames = info["CFBundleIconFiles"] as? [String] ?? []
        if let name = info["CFBundleIconFile"] as? String {
            iconNames.append(name)
        }
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            guard let icons = info[key] as? [String: Any],
                  let primary = icons["CFBundlePrimaryIcon"] as? [String: Any] else { continue }
            iconNames += primary["CFBundleIconFiles"] as? [String] ?? []
            if let name = primary["CFBundleIconName"] as? String {
                iconNames.append(name)
            }
        }

        func iconStem(_ fileName: String) -> String {
            let name = fileName.lowercased()
            let stem = name.hasSuffix(".png") ? String(name.dropLast(4)) : name
            return stem.replacingOccurrences(of: "(?:@[123]x|~(?:iphone|ipad))+$", with: "", options: .regularExpression)
        }

        let stems = Set(iconNames.map(iconStem))
        if !stems.isEmpty, let files = try? afcDirectory(afc, at: base) {
            let candidates = files.filter {
                isLiveContainerPathComponent($0) && $0.lowercased().hasSuffix(".png") &&
                    !$0.hasPrefix("LCAppIcon") && stems.contains(iconStem($0))
            }
            var best: (data: Data, width: Int)?
            for name in candidates {
                if let data = try? afcData(afc, at: base + "/" + name),
                   let image = UIImage(data: data)?.cgImage, image.width > (best?.width ?? 0) {
                    best = (data, image.width)
                }
            }
            if let best {
                return (best.data, false)
            }
        }

        return (try? afcData(afc, at: base + "/LCAppIconLight.png")).map { ($0, true) }
    }

    static func isLiveContainerPathComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    static func liveContainerDataFolder(_ afc: OpaquePointer, guest: LiveContainerGuest,
                                        settings: [String: Any], original: Data) throws -> String {
        guard settings["LCContainers"] == nil || settings["LCContainers"] is [[String: Any]] else {
            throw makeError(message: "LiveContainer data container settings are invalid.")
        }
        let containers = settings["LCContainers"] as? [[String: Any]] ?? []
        let root = "/Documents/Data/Application"
        if let selected = settings["LCDataUUID"] as? String, !selected.isEmpty {
            guard isLiveContainerPathComponent(selected) else {
                throw makeError(message: "Invalid LiveContainer data container")
            }
            return selected
        }
        if let first = containers.first?["folderName"] as? String, isLiveContainerPathComponent(first) {
            return first
        }
        guard containers.isEmpty else {
            throw makeError(message: "Open this app in LiveContainer once to select its data container.")
        }

        let folder = UUID().uuidString
        for path in ["/Documents/Data", root] where (try? afcDirectory(afc, at: path)) == nil {
            if let error = afc_make_directory(afc, path) {
                throw consumeFFIError(error, fallback: "Failed to create LiveContainer data directory")
            }
        }
        if let error = afc_make_directory(afc, root + "/" + folder) {
            throw consumeFFIError(error, fallback: "Failed to create LiveContainer app data container")
        }
        let containerPath = root + "/" + folder + "/LCContainerInfo.plist"
        let settingsPath = "/Documents/Applications/\(guest.folder)/LCAppInfo.plist"
        var saved = false
        defer {
            if !saved, (try? afcData(afc, at: settingsPath)) == original {
                for path in [containerPath, root + "/" + folder] {
                    if let error = afc_remove_path(afc, path) { idevice_error_free(error) }
                }
            }
        }
        let container: [String: Any] = [
            "appIdentifier": guest.bundleID, "name": folder, "keychainGroupId": Int.random(in: 0..<128),
            "isolateAppGroup": false, "spoofIdentifierForVendor": false
        ]
        try afcWritePlist(afc, at: containerPath, plist: container)

        var updated = settings
        updated["LCContainers"] = [["folderName": folder, "name": folder]]
        updated["LCDataUUID"] = folder
        let temporaryPath = settingsPath + "." + UUID().uuidString
        defer { if let error = afc_remove_path(afc, temporaryPath) { idevice_error_free(error) } }
        try afcWritePlist(afc, at: temporaryPath, plist: updated)
        guard try afcData(afc, at: settingsPath) == original else {
            throw makeError(message: "LiveContainer app settings changed. Try again.")
        }
        if let error = afc_rename_path(afc, temporaryPath, settingsPath) {
            throw consumeFFIError(error, fallback: "Failed to save LiveContainer app data settings")
        }
        saved = true
        return folder
    }

    static func afcWritePlist(_ client: OpaquePointer, at path: String, plist: [String: Any]) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        var file: OpaquePointer?
        if let error = afc_file_open(client, path, AfcWr, &file) {
            throw consumeFFIError(error, fallback: "Failed to open LiveContainer data file")
        }
        guard let file else { throw makeError(message: "LiveContainer file handle was not created") }
        let writeError = data.withUnsafeBytes { afc_file_write(file, $0.bindMemory(to: UInt8.self).baseAddress, data.count) }
        let closeError = afc_file_close(file)
        if let writeError {
            if let closeError { idevice_error_free(closeError) }
            throw consumeFFIError(writeError, fallback: "Failed to write LiveContainer data file")
        }
        if let closeError { throw consumeFFIError(closeError, fallback: "Failed to close LiveContainer data file") }
    }
}
