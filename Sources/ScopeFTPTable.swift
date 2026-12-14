// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI
import AppKit

struct ScopeFTPTable: NSViewRepresentable {
    struct DragItem: Codable {
        let listing: UUID
        let id: String
    }

    struct MenuAction {
        let title: String
        let enabled: Bool
        let run: () -> Void
    }

    let entries: [ScopeFTP.Entry]
    @Binding var selection: Set<String>
    let enabled: Bool
    var dragListing: UUID? = nil
    var drop: (([DragItem], ScopeFTP.Entry?, Bool) -> Bool)? = nil
    let open: (ScopeFTP.Entry) -> Void
    let actions: (Set<String>) -> [MenuAction]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = FileTable()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.rowHeight = 24
        table.style = .inset
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.delegate = coordinator
        table.dataSource = coordinator
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.openRow(_:))
        table.contextMenuAtRow = { [weak coordinator] row, table in coordinator?.menu(for: row, in: table) }
        table.pointerMoved = { [weak coordinator, weak table] point in
            guard let table else { return }
            coordinator?.hover(row: point.map { table.row(at: $0) } ?? -1, in: table)
        }
        table.interactionStarted = { [weak coordinator] in coordinator?.dismissPreview() }
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        if drop != nil { table.registerForDraggedTypes([Coordinator.dragType]) }

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.scrolled(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        table.reloadData()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.update(self, table: table)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.dismissPreview()
        NotificationCenter.default.removeObserver(coordinator)
    }

    final class FileTable: NSTableView {
        var pointerMoved: ((NSPoint?) -> Void)?
        var interactionStarted: (() -> Void)?
        private var hoverTracking: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTracking { removeTrackingArea(hoverTracking) }
            let area = NSTrackingArea(rect: .zero,
                                      options: [.inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverTracking = area
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            pointerMoved?(convert(event.locationInWindow, from: nil))
        }
        override func mouseExited(with event: NSEvent) { pointerMoved?(nil) }
        override func mouseDown(with event: NSEvent) {
            interactionStarted?()
            super.mouseDown(with: event)
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { interactionStarted?() }
            super.viewWillMove(toWindow: newWindow)
        }

        var contextMenuAtRow: ((Int, NSTableView) -> NSMenu?)?

        override func menu(for event: NSEvent) -> NSMenu? {
            interactionStarted?()
            return contextMenuAtRow?(row(at: convert(event.locationInWindow, from: nil)), self)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        static let dragType = NSPasteboard.PasteboardType("com.nebulist.ftp-selection")
        private var view: ScopeFTPTable
        private var updating = false
        private var hoveredEntry: String?
        private var hoverTask: Task<Void, Never>?
        private var preview: NSPanel?

        init(_ view: ScopeFTPTable) { self.view = view }

        func update(_ next: ScopeFTPTable, table: NSTableView) {
            let changed = view.entries != next.entries
            updating = true
            defer { updating = false }
            view = next
            if changed || !next.enabled { dismissPreview() }
            if changed { table.reloadData() }
            let rows = IndexSet(view.entries.indices.filter { view.selection.contains(view.entries[$0].id) })
            if table.selectedRowIndexes != rows { table.selectRowIndexes(rows, byExtendingSelection: false) }
        }

        @objc func scrolled(_ notification: Notification) { dismissPreview() }
        @objc private func windowLostFocus(_ notification: Notification) { dismissPreview() }

        func dismissPreview() {
            hoveredEntry = nil
            hoverTask?.cancel()
            hoverTask = nil
            if let preview {
                if let parent = preview.parent {
                    NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: parent)
                    parent.removeChildWindow(preview)
                }
                preview.orderOut(nil)
                self.preview = nil
            }
        }

        func hover(row: Int, in table: NSTableView) {
            guard view.enabled, let entry = entry(at: row), entry.isDirectory else {
                dismissPreview()
                return
            }
            guard hoveredEntry != entry.id else { return }
            dismissPreview()
            hoveredEntry = entry.id
            hoverTask = Task { @MainActor [weak self, weak table] in
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                guard let self, let table, let window = table.window, window.isKeyWindow,
                      self.hoveredEntry == entry.id, self.view.enabled else { return }
                let location = table.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                guard table.visibleRect.contains(location), self.entry(at: table.row(at: location))?.id == entry.id,
                      let target = FTPFolderPreview.target(named: entry.name) else { return }
                self.showPreview(target, row: row, in: table, window: window)
            }
        }

        private func showPreview(_ target: SkyCatalog.Object, row: Int, in table: NSTableView, window: NSWindow) {
            let width: CGFloat = 252, height: CGFloat = 264
            let anchor = window.convertToScreen(table.convert(table.rect(ofRow: row), to: nil))
            guard let screen = window.screen?.visibleFrame else { return }
            let right = anchor.maxX + 8
            let x = right + width <= screen.maxX ? right : anchor.minX - width - 8
            let y = min(screen.maxY - height, max(screen.minY, anchor.midY - height / 2))
            let frame = NSRect(x: max(screen.minX, x), y: y, width: width, height: height)
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = true
            panel.contentView = NSHostingView(rootView: FTPFolderPreview(target: target).frame(width: width, height: height))
            panel.setFrame(frame, display: false)
            preview = panel
            NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            window.addChildWindow(panel, ordered: .above)
        }

        func numberOfRows(in tableView: NSTableView) -> Int { view.entries.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let entry = entry(at: row) else { return nil }
            let cell = NSTableCellView()
            let image = NSImageView(image: NSImage(systemSymbolName: entry.isDirectory ? "folder" : "doc",
                                                   accessibilityDescription: nil) ?? NSImage())
            image.contentTintColor = entry.isDirectory ? .controlAccentColor : .secondaryLabelColor
            let title = NSTextField(labelWithString: entry.name)
            title.lineBreakMode = .byTruncatingMiddle
            image.translatesAutoresizingMaskIntoConstraints = false
            title.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.addSubview(title)
            cell.textField = title
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                image.widthAnchor.constraint(equalToConstant: 16),
                image.heightAnchor.constraint(equalToConstant: 16),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                title.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 8),
                title.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                title.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            view.selection = Set(table.selectedRowIndexes.compactMap { entry(at: $0)?.id })
        }

        @objc func openRow(_ table: NSTableView) {
            guard view.enabled, let entry = entry(at: table.clickedRow) else { return }
            view.open(entry)
        }

        func menu(for row: Int, in table: NSTableView) -> NSMenu? {
            guard let entry = entry(at: row) else { return nil }
            let ids = table.selectedRowIndexes.contains(row)
                ? Set(table.selectedRowIndexes.compactMap { self.entry(at: $0)?.id })
                : [entry.id]
            let actions = view.actions(ids)
            guard !actions.isEmpty else { return nil }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for action in actions {
                let item = NSMenuItem(title: action.title, action: #selector(runAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = action.run
                item.isEnabled = action.enabled
                menu.addItem(item)
            }
            return menu
        }

        @objc private func runAction(_ item: NSMenuItem) {
            (item.representedObject as? () -> Void)?()
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard view.enabled, let listing = view.dragListing, let entry = entry(at: row),
                  let data = try? JSONEncoder().encode(DragItem(listing: listing, id: entry.id)) else { return nil }
            let item = NSPasteboardItem()
            item.setData(data, forType: Self.dragType)
            return item
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            let hoveredRow = tableView.row(at: tableView.convert(info.draggingLocation, from: nil))
            let folder = entry(at: hoveredRow).flatMap { $0.isDirectory ? $0 : nil }
            guard view.enabled, view.drop?(dragItems(info), folder, false) == true else { return [] }
            tableView.setDropRow(folder == nil ? -1 : hoveredRow, dropOperation: .on)
            return .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            let folder = entry(at: row).flatMap { $0.isDirectory ? $0 : nil }
            return view.enabled && view.drop?(dragItems(info), folder, true) == true
        }

        private func dragItems(_ info: NSDraggingInfo) -> [DragItem] {
            (info.draggingPasteboard.pasteboardItems ?? []).compactMap {
                guard let data = $0.data(forType: Self.dragType) else { return nil }
                return try? JSONDecoder().decode(DragItem.self, from: data)
            }
        }

        private func entry(at row: Int) -> ScopeFTP.Entry? {
            view.entries.indices.contains(row) ? view.entries[row] : nil
        }
    }
}
