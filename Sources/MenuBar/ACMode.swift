import Foundation

enum ControlError: LocalizedError {
    case failure(String)
    var errorDescription: String? {
        switch self { case .failure(let message): return message }
    }
}

struct PowerModes: Equatable {
    let ac: Int
    let battery: Int

    static func parse(_ output: String) -> Self? {
        var section = ""
        var result: [String: Int] = [:]
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasSuffix(":") { section = line; continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.first == "powermode" else { continue }
            guard result[section] == nil, parts.count == 2, let number = Int(parts[1]), (0...2).contains(number)
            else { return nil }
            result[section] = number
        }
        guard let ac = result["AC Power:"], let battery = result["Battery Power:"] else { return nil }
        return Self(ac: ac, battery: battery)
    }

    static func read() -> Self? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "custom"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    var name: String {
        switch ac { case 0: return "自动"; case 1: return "低电量"; default: return "高性能" }
    }
}

// 临时信号目录的存在和修改时间代表存活。低电量子目录只传递一个布尔值。
// 提权脚本不加载应用代码，不读取用户文件内容，也不向用户目录写入任何东西。
final class ACChannel {
    let directory: URL
    private var low: URL { directory.appendingPathComponent("low") }
    private var active = false
    private var closed = false

    init(parent: URL) throws {
        directory = parent.appendingPathComponent("MacPower-" + UUID().uuidString, isDirectory: true)
        guard directory.isFileURL, directory.path.hasPrefix("/"),
              directory.path.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                      || [32, 45, 46, 47, 95].contains(byte)
              }) else { throw ControlError.failure("临时目录路径不兼容") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func beat(lowPower: Bool) throws {
        guard !closed else { throw ControlError.failure("会话已关闭") }
        if active != lowPower {
            if lowPower {
                guard mkdir(low.path, 0o700) == 0 else { throw ControlError.failure("低电量信号创建失败") }
            } else {
                guard rmdir(low.path) == 0 else { throw ControlError.failure("低电量信号撤销失败") }
            }
            active = lowPower
        }
        guard utimes(directory.path, nil) == 0 else { throw ControlError.failure("心跳更新失败") }
    }

    func close() {
        guard !closed else { return }
        closed = true
        // 只尝试删除本会话创建的空目录。
        if active { _ = rmdir(low.path) }
        _ = rmdir(directory.path)
    }
    deinit { close() }

    func shell(initial: PowerModes, heartbeat: Int) throws -> String {
        guard [0, 2].contains(initial.ac), (3...10).contains(heartbeat) else {
            throw ControlError.failure("原始模式或会话参数不符合条件")
        }
        return """
        LC_ALL=C
        export LC_ALL
        channel='\(directory.path)'
        original=\(initial.ac)
        owned=0
        mode() {
          /usr/bin/pmset -g custom | /usr/bin/awk '/^[^ ]+ Power:/ {ac=($1=="AC")} ac && $1=="powermode" {print $2}'
        }
        alive() {
          [ -d "$channel" ] && [ ! -L "$channel" ] || return 1
          current=$(/bin/date +%s) || return 1
          changed=$(/usr/bin/stat -f %m "$channel") || return 1
          case "$changed" in ''|*[!0-9]*) return 1;; esac
          [ "$changed" -le "$current" ] && [ $((current - changed)) -lt \(heartbeat) ]
        }
        release_mode() {
          [ "$owned" = 1 ] || return 0
          owned=0
          seen=$(mode)
          [ "$seen" = "$original" ] && return 0
          [ "$seen" = 1 ] || return 1
          /usr/bin/pmset -c powermode "$original" || return 1
          [ "$(mode)" = "$original" ] || return 1
        }
        finish() {
          result=$?
          trap - EXIT HUP INT TERM
          release_mode || exit 38
          [ "$(mode)" = "$original" ] || exit 39
          echo verified
          exit "$result"
        }
        alive || exit 30
        [ "$(mode)" = "$original" ] || exit 31
        trap finish EXIT
        trap 'exit 32' INT TERM HUP
        while alive; do
          /usr/bin/pmset -g batt | /usr/bin/grep -q "AC Power" || exit 33
          expected=$original
          if [ "$owned" = 1 ]; then expected=1; fi
          seen=$(mode)
          if [ "$seen" != "$expected" ]; then owned=0; exit 34; fi
          if [ -d "$channel/low" ]; then
            if [ "$owned" = 0 ]; then
              alive && [ -d "$channel/low" ] || break
              [ "$(mode)" = "$original" ] || exit 34
              owned=1
              /usr/bin/pmset -c powermode 1 || exit 35
              [ "$(mode)" = 1 ] || exit 36
            fi
          else
            release_mode || exit 37
          fi
          /bin/sleep 1 || exit 32
        done
        exit 0
        """
    }

    func appleScript(initial: PowerModes, heartbeat: Int) throws -> String {
        let fixed = try shell(initial: initial, heartbeat: heartbeat)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        do shell script "\(fixed)" with administrator privileges
        """
    }
}
