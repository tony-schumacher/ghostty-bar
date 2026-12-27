// Apple Events to one Ghostty process, addressed by pid. AppleScript's `tell application id` reaches only
// one instance when several run (e.g. after `open -n`); a pid target reaches each of them.
// Codes come from Ghostty.app/Contents/Resources/Ghostty.sdef.
import AppKit

func fourCC(_ s: String) -> FourCharCode {
    s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
}

/// An object specifier, built like AppleScript builds it (`id of every tab of window id "…"`).
indirect enum AESpec {
    case app
    case every(String, of: AESpec)                 // every <class>
    case byID(String, String, of: AESpec)          // <class> id "…"
    case prop(String, of: AESpec)                  // <property> of …

    static func window(_ id: String) -> AESpec { .byID("Gwnd", id, of: .app) }
    static func tab(_ id: String, inWindow wid: String) -> AESpec { .byID("Gtab", id, of: .window(wid)) }

    var descriptor: NSAppleEventDescriptor {
        switch self {
        case .app:
            return .null()
        case let .every(cls, of):
            var all = fourCC("all ")  // kAEAll, in host byte order
            let seld = NSAppleEventDescriptor(descriptorType: fourCC("abso"), bytes: &all, length: 4)!
            return Self.object(want: cls, form: "indx", seld: seld, from: of.descriptor)
        case let .byID(cls, id, of):
            return Self.object(want: cls, form: "ID  ", seld: NSAppleEventDescriptor(string: id), from: of.descriptor)
        case let .prop(code, of):
            return Self.object(want: "prop", form: "prop", seld: NSAppleEventDescriptor(typeCode: fourCC(code)),
                               from: of.descriptor)
        }
    }

    private static func object(want: String, form: String, seld: NSAppleEventDescriptor,
                               from: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let r = NSAppleEventDescriptor.record()
        r.setDescriptor(NSAppleEventDescriptor(typeCode: fourCC(want)), forKeyword: fourCC("want"))
        r.setDescriptor(NSAppleEventDescriptor(enumCode: fourCC(form)), forKeyword: fourCC("form"))
        r.setDescriptor(seld, forKeyword: fourCC("seld"))
        r.setDescriptor(from, forKeyword: fourCC("from"))
        return r.coerce(toDescriptorType: fourCC("obj ")) ?? r
    }
}

struct AEError: Error, CustomStringConvertible {
    let code: Int
    var description: String { "Apple Event error \(code)" }
}

/// Synchronous Apple Events to one Ghostty process (call off the main thread). 3 s timeout each.
struct GhosttyEvents {
    let pid: pid_t

    /// `get <spec>`. Throws on a send failure or an error reply (errn).
    func get(_ spec: AESpec) throws -> NSAppleEventDescriptor {
        try send("coregetd", spec)
    }

    /// A command whose direct object is `spec` (or none). Errors are ignored, like a fire-and-forget script.
    func command(_ code: String, _ spec: AESpec?) {
        _ = try? send(code, spec)
    }

    /// A command with named parameters (keyword → value). Throws on a send failure or an error reply.
    func call(_ code: String, params: [String: NSAppleEventDescriptor] = [:]) throws -> NSAppleEventDescriptor {
        try send(code, nil, params: params)
    }

    private func send(_ code: String, _ spec: AESpec?,
                      params: [String: NSAppleEventDescriptor] = [:]) throws -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: fourCC(String(code.prefix(4))), eventID: fourCC(String(code.suffix(4))),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let spec { event.setParam(spec.descriptor, forKeyword: keyDirectObject) }
        for (k, v) in params { event.setParam(v, forKeyword: fourCC(k)) }
        let reply = try event.sendEvent(options: [.waitForReply], timeout: 3)
        if let errn = reply.paramDescriptor(forKeyword: keyErrorNumber), errn.int32Value != 0 {
            throw AEError(code: Int(errn.int32Value))
        }
        return reply.paramDescriptor(forKeyword: keyDirectObject) ?? .null()
    }
}

extension NSAppleEventDescriptor {
    /// The items of a list reply; a single value counts as a one-item list.
    private var items: [NSAppleEventDescriptor] {
        guard descriptorType == typeAEList else { return descriptorType == typeNull ? [] : [self] }
        return numberOfItems > 0 ? (1...numberOfItems).compactMap { atIndex($0) } : []
    }

    /// Text items; `missing value` and non-text become "".
    var strings: [String] { items.map { $0.stringValue ?? "" } }
    var ints: [Int32] { items.map { $0.int32Value } }
    var bools: [Bool] { items.map { $0.booleanValue } }
}
