import Foundation
import Darwin

/// Single-producer / single-consumer float ring buffer.
///
/// The producer is the realtime CoreAudio IOProc; the consumer is the writer
/// thread. Both critical sections are just a copy of a few thousand floats, so
/// the lock is held for microseconds and file I/O always happens outside it.
final class AudioRingBuffer {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var head = 0            // read position
    private var count = 0          // samples currently stored
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage = .allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// Producer side. Overflowing samples are dropped (should not happen with an
    /// 8s buffer and a 15ms drain loop). Returns how many were actually stored, so a
    /// caller that keeps several buffers in lockstep can notice a drop.
    @discardableResult
    func write(_ src: UnsafePointer<Float>, _ n: Int) -> Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let writable = min(n, capacity - count)
        var tail = (head + count) % capacity
        var i = 0
        while i < writable {
            storage[tail] = src[i]
            tail += 1
            if tail == capacity { tail = 0 }
            i += 1
        }
        count += writable
        return writable
    }

    /// Producer side: `n` samples of silence. Returns how many were stored.
    @discardableResult
    func writeSilence(_ n: Int) -> Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let writable = min(n, capacity - count)
        var tail = (head + count) % capacity
        var i = 0
        while i < writable {
            storage[tail] = 0
            tail += 1
            if tail == capacity { tail = 0 }
            i += 1
        }
        count += writable
        return writable
    }

    var availableCount: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return count
    }

    /// Room left for the producer.
    var freeCount: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return capacity - count
    }

    /// Consumer side. Returns how many samples were copied into `dst`.
    func read(_ dst: UnsafeMutablePointer<Float>, _ n: Int) -> Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let readable = min(n, count)
        var h = head
        var i = 0
        while i < readable {
            dst[i] = storage[h]
            h += 1
            if h == capacity { h = 0 }
            i += 1
        }
        head = h
        count -= readable
        return readable
    }
}
