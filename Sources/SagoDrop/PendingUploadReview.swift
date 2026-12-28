import AppKit

@MainActor
enum PendingUploadReview {
    static func select(_ jobs: [PendingUpload]) -> Set<String> {
        let alert = NSAlert()
        alert.messageText = "Review Pending Uploads"
        alert.informativeText = "Choose files to share by public link. Anyone with a link can view or download the file. Unchecked files stay paused until you choose Retry Pending Uploads."
        if jobs.contains(where: { Date().timeIntervalSince($0.createdAt) >= 7 * 86400 }) {
            alert.informativeText += " Files older than a week may be uploaded again and count toward your quota."
        }
        alert.icon = AppResources.appIcon

        let width: CGFloat = 340
        let rowHeight: CGFloat = 28
        let height = rowHeight * CGFloat(jobs.count)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(height, 224)))
        scroll.hasVerticalScroller = true
        let list = NSView(frame: NSRect(x: 0, y: 0, width: width - 20, height: height))
        let reveal = FileRevealer(jobs: jobs)
        let boxes = jobs.enumerated().map { index, job in
            let title = "\(index + 1). \(job.filename)"
            let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            box.state = .off
            box.lineBreakMode = .byTruncatingMiddle
            box.toolTip = "\(job.filename)\n\(job.createdAt.formatted())\n\(job.fileURL.path)"
            box.frame = NSRect(x: 0, y: height - CGFloat(index + 1) * rowHeight,
                               width: list.frame.width - 48, height: rowHeight)
            list.addSubview(box)
            let button = NSButton(title: "Show", target: reveal, action: #selector(FileRevealer.show(_:)))
            button.bezelStyle = .inline
            button.toolTip = "Show in Finder"
            button.tag = index
            button.frame = NSRect(x: list.frame.width - 46, y: box.frame.minY, width: 46, height: rowHeight)
            list.addSubview(button)
            return box
        }
        scroll.documentView = list
        scroll.contentView.scroll(to: NSPoint(x: 0, y: height - scroll.contentSize.height))
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Upload Selected")
        alert.addButton(withTitle: "Not Now")

        NSApplication.shared.activate(ignoringOtherApps: true)
        let response = withExtendedLifetime(reveal) { alert.runModal() }
        guard response == .alertFirstButtonReturn else { return [] }
        return Set(zip(jobs, boxes).compactMap { job, box in box.state == .on ? job.id : nil })
    }
}

@MainActor
private final class FileRevealer: NSObject {
    let jobs: [PendingUpload]

    init(jobs: [PendingUpload]) { self.jobs = jobs }

    @objc func show(_ sender: NSButton) {
        NSWorkspace.shared.activateFileViewerSelecting([jobs[sender.tag].fileURL])
    }
}
