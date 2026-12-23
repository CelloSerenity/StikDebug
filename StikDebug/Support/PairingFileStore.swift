//
//  PairingFileStore.swift
//  StikDebug
//

import Foundation
import UniformTypeIdentifiers
import idevice

enum PairingFileStore {
    enum Kind: Equatable {
        case lockdown, remotePairing, dual

        var hasClassicPairing: Bool { self != .remotePairing }
        var hasRemotePairing: Bool { self != .lockdown }

        var importMessage: String {
            switch self {
            case .lockdown: return "Lockdown pairing imported successfully."
            case .remotePairing: return "RPPairing imported successfully."
            case .dual: return "Dual pairing imported successfully."
            }
        }
    }

    static let fileName = "pairingFile.plist"
    static let supportedContentTypes: [UTType] = [
        UTType(filenameExtension: "mobiledevicepairing", conformingTo: .data)!,
        UTType(filenameExtension: "mobiledevicepair", conformingTo: .data)!,
        .propertyList
    ]

    private static let legacyFileName = "rp_pairing_file.plist"
    private static let mutationLock = NSLock()

    static var url: URL {
        URL.documentsDirectory.appendingPathComponent(fileName)
    }

    @discardableResult
    static func prepareURL(fileManager: FileManager = .default) -> URL {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let destination = url
        if !fileManager.fileExists(atPath: destination.path),
           fileManager.fileExists(atPath: legacyDocumentsURL.path) {
            try? fileManager.moveItem(at: legacyDocumentsURL, to: destination)
        }
        if fileManager.fileExists(atPath: destination.path) {
            removeLegacyCopies(fileManager: fileManager)
        }
        return destination
    }

    static func replace(with sourceURL: URL, fileManager: FileManager = .default) throws {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let destination = url
        if sourceURL.standardizedFileURL != destination.standardizedFileURL {
            try replaceItem(at: destination, with: sourceURL, fileManager: fileManager)
        }
        removeLegacyCopies(fileManager: fileManager)
    }

    @discardableResult
    static func importFromPicker(_ sourceURL: URL, fileManager: FileManager = .default) throws -> Kind {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard fileManager.fileExists(atPath: sourceURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        guard let kind = kind(at: sourceURL) else { throw CocoaError(.fileReadCorruptFile) }
        if kind.hasClassicPairing {
            var pairing: OpaquePointer?
            if let error = idevice_pairing_file_read(sourceURL.path, &pairing) {
                idevice_error_free(error)
                throw CocoaError(.fileReadCorruptFile)
            }
            guard let pairing else { throw CocoaError(.fileReadCorruptFile) }
            idevice_pairing_file_free(pairing)
        }
        if kind.hasRemotePairing {
            var pairing: OpaquePointer?
            if let error = rp_pairing_file_read(sourceURL.path, &pairing) {
                idevice_error_free(error)
                throw CocoaError(.fileReadCorruptFile)
            }
            guard let pairing else { throw CocoaError(.fileReadCorruptFile) }
            rp_pairing_file_free(pairing)
        }

        try replace(with: sourceURL, fileManager: fileManager)
        return kind
    }

    static func remove(fileManager: FileManager = .default) throws {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let destination = url
        removeLegacyCopies(fileManager: fileManager)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
    }

    private static let classicPairingKeys: Set<String> = [
        "DeviceCertificate", "HostPrivateKey", "HostCertificate", "RootPrivateKey", "RootCertificate",
        "SystemBUID", "HostID", "EscrowBag", "WiFiMACAddress", "UDID"
    ]

    static func kind(at url: URL) -> Kind? {
        guard let data = try? Data(contentsOf: url),
              let dictionary = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        switch (dictionary["HostID"] != nil, dictionary["public_key"] != nil) {
        case (true, true): return .dual
        case (true, false): return .lockdown
        case (false, true): return .remotePairing
        case (false, false): return nil
        }
    }

    static func hasRemotePairing(at url: URL) -> Bool {
        kind(at: url)?.hasRemotePairing == true
    }

    static func storeClassicPairing(_ data: Data, original: Data, at destination: URL) throws {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard var combined = try PropertyListSerialization.propertyList(from: original, format: nil) as? [String: Any],
              let classic = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for key in classicPairingKeys {
            combined[key] = classic[key]
        }
        let merged = try PropertyListSerialization.data(fromPropertyList: combined, format: .xml, options: 0)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tmp")
        let files = FileManager.default
        defer { try? files.removeItem(at: temporary) }
        guard files.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try merged.write(to: temporary)
        guard try Data(contentsOf: destination) == original else { throw CancellationError() }
        _ = try files.replaceItemAt(destination, withItemAt: temporary, options: .usingNewMetadataOnly)
    }

    private static var directoryURL: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pairing", isDirectory: true)
    }

    private static var legacyURLs: [URL] {
        [
            legacyDocumentsURL,
            directoryURL.appendingPathComponent(legacyFileName),
            directoryURL.appendingPathComponent(fileName)
        ]
    }

    private static var legacyDocumentsURL: URL {
        URL.documentsDirectory.appendingPathComponent(legacyFileName)
    }

    private static func replaceItem(at destination: URL, with source: URL, fileManager: FileManager) throws {
        let temporary = destination
            .deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString + ".tmp")
        try? fileManager.removeItem(at: temporary)
        defer { try? fileManager.removeItem(at: temporary) }
        try fileManager.copyItem(at: source, to: temporary)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)

        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary, options: .usingNewMetadataOnly)
        } else {
            try fileManager.moveItem(at: temporary, to: destination)
        }
    }

    private static func removeLegacyCopies(fileManager: FileManager) {
        for legacyURL in legacyURLs where fileManager.fileExists(atPath: legacyURL.path) {
            try? fileManager.removeItem(at: legacyURL)
        }
    }
}
