import AppKit
import IOKit
import IOKit.pwr_mgt

/// Tells when a MacBook's lid is closed (open → closed transitions only).
///
/// Three sources, so a close is never missed: the power-management "clamshell state changed"
/// message, a check right before the system sleeps (closing the lid on battery sleeps the Mac at
/// once), and a light registry poll while someone is listening (`isWatching`). A lid that was
/// already closed when watching started (clamshell mode with an external display) doesn't count:
/// only closing it does.
@MainActor
final class LidMonitor {
    var onLidClosed: (() -> Void)?

    /// Turns the safety-net poll on or off; cheap enough to leave on while keep-awake is active.
    var isWatching = false {
        didSet {
            guard isWatching != oldValue else { return }
            wasClosed = Self.isLidClosed
            pollTimer?.invalidate()
            pollTimer = nil
            guard isWatching else { return }
            let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
            timer.tolerance = 1
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
        }
    }

    private var wasClosed = LidMonitor.isLidClosed
    private var pollTimer: Timer?
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var sleepObserver: NSObjectProtocol?

    /// `iokit_family_msg(sub_iokit_powermanagement, 0x100)`; the argument's bit 0 is "lid closed".
    nonisolated fileprivate static let clamshellStateChangeMessage: UInt32 = 0xE003_4100

    init() {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if root != 0, let port = IONotificationPortCreate(kIOMainPortDefault) {
            self.port = port
            IONotificationPortSetDispatchQueue(port, .main)
            let context = Unmanaged.passUnretained(self).toOpaque()
            let result = IOServiceAddInterestNotification(port, root, "IOGeneralInterest", lidInterestCallback, context, &notifier)
            if result != KERN_SUCCESS { NSLog("ControlBar: lid notifications unavailable (\(result))") }
        }
        if root != 0 { IOObjectRelease(root) }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    /// Reads the lid state from the power-management root domain; false on Macs without a lid.
    nonisolated static var isLidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }

    fileprivate func check(closed: Bool? = nil) {
        let closed = closed ?? Self.isLidClosed
        defer { wasClosed = closed }
        if closed, !wasClosed { onLidClosed?() }
    }
}

private func lidInterestCallback(refcon: UnsafeMutableRawPointer?, service: io_service_t,
                                 messageType: UInt32, argument: UnsafeMutableRawPointer?) {
    guard messageType == LidMonitor.clamshellStateChangeMessage, let refcon else { return }
    let closed = UInt(bitPattern: argument) & 1 != 0
    let monitor = Unmanaged<LidMonitor>.fromOpaque(refcon).takeUnretainedValue()
    // Delivered on the main queue (see `IONotificationPortSetDispatchQueue`).
    MainActor.assumeIsolated { monitor.check(closed: closed) }
}
