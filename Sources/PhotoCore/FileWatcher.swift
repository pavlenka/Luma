import Foundation
import CoreServices
import Darwin

public struct FileEvent: Sendable {
    public var path: String
    public var flags: UInt32
    public var id: UInt64
    public var receivedAt: Double
    public init(path: String, flags: UInt32, id: UInt64 = 0) {
        self.path = path; self.flags = flags; self.id = id
        self.receivedAt = ProcessInfo.processInfo.systemUptime
        DetectionMetrics.mark("event", path: path)
    }
    public var directory: Bool { flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 }
    public var contentChanged: Bool { flags & UInt32(kFSEventStreamEventFlagItemModified) != 0 }
    public var structural: Bool { flags & UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed) != 0 }
    public var recursive: Bool { flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 }
}
public struct FileChanges: Sendable {
    public var events: [FileEvent]
    public var cursor: UInt64
    public var fullScan: Bool
    public var historyDone: Bool
}

public final class FileWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let root: String
    private let physicalRoot: String
    private let callback: (FileChanges) -> Void
    private let queue = DispatchQueue(label: "photos.fsevents", qos: .userInitiated)
    public init(root: String, since: UInt64, callback: @escaping (FileChanges) -> Void) throws {
        self.root = root; self.callback = callback
        if let physical = realpath(root, nil) { physicalRoot = String(cString: physical); free(physical) }
        else { physicalRoot = root }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        // WatchRoot opens every ancestor synchronously and can stall on File Provider
        // roots on macOS. Root relocation is checked using the saved bookmark instead.
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(kCFAllocatorDefault, { _, info, count, paths, flags, ids in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let strings = unsafeBitCast(paths, to: NSArray.self) as! [String]
            var events: [FileEvent] = []; var full = false; var history = false; var cursor: UInt64 = 0
            for index in 0..<count {
                let flag = flags[index]
                cursor = max(cursor, ids[index])
                if flag & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { history = true; continue }
                let invalid = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
                if flag & invalid != 0 { full = true }
                // Preserve the event path even after rename/removal. Never resolve it on this queue.
                let raw = strings[index]
                // FSEvents uses /private/var and /private/tmp. Foundation collapses those
                // aliases only while a file exists, so resolving each event loses deletions.
                let path = PathScope.contains(watcher.physicalRoot, raw)
                    ? watcher.root + String(raw.dropFirst(watcher.physicalRoot.count)) : raw
                if PathScope.contains(watcher.root, path) { events.append(FileEvent(path: path, flags: flag, id: ids[index])) }
            }
            watcher.callback(FileChanges(events: events, cursor: cursor, fullScan: full, historyDone: history))
        }, &context, [root] as CFArray, since == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : since, 0.05, flags)
        guard let stream else { throw CocoaError(.fileReadUnknown) }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else { FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); self.stream = nil; throw CocoaError(.fileReadUnknown) }
    }
    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream); FSEventStreamInvalidate(stream)
        // Drain callbacks before releasing the unretained context.
        queue.sync {}
        FSEventStreamRelease(stream); self.stream = nil
    }
    deinit { stop() }
}
