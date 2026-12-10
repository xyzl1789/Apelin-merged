// swift-tools-version:6.2
//
// Two agent-tool extensions from one source tree, shipped as two packages:
//
// - apelintest-disassembler (com.xyzl.idetest.agent-tools.disassembler):
//   Capstone (BSD-3-Clause) and MachOReader (MIT). `disassemble`, `symbols`.
// - apelintest-assembler (com.xyzl.idetest.agent-tools.assembler): Keystone
//   (GPL-2.0). `assemble`. Nothing else links Keystone, so the disassembler
//   package carries no GPL code.
//
// 6.2 because libcapstone-spm declares it.

import PackageDescription

let package = Package(
    name: "LurosAgentToolsDisassembler",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .executable(name: "apelintest-disassembler", targets: ["apelintest-disassembler"]),
        .executable(name: "apelintest-assembler", targets: ["apelintest-assembler"]),
    ],
    dependencies: [
        .package(path: "../../../Packages/LurosToolHost"),
        .package(url: "https://github.com/Lakr233/libcapstone-spm.git", exact: "0.1.3"),
        // Tag 0.1.2, pinned by revision: CoreKeystone carries `unsafeFlags`,
        // which SwiftPM refuses in a dependency required by version.
        .package(url: "https://github.com/Lakr233/libkeystone-spm.git", revision: "3ff184008e1ba49577b944579cd32d32c78451b5"),
    ],
    targets: [
        .target(name: "MachOReader"),
        .target(
            name: "DisassemblerTools",
            dependencies: [
                "MachOReader",
                .product(name: "Capstone", package: "libcapstone-spm"),
                .product(name: "LurosToolExtension", package: "LurosToolHost"),
            ],
        ),
        .executableTarget(name: "apelintest-disassembler", dependencies: ["DisassemblerTools"]),
        .target(
            name: "AssemblerTools",
            dependencies: [
                .product(name: "Keystone", package: "libkeystone-spm"),
                .product(name: "LurosToolExtension", package: "LurosToolHost"),
            ],
        ),
        .executableTarget(name: "apelintest-assembler", dependencies: ["AssemblerTools"]),
        .testTarget(
            name: "DisassemblerTests",
            dependencies: [
                "MachOReader",
                "apelintest-disassembler",
                "apelintest-assembler",
                .product(name: "LurosToolHost", package: "LurosToolHost"),
            ],
        ),
    ],
    swiftLanguageModes: [.v5],
)
