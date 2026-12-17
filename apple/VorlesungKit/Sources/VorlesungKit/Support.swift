import Foundation

/// Sample rate of all audio inside the app (what Whisper expects).
public let sampleRate = 16000

/// JSON object as exchanged with the web UI.
public typealias JSONObject = [String: Any]

// MARK: - Errors

public enum VorlesungError: Error, LocalizedError, Equatable {
    /// Something the user tried isn't possible right now (HTTP 409 for the UI).
    case conflict(String)
    case notFound
    case badRequest(String)

    public var errorDescription: String? {
        switch self {
        case .conflict(let message), .badRequest(let message): return message
        case .notFound: return "not found"
        }
    }
}

// MARK: - JSON helpers

public enum JSON {
    public static func data(_ value: Any, pretty: Bool = false) -> Data {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        if pretty { options.insert(.prettyPrinted) }
        return (try? JSONSerialization.data(withJSONObject: sanitize(value), options: options)) ?? Data("null".utf8)
    }

    public static func string(_ value: Any) -> String {
        String(decoding: data(value), as: UTF8.self)
    }

    public static func object(_ data: Data) -> JSONObject? {
        (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? JSONObject
    }

    public static func any(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    /// Non-finite numbers are not valid JSON.
    private static func sanitize(_ value: Any) -> Any {
        switch value {
        case let d as Double: return d.isFinite ? d : 0.0
        case let f as Float: return f.isFinite ? Double(f) : 0.0
        case let dict as [String: Any]: return dict.mapValues(sanitize)
        case let array as [Any]: return array.map(sanitize)
        default: return value
        }
    }
}

/// Lenient conversions, like Python's int()/float()/str() on JSON values.
enum Value {
    static func int(_ v: Any?) -> Int? {
        switch v {
        case let b as Bool: return b ? 1 : 0
        case let i as Int: return i
        case let d as Double: return d.isFinite ? Int(d) : nil
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func double(_ v: Any?) -> Double? {
        switch v {
        case let d as Double: return d
        case let i as Int: return Double(i)
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    static func string(_ v: Any?) -> String {
        switch v {
        case nil, is NSNull: return ""
        case let s as String: return s
        case let i as Int: return String(i)
        case let d as Double: return String(d)
        default: return "\(v!)"
        }
    }

    static func bool(_ v: Any?) -> Bool {
        switch v {
        case nil, is NSNull: return false
        case let b as Bool: return b
        case let i as Int: return i != 0
        case let n as NSNumber: return n.boolValue
        case let s as String: return !s.isEmpty
        case let a as [Any]: return !a.isEmpty
        default: return true
        }
    }
}

// MARK: - Text helpers

extension String {
    /// Python's `" ".join(s.split())`.
    var normalizedWhitespace: String {
        split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Thin wrapper around NSRegularExpression with Python-like helpers.
/// Positions are UTF-16 offsets (NSString indices).
final class Regex {
    let re: NSRegularExpression

    init(_ pattern: String, caseInsensitive: Bool = false) {
        var options: NSRegularExpression.Options = []
        if caseInsensitive { options.insert(.caseInsensitive) }
        re = try! NSRegularExpression(pattern: pattern, options: options)
    }

    /// Like Python's `pattern.match(text, pos)`: anchored at `pos`, lookbehind
    /// can see the text before it.
    func match(_ text: NSString, at pos: Int) -> NSTextCheckingResult? {
        guard pos <= text.length else { return nil }
        return re.firstMatch(in: text as String, options: [.anchored, .withTransparentBounds],
                             range: NSRange(location: pos, length: text.length - pos))
    }

    func firstMatch(_ text: String) -> NSTextCheckingResult? {
        re.firstMatch(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length))
    }

    func matches(_ text: NSString) -> [NSTextCheckingResult] {
        re.matches(in: text as String, options: [], range: NSRange(location: 0, length: text.length))
    }

    func fullMatch(_ text: String) -> Bool {
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, options: [.anchored], range: NSRange(location: 0, length: ns.length)) else {
            return false
        }
        return m.range.location == 0 && m.range.length == ns.length
    }

    /// Replace every match with the string returned by `transform`.
    func replace(_ text: String, _ transform: (NSTextCheckingResult, NSString) -> String) -> String {
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += transform(m, ns)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    static func escape(_ s: String) -> String { NSRegularExpression.escapedPattern(for: s) }
}

extension NSTextCheckingResult {
    /// Group text or nil if the group didn't participate.
    func group(_ i: Int, in text: NSString) -> String? {
        let r = range(at: i)
        return r.location == NSNotFound ? nil : text.substring(with: r)
    }

    var end: Int { range.location + range.length }
}

// MARK: - Dates

enum Dates {
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = format
        return f
    }

    /// Python's `datetime.now().isoformat(timespec="seconds")`.
    static func isoNow() -> String { formatter("yyyy-MM-dd'T'HH:mm:ss").string(from: Date()) }

    static func format(_ date: Date, _ format: String) -> String { formatter(format).string(from: date) }

    /// Parses "2026-11-10T10:15:00" (also with a space, fractions, or date only).
    static func parseISO(_ s: String) -> Date? {
        let rx = Regex(#"^(\d{4}-\d{2}-\d{2})(?:[T ](\d{2}:\d{2}(?::\d{2})?))?"#)
        guard let m = rx.firstMatch(s) else { return nil }
        let ns = s as NSString
        let day = m.group(1, in: ns)!
        var time = m.group(2, in: ns) ?? "00:00:00"
        if time.count == 5 { time += ":00" }
        return formatter("yyyy-MM-dd HH:mm:ss").date(from: "\(day) \(time)")
    }
}

// MARK: - Threading helpers

/// Like Python's `threading.Event`.
public final class Flag {
    private let cond = NSCondition()
    private var value = false

    public init(_ initial: Bool = false) { value = initial }

    public var isSet: Bool {
        cond.lock(); defer { cond.unlock() }
        return value
    }

    public func set() {
        cond.lock(); value = true; cond.broadcast(); cond.unlock()
    }

    public func clear() {
        cond.lock(); value = false; cond.unlock()
    }

    /// Waits until set; returns the flag's value (false on timeout).
    @discardableResult
    public func wait(_ timeout: Double? = nil) -> Bool {
        cond.lock(); defer { cond.unlock() }
        if let timeout {
            let deadline = Date(timeIntervalSinceNow: timeout)
            while !value { if !cond.wait(until: deadline) { break } }
        } else {
            while !value { cond.wait() }
        }
        return value
    }
}

/// Thread-safe FIFO queue (like Python's `queue.Queue`). After `close()`,
/// `get()` drains what's left and then returns nil.
public final class BlockingQueue<T> {
    private let cond = NSCondition()
    private var items: [T] = []
    private var head = 0
    private var closed = false

    public init() {}

    public func put(_ item: T) {
        cond.lock(); items.append(item); cond.signal(); cond.unlock()
    }

    public func close() {
        cond.lock(); closed = true; cond.broadcast(); cond.unlock()
    }

    public var count: Int {
        cond.lock(); defer { cond.unlock() }
        return items.count - head
    }

    /// Next item; waits up to `timeout` seconds (forever if nil). nil on timeout or when closed and empty.
    public func get(timeout: Double? = nil) -> T? {
        cond.lock(); defer { cond.unlock() }
        let deadline = timeout.map { Date(timeIntervalSinceNow: $0) }
        while head >= items.count {
            if closed { return nil }
            if let deadline {
                if !cond.wait(until: deadline) && head >= items.count { return nil }
            } else {
                cond.wait()
            }
        }
        let item = items[head]
        head += 1
        if head > 256 && head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
        return item
    }
}

/// Starts a named background thread.
@discardableResult
func spawn(_ name: String, _ body: @escaping () -> Void) -> Thread {
    let t = Thread(block: body)
    t.name = name
    t.start()
    return t
}

/// A thread whose end can be awaited (like `threading.Thread.join`).
final class Job {
    private let done = Flag()
    let thread: Thread

    init(_ name: String, _ body: @escaping () -> Void) {
        let done = self.done
        thread = Thread { body(); done.set() }
        thread.name = name
    }

    func start() { thread.start() }
    var isAlive: Bool { !done.isSet }
    @discardableResult func join(_ timeout: Double? = nil) -> Bool { done.wait(timeout) }
}

// MARK: - Files

extension FileManager {
    func isDirectory(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    func isFile(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return fileExists(atPath: url.path, isDirectory: &dir) && !dir.boolValue
    }

    func exists(_ url: URL) -> Bool { fileExists(atPath: url.path) }

    func fileSize(_ url: URL) -> Int {
        ((try? attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }
}

/// Write via a temporary file and rename (no half-written files after a crash).
func atomicWrite(_ url: URL, _ text: String) throws {
    try atomicWrite(url, Data(text.utf8))
}

func atomicWrite(_ url: URL, _ data: Data) throws {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".tmp")
    try data.write(to: tmp)
    // rename(2) replaces the target atomically.
    if rename(tmp.path, url.path) != 0 {
        let code = errno
        try? FileManager.default.removeItem(at: tmp)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                      userInfo: [NSLocalizedDescriptionKey: "Datei konnte nicht gespeichert werden: \(url.lastPathComponent)"])
    }
}

func readText(_ url: URL) throws -> String {
    String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

func readJSONObject(_ url: URL) -> JSONObject? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return JSON.object(data)
}

func writeJSON(_ url: URL, _ value: Any) throws {
    try atomicWrite(url, JSON.data(value, pretty: true))
}
