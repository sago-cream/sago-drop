import AppKit

@MainActor
enum PendingUploadReview {
    static func select(_ jobs: [PendingUpload]) -> Set<String> {
        let alert = NSAlert()
        alert.messageText = "Review Pending Uploads"
        alert.informativeText = "Choose files to share by public link. Anyone with a link can view or download the file. Unchecked files stay paused until you choose Retry Pending Uploads."
        alert.icon = AppResources.appIcon

        let width: CGFloat = 340
        let rowHeight: CGFloat = 28
        let height = rowHeight * CGFloat(jobs.count)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(height, 224)))
        scroll.hasVerticalScroller = true
        let list = NSView(frame: NSRect(x: 0, y: 0, width: width - 20, height: height))
        let counts = Dictionary(grouping: jobs, by: \.filename).mapValues(\.count)
        let boxes = jobs.enumerated().map { index, job in
            let title = counts[job.filename] == 1
                ? job.filename
                : "\(job.filename) — \(job.createdAt.formatted(date: .abbreviated, time: .standard))"
            let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            box.state = .off
            box.lineBreakMode = .byTruncatingMiddle
            box.toolTip = "\(job.filename)\n\(job.createdAt.formatted())\n\(job.fileURL.path)"
            box.frame = NSRect(x: 0, y: height - CGFloat(index + 1) * rowHeight,
                               width: list.frame.width, height: rowHeight)
            list.addSubview(box)
            return box
        }
        scroll.documentView = list
        scroll.contentView.scroll(to: NSPoint(x: 0, y: height - scroll.contentSize.height))
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Upload Selected")
        alert.addButton(withTitle: "Not Now")

        NSApplication.shared.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return [] }
        return Set(zip(jobs, boxes).compactMap { job, box in box.state == .on ? job.id : nil })
    }
}
