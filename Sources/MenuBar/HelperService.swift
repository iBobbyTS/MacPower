import Foundation
import ServiceManagement

enum HelperService {
    static let service = SMAppService.daemon(plistName: "local.macpower.limiter.helper.plist")
    static var canFollowGPU: Bool { service.status == .enabled }

    static var state: String {
        switch service.status {
        case .enabled: return "已批准"
        case .requiresApproval: return "待批准"
        case .notRegistered, .notFound: return "未启用"
        @unknown default: return "未知"
        }
    }

    static func requireEnabled() throws {
        if service.status == .enabled { return }
        if service.status != .requiresApproval {
            do { try service.register() }
            catch {
                if service.status != .requiresApproval && service.status != .enabled { throw error }
            }
        }
        guard service.status == .enabled else {
            SMAppService.openSystemSettingsLoginItems()
            throw ControlError.failure("请在系统设置允许 MacPower 后台运行，再点「应用」")
        }
    }

    // Read-only diagnostics: exercise the real worker with stock targets only.
    static func diagnose(_ option: String) throws -> Int32 {
        print("MacPower Helper · \(state)")
        if option == "--helper-register" { try requireEnabled(); return 0 }
        guard service.status == .enabled else { return 1 }
        let done = DispatchSemaphore(value: 0)
        var result: Int32 = 90
        let finish: (Int32, String) -> Void = { code, text in
            print("status=\(code) \(text)")
            result = code
            done.signal()
        }
        let parent = FileManager.default.temporaryDirectory
        switch option {
        case "--helper-check":
            guard MPRequest("check", "", [], finish) else { return 2 }
        case "--helper-check-ac":
            guard let modes = PowerModes.read(), modes.ac != 1 else { return 3 }
            let ac = try ACChannel(parent: parent)
            try ac.beat(lowPower: false)
            guard MPRequest("ac", ac.directory.path, [4, NSNumber(value: modes.ac)], finish) else { return 2 }
            Thread.sleep(forTimeInterval: 1.5)
            ac.close()
            guard done.wait(timeout: .now() + 8) == .success, modes == PowerModes.read() else { return 4 }
            return result
        case "--helper-check-domains", "--helper-check-disconnect":
            guard let url = Bundle.main.url(forResource: "Defaults", withExtension: "json") else { return 8 }
            let config = try Settings.load(url)
            let io = try DomainChannel(parent: parent)
            try DiagnosticLog.prepare(DiagnosticLog.folder)
            guard MPRequest("domains", io.endpoint, DomainChannel.parameters(config), finish) else { return 2 }
            for _ in 0..<100 {
                if try io.connectIfReady() { break }
                if done.wait(timeout: .now() + 0.05) == .success { return 5 }
            }
            guard io.connected else { return 6 }
            try io.send(.stock, sampledAt: continuousTime())
            Thread.sleep(forTimeInterval: 1.2)
            if option == "--helper-check-disconnect" { _exit(0) }
            io.close()
        default: return 64
        }
        guard done.wait(timeout: .now() + 10) == .success else { return 7 }
        return result
    }
}
