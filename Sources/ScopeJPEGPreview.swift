// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import SwiftUI
import AppKit

enum ScopeDownload: String, CaseIterable, Identifiable, Sendable {
    case off, stack, subs, both
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return LS("Off")
        case .stack: return LS("Final stack (TIFF)")
        case .subs: return LS("Individual subs (FITS)")
        case .both: return LS("Final stack and subs (TIFF + FITS)")
        }
    }
    var storage: Set<ScopeStorageCategory> {
        switch self {
        case .off: return []
        case .stack: return [.tiff]
        case .subs: return [.raw]
        case .both: return [.tiff, .raw]
        }
    }

    var includesStack: Bool { self == .stack || self == .both }

}

struct ScopeJPEGPreview: View {
    @ObservedObject var client: VesperaClient

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(LS("Live stacked preview")).font(.headline)
            if let image = client.previewImage {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 240)
                    .accessibilityLabel(LS("Latest telescope JPEG"))
            }
            Text(client.previewStatus.isEmpty ? LS("Preview starts automatically with a capture.") : client.previewStatus)
                .font(.caption).foregroundStyle(.secondary)
        }.padding(8)
    }
}

struct ScopeFTPCapture: Sendable {
    let host: String
    let name: String
    let existing: Set<String>
    let project: URL?
    let download: ScopeDownload

    func observation() throws -> String? {
        let fresh = try ScopeFTP.names(host: host, in: "/user/").filter {
            !existing.contains($0) && $0.lowercased().contains("_observation")
        }
        let target = normalized(name)
        let matching = fresh.filter {
            guard let marker = $0.lowercased().range(of: "_observation") else { return false }
            return normalized(String($0[marker.upperBound...])) == target
        }
        if matching.count == 1 { return matching[0] }
        return nil
    }

    private func normalized(_ s: String) -> String {
        String(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

enum ScopeFTP {
    static func names(host: String, in folder: String) throws -> [String] {
        let url = try ftpURL(host: host, path: folder)
        return try temporaryFile(from: url, listing: true, limit: 1_048_576) {
            String(decoding: try Data(contentsOf: $0), as: UTF8.self)
                .split(whereSeparator: \.isNewline).map(String.init).filter(validComponent)
        }
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let name: String
        let isDirectory: Bool
        var id: String { name }
    }

    static func list(host: String, path: String) throws -> [Entry] {
        let url = try ftpURL(host: host, path: path)
        return try temporaryFile(from: url, limit: 1_048_576) {
            let listing = String(decoding: try Data(contentsOf: $0), as: UTF8.self)
            return listing.split(whereSeparator: \.isNewline).compactMap { line -> Entry? in
                let fields = line.split(maxSplits: 8, whereSeparator: \.isWhitespace)
                guard fields.count == 9, let kind = fields[0].first, kind == "d" || kind == "-" else { return nil }
                let name = String(fields[8])
                guard validComponent(name) else { return nil }
                return Entry(name: name, isDirectory: kind == "d")
            }.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    static func downloadFile(host: String, path: String, name: String, into folder: URL) throws {
        guard validComponent(name) else { throw Failure(LS("Invalid filename.")) }
        let destination = folder.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw Failure(LS("A local item with that name already exists."))
        }
        try temporaryFile(from: ftpURL(host: host, path: path + name), limit: 8 * 1024 * 1024 * 1024,
                          parent: folder, timeout: 900) {
            try FileManager.default.moveItem(at: $0, to: destination)
        }
    }

    static func download(_ entry: Entry, host: String, path: String, into folder: URL) throws {
        guard validComponent(entry.name) else { throw Failure(LS("Invalid filename.")) }
        guard entry.isDirectory else {
            try downloadFile(host: host, path: path, name: entry.name, into: folder)
            return
        }

        let fm = FileManager.default
        let destination = folder.appendingPathComponent(entry.name, isDirectory: true)
        guard !fm.fileExists(atPath: destination.path) else {
            throw Failure(LS("A local item with that name already exists."))
        }
        let staging = folder.appendingPathComponent(".neb-transfer-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        try downloadContents(host: host, path: path + entry.name + "/", into: staging)
        try fm.moveItem(at: staging, to: destination)
    }

    private static func downloadContents(host: String, path: String, into folder: URL) throws {
        for entry in try list(host: host, path: path) {
            if entry.isDirectory {
                let child = folder.appendingPathComponent(entry.name, isDirectory: true)
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                try downloadContents(host: host, path: path + entry.name + "/", into: child)
            } else {
                try downloadFile(host: host, path: path, name: entry.name, into: folder)
            }
        }
    }

    static func delete(_ entry: Entry, host: String, path: String) throws {
        guard path.hasPrefix("/user/"), path.hasSuffix("/"),
              path.split(separator: "/").allSatisfy({ validComponent(String($0)) }),
              validComponent(entry.name) else {
            throw Failure(LS("Only items in the telescope’s user folder can be deleted."))
        }
        let command = (entry.isDirectory ? "RMD " : "DELE ") + path + entry.name
        try temporaryFile(from: ftpURL(host: host, path: path), limit: 1_048_576, quote: command) { _ in }
    }

    static func imageFolder(host: String, observation: String) throws -> String? {
        let path = "/user/\(observation)/"
        let entries = try names(host: host, in: path)
        let folders = entries.filter {
            let name = $0.lowercased()
            return name.hasSuffix("images-initial") || name.hasSuffix("images-adjust-framing")
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return folders.last.map { path + $0 + "/" }
    }

    static func latestJPEG(host: String, folder: String) throws -> (data: Data, name: String)? {
        let files = try names(host: host, in: folder).filter {
            $0.range(of: #"^img-[0-9]+-output\.jpe?g$"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        guard let name = numbered(files).last else { return nil }
        let data = try temporaryFile(from: ftpURL(host: host, path: folder + name), limit: 16_777_216) {
            try Data(contentsOf: $0)
        }
        return (data, name)
    }

    static func download(_ session: ScopeFTPCapture, observation: String) throws -> Int? {
        guard let project = session.project, session.download != .off else { return 0 }
        guard FileManager.default.fileExists(atPath: project.appendingPathComponent("project.json").path) else {
            throw Failure(LS("The capture project folder is no longer available."))
        }
        guard let folder = try imageFolder(host: session.host, observation: observation) else { return nil }
        let files = try names(host: session.host, in: folder)
        let stack = numbered(files.filter { ["tif", "tiff"].contains(ext($0)) }).last
        let subs = numbered(files.filter {
            $0.range(of: #"^img-[0-9]+\.fits?$"#, options: [.regularExpression, .caseInsensitive]) != nil
        })
        var selected: [String] = []
        if session.download.includesStack {
            guard let stack else { return nil }
            selected.append(stack)
        }
        if session.download == .subs || session.download == .both {
            guard !subs.isEmpty else { return nil }
            selected.append(contentsOf: subs)
        }
        guard !selected.isEmpty else { return nil }
        let dso = String(session.name.map { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" ? $0 : "_" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let folderURL = project.appendingPathComponent(dso.isEmpty ? "Observation" : dso, isDirectory: true)
            .appendingPathComponent(observation, isDirectory: true)
        let fm = FileManager.default
        let resolved = folderURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(project.resolvingSymlinksInPath().path + "/") else {
            throw Failure(LS("The capture destination points outside the current project."))
        }
        try fm.createDirectory(at: resolved, withIntermediateDirectories: true)
        for file in selected {
            let path = resolved.appendingPathComponent(file)
            if fm.fileExists(atPath: path.path) { continue }
            try temporaryFile(from: ftpURL(host: session.host, path: folder + file), limit: 536_870_912,
                              parent: resolved, timeout: 90) { temp in
                try fm.moveItem(at: temp, to: path)
            }
        }
        return selected.count
    }

    private static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") &&
            !name.contains(where: { $0.isNewline || $0 == "\0" })
    }

    private static func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
    private static func numbered(_ names: [String]) -> [String] {
        names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func ftpURL(host: String, path: String) throws -> URL {
        var url = URLComponents()
        url.scheme = "ftp"
        url.host = host
        url.path = path
        guard let result = url.url else { throw Failure(LS("Invalid telescope FTP address.")) }
        return result
    }

    private static func temporaryFile<T>(from url: URL, listing: Bool = false, limit: Int,
                                         parent: URL = FileManager.default.temporaryDirectory, timeout: Int = 8,
                                         quote: String? = nil,
                                         use: (URL) throws -> T) throws -> T {
        let output = parent.appendingPathComponent(".neb-transfer-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        proc.arguments = ["-q", "--globoff", "--silent", "--fail", "--noproxy", "*", "--proto", "=ftp",
                          "--connect-timeout", "3", "--max-time", String(timeout), "--max-filesize", String(limit),
                          "--output", output.path] + (listing ? ["--list-only"] : [])
            + (quote.map { ["--quote", $0, "--head"] } ?? []) + [url.absoluteString]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw Failure(LS("Could not read the telescope FTP location (curl {0}).", Int(proc.terminationStatus)))
        }
        return try use(output)
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
