import CommonCrypto
import CryptoKit
import Foundation
import Network

/// The Wi-Fi bulb (a Nedis / Tuya "dj" bulb in the Smart Life app), switched on the local network with Tuya's
/// protocol 3.3: frames 0x000055AA … 0x0000AA55 over TCP 6668, JSON encrypted with AES-128-ECB and the bulb's
/// local key, CRC32 checked. The id and local key come from ~/.config/home-lamp/devices.json, written once by
/// ~/Projects/home-lamp/login.py (Smart Life login). The bulb's address is the last one seen, else found from its
/// broadcast on UDP 6667 (encrypted with Tuya's public discovery key).
final class TuyaLamp: @unchecked Sendable {
    struct Config { let id: String, key: Data, name: String }
    enum LampError: Error, CustomStringConvertible {
        case notFound, noReply, bad(String)
        var description: String {
            switch self {
            case .notFound: "not found on the network"
            case .noReply: "no reply"
            case .bad(let s): s
            }
        }
    }

    static let configFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/home-lamp/devices.json")
    static let dpSwitch = "20"  // switch_led (21 work_mode, 22 brightness 10-1000, 23 colour temperature 0-1000)

    let config: Config
    private var ip: String? = UserDefaults.standard.string(forKey: "lampIP")
    private var seq: UInt32 = 1
    private let queue = DispatchQueue(label: "lamp")

    init?() {
        guard let d = try? Data(contentsOf: Self.configFile),
              let list = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]],
              let dev = list.first(where: { ($0["category"] as? String) == "dj" }) ?? list.first,
              let id = dev["id"] as? String, let key = dev["local_key"] as? String, key.utf8.count == 16
        else { return nil }
        config = Config(id: id, key: Data(key.utf8), name: dev["name"] as? String ?? "Lamp")
    }

    /// Reads (on == nil) or sets the switch; calls back with the bulb's switch state, off the main thread.
    func run(_ on: Bool?, done: @escaping @Sendable (Result<Bool, LampError>) -> Void) {
        queue.async { [self] in
            var result = attempt(on)
            if case .failure = result {  // address changed (DHCP) or a hiccup: find it again, once
                if let found = Self.discover(id: config.id, seconds: 7) {
                    ip = found
                    UserDefaults.standard.set(found, forKey: "lampIP")
                    result = attempt(on)
                } else if case .failure(.noReply) = result {
                    result = .failure(.notFound)
                }
            }
            done(result)
        }
    }

    private func attempt(_ on: Bool?) -> Result<Bool, LampError> {
        guard let ip else { return .failure(.notFound) }
        let t = String(Int(Date().timeIntervalSince1970))
        var frames: [Data] = []
        if let on {  // CONTROL (7): "3.3" + 12 zero bytes + encrypted JSON
            let body = json(["devId": config.id, "uid": config.id, "t": t, "dps": [Self.dpSwitch: on]])
            frames.append(frame(cmd: 7, payload: Data("3.3".utf8) + Data(count: 12) + aes(body, encrypt: true)))
        }
        // DP_QUERY (10): encrypted JSON only; its reply carries the state
        let query = json(["gwId": config.id, "devId": config.id, "uid": config.id, "t": t])
        frames.append(frame(cmd: 10, payload: aes(query, encrypt: true)))
        guard let replies = Self.exchange(host: ip, frames: frames, wantCmd: 10, timeout: 4) else {
            return .failure(.noReply)
        }
        for (cmd, data) in replies where cmd == 10 || cmd == 8 {
            if let dps = decodeDPS(data), let state = dps[Self.dpSwitch] as? Bool { return .success(state) }
        }
        return .failure(.bad("unexpected reply"))
    }

    // MARK: frames

    private func json(_ o: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
    }

    private func frame(cmd: UInt32, payload: Data) -> Data {
        var f = Data()
        func be(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { f.append(contentsOf: $0) } }
        be(0x0000_55AA); be(seq); be(cmd); be(UInt32(payload.count + 8))
        seq &+= 1
        f.append(payload)
        be(CRC32.of(f)); be(0x0000_AA55)
        return f
    }

    /// The reply's payload (after the 4-byte return code): maybe "3.3" + 12 header bytes, then AES data.
    private func decodeDPS(_ data: Data) -> [String: Any]? {
        var d = data
        if d.starts(with: Data("3.3".utf8)) { d = d.dropFirst(15) }
        guard !d.isEmpty, d.count % 16 == 0, let plain = aes(Data(d), encrypt: false),
              let o = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else { return nil }
        return o["dps"] as? [String: Any]
    }

    private func aes(_ data: Data, encrypt: Bool) -> Data! { Self.aes(data, key: config.key, encrypt: encrypt) }

    static func aes(_ data: Data, key: Data, encrypt: Bool) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding), k.baseAddress, key.count, nil,
                            i.baseAddress, data.count, o.baseAddress, outCount, &moved)
                }
            }
        }
        return status == kCCSuccess ? out.prefix(moved) : nil
    }

    // MARK: network

    /// Sends the frames over one TCP connection and collects (cmd, payload) replies until one with `wantCmd`.
    private static func exchange(host: String, frames: [Data], wantCmd: UInt32, timeout: TimeInterval) -> [(UInt32, Data)]? {
        let conn = NWConnection(host: NWEndpoint.Host(host), port: 6668, using: .tcp)
        let q = DispatchQueue(label: "lamp.tcp")
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var ok = false
        conn.stateUpdateHandler = { s in
            switch s {
            case .ready: ok = true; ready.signal()
            case .failed, .cancelled: ready.signal()
            case .waiting: conn.cancel()
            default: break
            }
        }
        conn.start(queue: q)
        defer { conn.cancel() }
        guard ready.wait(timeout: .now() + timeout) == .success, ok else { return nil }

        let lock = NSLock()
        nonisolated(unsafe) var buffer = Data()
        let got = DispatchSemaphore(value: 0)
        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
                if let data { lock.lock(); buffer.append(data); lock.unlock(); got.signal() }
                if !done && error == nil { receive() } else { got.signal() }
            }
        }
        receive()
        for f in frames { conn.send(content: f, completion: .contentProcessed { _ in }) }

        var replies: [(UInt32, Data)] = []
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            _ = got.wait(timeout: .now() + deadline.timeIntervalSinceNow)
            lock.lock()
            while let (cmd, payload, used) = parse(buffer) { replies.append((cmd, payload)); buffer.removeFirst(used) }
            lock.unlock()
            if replies.contains(where: { $0.0 == wantCmd && !$0.1.isEmpty }) { return replies }
        }
        return replies.isEmpty ? nil : replies
    }

    /// One frame from the start of `b`: (cmd, payload after the return code, bytes used), or nil if incomplete.
    private static func parse(_ b: Data) -> (UInt32, Data, Int)? {
        let b = Data(b)
        guard b.count >= 16 else { return nil }
        func u32(_ at: Int) -> UInt32 { b[at..<at + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        guard u32(0) == 0x0000_55AA else { return (0, Data(), b.count) }  // out of sync: drop it
        let len = Int(u32(12)), total = 16 + len
        guard b.count >= total, len >= 12 else { return nil }
        let payload = b[20..<(total - 8)]
        return (u32(8), Data(payload), total)
    }

    /// Listens for the bulb's UDP 6667 broadcast and returns its IP.
    static func discover(id: String, seconds: TimeInterval) -> String? {
        let key = Data(Insecure.MD5.hash(data: Data("yGAdlopoPVldABfn".utf8)))
        let s = socket(AF_INET, SOCK_DGRAM, 0)
        guard s >= 0 else { return nil }
        defer { close(s) }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(6667).bigEndian
        addr.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: 2048)
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            let n = recv(s, &buf, buf.count, 0)
            guard n > 28 else { continue }
            let d = Data(buf[0..<n])
            guard let (_, payload, _) = parse(d), let plain = aes(payload, key: key, encrypt: false),
                  let o = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
                  (o["gwId"] as? String) == id, let ip = o["ip"] as? String else { continue }
            return ip
        }
        return nil
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        (0..<8).reduce(UInt32(i)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }
    static func of(_ d: Data) -> UInt32 {
        ~d.reduce(~UInt32(0)) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }
}
