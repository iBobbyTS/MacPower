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
        return "set -- '\(directory.path)' \(initial.ac) \(heartbeat)\n" + MPModeProgram()
    }
}
