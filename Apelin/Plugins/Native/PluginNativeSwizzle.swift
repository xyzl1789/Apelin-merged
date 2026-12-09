import ApelinCore
import ObjectiveC.runtime
import UIKit

/// Restorable method-swizzle registry for plugin hooks. One active hook per
/// (class, selector); a second hook on the same pair is refused until the first
/// is restored, so rollback is always a single `method_setImplementation` back
/// to the saved IMP. before/after call the original; replace suppresses it and
/// only fires the event (JS cannot return a value synchronously).
@MainActor
final class PluginNativeSwizzle {
    static let shared = PluginNativeSwizzle()

    /// Set by the executor: (pluginID, hookID, argument descriptors).
    var onFire: ((String, String, [JSONValue]) -> Void)?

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

    private func key(_ cls: AnyClass, _ selector: Selector) -> String {
        "\(NSStringFromClass(cls))#\(NSStringFromSelector(selector))"
    }

    @objc dynamic func hook(pluginID: String, hookID: String, className: String, selectorName: String, mode: String, signature: String) -> String? {
        guard let cls = NSClassFromString(className) else { return "Unknown class \(className)" }
        let selector = NSSelectorFromString(selectorName)
        guard let method = class_getInstanceMethod(cls, selector) else { return "Unknown method \(selectorName)" }
        // class_getInstanceMethod searches superclasses. Replacing the shared
        // Method would also modify the superclass and sibling subclasses.
        if let superclass = class_getSuperclass(cls), class_getInstanceMethod(superclass, selector) == method {
            return "Inherited method must be hooked on its declaring class"
        }
        guard ["before", "after", "replace"].contains(mode) else { return "Unsupported hook mode \(mode)" }
        guard Self.matches(method, signature: signature) else {
            return "Method does not match requested signature \(signature)"
        }
        guard !entries.contains(where: { $0.pluginID == pluginID && $0.hookID == hookID }) else {
            return "Hook ID is already in use"
        }
        let pairKey = key(cls, selector)
        if activeKeys[pairKey] != nil { return "Already hooked by another plugin" }
        let previousIMP = method_getImplementation(method)
        let fire: ([JSONValue]) -> Void = { [weak self] args in
            self?.onFire?(pluginID, hookID, args)
        }
        // A block IMP receives self and the method's explicit arguments, never _cmd.
        // The saved IMP, in contrast, needs the actual selector as its second argument.
        let newIMP: IMP
        switch signature {
        case "v":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject) in
                if mode == "before" { fire([]) }
                if mode != "replace" {
                    unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> Void).self)(obj, selector)
                }
                if mode != "before" { fire([]) }
            } as @convention(block) (AnyObject) -> Void)
        case "o":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject) -> AnyObject? in
                if mode == "before" { fire([]) }
                let result = mode == "replace" ? nil : unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> AnyObject?).self)(obj, selector)
                if mode != "before" { fire([]) }
                return result
            } as @convention(block) (AnyObject) -> AnyObject?)
        case "vo":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, arg: AnyObject?) in
                if mode == "before" { fire([PluginNativeValues.encode(arg)]) }
                if mode != "replace" {
                    unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void).self)(obj, selector, arg)
                }
                if mode != "before" { fire([PluginNativeValues.encode(arg)]) }
            } as @convention(block) (AnyObject, AnyObject?) -> Void)
        default:
            return "Unsupported signature \(signature); use v, o or vo"
        }
        method_setImplementation(method, newIMP)
        entries.append(Entry(pluginID: pluginID, hookID: hookID, cls: cls, selector: selector, previousIMP: previousIMP, mode: mode))
        activeKeys[pairKey] = hookID
        return nil
    }

    private static func matches(_ method: Method, signature: String) -> Bool {
        func encoding(_ value: UnsafeMutablePointer<CChar>?) -> String {
            guard let value else { return "" }
            defer { free(value) }
            return String(cString: value)
        }
        func isObject(_ type: String) -> Bool { type == "@" || type.hasPrefix("@\"") }
        let result = encoding(method_copyReturnType(method))
        let argc = method_getNumberOfArguments(method)
        switch signature {
        case "v": return argc == 2 && result == "v"
        case "o": return argc == 2 && isObject(result)
        case "vo": return argc == 3 && result == "v" && isObject(encoding(method_copyArgumentType(method, 2)))
        default: return false
        }
    }

    @objc dynamic func unhook(pluginID: String, hookID: String) -> Bool {
        guard let index = entries.firstIndex(where: { $0.pluginID == pluginID && $0.hookID == hookID }) else { return false }
        restore(at: index)
        return true
    }

    @objc dynamic func restore(pluginID: String) {
        for index in entries.indices.reversed() where entries[index].pluginID == pluginID {
            restore(at: index)
        }
    }

    @objc dynamic func restoreAll() {
        for index in entries.indices.reversed() { restore(at: index) }
    }

    private func restore(at index: Int) {
        let entry = entries[index]
        if let method = class_getInstanceMethod(entry.cls, entry.selector) {
            method_setImplementation(method, entry.previousIMP)
        }
        activeKeys[key(entry.cls, entry.selector)] = nil
        entries.remove(at: index)
    }
}