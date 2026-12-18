import Foundation

/// 三个域只共享连续位置。先对各自的量化中点求逆，再在相邻分界之间取样。
enum JointLevels {
    private static let p = Steps.p
    private static let e = Array(Steps.e.dropLast())
    private static let watts = Array(Int(MPGPUFloorW)...Int(MPGPUCeilingW))
    static let knee = Double(e.last! - p.first!) / Double(p.last! - p.first!)

    static func request(at position: Double) -> DomainRequest {
        let level = min(1, max(0, position))
        func nearest(_ table: [Int], _ fraction: Double) -> Int {
            let target = Double(table.first!) + Double(table.last! - table.first!) * fraction
            return table.min { abs(Double($0) - target) < abs(Double($1) - target) }!
        }
        return DomainRequest(
            p: nearest(p, level), e: nearest(e, min(1, level / knee)),
            gpu: GPUCap(mW: nearest(watts, level) * 1000))
    }

    static let all: [DomainRequest] = {
        func boundaries(_ table: [Int], end: Double = 1) -> [Double] {
            let start = Double(table.first!)
            let span = Double(table.last!) - start
            return zip(table, table.dropFirst()).map { a, b in
                (Double(a + b) / 2 - start) / span * end
            }
        }
        let cuts = ([0.0, 1.0] + boundaries(p) + boundaries(e, end: knee) + boundaries(watts)).sorted()
        var rows = [DomainRequest]()
        for (left, right) in zip(cuts, cuts.dropFirst()) where right - left > 1e-12 {
            let row = request(at: (left + right) / 2)
            if rows.last != row { rows.append(row) }
        }
        return rows
    }()

    // 封顶只约束 GPU，不压缩 CPU 的范围。未能读取初始频率的簇保留原厂控制。
    static func projected(_ index: Int, cap: GPUCap, pActive: Bool, eActive: Bool) -> DomainRequest {
        var row = all[index]
        if !pActive { row.p = 0 }
        if !eActive { row.e = 0 }
        if row.gpu.mW > cap.mW { row.gpu = cap }
        return row
    }
}
