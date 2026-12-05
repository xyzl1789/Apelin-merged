@testable import ApelinBuild
import Foundation
import XCTest

/// 直接执行生产扫描和映射器；需统一验收时在 Xcode 环境运行，不用 Python 仿制引擎冒充。
final class ObjCAutoRenameTests: XCTestCase {
    private func input(_ text: String, _ role: ObjCAutoRename.Role = .implementation, path: String = "Sources/Secret.m") -> ObjCAutoRename.Input {
        .init(path: path, data: Data(text.utf8), role: role)
    }
    private func map(_ text: String, extras: [ObjCAutoRename.Input] = [], excludes: [String] = []) throws -> ObjCAutoRename.Mapping {
        ObjCAutoRename.makeMap(try ObjCAutoRename.analyze([input(text)] + extras, excludes: excludes, hasSwift: false), nonce: "test")
    }
    private static let source = """
    #import "SecretManager.h"
    @implementation SecretManager
    - (void)handleInternalCommand:(id)value {}
    - (void)performAnotherSecret:(id)value withSecretArgument:(id)other {}
    @end
    """

    func testOnlyImplementedClassesAndAdoptedDefinedProtocolsAreCandidates() throws {
        let header = """
        @protocol ForwardOnly;
        @protocol SecondForward, ThirdForward;
        @protocol UnusedProtocol
        - (void)unusedProtocolMethod;
        @end
        @protocol SecretProtocol
        - (void)performProtocolAction;
        @end
        @interface PrivateAppleClass : NSObject
        - (void)privateAppleSelector;
        @end
        @interface SecretManager : NSObject <SecretProtocol>
        - (void)handleInternalCommand:(id)value;
        @end
        """
        let result = try map(Self.source, extras: [input(header, .header)])
        XCTAssertNotNil(result.classes["SecretManager"])
        XCTAssertNotNil(result.protocols["SecretProtocol"])
        XCTAssertNotNil(result.selectors["handleInternalCommand"])
        for name in ["ForwardOnly", "ForwardOnl", "SecondForward", "ThirdForward", "UnusedProtocol", "unusedProtocolMethod", "PrivateAppleClass", "privateAppleSelector"] {
            XCTAssertNil(result.all[name], name)
        }
    }

    func testCategoriesDoNotCreateFakeOwnedClassesOrPartialNames() throws {
        let result = try map("""
        @implementation PrivateAppleClass (Category)
        - (void)privateAppleSelector {}
        @end
        """ + Self.source)
        for name in ["PrivateAppleClass", "PrivateAppleClas", "privateAppleSelector"] { XCTAssertNil(result.all[name]) }
        XCTAssertNotNil(result.all["SecretManager"])
    }

    func testPropertiesAllAccessorsAndARCFamiliesAreKept() throws {
        let header = """
        @interface SecretManager : NSObject
        @property (nonatomic, getter=performCustomGetter, setter=performCustomSetter:) BOOL secretProperty;
        @property (copy) void (^performBlockProperty)(void);
        @end
        """
        let result = try map(Self.source + """
        @implementation SecondManager
        - (id)newSecretInstance { return nil; }
        - (id)copySecretInstance { return nil; }
        - (id)initWithSecretValue { return nil; }
        - (void)performCustomGetter {}
        - (void)performCustomSetter:(id)v {}
        - (void)performBlockProperty {}
        - (void)secretProperty {}
        @end
        """, extras: [input(header, .header)])
        for name in ["newSecretInstance", "copySecretInstance", "initWithSecretValue", "performCustomGetter", "performCustomSetter", "performBlockProperty", "secretProperty"] {
            XCTAssertNil(result.all[name], name)
        }
        XCTAssertNotNil(result.all["handleInternalCommand"])
    }

    func testRuntimeStringsProtectDecodedAndAdjacentNames() throws {
        let variants = [
            #"id a = @"Secret\115anager";"#,
            #"id a = @"Secret" /* 空白 */ "Manager";"#,
            #"id a = @"\u0053ecretManager";"#,
            #"id a = @"\x53" "ecretManager";"#,
            #"const char *a = R"tag(SecretManager @implementation FakeManager @end)tag";"#,
            #"const char *a = u8R"tag(SecretManager @implementation FakeManager @end)tag";"#,
        ]
        for variant in variants {
            let result = try map(Self.source + "\n" + variant)
            XCTAssertNil(result.all["SecretManager"], variant)
            XCTAssertNil(result.all["FakeManager"], variant)
        }
    }

    func testLiteralsCannotImpersonateScopeAndMethodDelimiters() throws {
        let text = """
        @implementation SecretManager
        - (void)handleInternalCommand:(id)value {
            id a = @"implementation";
            id b = @"end";
            id c = @"}";
            char d = '}';
            id e = @protocol(NSObject);
        }
        @end
        """
        let result = try map(text)
        XCTAssertNotNil(result.all["SecretManager"])
        XCTAssertNotNil(result.all["handleInternalCommand"])
    }

    func testMacrosAndEscapedLineCommentsNeverCreateFakeCandidates() throws {
        let text = "// 续行 \\\n@implementation FakeManager\n" + Self.source
        let result = try map(text)
        XCTAssertNil(result.all["FakeManager"])
        let defined = try map("#define import handleInternalCommand\n" + Self.source)
        XCTAssertNil(defined.all["handleInternalCommand"])
        let literal = try map("#define RUNTIME_NAME \"SecretManager\"\n" + Self.source)
        XCTAssertNil(literal.all["SecretManager"])
    }

    func testMultilineSelectorsExcludeEveryRequestedPart() throws {
        let result = try map(Self.source, excludes: ["performAnotherSecret:withSecretArgument:"])
        XCTAssertNil(result.all["performAnotherSecret"])
        XCTAssertNil(result.all["withSecretArgument"])
        XCTAssertNotNil(result.all["handleInternalCommand"])
    }

    func testMetadataNonObjCAndSwiftHeadersProtectNames() throws {
        for role: ObjCAutoRename.Role in [.metadata, .otherSource] {
            let result = try map(Self.source, extras: [input("SecretManager handleInternalCommand:", role)])
            XCTAssertNil(result.all["SecretManager"])
            XCTAssertNil(result.all["handleInternalCommand"])
        }
        let analysis = try ObjCAutoRename.analyze([input(Self.source), input("@interface SecretManager : NSObject\n- (void)handleInternalCommand:(id)v;\n@end", .header)], excludes: [], hasSwift: true)
        XCTAssertTrue(ObjCAutoRename.makeMap(analysis).all.isEmpty)
    }

    func testNameCollisionAndClassProtocolOverlapHaveOneMacroValue() throws {
        var analysis = try ObjCAutoRename.analyze([input(Self.source)], excludes: [], hasSwift: false)
        analysis.protocols.insert("SecretManager")
        analysis.occupied.insert("_xyzl_test_0")
        let result = ObjCAutoRename.makeMap(analysis, nonce: "test")
        XCTAssertEqual(result.classes["SecretManager"], result.protocols["SecretManager"])
        XCTAssertEqual(Set(result.all.values).count, result.all.count)
        XCTAssertFalse(result.all.values.contains("_xyzl_test_0"))
        XCTAssertEqual(result.header.components(separatedBy: "#define SecretManager ").count, 2)
        XCTAssertEqual(result.all, ObjCAutoRename.makeMap(analysis, nonce: "test").all)
        XCTAssertNotEqual(result.all, ObjCAutoRename.makeMap(analysis, nonce: "different").all)
    }

    func testCStringEscapesAndMacroStringificationAreConservative() throws {
        let c = input(#"const char *p = "Secret\115anager";"#, .otherSource, path: "Sources/Lookup.c")
        XCTAssertNil(try map(Self.source, extras: [c]).all["SecretManager"])
        let macro = try map("#define RUNTIME_NAME \"Secret\\115anager\"\n" + Self.source)
        XCTAssertNil(macro.all["SecretManager"])
        for definition in ["#define NAME(x) #x\n", "#define JOIN(a,b) a##b\n", "##\n",
                           "#include HEADER\n", "#include \"../Outside.h\"\n", "#include \"/tmp/Outside.h\"\n",
                           "#include \"Unscanned.xyz\"\n", "#include_next <Foundation/Foundation.h>\n"] {
            XCTAssertThrowsError(try map(definition + Self.source))
        }
    }

    func testUnknownOrTruncatedSyntaxFailsInsteadOfDroppingExclusions() {
        for text in ["/*", "@implementation SecretManager", "@end", "@interface (Secret)\n@end",
                     "#define A /* 跨行\n */\n" + Self.source, "const char *p = R\"bad(unclosed\";"] {
            XCTAssertThrowsError(try map(text), text)
        }
    }
}
