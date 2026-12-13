import ApelinCore
import ObjectiveC.runtime
import UIKit

/// 可还原的方法hook；每个类与选择器仅允许一个拥有者，before/after保留原调用。
@MainActor
final class PluginNativeSwizzle {
    static let shared = PluginNativeSwizzle()
    var onFire: ((String, String, NSObject?, [JSONValue]) -> Void)?

    struct Entry {
        let pluginID: String
        let hookID: String
        let cls: AnyClass
        let selector: Selector
        let previousIMP: IMP
        let mode: String
    }
    private var entries: [Entry] = []
    private var activeKeys: [String: String] = [:]
    @objc dynamic var pluginIDs: Set<String> { Set(entries.map(\.pluginID)) }
    private init() {}

    @objc private dynamic func key(_ cls: AnyClass, _ selector: Selector) -> String {
        "\(NSStringFromClass(cls))#\(NSStringFromSelector(selector))"
    }

    @objc dynamic func hook(pluginID: String, hookID: String, className: String, selectorName: String,
                            mode: String, signature: String, isClassMethod: Bool = false) -> String? {
        guard let base = Self.resolveClass(className) else { return "无法找到原生类 \(className)" }
        let cls: AnyClass
        if isClassMethod {
            guard let meta = object_getClass(base) else { return "无法找到类 \(className) 的元类" }
            cls = meta
        } else { cls = base }
        let selector = NSSelectorFromString(selectorName)
        guard let method = class_getInstanceMethod(cls, selector) else { return "无法找到方法 \(selectorName)" }
        let resolved = signature.isEmpty ? (Self.inferSignature(method) ?? "") : signature
        guard ["before", "after", "replace"].contains(mode) else { return "不支持的hook模式 \(mode)" }
        guard Self.matches(method, signature: resolved) else { return "方法与请求的签名 \(resolved) 不匹配" }
        guard !entries.contains(where: { $0.pluginID == pluginID && $0.hookID == hookID }) else { return "hook标识已被使用" }
        let pair = key(cls, selector)
        guard activeKeys[pair] == nil else { return "该方法已被其他插件hook" }
        let previous = method_getImplementation(method)
        let fire: (AnyObject?, [JSONValue]) -> Void = { [weak self] target, args in
            self?.onFire?(pluginID, hookID, target as? NSObject, args)
        }
        // block IMP不包含_cmd，原IMP则必须收到真正的selector。
        let replacement: IMP
        switch resolved {
        case "v":
            replacement = imp_implementationWithBlock({ (object: AnyObject) in
                if mode == "before" { fire(object, []) }
                if mode != "replace" { unsafeBitCast(previous, to: (@convention(c) (AnyObject, Selector) -> Void).self)(object, selector) }
                if mode != "before" { fire(object, []) }
            } as @convention(block) (AnyObject) -> Void)
        case "o":
            replacement = imp_implementationWithBlock({ (object: AnyObject) -> AnyObject? in
                if mode == "before" { fire(object, []) }
                let result = mode == "replace" ? nil : unsafeBitCast(previous, to: (@convention(c) (AnyObject, Selector) -> AnyObject?).self)(object, selector)
                if mode != "before" { fire(object, []) }
                return result
            } as @convention(block) (AnyObject) -> AnyObject?)
        case "vo":
            replacement = imp_implementationWithBlock({ (object: AnyObject, arg: AnyObject?) in
                if mode == "before" { fire(object, [PluginNativeValues.encode(arg)]) }
                if mode != "replace" { unsafeBitCast(previous, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void).self)(object, selector, arg) }
                if mode != "before" { fire(object, [PluginNativeValues.encode(arg)]) }
            } as @convention(block) (AnyObject, AnyObject?) -> Void)
        case "vB":
            replacement = imp_implementationWithBlock({ (object: AnyObject, flag: ObjCBool) in
                if mode == "before" { fire(object, [.bool(flag.boolValue)]) }
                if mode != "replace" { unsafeBitCast(previous, to: (@convention(c) (AnyObject, Selector, ObjCBool) -> Void).self)(object, selector, flag) }
                if mode != "before" { fire(object, [.bool(flag.boolValue)]) }
            } as @convention(block) (AnyObject, ObjCBool) -> Void)
        case "voB":
            replacement = imp_implementationWithBlock({ (object: AnyObject, arg: AnyObject?, flag: ObjCBool) in
                if mode == "before" { fire(object, [PluginNativeValues.encode(arg), .bool(flag.boolValue)]) }
                if mode != "replace" { unsafeBitCast(previous, to: (@convention(c) (AnyObject, Selector, AnyObject?, ObjCBool) -> Void).self)(object, selector, arg, flag) }
                if mode != "before" { fire(object, [PluginNativeValues.encode(arg), .bool(flag.boolValue)]) }
            } as @convention(block) (AnyObject, AnyObject?, ObjCBool) -> Void)
        case "voo":
            replacement = imp_implementationWithBlock({ (object: AnyObject, first: AnyObject?, second: AnyObject?) in
                if mode == "before" { fire(object, [PluginNativeValues.encode(first), PluginNativeValues.encode(second)]) }
                if mode != "replace" { unsafeBitCast(previous, to: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void).self)(object, selector, first, second) }
                if mode != "before" { fire(object, [PluginNativeValues.encode(first), PluginNativeValues.encode(second)]) }
            } as @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void)
        case "oo":
            replacement = imp_implementationWithBlock({ (object: AnyObject, arg: AnyObject?) -> AnyObject? in
                if mode == "before" { fire(object, [PluginNativeValues.encode(arg)]) }
                let result = mode == "replace" ? nil : unsafeBitCast(previous, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> AnyObject?).self)(object, selector, arg)
                if mode != "before" { fire(object, [PluginNativeValues.encode(arg)]) }
                return result
            } as @convention(block) (AnyObject, AnyObject?) -> AnyObject?)
        default: return "不支持的签名 \(resolved)，支持 v、o、vo、vB、voB、voo、oo"
        }
        // 继承方法只添加本类覆盖，失败时拒绝，绝不改写父类或兄弟类的共享Method。
        if let superclass = class_getSuperclass(cls), class_getInstanceMethod(superclass, selector) == method {
            guard class_addMethod(cls, selector, replacement, method_getTypeEncoding(method)) else {
                imp_removeBlock(replacement)
                return "无法为继承方法建立独立覆盖"
            }
        } else { method_setImplementation(method, replacement) }
        entries.append(Entry(pluginID: pluginID, hookID: hookID, cls: cls, selector: selector, previousIMP: previous, mode: mode))
        activeKeys[pair] = hookID
        return nil
    }

    @objc private static dynamic func resolveClass(_ name: String) -> AnyClass? {
        if let direct = NSClassFromString(name) { return direct }
        if !name.contains("."), let module = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String,
           let cls = NSClassFromString("\(module.replacingOccurrences(of: " ", with: "_")).\(name)") { return cls }
        if !name.contains("."), let cls = NSClassFromString("Apelin.\(name)") { return cls }
        return nil
    }
    private static func encoding(_ value: UnsafeMutablePointer<CChar>?) -> String {
        guard let value else { return "" }
        defer { free(value) }
        return String(cString: value)
    }
    @objc private static dynamic func isObjectType(_ type: String) -> Bool { type == "@" || type.hasPrefix("@\"") || type == "#" }
    @objc private static dynamic func isBoolType(_ type: String) -> Bool { type == "B" || type == "c" }
    private static func inferSignature(_ method: Method) -> String? {
        let result = encoding(method_copyReturnType(method))
        switch method_getNumberOfArguments(method) {
        case 2:
            if result == "v" { return "v" }
            if isObjectType(result) { return "o" }
        case 3:
            let arg = encoding(method_copyArgumentType(method, 2))
            if result == "v", isObjectType(arg) { return "vo" }
            if result == "v", isBoolType(arg) { return "vB" }
            if isObjectType(result), isObjectType(arg) { return "oo" }
        case 4:
            let first = encoding(method_copyArgumentType(method, 2)), second = encoding(method_copyArgumentType(method, 3))
            if result == "v", isObjectType(first), isBoolType(second) { return "voB" }
            if result == "v", isObjectType(first), isObjectType(second) { return "voo" }
        default: break
        }
        return nil
    }
    private static func matches(_ method: Method, signature: String) -> Bool {
        inferSignature(method) == signature
    }
    @objc dynamic func unhook(pluginID: String, hookID: String) -> Bool {
        guard let index = entries.firstIndex(where: { $0.pluginID == pluginID && $0.hookID == hookID }) else { return false }
        restore(at: index)
        return true
    }
    @objc dynamic func restore(pluginID: String) {
        for index in entries.indices.reversed() where entries[index].pluginID == pluginID { restore(at: index) }
    }
    @objc dynamic func restoreAll() {
        for index in entries.indices.reversed() { restore(at: index) }
    }
    @objc private dynamic func restore(at index: Int) {
        let entry = entries[index]
        if let method = class_getInstanceMethod(entry.cls, entry.selector) { method_setImplementation(method, entry.previousIMP) }
        activeKeys[key(entry.cls, entry.selector)] = nil
        entries.remove(at: index)
    }
}
