import Foundation

/// The unprivileged application owns retention. Privileged code only writes to
/// the two exclusive descriptors it created for a single authorized session.
final class DiagnosticLog: @unchecked Sendable {
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacPower", isDirectory: true)
    let directory: URL
    private let queue = DispatchQueue(label: "local.macpower.diagnostics", qos: .utility)
    private let limit: Int
    private let failure: () -> Void
    private var failed = false

    init(directory: URL = DiagnosticLog.folder, limit: Int = 4 * 1024 * 1024,
         failure: @escaping () -> Void = {}) {
        self.directory = directory
        self.limit = limit
        self.failure = failure
    }

    static func prepare(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var st = stat()
        guard lstat(folder.path, &st) == 0, st.st_uid == getuid(),
              st.st_mode & S_IFMT == S_IFDIR, st.st_mode & 0o077 == 0 else {
            throw ControlError.failure("日志目录须为当前用户私有目录")
        }
    }

    static func prepareSession(_ folder: URL) throws {
        try prepare(folder)
        let fm = FileManager.default
        let old = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
            .filter { $0.lastPathComponent.range(of: #"^follow-[0-9]+-[0-9]+-[01]\.log$"#,
                                                options: .regularExpression) != nil }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for file in old.dropFirst(6) {
            let attrs = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if attrs.isRegularFile == true && attrs.isSymbolicLink == false { try fm.removeItem(at: file) }
        }
    }

    func write(_ text: String) {
        let data = Data("\(Date().timeIntervalSince1970) \(text.replacingOccurrences(of: "\n", with: " "))\n".utf8)
        queue.async { [self] in
            do {
                try Self.prepare(directory)
                let file = directory.appendingPathComponent("MacPower.log").path
                var info = stat()
                if lstat(file, &info) == 0 && info.st_size + Int64(data.count) > Int64(limit) {
                    guard rename(file, file + ".1") == 0 else { throw CocoaError(.fileWriteUnknown) }
                }
                let fd = open(file, O_APPEND | O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                defer { _ = close(fd) }
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_nlink == 1, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
                      data.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == data.count
                else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                if !failed { failed = true; failure() }
            }
        }
    }

    func flush() { queue.sync {} }
}

extension Sample {
    var diagnosticLine: String {
        func values(_ fields: [Double?]) -> String {
            fields.map { v in v.map { String(format: "%.1f", $0) } ?? "-" }.joined(separator: ",")
        }
        let fixed = [p0Fixed, p1Fixed, eFixed, gpuTarget].map { $0.map(String.init) ?? "-" }.joined(separator: ",")
        return "sample t=\(time) source=\(source ?? "-") adapter=\(adapter ?? -1) thermal=\(thermal ?? -1)"
            + " warning=\(warning) cpuLimited=\(cpuLimited) lowPower=\(lowPower.map(String.init) ?? "-")"
            + " hold=\(clusterHold ?? -1) requests=\(fixed)"
            + " MHz=\(values([p0.mhz,p1.mhz,e.mhz])) W=\(values([cpu,gpu,package,system]))"
            + " C=\(values([cpuMean,cpuPeak,gpuMean,gpuPeak,batteryMax])) rpm=\(values([fan0,fan1]))"
            + " probes=\(validCPU ?? -1),\(validGPU ?? -1) readMS=\(values([readMS]))"
            + " trusted=\(trustedCount ?? -1) uniform=\(uniformTp ?? -1) knownGap=\(knownGap)"
            + " refPeak=\(values([referenceCPU,visiblePeak]))"
    }
}
