// MIT License — Copyright (c) 2026 Luros contributors.
// Android 性能预算移植自固定上游；来源与许可见 Licenses/LurosAndroid。
import ApelinCore
import ApelinProject
import ApelinProtocol
import Foundation

public extension AndroidGradleBuild {
    struct BuildBudget: Sendable, Equatable {
        public let profile: AndroidBuildPerformanceProfile
        public let processors: Int
        public let softHeapMB: Int
        public let hardHeapMB: Int
        public let maxWorkers: Int
    }

    /// 参数可注入，回归无需读取真实设备或启动 JVM。
    static func buildBudget(
        profile: AndroidBuildPerformanceProfile, processors: Int, physicalMemoryMB: Int,
        explicitHeapMB: Int? = nil, isReleaseR8: Bool = false
    ) -> BuildBudget {
        let ncpu = max(2, processors)
        let totalMB = max(1024, physicalMemoryMB)
        let cores: Int, softRatio: Double, hardRatio: Double, reserve: Int
        switch profile {
        case .conservative:
            cores = max(2, min(3, ncpu - 3)); softRatio = 0.34; hardRatio = 0.44; reserve = 2800
        case .balanced:
            cores = max(2, ncpu - 2); softRatio = 0.40; hardRatio = 0.48; reserve = 2600
        case .fast:
            cores = max(2, ncpu - 1); softRatio = 0.50; hardRatio = 0.60; reserve = 2048
        }
        let hard: Int, soft: Int
        if let explicitHeapMB, explicitHeapMB > 0 {
            hard = max(256, explicitHeapMB)
            soft = max(256, Int(Double(hard) * 0.8))
        } else {
            hard = max(768, min(Int(Double(totalMB) * hardRatio), max(1024, totalMB - reserve)))
            soft = min(hard, max(512, Int(Double(totalMB) * softRatio)))
        }
        return BuildBudget(
            profile: profile, processors: isReleaseR8 ? max(2, cores - 1) : cores,
            softHeapMB: soft, hardHeapMB: hard,
            maxWorkers: isReleaseR8 || profile == .conservative || totalMB < 5000 ? 1 : 2
        )
    }

    static func savedPerformanceProfile(dataFolder: DataFolder) -> AndroidBuildPerformanceProfile {
        struct Partial: Decodable { var buildPerformanceProfile: AndroidBuildPerformanceProfile? }
        guard let bytes = try? Data(contentsOf: dataFolder.androidRegistry),
              let value = try? JSONCoding.decode(Partial.self, from: bytes) else { return .balanced }
        return value.buildPerformanceProfile ?? .balanced
    }

    static func projectUsesR8(project: ResolvedAndroidProject) -> Bool {
        for name in ["build.gradle.kts", "build.gradle"] {
            guard let bytes = try? ProjectFiles.read("\(project.config.module)/\(name)", in: project.root),
                  let source = String(data: bytes, encoding: .utf8) else { continue }
            let text = source.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                line.range(of: "//").map { range in String(line[..<range.lowerBound]) } ?? String(line)
            }.joined(separator: "\n")
            if text.range(of: #"(?:isMinifyEnabled|minifyEnabled)\s*=?\s*true"#, options: .regularExpression) != nil { return true }
        }
        return false
    }

    static func hasGradleProperty(_ key: String, in root: URL) -> Bool {
        guard let bytes = try? ProjectFiles.read("gradle.properties", in: root),
              let text = String(data: bytes, encoding: .utf8) else { return false }
        return text.split(separator: "\n").contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), !line.hasPrefix("!") else { return false }
            return line.hasPrefix("\(key)=") || line.hasPrefix("\(key) ") || line.hasPrefix("\(key):")
        }
    }

    static func gradleJVMArguments(budget: BuildBudget, temporaryDirectory: URL) -> String {
        let temp = temporaryDirectory.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "-XX:ReservedCodeCacheSize=64m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops -XX:+UseG1GC -XX:+UseStringDeduplication -XX:ActiveProcessorCount=\(budget.processors) -XX:G1PeriodicGCInterval=15000 -XX:MinHeapFreeRatio=10 -XX:MaxHeapFreeRatio=25 -XX:SoftMaxHeapSize=\(budget.softHeapMB)m -Xmx\(budget.hardHeapMB)m -Dfile.encoding=UTF-8 -Dorg.gradle.native=false \"-Djava.io.tmpdir=\(temp)\""
    }
}
