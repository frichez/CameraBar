import CLibUSB
import Foundation

/// Pinnacle Dazzle DVC100 capture (USB 2304:021a, Empia EM2820 bridge + Philips SAA7113 decoder) in user space
/// through libusb. Swift port of tools/dvc100.c; the register sequences follow the Linux em28xx and saa7115 drivers.
/// Delivers raw interlaced YUYV 4:2:2 frames, 720x576 PAL, 25 fps.
final class DazzleCapture {
    static let vid: UInt16 = 0x2304, pid: UInt16 = 0x021a
    static let width = 720, height = 576
    static var frameBytes: Int { width * height * 2 }

    private static let epVideo: UInt8 = 0x82
    private static let iface: Int32 = 0
    private static let saaAddr: UInt16 = 0x4a  // 8-bit I2C address
    private static let numXfers = 16, pktsPerXfer: Int32 = 64

    enum CaptureError: Error, CustomStringConvertible {
        case notFound, busy(String), setup(String)
        var description: String {
            switch self {
            case .notFound: return "Dazzle DVC100 not found (USB unplugged?)"
            case .busy(let s): return "Dazzle in use by another program (\(s))"
            case .setup(let s): return "Dazzle setup failed: \(s)"
            }
        }
    }

    /// Called on the capture thread with each complete frame (YUYV). Keep it short: copy and hand off.
    var onFrame: ((UnsafeBufferPointer<UInt8>) -> Void)?
    /// Called once when the stream stops by itself (unplugged, Mac asleep, transfer errors).
    var onStop: ((String) -> Void)?
    private(set) var signalLocked = false

    private var ctx: OpaquePointer?
    /// One libusb context for the whole app, never closed: on macOS libusb_exit can wait forever after the Dazzle
    /// was unplugged (seen when the Mac left the Studio Display it was plugged into), and capture never restarted.
    private static let sharedCtx: OpaquePointer? = { var c: OpaquePointer?; return libusb_init(&c) == 0 ? c : nil }()
    private var handle: OpaquePointer?
    private var transfers: [UnsafeMutablePointer<libusb_transfer>] = []
    private var busy: [Bool] = []
    private let stopLock = NSLock()
    private var stopFlag = false
    private var stopRequested: Bool {
        get { stopLock.lock(); defer { stopLock.unlock() }; return stopFlag }
        set { stopLock.lock(); stopFlag = newValue; stopLock.unlock() }
    }
    private let looping = DispatchGroup()  // entered while the capture thread runs
    private var pktSize = 0

    // frame assembly (capture thread only)
    private var frame: UnsafeMutablePointer<UInt8>
    private var fieldPos = 0
    private var curTop = -1
    private var haveTop = false, haveBottom = false

    init() {
        frame = .allocate(capacity: Self.frameBytes)
        for i in stride(from: 0, to: Self.frameBytes, by: 2) { frame[i] = 16; frame[i + 1] = 128 }  // black
    }

    deinit { frame.deallocate() }

    // MARK: em28xx registers and I2C

    private func regRead(_ reg: UInt8) -> Int {
        var v: UInt8 = 0
        let r = libusb_control_transfer(handle, 0xC0, 0, 0, UInt16(reg), &v, 1, 1000)
        return r == 1 ? Int(v) : -1
    }

    @discardableResult private func regWrite(_ reg: UInt8, _ val: UInt8) -> Bool {
        var v = val
        return libusb_control_transfer(handle, 0x40, 0, 0, UInt16(reg), &v, 1, 1000) == 1
    }

    private func regWrite(_ reg: UInt8, _ bytes: [UInt8]) {
        var b = bytes
        _ = libusb_control_transfer(handle, 0x40, 0, 0, UInt16(reg), &b, UInt16(b.count), 1000)
    }

    private func regWriteBits(_ reg: UInt8, _ val: UInt8, mask: UInt8) {
        let old = regRead(reg)
        if old >= 0 { regWrite(reg, (UInt8(old) & ~mask) | (val & mask)) }
    }

    private func i2cWait() -> Bool {
        for _ in 0..<40 {
            let s = regRead(0x05)
            if s == 0 { return true }
            if s == 0x10 || s < 0 { return false }  // no ACK / USB error
            usleep(1000)
        }
        return false
    }

    private func i2cSend(_ bytes: [UInt8], stop: Bool) -> Bool {
        var b = bytes
        let r = libusb_control_transfer(handle, 0x40, stop ? 2 : 3, 0, Self.saaAddr, &b, UInt16(b.count), 1000)
        return r == Int32(b.count) && i2cWait()
    }

    @discardableResult private func saaWrite(_ reg: UInt8, _ val: UInt8) -> Bool { i2cSend([reg, val], stop: true) }

    private func saaRead(_ reg: UInt8) -> Int {
        guard i2cSend([reg], stop: false) else { return -1 }
        var v: UInt8 = 0
        guard libusb_control_transfer(handle, 0xC0, 2, 0, Self.saaAddr, &v, 1, 1000) == 1 else { return -1 }
        return regRead(0x05) == 0x10 ? -1 : Int(v)
    }

    private static let saa7113Init: [(UInt8, UInt8)] = [
        (0x01, 0x08), (0x02, 0xc0), (0x03, 0x30), (0x04, 0x00), (0x05, 0x00), (0x06, 0x89), (0x07, 0x0d),
        (0x08, 0x88), (0x09, 0x01), (0x0a, 0x80), (0x0b, 0x47), (0x0c, 0x40), (0x0d, 0x00), (0x0e, 0x01),
        (0x0f, 0x2a), (0x10, 0x08), (0x11, 0x0c), (0x12, 0x07), (0x13, 0x00), (0x14, 0x00), (0x15, 0x00),
        (0x16, 0x00), (0x17, 0x00),
    ]

    private func setup() throws {
        guard regRead(0x0a) >= 0 else { throw CaptureError.setup("no answer from the EM2820") }
        regWrite(0x0f, 0x07)  // 12 MHz
        regWrite(0x06, 0x40)  // I2C 100 kHz
        guard saaRead(0x00) >= 0 else { throw CaptureError.setup("SAA7113 not answering on I2C") }
        for (r, v) in Self.saa7113Init where !saaWrite(r, v) { throw CaptureError.setup("SAA7113 write \(r)") }
        saaWrite(0x02, 0xc0)  // composite input (mode 0)
        saaWrite(0x09, 0x01)
        usleep(300_000)  // let the decoder lock
        let st = saaRead(0x1f)
        signalLocked = st >= 0 && st & 0x40 == 0

        let w = Self.width, fh = Self.height / 2
        regWriteBits(0x27, 0x14 | 0x20, mask: 0x3f)  // YUYV
        regWrite(0x10, 0x10)
        regWrite(0x11, 0x11)  // interlaced, CCIR656
        regWrite(0x28, [1, UInt8((w - 4) >> 2), 1, UInt8((fh - 4) >> 2)])
        regWrite(0x1c, 0); regWrite(0x1d, 0)
        regWrite(0x1e, UInt8(w >> 2)); regWrite(0x1f, UInt8(fh >> 2))
        regWrite(0x1b, UInt8(((fh >> 9) & 0x02) | ((w >> 10) & 0x01)))
        regWrite(0x30, [0, 0]); regWrite(0x32, [0, 0])
        regWriteBits(0x26, 0x00, mask: 0x30)
        regWrite(0x20, [0x10, 0x00, 0x10, 0x00, 0x00, 0x00])
        regWrite(0x14, [0x20, 0x20, 0x20, 0x20, 0x00, 0x00, 0x00])
    }

    private func captureEnable(_ on: Bool) {
        regWriteBits(0x0c, on ? 0x10 : 0x00, mask: 0x10)
        if on {
            regWrite(0x48, 0x00)
            regWrite(0x12, 0x67)
            usleep(6000)
        } else {
            regWrite(0x12, 0x27)
        }
    }

    // MARK: start / stop

    func start() throws {
        stopRequested = false
        ctx = Self.sharedCtx
        guard ctx != nil else { throw CaptureError.setup("libusb_init") }
        handle = libusb_open_device_with_vid_pid(ctx, Self.vid, Self.pid)
        guard handle != nil else { closeAll(); throw CaptureError.notFound }
        let r = libusb_claim_interface(handle, Self.iface)
        guard r == 0 else { let s = String(cString: libusb_error_name(r)); closeAll(); throw CaptureError.busy(s) }
        do { try setup() } catch { closeAll(); throw error }

        // highest-bandwidth alternate setting of the video endpoint
        var cfg: UnsafeMutablePointer<libusb_config_descriptor>?
        libusb_get_active_config_descriptor(libusb_get_device(handle), &cfg)
        var bestAlt: Int32 = 0, best = 0
        if let cfg {
            let itf = cfg.pointee.interface[Int(Self.iface)]
            for a in 0..<Int(itf.num_altsetting) {
                let alt = itf.altsetting[a]
                for e in 0..<Int(alt.bNumEndpoints) {
                    let ep = alt.endpoint[e]
                    guard ep.bEndpointAddress == Self.epVideo else { continue }
                    let m = Int(ep.wMaxPacketSize & 0x7ff) * (Int((ep.wMaxPacketSize >> 11) & 3) + 1)
                    if m > best { best = m; bestAlt = Int32(a) }
                }
            }
            libusb_free_config_descriptor(cfg)
        }
        pktSize = best
        guard best > 0, libusb_set_interface_alt_setting(handle, Self.iface, bestAlt) == 0 else {
            closeAll(); throw CaptureError.setup("alternate setting \(bestAlt)")
        }
        captureEnable(true)

        DazzleCapture.current = self
        busy = Array(repeating: false, count: Self.numXfers)
        for i in 0..<Self.numXfers {
            guard let x = libusb_alloc_transfer(Self.pktsPerXfer) else { continue }
            let len = pktSize * Int(Self.pktsPerXfer)
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: len)
            libusb_fill_iso_transfer(x, handle, Self.epVideo, buf, Int32(len), Self.pktsPerXfer, isoCallback,
                                     UnsafeMutableRawPointer(bitPattern: i + 1), 1000)
            libusb_set_iso_packet_lengths(x, UInt32(pktSize))
            transfers.append(x)
            busy[i] = libusb_submit_transfer(x) == 0
        }
        guard busy.contains(true) else { closeAll(); throw CaptureError.setup("isochronous transfers refused") }

        looping.enter()
        let t = Thread { [self] in eventLoop(); looping.leave() }
        t.name = "Dazzle USB"
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Stops capture and releases the device (safe to call more than once).
    func stop() {
        stopRequested = true
        looping.wait()
    }

    private func eventLoop() {
        var reason = ""
        while !stopRequested {
            var tv = timeval(tv_sec: 0, tv_usec: 100_000)
            let r = libusb_handle_events_timeout(ctx, &tv)
            if r != 0 && r != LIBUSB_ERROR_INTERRUPTED.rawValue { reason = String(cString: libusb_error_name(r)); break }
            if !busy.contains(true) { reason = "video stream ended"; break }
        }
        let byItself = !stopRequested
        for (i, x) in transfers.enumerated() where busy[i] { libusb_cancel_transfer(x) }
        for _ in 0..<50 where busy.contains(true) {
            var tv = timeval(tv_sec: 0, tv_usec: 20_000)
            libusb_handle_events_timeout(ctx, &tv)
        }
        captureEnable(false)
        libusb_set_interface_alt_setting(handle, Self.iface, 0)
        closeAll()
        if byItself { onStop?(reason) }
    }

    private func closeAll() {
        for x in transfers {
            if !busy[transfers.firstIndex(of: x)!] {
                x.pointee.buffer?.deallocate()
                libusb_free_transfer(x)
            }
        }
        transfers.removeAll()
        if let h = handle {
            libusb_release_interface(h, Self.iface)
            libusb_close(h)
        }
        handle = nil
        ctx = nil  // the shared context stays open (see sharedCtx)
        if DazzleCapture.current === self { DazzleCapture.current = nil }
    }

    // MARK: frame assembly

    fileprivate static weak var current: DazzleCapture?
    private static let isoDescOffset = MemoryLayout<libusb_transfer>.offset(of: \.num_iso_packets)! + 4

    fileprivate func completed(_ x: UnsafeMutablePointer<libusb_transfer>) {
        guard transfers.contains(x) else { return }  // a late one from an earlier connection (one shared context)
        let idx = Int(bitPattern: x.pointee.user_data) - 1
        let status = x.pointee.status
        if status == LIBUSB_TRANSFER_COMPLETED {
            // iso_packet_desc[] is a C flexible array (Swift can't import it): it starts right after
            // num_iso_packets, an Int32, and its elements are 4-byte aligned, so there is no padding in between
            let descs = (UnsafeMutableRawPointer(x) + Self.isoDescOffset)
                .assumingMemoryBound(to: libusb_iso_packet_descriptor.self)
            var off = 0
            for i in 0..<Int(x.pointee.num_iso_packets) {
                let d = descs[i]
                if d.status == LIBUSB_TRANSFER_COMPLETED && d.actual_length > 0 {
                    packet(x.pointee.buffer + off, Int(d.actual_length))
                }
                off += Int(d.length)
            }
        }
        if !stopRequested && status != LIBUSB_TRANSFER_CANCELLED && status != LIBUSB_TRANSFER_NO_DEVICE {
            if libusb_submit_transfer(x) != 0 { busy[idx] = false }
        } else {
            busy[idx] = false
        }
    }

    private func packet(_ start: UnsafeMutablePointer<UInt8>, _ length: Int) {
        var p = start, len = length
        if len >= 4 {
            if p[0] == 0x88 && p[1] == 0x88 && p[2] == 0x88 && p[3] == 0x88 {
                p += 4; len -= 4
            } else if (p[0] == 0x22 && p[1] == 0x5a) || (p[0] == 0x33 && p[1] == 0x95) {
                let top = p[2] & 1 == 0
                if top {
                    if haveTop && haveBottom { emit() }
                    haveTop = false; haveBottom = false
                }
                curTop = top ? 1 : 0
                if top { haveTop = true } else if haveTop { haveBottom = true }
                fieldPos = 0
                p += 4; len -= 4
            }
        }
        guard curTop >= 0, len > 0 else { return }
        let bpl = Self.width * 2, fieldBytes = bpl * (Self.height / 2)
        while len > 0 && fieldPos < fieldBytes {
            let line = fieldPos / bpl, col = fieldPos % bpl
            let n = min(bpl - col, len)
            (frame + (line * 2 + (curTop == 1 ? 0 : 1)) * bpl + col).update(from: p, count: n)
            fieldPos += n; p += n; len -= n
        }
    }

    private func emit() {
        onFrame?(UnsafeBufferPointer(start: frame, count: Self.frameBytes))
    }

    /// One-shot decoder check without streaming: (found, locked).
    static func probe() -> (found: Bool, locked: Bool) {
        let c = DazzleCapture()
        do { try c.start() } catch { return (false, false) }
        let locked = c.signalLocked
        c.stop()
        return (true, locked)
    }
}

private func isoCallback(_ x: UnsafeMutablePointer<libusb_transfer>?) {
    guard let x else { return }
    DazzleCapture.current?.completed(x)
}
