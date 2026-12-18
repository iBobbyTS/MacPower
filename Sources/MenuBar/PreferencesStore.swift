import Foundation

struct Pending: Codable {
    let actuator: Actuator
    let originalAC: Int?
    let originalBattery: Int?
    let originalGPU: Int
    let started: Date
    var initiallyUnpublishedE: Bool? = nil

    func matches(_ sample: Sample?, modes: PowerModes?) -> Bool {
        if actuator == .domains {
            guard let sample, sample.supported else { return false }
            return sample.p0Fixed == 0 && sample.p1Fixed == 0 && sample.clusterHold == 0
                && (sample.eFixed == 0 || (initiallyUnpublishedE == true && sample.eFixed == nil))
                && sample.gpuTarget == originalGPU
        }
        if actuator == .gpu { return sample?.gpuTarget == originalGPU }
        guard let modes else { return false }
        return modes.ac == originalAC && modes.battery == originalBattery
    }
}

struct PreferencesStore {
    let home: URL
    let defaults: Settings
    var file: URL { home.appendingPathComponent("Settings.json") }
    var journal: URL { home.appendingPathComponent("Pending.json") }
    var pending: Bool { FileManager.default.fileExists(atPath: journal.path) }
    var exists: Bool { FileManager.default.fileExists(atPath: file.path) }
    func prepare() throws {
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }
    func read() throws -> Settings { try exists ? Settings.load(file) : defaults }
    func pendingRecord() throws -> Pending {
        try JSONDecoder().decode(Pending.self, from: Data(contentsOf: journal))
    }
    func mark(_ status: Pending) throws {
        try prepare()
        try JSONEncoder().encode(status).write(to: journal, options: .withoutOverwriting)
    }
    func clear() throws {
        if pending { try FileManager.default.removeItem(at: journal) }
    }
}
