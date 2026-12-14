// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import AppKit

struct ScopeFTPPanel: View {
    @ObservedObject var client: VesperaClient
    let canSwitchWiFi: () -> Bool
    @State private var pendingBand: ScopeWiFiBand?
    @State private var switchingBand = false
    @ObservedObject private var projects = ProjectManager.shared
    @ObservedObject private var settings = ScopeSettings.shared
    @State private var remotePath = "/user/"
    @State private var remote: [ScopeFTP.Entry] = []
    @State private var remoteSelection: Set<String> = []
    @State private var local: [ScopeFTP.Entry] = []
    @State private var localSelection: Set<String> = []
    @State private var localParts: [String] = []
    @State private var loadingRemote = false
    @State private var transferring = false
    private var busy: Bool { loadingRemote || transferring || switchingBand }
    @State private var message = ""
    @State private var newFolder = false
    @State private var folderName = ""
    @State private var pendingDeletion: Deletion?
    @State private var listing = UUID()
    @State private var remoteRequest = UUID()
    @State private var loadedRemoteHost: String?
    @State private var loadedRemotePath: String?
    @State private var loadedLocalFolder: URL?

    private enum Deletion {
        case local(URL, Set<String>)
        case telescope(String, String, [ScopeFTP.Entry])
    }

    private var root: URL {
        projects.current ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    private var destination: URL {
        localParts.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    private func isInHome(_ url: URL) -> Bool {
        let home = root.resolvingSymlinksInPath().standardizedFileURL.path
        let folder = url.resolvingSymlinksInPath().standardizedFileURL.path
        return folder == home || folder.hasPrefix(home + "/")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(LS("Telescope FTP"), systemImage: "externaldrive.connected.to.line.below")
                    .font(.headline)
                Text(client.ftpHost).font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                if settings.model.supportsFTPPreview {
                    wifiMenu
                }
                if busy { ProgressView().controlSize(.small) }
                Button { Task { await loadRemote() } } label: { Label(LS("Refresh"), systemImage: "arrow.clockwise") }
                    .disabled(busy || !settings.model.supportsFTPPreview)
            }.padding(12)
            Divider()
            if settings.model.supportsFTPPreview {
                HSplitView {
                    remoteBrowser.frame(minWidth: 250, maxHeight: .infinity)
                    localBrowser.frame(minWidth: 250, maxHeight: .infinity)
                }
            } else {
                Text(LS("This telescope uses USB-C for file transfer."))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !message.isEmpty {
                Divider()
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .task(id: client.ftpHost) {
            remotePath = "/user/"
            if settings.model.supportsFTPPreview { await loadRemote() }
        }
        .task(id: destination) { loadLocal() }
        .onChange(of: projects.current) { _ in localParts.removeAll() }
        .alert(LS("New local folder"), isPresented: $newFolder) {
            TextField(LS("Folder name"), text: $folderName)
            Button(LS("Create")) { createFolder() }
            Button(LS("Cancel"), role: .cancel) {}
        }
        .alert(LS("Change telescope Wi-Fi band?"), isPresented: Binding(
            get: { pendingBand != nil },
            set: { if !$0 { pendingBand = nil } }
        ), presenting: pendingBand) { band in
            Button(LS("Switch to {0}", band.title)) { switchBand(band) }
            Button(LS("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(LS("The telescope Wi-Fi may disconnect briefly. Rejoin it on your Mac, reconnect in Telescope, then refresh FTP."))
        }
        .confirmationDialog(deletionTitle, isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { deletion in
            switch deletion {
            case .local:
                Button(LS("Move to Trash"), role: .destructive) { delete(deletion) }
            case .telescope:
                Button(LS("Delete from telescope"), role: .destructive) { delete(deletion) }
            }
        } message: { deletion in
            if case .telescope = deletion {
                Text(LS("This permanently deletes the selected files or empty folders from the telescope."))
            }
        }
    }

    private var wifiMenu: some View {
        Menu {
            if let reason = wifiUnavailableReason {
                Text(reason)
                if !client.connected && !client.connecting {
                    Button(LS("Connect")) { client.connect() }.disabled(busy || client.busy)
                } else if client.connected && !client.hasControl {
                    Button(LS("Take control")) { Task { await client.requestControl(true) } }
                        .disabled(busy || client.busy)
                }
                Divider()
            }
            ForEach(ScopeWiFiBand.allCases, id: \.self) { band in
                Button {
                    pendingBand = band
                } label: {
                    if band == client.status.wifiBand {
                        Label(band.title, systemImage: "checkmark")
                    } else {
                        Text(band.title)
                    }
                }
                .disabled(wifiUnavailableReason != nil || band == client.status.wifiBand)
            }
        } label: {
            Image(systemName: "wifi")
        }
        .menuIndicator(.hidden)
        .controlSize(.small)
        .accessibilityLabel(LS("Wi-Fi band"))
        .help(client.status.wifiBand?.title ?? LS("Wi-Fi band"))
    }

    private var wifiUnavailableReason: String? {
        if busy || client.busy { return LS("Wait for the current telescope or FTP operation.") }
        if client.connecting { return LS("Connecting…") }
        if !client.connected { return LS("Connect to the telescope to change Wi-Fi bands.") }
        if !client.hasControl { return LS("Take control to change Wi-Fi bands.") }
        if !client.canCommand { return LS("Enable the OpenStellina signer first.") }
        if client.status.observing || !canSwitchWiFi() {
            return LS("Finish the capture or disarm the schedule to change Wi-Fi bands.")
        }
        return nil
    }

    private var remoteBrowser: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    let parent = (remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) as NSString)
                        .deletingLastPathComponent
                    remotePath = parent.isEmpty ? "/" : "/" + parent + "/"
                    Task { await loadRemote() }
                } label: { Image(systemName: "arrow.up") }
                .disabled(busy || remotePath == "/")
                Text(LS("On telescope")).fontWeight(.semibold)
                Spacer()
                Text(remotePath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }.padding(10)
            ScopeFTPTable(entries: remote, selection: $remoteSelection, enabled: !busy,
                          dragListing: listing, open: { entry in
                guard !busy, entry.isDirectory else { return }
                remotePath += entry.name + "/"
                Task { await loadRemote() }
            }, actions: { ids in
                let entries = remote.filter { ids.contains($0.id) }
                guard !entries.isEmpty else { return [] }
                return [
                    .init(title: LS("Download"), enabled: !busy) {
                        startDownload(entries, into: destination)
                    },
                    .init(title: LS("Delete from telescope"), enabled: !busy && remotePath.hasPrefix("/user/")) {
                        pendingDeletion = .telescope(client.ftpHost, remotePath, entries)
                    }
                ]
            })
        }
    }

    private var localBrowser: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button { if !localParts.isEmpty { localParts.removeLast() } } label: {
                    Image(systemName: "arrow.up")
                }.disabled(busy || localParts.isEmpty)
                Text(LS("On Mac")).fontWeight(.semibold)
                Spacer()
                Button { folderName = ""; newFolder = true } label: { Image(systemName: "folder.badge.plus") }
                    .help(LS("Create local folder")).disabled(busy)
                Button { pendingDeletion = .local(destination, localSelection) } label: { Image(systemName: "trash") }
                    .help(LS("Move selected local items to Trash")).disabled(busy || localSelection.isEmpty)
            }.padding(10)
            Text(destination.path).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).padding([.horizontal, .bottom], 10)
            ScopeFTPTable(entries: local, selection: $localSelection, enabled: !busy,
                          drop: handleDrop, open: { entry in
                if !busy, entry.isDirectory { localParts.append(entry.name) }
            }, actions: { ids in
                [.init(title: LS("Move to Trash"), enabled: !busy) {
                    pendingDeletion = .local(destination, ids)
                }]
            })
            Label(LS("Drop onto a folder or into the empty area above"), systemImage: "tray.and.arrow.down")
                .font(.caption).foregroundStyle(.secondary)
                .padding([.horizontal, .bottom], 10)
                .accessibilityHidden(true)
        }
    }

    private func handleDrop(_ items: [ScopeFTPTable.DragItem], on folder: ScopeFTP.Entry?, perform: Bool) -> Bool {
        guard !busy, !items.isEmpty, items.allSatisfy({ $0.listing == listing }) else { return false }
        let ids = Set(items.map(\.id))
        let entries = remote.filter { ids.contains($0.id) }
        let target = folder.map { destination.appendingPathComponent($0.name, isDirectory: true) } ?? destination
        guard entries.count == ids.count, isInHome(target) else { return false }
        return !perform || startDownload(entries, into: target)
    }

    private func loadRemote() async {
        let host = client.ftpHost, path = remotePath
        let request = UUID()
        remoteRequest = request
        listing = UUID()
        if loadedRemoteHost != host || loadedRemotePath != path {
            remote = []
            remoteSelection.removeAll()
        }
        loadingRemote = true
        defer { if request == remoteRequest { loadingRemote = false } }
        do {
            let entries = try await Task.detached(priority: .utility) { try ScopeFTP.list(host: host, path: path) }.value
            guard request == remoteRequest, host == client.ftpHost, path == remotePath else { return }
            remote = entries
            remoteSelection.formIntersection(entries.map(\.id))
            loadedRemoteHost = host
            loadedRemotePath = path
            message = entries.isEmpty ? LS("No files in this telescope folder.") : ""
        } catch { if request == remoteRequest { message = error.localizedDescription } }
    }

    private func loadLocal() {
        if loadedLocalFolder != destination { localSelection.removeAll() }
        loadedLocalFolder = destination
        do {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            local = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: Array(keys),
                                                                  options: .skipsHiddenFiles).map { url in
                let attributes = try url.resourceValues(forKeys: keys)
                return ScopeFTP.Entry(name: url.lastPathComponent,
                                      isDirectory: attributes.isDirectory == true && attributes.isSymbolicLink != true)
            }.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            localSelection.formIntersection(local.map(\.id))
        } catch { local = []; localSelection.removeAll(); message = error.localizedDescription }
    }

    private func createFolder() {
        guard !busy, isInHome(destination) else { return }
        let name = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            message = LS("Enter a valid local folder name.")
            return
        }
        do {
            try FileManager.default.createDirectory(at: destination.appendingPathComponent(name),
                                                    withIntermediateDirectories: false)
            loadLocal()
        } catch { message = error.localizedDescription }
    }

    private func switchBand(_ band: ScopeWiFiBand) {
        guard wifiUnavailableReason == nil else { return }
        switchingBand = true
        message = LS("Requesting {0} Wi-Fi…", band.title)
        Task {
            defer { switchingBand = false }
            let accepted = await client.switchWiFiBand(band, whileIdle: canSwitchWiFi)
            message = accepted
                ? LS("Wi-Fi change requested. Reconnect if the telescope disappears.")
                : LS("Wi-Fi change could not be confirmed. Check the telescope connection before trying again.")
        }
    }

    private var deletionTitle: String {
        if case .telescope = pendingDeletion { return LS("Delete the selected telescope items?") }
        return LS("Move the selected local items to Trash?")
    }

    private func delete(_ deletion: Deletion) {
        guard !busy else { return }
        switch deletion {
        case .local(let folder, let ids):
            guard folder == destination, isInHome(folder) else { return }
            for entry in local where ids.contains(entry.id) {
                do {
                    try FileManager.default.trashItem(at: folder.appendingPathComponent(entry.name), resultingItemURL: nil)
                } catch { message = error.localizedDescription }
            }
            loadLocal()
        case .telescope(let host, let path, let entries):
            guard host == client.ftpHost, path == remotePath else { return }
            transferring = true
            Task {
                defer { transferring = false }
                var failure: String?
                for entry in entries {
                    do {
                        try await Task.detached(priority: .utility) {
                            try ScopeFTP.delete(entry, host: host, path: path)
                        }.value
                    } catch { failure = entry.name + ": " + error.localizedDescription }
                }
                if host == client.ftpHost, path == remotePath {
                    await loadRemote()
                    if let failure { message = failure }
                }
            }
        }
    }

    @discardableResult
    private func startDownload(_ entries: [ScopeFTP.Entry], into folder: URL) -> Bool {
        guard !busy, !entries.isEmpty, isInHome(folder) else { return false }
        let host = client.ftpHost, path = remotePath
        let folder = folder.resolvingSymlinksInPath()
        transferring = true
        Task {
            defer { transferring = false }
            var written = 0
            var failure: String?
            for (index, entry) in entries.enumerated() {
                message = LS("Downloading {0} of {1}: {2}", index + 1, entries.count, entry.name)
                do {
                    try await Task.detached(priority: .utility) {
                        try ScopeFTP.download(entry, host: host, path: path, into: folder)
                    }.value
                    written += 1
                } catch { failure = entry.name + ": " + error.localizedDescription }
            }
            loadLocal()
            message = LS("Downloaded {0} of {1} items.", written, entries.count) + (failure.map { " " + $0 } ?? "")
        }
        return true
    }
}
