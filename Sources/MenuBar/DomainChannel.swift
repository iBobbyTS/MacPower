import CryptoKit
import Foundation

// The socket carries only monotonic time, paired P MHz, E MHz and GPU mW.
// A cancelled or late authentication cannot replay queued control commands.
final class DomainChannel {
    private let directory: URL
    private let endpoint: String
    private var server: Int32 = -1
    private var peer: Int32 = -1
    private(set) var closed = false
    var connected: Bool { peer >= 0 && !closed }

    init(parent: URL) throws {
        directory = parent.appendingPathComponent("mp-" + UUID().uuidString.prefix(20))
        endpoint = directory.appendingPathComponent("s").path
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        server = MPControlSocket(endpoint, 1)
        if server < 0 {
            close()
            throw ControlError.failure("无法建立本地调节连接")
        }
    }

    func connectIfReady() throws -> Bool {
        if connected { return true }
        guard !closed else { throw ControlError.failure("连接已关闭") }
        peer = MPAcceptHelper(server)
        if peer == -2 { return false }
        guard peer >= 0 else { throw ControlError.failure("无法核对执行端身份") }
        return true
    }

    func send(_ target: DomainRequest, sampledAt: Double) throws {
        guard connected, Steps.manualP.contains(target.p), Steps.manualE.contains(target.e),
            GPUCap.allCases.contains(target.gpu)
        else { throw ControlError.failure("请求无效") }
        let frame: [UInt64] = [UInt64(sampledAt * 1e9), UInt64(target.p), UInt64(target.e), UInt64(target.gpu.mW)]
        let ok = frame.withUnsafeBytes { Darwin.write(peer, $0.baseAddress, $0.count) == $0.count }
        if !ok { throw ControlError.failure("执行端连接中断") }
    }

    func close() {
        if closed { return }
        closed = true
        if peer >= 0 { _ = Darwin.close(peer) }
        if server >= 0 { _ = Darwin.close(server) }
        _ = unlink(endpoint)
        _ = rmdir(directory.path)
    }
    deinit { close() }

    func appleScript(helper: URL, heartbeat: Int, battery: Bool, settings: Settings) throws -> String {
        guard helper.isFileURL, (3...10).contains(heartbeat), getuid() != 0,
            [helper.path, endpoint, DiagnosticLog.folder.path].allSatisfy({ !$0.contains("\n") && !$0.contains("\r") }),
            SHA256.hash(data: try Data(contentsOf: helper)).map({ String(format: "%02x", $0) }).joined()
                == domainHelperSHA256
        else { throw ControlError.failure("三域执行端校验失败") }
        let validated = try settings.validated()
        let guards = [Rule.followMean, .followPeak, .battery].map {
            validated[$0].enabled ? String(validated[$0].value) : "0"
        }.joined(separator: " ") + (validated.lidGuard ? " 1" : " 0")
        try DiagnosticLog.prepareSession(DiagnosticLog.folder)
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // Verify the exact private copy after copying, before executing it.
        // It is never installed as a service or made setuid.
        let shell = """
            set -eu
            umask 077
            d=$(/usr/bin/mktemp -d /private/var/run/macpower.XXXXXXXX)
            trap '/bin/rm -f "$d/controller"; /bin/rmdir "$d"' EXIT
            /bin/cat \(quote(helper.path)) > "$d/controller"
            hash=$(/usr/bin/shasum -a 256 "$d/controller" | /usr/bin/cut -c1-64)
            [ "$hash" = '\(domainHelperSHA256)' ] || exit 78
            /bin/chmod 500 "$d/controller"
            rc=0
            "$d/controller" \(quote(endpoint)) \(getpid()) \(getuid()) \(heartbeat) \(battery ? 1 : 0) \(quote(DiagnosticLog.folder.path)) \(guards) 2>&1 || rc=$?
            echo "domain_status $rc"
            """
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "do shell script \"\(escaped)\" with administrator privileges"
    }
}
