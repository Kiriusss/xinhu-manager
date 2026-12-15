import Darwin
import Foundation

enum LargeFileType: String, CaseIterable, Sendable {
    case movie = "视频", audio = "音频", image = "图片", archive = "归档与安装包"
    case model = "模型", disk = "磁盘与虚拟机", document = "文档", other = "其他"

    static func classify(_ name: String) -> Self {
        switch (name as NSString).pathExtension.lowercased() {
        case "mkv","mp4","m4v","mov","avi","ts","mts","m2ts","wmv","webm","flv","mxf": .movie
        case "wav","aiff","aif","m4a","mp3","flac","alac","ogg","caf","aac": .audio
        case "dng","jpeg","jpg","heic","tiff","tif","png","webp","raw","cr2","cr3","arw","nef","psd","psb": .image
        case "gz","rar","tar","tgz","zip","7z","bz2","xz","zst","pkg","dmg","ipsw","xip","ipa": .archive
        case "gguf","safetensors","pt","pth","onnx","ckpt","mlmodel","tflite","ggml": .model
        case "iso","vdi","vmdk","vhd","vhdx","img","qcow2","hds","sparseimage": .disk
        case "pdf","key","pages","numbers","doc","docx","ppt","pptx","xls","xlsx","csv","txt": .document
        default: .other
        }
    }
}

private struct LargeFileID: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSecond, birthNanos: Int
    init(_ s: stat) {
        device = s.st_dev
        inode = s.st_ino
        birthSecond = s.st_birthtimespec.tv_sec
        birthNanos = s.st_birthtimespec.tv_nsec
    }
}

/// Read-only metadata. This type has no conversion to a cleanup candidate.
struct LargeFileItem: Identifiable, Sendable {
    let id: Int
    let name, path: String
    let logicalBytes, allocatedBytes: Int64
    let date: Date
    let type: LargeFileType
    private let identity: LargeFileID
    private let modified: timespec
    fileprivate init(id: Int, name: String, path: String, info: stat, allocated: Int64) {
        self.id = id
        self.name = name
        self.path = path
        logicalBytes = info.st_size
        allocatedBytes = allocated
        date = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
        type = .classify(name)
        identity = LargeFileID(info)
        modified = info.st_mtimespec
    }
    // Check the whole path again before asking Finder to select the file.
    func isCurrent() -> Bool {
        let fd = open(path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var s = stat()
        return fstat(fd,&s) == 0 && (s.st_mode & S_IFMT) == S_IFREG &&
            s.st_flags & UInt32(SF_DATALESS) == 0 && LargeFileID(s) == identity &&
            s.st_size == logicalBytes && s.st_mtimespec.tv_sec == modified.tv_sec &&
            s.st_mtimespec.tv_nsec == modified.tv_nsec
    }
}

struct LargeFileReport: Sendable {
    var items: [LargeFileItem] = []
    var visited = 0
    var files = 0
    var matches = 0
    // Many sparse files can have a logical total beyond the range of off_t.
    var logicalBytes: Int128 = 0
    var allocatedBytes: Int128 = 0
    var inaccessible = 0
    var denied = 0
    var vanished = 0
    var limited = 0
    var duplicates = 0
    var hidden = 0
    var links = 0
    var nonlocal = 0
    var placeholders = 0
    var stopped = false
    var issues: [String] = []
    var unlistedIssues = 0
    var partial: Bool { stopped || inaccessible > 0 || limited > 0 }
    var truncated: Bool { matches > items.count }
    fileprivate mutating func issue(_ path: String, _ message: String, error: Int32? = nil) {
        let reason: String
        if let error {
            inaccessible += 1
            switch error {
            case EPERM,EACCES: denied += 1; reason = "权限不足"
            case ENOENT,ESTALE: vanished += 1; reason = "路径已变化或不存在"
            case ELOOP: reason = "路径含符号链接"
            case EMFILE,ENFILE: reason = "系统打开文件数受限"
            default: reason = String(cString:strerror(error))
            }
        } else { limited += 1; reason = "未覆盖" }
        if issues.count < 512 {
            issues.append("\(reason) · \(message)\n\(path)")
        } else { unlistedIssues += 1 }
    }
}

// Owns exactly one directory stream, including when an analysis is paused.
private final class ScanDirectory {
    let stream: UnsafeMutablePointer<DIR>
    let fd: Int32
    let path: String
    init?(_ descriptor: Int32, path: String) {
        guard let stream = fdopendir(descriptor) else { return nil }
        self.stream = stream
        self.fd = descriptor
        self.path = path
    }
    deinit { closedir(stream) }
}

/// Bounded batches preserve readdir's next position. Directory handles are
/// isolated to this actor. Neither a batch nor a full result heap ends a scan.
actor LargeFileScan {
    private let path: String
    private let threshold: Int64
    private let includeHidden: Bool
    private let capacity: Int
    private var device: dev_t?
    private var stack: [ScanDirectory] = []
    private var hardlinks = Set<LargeFileID>()
    private var report = LargeFileReport()
    private var smallestFirst: [LargeFileItem] = []
    private var started = false
    private var finished = false
    private let dirOptions = O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY

    init(root: URL, threshold: Int64, includeHidden: Bool, capacity: Int = 10_000) {
        var path = root.isFileURL ? root.path : ""
        // Darwin's two standard temporary-directory aliases point into /private.
        if path.hasPrefix("/var/folders/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        self.path = path
        self.threshold = max(1,threshold)
        self.includeHidden = includeHidden
        self.capacity = min(10_000,max(1,capacity))
    }

    private func push(_ fd: Int32, path: String, expected: LargeFileID?) {
        guard fd >= 0 else {
            let code = errno
            report.issue(path,"无法打开目录",error:code); return
        }
        var owned = true
        defer { if owned { close(fd) } }
        var s = stat()
        guard fstat(fd,&s) == 0 else {
            let code = errno
            report.issue(path,"无法读取目录信息",error:code); return
        }
        if let expected {
            guard expected == LargeFileID(s), device == s.st_dev else {
                report.issue(path,"目录在扫描期间已被替换",error:ESTALE); return
            }
        } else {
            var fs = statfs()
            guard fstatfs(fd,&fs) == 0 else {
                let code = errno
                report.issue(path,"无法检查卷类型",error:code); return
            }
            guard fs.f_flags & UInt32(MNT_LOCAL) != 0 else {
                report.issue(path,"请选择本地磁盘上的文件夹"); return
            }
            device = s.st_dev
        }
        guard s.st_flags & UInt32(SF_DATALESS) == 0 else {
            report.issue(path,"目录尚未下载到本机"); return
        }
        guard let directory = ScanDirectory(fd,path:path) else {
            let code = errno
            report.issue(path,"无法列出目录",error:code); return
        }
        owned = false
        stack.append(directory)
    }

    // A minimum heap keeps only the largest K rows, regardless of traversal
    // order. Counts and both byte totals always include all matching files.
    private func keep(_ item: LargeFileItem) {
        if smallestFirst.count < capacity {
            smallestFirst.append(item)
            var index = smallestFirst.count - 1
            while index > 0 {
                let parent = (index-1)/2
                guard smallestFirst[index].logicalBytes < smallestFirst[parent].logicalBytes else { break }
                smallestFirst.swapAt(index,parent)
                index = parent
            }
        } else if item.logicalBytes > smallestFirst[0].logicalBytes {
            smallestFirst[0] = item
            var index = 0
            while index * 2 + 1 < capacity {
                var child = index*2 + 1
                if child+1 < capacity, smallestFirst[child+1].logicalBytes < smallestFirst[child].logicalBytes {
                    child += 1
                }
                guard smallestFirst[child].logicalBytes < smallestFirst[index].logicalBytes else { break }
                smallestFirst.swapAt(index,child)
                index = child
            }
        }
    }

    private func visit(_ parent: ScanDirectory, name: String) {
        let path = (parent.path == "/" ? "" : parent.path) + "/" + name
        var s = stat()
        guard fstatat(parent.fd,name,&s,AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            report.issue(path,"读取元数据失败",error:code); return
        }
        if s.st_mode & S_IFMT == S_IFLNK { report.links += 1; return }
        if !includeHidden, s.st_flags & UInt32(UF_HIDDEN) != 0 { report.hidden += 1; return }
        if s.st_dev != device { report.nonlocal += 1; return }
        if s.st_flags & UInt32(SF_DATALESS) != 0 || name.hasSuffix(".icloud") {
            report.placeholders += 1; return
        }
        if s.st_mode & S_IFMT == S_IFDIR {
            guard stack.count < 128 else {
                report.issue(path,"目录嵌套超过 128 层，可单独选择此目录"); return
            }
            let identity = LargeFileID(s)
            let fd = openat(parent.fd,name,dirOptions)
            push(fd,path:path,expected:identity)
            return
        }
        guard s.st_mode & S_IFMT == S_IFREG else { return }
        report.files += 1
        guard s.st_size >= threshold else { return }
        if s.st_nlink > 1, !hardlinks.insert(LargeFileID(s)).inserted {
            report.duplicates += 1; return
        }
        let blocks = max(0,s.st_blocks)
        guard blocks <= Int64.max / 512 else {
            report.issue(path,"磁盘块计数异常"); return
        }
        let size = blocks * 512
        report.matches += 1
        report.logicalBytes += Int128(s.st_size)
        report.allocatedBytes += Int128(size)
        if smallestFirst.count == capacity, s.st_size <= smallestFirst[0].logicalBytes { return }
        keep(LargeFileItem(id:report.matches,name:name,path:path,info:s,allocated:size))
    }

    /// Returns true only after exhaustion or an explicit stop. No per-root
    /// entry limit. Time slices allow UI cancellation and progress updates.
    @discardableResult
    func advance(maxEntries: Int = 4096) -> Bool {
        if finished { return true }
        if !started {
            started = true
            if !path.hasPrefix("/") { report.issue(path,"无效的本地路径") }
            else {
                let fd = open(path,dirOptions)
                push(fd,path:path,expected:nil)
            }
        }
        let deadline = ContinuousClock.now + .milliseconds(100)
        var count = 0
        while let current = stack.last {
            if Task.isCancelled { closeScan(); return true }
            if count >= max(1,maxEntries) || (count % 128 == 0 && ContinuousClock.now >= deadline) { return false }
            errno = 0
            guard let next = readdir(current.stream) else {
                let code = errno
                if code != 0 { report.issue(current.path,"枚举目录中断",error:code) }
                stack.removeLast()
                continue
            }
            let n = Int(next.pointee.d_namlen)
            guard n > 0 else { continue }
            let raw = next.pointee.d_name
            if raw.0 == 46 && (n == 1 || (n == 2 && raw.1 == 46)) { continue }
            count += 1
            report.visited += 1
            if !includeHidden, raw.0 == 46 { report.hidden += 1; continue }
            guard let name = withUnsafeBytes(of:raw, { String(bytes:$0.prefix(n),encoding:.utf8) }) else {
                report.issue(current.path,"此目录中有名称无法解码的条目"); continue
            }
            visit(current,name:name)
        }
        finished = true
        hardlinks.removeAll()
        return true
    }

    func progress() -> (visited: Int, matches: Int, skipped: Int) {
        (report.visited,report.matches,report.inaccessible+report.limited)
    }

    func snapshot() -> LargeFileReport {
        var copy = report
        copy.items = smallestFirst.sorted {
            if $0.logicalBytes != $1.logicalBytes { return $0.logicalBytes > $1.logicalBytes }
            return $0.id < $1.id
        }
        return copy
    }
    private func closeScan() {
        guard !finished else { return }
        report.stopped = true
        finished = true
        stack.removeAll()
        hardlinks.removeAll()
    }
    func stop() -> LargeFileReport {
        closeScan()
        return snapshot()
    }
}
