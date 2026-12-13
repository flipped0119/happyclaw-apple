// Adapted from nwverse/persona (apple/Persona/App/MainThreadStack.swift), MIT License. See THIRD_PARTY_NOTICES.md.
// Changes: a public capture for any suspended thread with a fixed frame budget, and frames
// formatted as crash-report lines for the hang report.
import Foundation
import MachO

/// The return addresses of a stopped thread, read from another thread (the hang watchdog).
///
/// The caller suspends the thread, calls `capture`, and resumes it; nothing in `capture`
/// allocates, takes a lock or looks a symbol up, so the suspended thread cannot be holding
/// anything it needs. Symbols are resolved afterwards with `locate`, once the thread runs again.
public enum HCMainThreadStack {
    private struct Frame {
        var next: UInt64 = 0
        var returnAddress: UInt64 = 0
    }

    /// The address without pointer-authentication bits.
    static func strip(_ value: UInt64) -> UInt64 {
        #if arch(arm64)
        return value & 0x0000_7FFF_FFFF_FFFF
        #else
        return value
        #endif
    }

    private static func readFrame(_ address: UInt64) -> Frame? {
        var frame = Frame()
        var out = vm_size_t()
        let result = withUnsafeMutablePointer(to: &frame) {
            vm_read_overwrite(mach_task_self_, vm_address_t(address), vm_size_t(MemoryLayout<Frame>.size),
                              vm_address_t(UInt(bitPattern: $0)), &out)
        }
        guard result == KERN_SUCCESS, Int(out) == MemoryLayout<Frame>.size else { return nil }
        return frame
    }

    /// The suspended `thread`'s pc, link register and frame-pointer chain into `buffer`, innermost
    /// first. Returns how many addresses were written.
    public static func capture(_ thread: thread_act_t, buffer: UnsafeMutablePointer<UInt64>, capacity: Int) -> Int {
        var pc: UInt64 = 0
        var lr: UInt64 = 0
        var fp: UInt64 = 0
        #if arch(arm64)
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(thread, ARM_THREAD_STATE64, $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            pc = strip(UInt64(state.__pc))
            lr = strip(UInt64(state.__lr))
            fp = strip(UInt64(state.__fp))
        }
        #elseif arch(x86_64)
        var state = x86_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<x86_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(thread, x86_THREAD_STATE64, $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            pc = UInt64(state.__rip)
            fp = UInt64(state.__rbp)
        }
        #else
        let result = KERN_FAILURE
        #endif
        guard result == KERN_SUCCESS, capacity > 0 else { return 0 }

        var frames = 0
        if pc != 0 {
            buffer[frames] = pc
            frames += 1
        }
        if lr != 0, lr != pc, frames < capacity {
            buffer[frames] = lr
            frames += 1
        }
        for _ in 0..<(capacity + 2) {
            guard frames < capacity, fp != 0, fp & 0x7 == 0, let frame = readFrame(fp) else { break }
            let returnAddress = strip(frame.returnAddress)
            if returnAddress != 0 {
                buffer[frames] = returnAddress
                frames += 1
            }
            let next = strip(frame.next)
            guard next > fp, next - fp < 16 * 1024 * 1024 else { break }
            fp = next
        }
        return frames
    }

    /// Runs `capture` once on the calling thread, which is never suspended, so whatever the Swift
    /// runtime resolves lazily on that path (type metadata, in an unoptimized build) is resolved
    /// before the first real sample: a lazy lookup between suspend and resume could wait on a
    /// lock the suspended main thread holds. The result is discarded.
    public static func warmUp(buffer: UnsafeMutablePointer<UInt64>, capacity: Int) {
        _ = capture(pthread_mach_thread_np(pthread_self()), buffer: buffer, capacity: capacity)
    }

    /// Suspends `thread`, copies its stack into `buffer` and resumes it.
    public static func sample(_ thread: thread_act_t, buffer: UnsafeMutablePointer<UInt64>, capacity: Int) -> [UInt64] {
        // Suspending the calling thread would never return.
        guard thread != pthread_mach_thread_np(pthread_self()), capacity > 0,
              thread_suspend(thread) == KERN_SUCCESS else { return [] }
        // Nothing between suspend and resume allocates: the buffer belongs to the caller.
        let count = capture(thread, buffer: buffer, capacity: capacity)
        _ = thread_resume(thread)
        return Array(UnsafeBufferPointer(start: buffer, count: count))
    }

    /// One frame as a crash report writes it: binary, offset into it, and the symbol where the
    /// system gives one (an App Store build's own symbols are stripped; binary, UUID and offset
    /// symbolicate it with the dSYM).
    public struct Located: Equatable, Sendable, Codable {
        public var image: String
        public var uuid: String?
        public var offset: UInt64
        public var symbol: String?

        public var line: String {
            let base = "\(image) +0x\(String(offset, radix: 16))"
            let id = uuid.map { " <\($0)>" } ?? ""
            return symbol.map { "\(base) \($0)\(id)" } ?? base + id
        }
    }

    /// Where each address lies (`dladdr`). Call only after the sampled thread was resumed.
    public static func locate(_ addresses: [UInt64]) -> [Located] {
        var uuids: [UInt: String?] = [:]
        return addresses.map { address in
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: UInt(address)), dladdr(pointer, &info) != 0,
                  let base = info.dli_fbase else {
                return Located(image: "?", uuid: nil, offset: address, symbol: nil)
            }
            let key = UInt(bitPattern: base)
            let image = info.dli_fname.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
            if uuids[key] == nil { uuids[key] = uuid(of: base) }
            var symbol: String?
            if let name = info.dli_sname {
                let text = String(cString: name)
                if text != "<redacted>" { symbol = text }
            }
            return Located(image: image, uuid: uuids[key] ?? nil, offset: UInt64(UInt(bitPattern: pointer) - key), symbol: symbol)
        }
    }

    /// The Mach-O header's LC_UUID at `base`, as a crash report writes it.
    private static func uuid(of base: UnsafeMutableRawPointer) -> String? {
        let header = base.assumingMemoryBound(to: mach_header_64.self)
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var command = UnsafeRawPointer(base).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.assumingMemoryBound(to: load_command.self).pointee
            if load.cmd == UInt32(LC_UUID) {
                let id = command.assumingMemoryBound(to: uuid_command.self).pointee.uuid
                return UUID(uuid: id).uuidString
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        return nil
    }
}
