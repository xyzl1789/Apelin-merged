@testable import ApelinBuild
import Foundation
import XCTest

/// 直接验证字符串保护的安全边界；完整 Swift 类型检查和真实 clang 后端仍归统一 Xcode 验收。
final class StringObfuscationTests: XCTestCase {
    private let bytes = """
    @.str = private unnamed_addr constant [6 x i8] c"hello\\00", section "__TEXT,__cstring"
    @objc.name = private unnamed_addr constant [5 x i8] c"Class\\00", section "__DATA,__objc_methname"
    define ptr @read() {
    entry:
      %p = getelementptr inbounds [6 x i8], ptr @.str, i64 0, i64 0
      ret ptr %p
    }
    """

    private let utf16 = """
    @.ustr = private unnamed_addr constant [4 x i16] [i16 72, i16 105, i16 33, i16 0], section "__TEXT,__ustring"
    define ptr @read() {
    entry:
      ret ptr @.ustr
    }
    """

    func testEligibleStringsAreRewrittenAndRuntimeMetadataIsPreserved() {
        let report = StringObfuscation.rewriteLLVMIR(in: bytes, randomBytes: { Array(repeating: 0x5A, count: $0) })
        XCTAssertNil(report.failure)
        XCTAssertEqual(report.strings, 1)
        XCTAssertTrue(report.text.contains("@__apelin_string_0 = private global"))
        XCTAssertFalse(report.text.contains("@.str = private unnamed_addr constant"))
        XCTAssertTrue(report.text.contains("call void @__apelin_decrypt_strings()"))
        XCTAssertTrue(report.text.contains("cmpxchg ptr @__apelin_string_state"))
        XCTAssertFalse(report.text.contains("@llvm.global_ctors"))
        XCTAssertTrue(report.text.contains("store volatile i8"))
        XCTAssertTrue(report.text.contains("@objc.name = private unnamed_addr constant"))
        XCTAssertTrue(report.text.contains("@__apelin_decrypt_strings"))
    }

    func testSameInjectedKeyIsStableAndReferencesAreRenamedAsWholeGlobals() {
        let key = Array(repeating: UInt8(0x31), count: 16)
        let first = StringObfuscation.rewriteLLVMIR(in: bytes, randomBytes: { Array(key.prefix($0)) })
        let second = StringObfuscation.rewriteLLVMIR(in: bytes, randomBytes: { Array(key.prefix($0)) })
        XCTAssertEqual(first.text, second.text)
        XCTAssertTrue(first.text.contains("@__apelin_string_0"))
        XCTAssertFalse(first.text.contains("@.str, i64"))
        XCTAssertTrue(first.text.contains("@__apelin_string_0, i64"))
        let compact = StringObfuscation.rewriteLLVMIR(in: bytes.replacingOccurrences(of: "@.str = ", with: "@.str="), randomBytes: { Array(key.prefix($0)) })
        XCTAssertNil(compact.failure)
        XCTAssertEqual(compact.strings, 1)
        XCTAssertTrue(compact.text.contains("@__apelin_string_0 = private global"))
    }

    func testUTF16UsesWordXorAndMalformedFunctionFailsClosed() {
        let report = StringObfuscation.rewriteLLVMIR(in: utf16, randomBytes: { Array(repeating: 0x22, count: $0) })
        XCTAssertNil(report.failure)
        XCTAssertEqual(report.strings, 1)
        XCTAssertTrue(report.text.contains("x i16]"))
        XCTAssertFalse(report.text.contains("i16 0x"))
        XCTAssertTrue(report.text.contains("load volatile i16"))
        XCTAssertTrue(report.text.contains("store volatile i16"))

        let malformed = utf16 + "\ndefine void @truncated() {\nentry:\n"
        let refused = StringObfuscation.rewriteLLVMIR(in: malformed, randomBytes: { Array(repeating: 0x22, count: $0) })
        XCTAssertEqual(refused.strings, 0)
        XCTAssertNotNil(refused.failure)
        XCTAssertEqual(refused.text, malformed)
    }

    func testDefaultCompilerStringSectionIsSupportedButCustomSectionsAreNot() {
        let ordinary = bytes.replacingOccurrences(of: ", section \"__TEXT,__cstring\"", with: ", align 1")
        let report = StringObfuscation.rewriteLLVMIR(in: ordinary)
        XCTAssertNil(report.failure)
        XCTAssertEqual(report.strings, 1)
        XCTAssertTrue(report.text.contains("@__apelin_string_0 = private global"))
        let custom = bytes.replacingOccurrences(of: "__TEXT,__cstring", with: "__DATA,__custom")
        let untouched = StringObfuscation.rewriteLLVMIR(in: custom)
        XCTAssertNil(untouched.failure)
        XCTAssertEqual(untouched.strings, 0)
        XCTAssertEqual(untouched.text, custom)
    }

    func testEntryCommentsAndMemoryAttributeNamedGlobalsRemainValid() {
        let input = bytes.replacingOccurrences(of: "entry:\n", with: "\n; 入口注释\nentry:\n")
            + "\n@readonly = internal global i32 0\nattributes #0 = { readonly nosync }\n"
        let report = StringObfuscation.rewriteLLVMIR(in: input, randomBytes: { Array(repeating: 0x31, count: $0) })
        XCTAssertNil(report.failure)
        XCTAssertEqual(report.strings, 1)
        XCTAssertTrue(report.text.contains("; 入口注释\nentry:\n  call void"))
        XCTAssertTrue(report.text.contains("@readonly = internal global i32 0"))
        XCTAssertFalse(report.text.contains("{ readonly nosync }"))
    }

    func testGlobalInitializerReferencesAndNakedFunctionsFailSafely() {
        let exported = bytes + "\n@exportedPointer = global ptr @.str\n"
        let untouched = StringObfuscation.rewriteLLVMIR(in: exported)
        XCTAssertNil(untouched.failure)
        XCTAssertEqual(untouched.strings, 0)
        XCTAssertEqual(untouched.text, exported)

        let naked = bytes.replacingOccurrences(of: "@read() {", with: "@read() naked {")
        let refused = StringObfuscation.rewriteLLVMIR(in: naked)
        XCTAssertNotNil(refused.failure)
        XCTAssertEqual(refused.strings, 0)
        XCTAssertEqual(refused.text, naked)

        let withAssembly = bytes + "\nmodule asm \".text\"\n"
        let assemblyRefused = StringObfuscation.rewriteLLVMIR(in: withAssembly)
        XCTAssertNotNil(assemblyRefused.failure)
        XCTAssertEqual(assemblyRefused.text, withAssembly)
    }

    func testLogFormatsReferencedThroughSSAStayUntouched() {
        let logging = bytes.replacingOccurrences(
            of: "ret ptr %p", with: "call void @_os_log_impl(ptr %p)\n  ret ptr %p"
        )
        let report = StringObfuscation.rewriteLLVMIR(in: logging)
        XCTAssertNil(report.failure)
        XCTAssertEqual(report.strings, 0)
        XCTAssertEqual(report.text, logging)
    }

    func testExistingGlobalConstructorIsPreservedWithoutSynthesizingOne() {
        let constructor = "@llvm.global_ctors = appending global [1 x { i32, ptr, ptr }] zeroinitializer"
        let withConstructor = bytes + "\n" + constructor + "\n"
        let report = StringObfuscation.rewriteLLVMIR(in: withConstructor, randomBytes: { Array(repeating: 0x5A, count: $0) })
        XCTAssertNil(report.failure)
        XCTAssertEqual(report.strings, 1)
        XCTAssertTrue(report.text.contains(constructor))

        let withoutConstructor = StringObfuscation.rewriteLLVMIR(in: bytes, randomBytes: { Array(repeating: 0x5A, count: $0) })
        XCTAssertFalse(withoutConstructor.text.contains("@llvm.global_ctors"))
    }
}
